import AVFAudio
import AudioToolbox
import Darwin
import Synchronization

enum AudioRuntimeSampleEncoding: Sendable, Hashable {
    case floatPCM
    case signedIntegerPCM

    var displayName: String {
        switch self {
        case .floatPCM:
            return "Float"
        case .signedIntegerPCM:
            return "Integer"
        }
    }
}

/// The actual sample representation audiofx supplies to AUHAL on bus 0. This
/// is separate from the AVAudioEngine graph format, which remains planar
/// Float32. Integer instances are derived from one exact physical-device ASBD,
/// preserving container size, packing, alignment, endian, and interleaving.
struct AudioRuntimeOutputFormat: Sendable, Hashable {
    let sampleRate: Double
    let encoding: AudioRuntimeSampleEncoding
    let bitDepth: UInt32
    let containerBitDepth: UInt32
    let channelCount: UInt32
    let formatFlags: AudioFormatFlags
    let bytesPerPacket: UInt32
    let framesPerPacket: UInt32
    let bytesPerFrame: UInt32

    var isInterleaved: Bool {
        formatFlags & kAudioFormatFlagIsNonInterleaved == 0
    }

    var isPacked: Bool {
        formatFlags & kAudioFormatFlagIsPacked != 0
    }

    var isAlignedHigh: Bool {
        formatFlags & kAudioFormatFlagIsAlignedHigh != 0
    }

    var isBigEndian: Bool {
        formatFlags & kAudioFormatFlagIsBigEndian != 0
    }

    var bytesPerSample: UInt32 {
        containerBitDepth / 8
    }

    var streamDescription: AudioStreamBasicDescription {
        AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: formatFlags,
            mBytesPerPacket: bytesPerPacket,
            mFramesPerPacket: framesPerPacket,
            mBytesPerFrame: bytesPerFrame,
            mChannelsPerFrame: channelCount,
            mBitsPerChannel: bitDepth,
            mReserved: 0
        )
    }

    func exactlyMatches(_ format: AudioStreamBasicDescription) -> Bool {
        abs(sampleRate - format.mSampleRate) <= 0.5
            && format.mFormatID == kAudioFormatLinearPCM
            && format.mFormatFlags == formatFlags
            && format.mBytesPerPacket == bytesPerPacket
            && format.mFramesPerPacket == framesPerPacket
            && format.mBytesPerFrame == bytesPerFrame
            && format.mChannelsPerFrame == channelCount
            && format.mBitsPerChannel == bitDepth
    }

    var summary: String {
        let encodingText = encoding == .signedIntegerPCM ? "signed integer" : "float"
        let layoutText = isInterleaved ? "interleaved" : "noninterleaved"
        let endianText = isBigEndian ? "big-endian" : "little-endian"
        let packingText: String
        if isPacked {
            packingText = "packed"
        } else if isAlignedHigh {
            packingText = "\(containerBitDepth)-bit container, high-aligned"
        } else {
            packingText = "\(containerBitDepth)-bit container, low-aligned"
        }
        return "\(bitDepth)-bit \(encodingText), \(packingText), \(layoutText), \(endianText), flags 0x\(String(format: "%X", formatFlags))"
    }

    /// Formats accepted by the allocation-free bridge converter. Both Float32
    /// and the supported signed-integer layouts are safe for live device
    /// selection; the render path handles interleaved and planar buffers.
    var isConverterSupported: Bool {
        guard sampleRate.isFinite, sampleRate > 0,
              channelCount == 2,
              framesPerPacket == 1,
              containerBitDepth.isMultiple(of: 8),
              bytesPerSample > 0,
              bytesPerFrame == bytesPerSample * (isInterleaved ? channelCount : 1),
              bytesPerPacket == bytesPerFrame else { return false }

        switch encoding {
        case .floatPCM:
            return bitDepth == 32
                && containerBitDepth == 32
                && formatFlags & kAudioFormatFlagIsFloat != 0
        case .signedIntegerPCM:
            guard formatFlags & kAudioFormatFlagIsSignedInteger != 0,
                  formatFlags & kAudioFormatFlagIsFloat == 0 else { return false }
            let supportedContainer: Bool
            switch bitDepth {
            case 16:
                supportedContainer = containerBitDepth == 16 || containerBitDepth == 32
            case 24:
                supportedContainer = containerBitDepth == 24 || containerBitDepth == 32
            case 32:
                supportedContainer = containerBitDepth == 32
            default:
                supportedContainer = false
            }
            guard supportedContainer else { return false }
            // Packed means every container bit is meaningful; padded formats
            // must describe their low/high alignment explicitly via flags.
            return !isPacked || bitDepth == containerBitDepth
        }
    }

    func hasSameSampleLayout(as other: AudioRuntimeOutputFormat) -> Bool {
        encoding == other.encoding
            && bitDepth == other.bitDepth
            && containerBitDepth == other.containerBitDepth
            && channelCount == other.channelCount
            && formatFlags == other.formatFlags
            && bytesPerPacket == other.bytesPerPacket
            && framesPerPacket == other.framesPerPacket
            && bytesPerFrame == other.bytesPerFrame
    }

    static func float32Stereo(sampleRate: Double) -> AudioRuntimeOutputFormat {
        AudioRuntimeOutputFormat(
            sampleRate: sampleRate,
            encoding: .floatPCM,
            bitDepth: 32,
            containerBitDepth: 32,
            channelCount: 2,
            formatFlags: kAudioFormatFlagsNativeFloatPacked
                | kAudioFormatFlagIsNonInterleaved,
            bytesPerPacket: 4,
            framesPerPacket: 1,
            bytesPerFrame: 4
        )
    }
}

/// Real-time-safe, single-producer/single-consumer audio bridge.
///
/// BlackHole and a USB DAC have independent hardware clocks even when both
/// advertise the same nominal sample rate. A plain FIFO therefore eventually
/// underruns or overruns. This buffer keeps monotonic positions (so full and
/// empty are never ambiguous), performs bulk copies on the normal path, and
/// occasionally stretches or contracts one frame across an entire render
/// quantum to keep the FIFO near its target fill. At a 4096-frame quantum the
/// correction is far below audibility while preventing long-running drift.
final class AudioRingBuffer: @unchecked Sendable {
    struct Diagnostics: Sendable {
        let capacityFrames: Int
        let availableFrames: Int
        let targetFillFrames: Int
        let underrunFrames: Int
        let overrunFrames: Int
        let driftCorrectionFrames: Int
    }

    private let capacity: Int
    private let mask: Int
    private let channelCount: Int
    private let targetFillFrames: Int
    private let storage: [UnsafeMutablePointer<Float>]
    private let outputFormat: AudioRuntimeOutputFormat

    // Positions are monotonically increasing. Only the producer writes
    // writePosition and only the consumer writes readPosition.
    private let writePosition = Atomic<UInt64>(0)
    private let readPosition = Atomic<UInt64>(0)
    private let underrunFrames = Atomic<Int>(0)
    private let overrunFrames = Atomic<Int>(0)
    private let driftCorrectionFrames = Atomic<Int>(0)

    // Consumer-thread-only feedback state; no synchronization is required.
    private var correctionAccumulator = 0.0

    // Ask for 32 ppm of correction per render quantum of FIFO displacement,
    // capped at 50 ppm. The two live endpoints differ by about 7 ppm, so the
    // steady-state displacement is only 7 / 32 = 0.22 quantum while the cap
    // still covers a much wider realistic hardware-clock mismatch.
    private static let correctionPPMPerQuantum = 32.0
    private static let maximumCorrectionPPM = 50.0
    private static let partsPerMillion = 1_000_000.0

    init(
        capacity requestedCapacity: Int,
        channels: Int,
        targetFill: Int,
        outputFormat: AudioRuntimeOutputFormat = .float32Stereo(sampleRate: 48_000)
    ) {
        precondition(outputFormat.isConverterSupported)
        precondition(Int(outputFormat.channelCount) == max(1, channels))
        channelCount = max(1, channels)
        targetFillFrames = max(1, targetFill)
        self.outputFormat = outputFormat

        // Power-of-two storage replaces per-sample modulo with a mask. Keep at
        // least four target quanta so normal scheduling jitter cannot fill it.
        let minimum = max(1024, requestedCapacity, targetFillFrames * 4)
        var rounded = 1
        while rounded < minimum { rounded <<= 1 }
        capacity = rounded
        mask = rounded - 1

        storage = (0..<channelCount).map { _ in
            let pointer = UnsafeMutablePointer<Float>.allocate(capacity: rounded)
            pointer.initialize(repeating: 0, count: rounded)
            return pointer
        }
    }

    deinit {
        for pointer in storage {
            pointer.deinitialize(count: capacity)
            pointer.deallocate()
        }
    }

    var availableFrames: Int {
        // This property is read by the control/UI thread while both SPSC
        // positions are moving. Reading write then read can pair a stale write
        // with a newer read, underflow the subtraction, and trap while converting
        // the wrapped UInt64 to Int. A stable read/write/read snapshot cannot do
        // that: write is monotonic and therefore cannot precede the unchanged
        // read position (apart from the intentional UInt64 wrap handled by &-).
        while true {
            let readBefore = readPosition.load(ordering: .acquiring)
            let write = writePosition.load(ordering: .acquiring)
            let readAfter = readPosition.load(ordering: .acquiring)
            guard readBefore == readAfter else { continue }

            let distance = write &- readAfter
            return Int(min(distance, UInt64(capacity)))
        }
    }

    func diagnostics() -> Diagnostics {
        Diagnostics(
            capacityFrames: capacity,
            availableFrames: availableFrames,
            targetFillFrames: targetFillFrames,
            underrunFrames: underrunFrames.load(ordering: .relaxed),
            overrunFrames: overrunFrames.load(ordering: .relaxed),
            driftCorrectionFrames: driftCorrectionFrames.load(ordering: .relaxed)
        )
    }

    func write(from buffer: AVAudioPCMBuffer) {
        // AVAudioEngine supplies the graph's Float32, deinterleaved format here.
        // Delegate to the raw ABL entry point so an AVAudioSinkNode can publish
        // synchronously from its receiver block without constructing a PCM
        // buffer or taking a second code path through the ring.
        guard buffer.format.commonFormat == .pcmFormatFloat32,
              !buffer.format.isInterleaved else { return }
        write(from: buffer.audioBufferList, frames: Int(buffer.frameLength))
    }

    /// Writes a Float32, non-interleaved AudioBufferList into the SPSC bridge.
    /// This overload is suitable for AVAudioSinkNode's receiver block and does
    /// not allocate, lock, retain, or call Objective-C from the real-time path.
    func write(from bufferList: UnsafePointer<AudioBufferList>, frames requestedFrames: Int) {
        guard requestedFrames > 0 else { return }

        // CoreAudio only exposes a mutable collection wrapper. The source data
        // remains read-only; the cast does not mutate the caller's ABL.
        let buffers = UnsafeMutableAudioBufferListPointer(
            UnsafeMutablePointer(mutating: bufferList)
        )

        let write = writePosition.load(ordering: .relaxed)
        let read = readPosition.load(ordering: .acquiring)
        let used = min(capacity, Int(write &- read))
        let writable = min(requestedFrames, capacity - used)
        guard writable > 0 else {
            overrunFrames.wrappingAdd(requestedFrames, ordering: .relaxed)
            return
        }

        let sourceChannels = min(channelCount, buffers.count)
        let destinationIndex = Int(write) & mask
        for channel in 0..<sourceChannels {
            let sourceBuffer = buffers[channel]
            guard sourceBuffer.mNumberChannels == 1,
                  let source = sourceBuffer.mData?.assumingMemoryBound(to: Float.self) else {
                zeroRing(channel: channel, destinationIndex: destinationIndex, count: writable)
                continue
            }
            let sourceFrames = min(
                writable,
                Int(sourceBuffer.mDataByteSize) / MemoryLayout<Float>.size
            )
            if sourceFrames > 0 {
                copyIntoRing(
                    channel: channel,
                    destinationIndex: destinationIndex,
                    source: source,
                    count: sourceFrames
                )
            }
            if sourceFrames < writable {
                zeroRing(
                    channel: channel,
                    destinationIndex: (destinationIndex + sourceFrames) & mask,
                    count: writable - sourceFrames
                )
            }
        }
        if sourceChannels < channelCount {
            for channel in sourceChannels..<channelCount {
                zeroRing(channel: channel, destinationIndex: destinationIndex, count: writable)
            }
        }

        if writable < requestedFrames {
            overrunFrames.wrappingAdd(requestedFrames - writable, ordering: .relaxed)
        }
        writePosition.store(write &+ UInt64(writable), ordering: .releasing)
    }

    func read(into bufferList: UnsafeMutablePointer<AudioBufferList>, frames: UInt32) {
        let outputFrames = Int(frames)
        guard outputFrames > 0 else { return }
        let buffers = UnsafeMutableAudioBufferListPointer(bufferList)

        let write = writePosition.load(ordering: .acquiring)
        let read = readPosition.load(ordering: .relaxed)
        let available = min(capacity, Int(write &- read))

        // Proportional clock-drift controller expressed in ppm. Multiplying the
        // requested rate by this callback's frame count makes its behavior
        // independent of HAL buffer size: 7 ppm always means seven one-frame
        // corrections per million output frames, whether callbacks contain 116,
        // 512, or 4096 frames. At 384 kHz that is about 2.7 interpolation blocks
        // per second for the measured endpoint drift; every other block stays on
        // the bulk-memcpy path.
        let fillError = available - targetFillFrames
        let errorInQuanta = Double(fillError) / Double(outputFrames)
        let requestedCorrectionPPM = min(
            Self.maximumCorrectionPPM,
            max(-Self.maximumCorrectionPPM, errorInQuanta * Self.correctionPPMPerQuantum)
        )
        correctionAccumulator += requestedCorrectionPPM
            * Double(outputFrames)
            / Self.partsPerMillion

        var adjustment = 0
        if correctionAccumulator >= 1,
           outputFrames > 1,
           available >= outputFrames + 1 {
            adjustment = 1
            correctionAccumulator -= 1
        } else if correctionAccumulator <= -1, outputFrames > 2, available >= outputFrames - 1 {
            adjustment = -1
            correctionAccumulator += 1
        }
        let sourceFrames = outputFrames + adjustment

        guard available >= sourceFrames else {
            // Copy all complete data that is available, then explicitly emit
            // silence. Never read unpublished or stale producer memory.
            let readable = min(outputFrames, available)
            if outputFormat.encoding == .signedIntegerPCM {
                renderSignedInteger(
                    into: buffers,
                    outputFrames: outputFrames,
                    renderedFrames: readable,
                    sourceIndex: Int(read) & mask,
                    sourceFrames: readable,
                    adjustment: 0
                )
            } else {
                renderFloat(
                    into: buffers,
                    outputFrames: outputFrames,
                    renderedFrames: readable,
                    sourceIndex: Int(read) & mask,
                    sourceFrames: readable,
                    adjustment: 0
                )
            }
            readPosition.store(read &+ UInt64(readable), ordering: .releasing)
            underrunFrames.wrappingAdd(outputFrames - readable, ordering: .relaxed)
            correctionAccumulator = 0
            return
        }

        let sourceIndex = Int(read) & mask
        if outputFormat.encoding == .signedIntegerPCM {
            renderSignedInteger(
                into: buffers,
                outputFrames: outputFrames,
                renderedFrames: outputFrames,
                sourceIndex: sourceIndex,
                sourceFrames: sourceFrames,
                adjustment: adjustment
            )
        } else {
            renderFloat(
                into: buffers,
                outputFrames: outputFrames,
                renderedFrames: outputFrames,
                sourceIndex: sourceIndex,
                sourceFrames: sourceFrames,
                adjustment: adjustment
            )
        }
        if adjustment != 0 {
            driftCorrectionFrames.wrappingAdd(adjustment, ordering: .relaxed)
        }
        readPosition.store(read &+ UInt64(sourceFrames), ordering: .releasing)
    }

    /// Copies planar Float ring storage into the exact Float32 ABL requested by
    /// AUHAL. Physical devices commonly advertise interleaved Float32 even
    /// though AVAudioEngine supplies the graph as deinterleaved Float32.
    private func renderFloat(
        into buffers: UnsafeMutableAudioBufferListPointer,
        outputFrames: Int,
        renderedFrames: Int,
        sourceIndex: Int,
        sourceFrames: Int,
        adjustment: Int
    ) {
        let bytesPerFrame = Int(outputFormat.bytesPerFrame)
        let bytesPerSample = Int(outputFormat.bytesPerSample)
        guard bytesPerFrame > 0, bytesPerSample == MemoryLayout<Float>.size else { return }

        if outputFormat.isInterleaved {
            guard let firstIndex = buffers.indices.first else { return }
            for index in buffers.indices where index != firstIndex {
                guard let data = buffers[index].mData else { continue }
                memset(data, 0, Int(buffers[index].mDataByteSize))
            }
            let buffer = buffers[firstIndex]
            guard let data = buffer.mData else { return }
            let writableFrames = min(outputFrames, Int(buffer.mDataByteSize) / bytesPerFrame)
            guard buffer.mNumberChannels >= outputFormat.channelCount else {
                memset(data, 0, writableFrames * bytesPerFrame)
                return
            }
            let framesToRender = min(renderedFrames, writableFrames)
            let destination = data.assumingMemoryBound(to: Float.self)
            for frame in 0..<framesToRender {
                for channel in 0..<channelCount {
                    let sample = ringSample(
                        channel: channel,
                        sourceIndex: sourceIndex,
                        outputFrame: frame,
                        outputFrames: outputFrames,
                        sourceFrames: sourceFrames,
                        adjustment: adjustment
                    )
                    if outputFormat.isBigEndian {
                        writeFloat(
                            sample,
                            to: data.assumingMemoryBound(to: UInt8.self).advanced(
                                by: frame * bytesPerFrame + channel * bytesPerSample
                            )
                        )
                    } else {
                        destination[frame * channelCount + channel] = sample
                    }
                }
            }
            if framesToRender < writableFrames {
                memset(
                    data.advanced(by: framesToRender * bytesPerFrame),
                    0,
                    (writableFrames - framesToRender) * bytesPerFrame
                )
            }
            return
        }

        let outputChannels = min(channelCount, buffers.count)
        for channel in 0..<outputChannels {
            let buffer = buffers[channel]
            guard let data = buffer.mData else { continue }
            let writableFrames = min(outputFrames, Int(buffer.mDataByteSize) / bytesPerFrame)
            guard buffer.mNumberChannels == 1 else {
                memset(data, 0, writableFrames * bytesPerFrame)
                continue
            }
            let framesToRender = min(renderedFrames, writableFrames)
            let destination = data.assumingMemoryBound(to: Float.self)
            if framesToRender > 0, adjustment == 0, !outputFormat.isBigEndian {
                copyFromRing(
                    channel: channel,
                    sourceIndex: sourceIndex,
                    destination: destination,
                    count: framesToRender
                )
            } else {
                for frame in 0..<framesToRender {
                    let sample = ringSample(
                        channel: channel,
                        sourceIndex: sourceIndex,
                        outputFrame: frame,
                        outputFrames: outputFrames,
                        sourceFrames: sourceFrames,
                        adjustment: adjustment
                    )
                    if outputFormat.isBigEndian {
                        writeFloat(
                            sample,
                            to: data.assumingMemoryBound(to: UInt8.self).advanced(
                                by: frame * bytesPerFrame
                            )
                        )
                    } else {
                        destination[frame] = sample
                    }
                }
            }
            if framesToRender < writableFrames {
                memset(
                    data.advanced(by: framesToRender * bytesPerFrame),
                    0,
                    (writableFrames - framesToRender) * bytesPerFrame
                )
            }
        }
        guard outputChannels < buffers.count else { return }
        for channel in outputChannels..<buffers.count {
            guard let data = buffers[channel].mData else { continue }
            memset(data, 0, min(Int(buffers[channel].mDataByteSize), outputFrames * bytesPerFrame))
        }
    }

    /// Converts planar Float ring storage directly into the exact integer ABL
    /// requested by AUHAL. The output is zeroed up front so underruns, padding,
    /// malformed channel layouts, and short CoreAudio buffers all produce
    /// deterministic silence rather than stale bytes.
    private func renderSignedInteger(
        into buffers: UnsafeMutableAudioBufferListPointer,
        outputFrames: Int,
        renderedFrames: Int,
        sourceIndex: Int,
        sourceFrames: Int,
        adjustment: Int
    ) {
        let bytesPerFrame = Int(outputFormat.bytesPerFrame)
        let bytesPerSample = Int(outputFormat.bytesPerSample)
        guard bytesPerFrame > 0, bytesPerSample > 0 else { return }

        if outputFormat.isInterleaved {
            for index in buffers.indices {
                guard let data = buffers[index].mData else { continue }
                let requestedBytes = index == buffers.startIndex
                    ? outputFrames * bytesPerFrame
                    : Int(buffers[index].mDataByteSize)
                memset(data, 0, min(requestedBytes, Int(buffers[index].mDataByteSize)))
            }
            guard let buffer = buffers.first,
                  buffer.mNumberChannels >= outputFormat.channelCount,
                  let destination = buffer.mData?.assumingMemoryBound(to: UInt8.self) else {
                return
            }
            let writableFrames = min(
                renderedFrames,
                Int(buffer.mDataByteSize) / bytesPerFrame
            )
            for frame in 0..<writableFrames {
                let frameDestination = destination.advanced(by: frame * bytesPerFrame)
                for channel in 0..<channelCount {
                    let sample = ringSample(
                        channel: channel,
                        sourceIndex: sourceIndex,
                        outputFrame: frame,
                        outputFrames: outputFrames,
                        sourceFrames: sourceFrames,
                        adjustment: adjustment
                    )
                    writeSignedInteger(
                        sample,
                        to: frameDestination.advanced(by: channel * bytesPerSample)
                    )
                }
            }
            return
        }

        for bufferIndex in buffers.indices {
            guard let data = buffers[bufferIndex].mData else { continue }
            memset(
                data,
                0,
                min(outputFrames * bytesPerFrame, Int(buffers[bufferIndex].mDataByteSize))
            )
        }
        let writableChannels = min(channelCount, buffers.count)
        for channel in 0..<writableChannels {
            let buffer = buffers[channel]
            guard buffer.mNumberChannels == 1,
                  let destination = buffer.mData?.assumingMemoryBound(to: UInt8.self) else {
                continue
            }
            let writableFrames = min(
                renderedFrames,
                Int(buffer.mDataByteSize) / bytesPerFrame
            )
            for frame in 0..<writableFrames {
                let sample = ringSample(
                    channel: channel,
                    sourceIndex: sourceIndex,
                    outputFrame: frame,
                    outputFrames: outputFrames,
                    sourceFrames: sourceFrames,
                    adjustment: adjustment
                )
                writeSignedInteger(
                    sample,
                    to: destination.advanced(by: frame * bytesPerFrame)
                )
            }
        }
    }

    @inline(__always)
    private func ringSample(
        channel: Int,
        sourceIndex: Int,
        outputFrame: Int,
        outputFrames: Int,
        sourceFrames: Int,
        adjustment: Int
    ) -> Float {
        let source = storage[channel]
        guard adjustment != 0, outputFrames > 1 else {
            return source[(sourceIndex + outputFrame) & mask]
        }
        let scale = Double(sourceFrames - 1) / Double(outputFrames - 1)
        let position = Double(outputFrame) * scale
        let lower = Int(position)
        let upper = min(lower + 1, sourceFrames - 1)
        let fraction = Float(position - Double(lower))
        let a = source[(sourceIndex + lower) & mask]
        let b = source[(sourceIndex + upper) & mask]
        return a + (b - a) * fraction
    }

    @inline(__always)
    private func writeSignedInteger(
        _ sample: Float,
        to destination: UnsafeMutablePointer<UInt8>
    ) {
        let bits = Int(outputFormat.bitDepth)
        let containerBits = Int(outputFormat.containerBitDepth)
        let containerBytes = Int(outputFormat.bytesPerSample)
        let magnitude = Int64(1) << (bits - 1)
        let minimum = -magnitude
        let maximum = magnitude - 1
        let normalized = sample.isNaN ? 0 : min(1, max(-1, Double(sample)))
        let quantized: Int64
        if normalized >= 1 {
            quantized = maximum
        } else if normalized <= -1 {
            quantized = minimum
        } else {
            quantized = min(
                maximum,
                max(minimum, Int64((normalized * Double(magnitude)).rounded()))
            )
        }
        let alignmentShift = outputFormat.isAlignedHigh
            ? containerBits - bits
            : 0
        let aligned = quantized << alignmentShift
        let raw = UInt64(bitPattern: aligned)
        for byte in 0..<containerBytes {
            let sourceByte = outputFormat.isBigEndian
                ? containerBytes - byte - 1
                : byte
            destination[byte] = UInt8(truncatingIfNeeded: raw >> (sourceByte * 8))
        }
    }

    @inline(__always)
    private func writeFloat(
        _ sample: Float,
        to destination: UnsafeMutablePointer<UInt8>
    ) {
        let raw = sample.bitPattern
        for byte in 0..<MemoryLayout<Float>.size {
            let sourceByte = outputFormat.isBigEndian
                ? MemoryLayout<Float>.size - byte - 1
                : byte
            destination[byte] = UInt8(truncatingIfNeeded: raw >> (sourceByte * 8))
        }
    }

    private func copyIntoRing(
        channel: Int,
        destinationIndex: Int,
        source: UnsafePointer<Float>,
        count: Int
    ) {
        let first = min(count, capacity - destinationIndex)
        memcpy(storage[channel].advanced(by: destinationIndex), source, first * MemoryLayout<Float>.size)
        let remaining = count - first
        if remaining > 0 {
            memcpy(storage[channel], source.advanced(by: first), remaining * MemoryLayout<Float>.size)
        }
    }

    private func copyFromRing(
        channel: Int,
        sourceIndex: Int,
        destination: UnsafeMutablePointer<Float>,
        count: Int
    ) {
        let first = min(count, capacity - sourceIndex)
        memcpy(destination, storage[channel].advanced(by: sourceIndex), first * MemoryLayout<Float>.size)
        let remaining = count - first
        if remaining > 0 {
            memcpy(destination.advanced(by: first), storage[channel], remaining * MemoryLayout<Float>.size)
        }
    }

    private func zeroRing(channel: Int, destinationIndex: Int, count: Int) {
        let first = min(count, capacity - destinationIndex)
        memset(storage[channel].advanced(by: destinationIndex), 0, first * MemoryLayout<Float>.size)
        let remaining = count - first
        if remaining > 0 {
            memset(storage[channel], 0, remaining * MemoryLayout<Float>.size)
        }
    }

}
