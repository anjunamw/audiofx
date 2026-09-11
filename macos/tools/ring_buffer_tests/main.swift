import AVFAudio
import Darwin
import Foundation

private struct CheckFailure: Error, CustomStringConvertible {
    let description: String
}

private final class Harness {
    private(set) var passed = 0
    private(set) var failed = 0

    func run(_ name: String, _ body: () throws -> Void) {
        do {
            try body()
            passed += 1
            print("PASS  \(name)")
        } catch {
            failed += 1
            let message = "FAIL  \(name): \(error)\n"
            FileHandle.standardError.write(message.data(using: .utf8)!)
        }
    }
}

private func expectEqual<T: Equatable>(
    _ actual: T,
    _ expected: T,
    _ context: String
) throws {
    guard actual == expected else {
        throw CheckFailure(description: "\(context): expected \(expected), got \(actual)")
    }
}

private func expectSamples(
    _ actual: [Float],
    _ expected: [Float],
    _ context: String
) throws {
    guard actual.count == expected.count else {
        throw CheckFailure(
            description: "\(context): expected \(expected.count) frames, got \(actual.count)"
        )
    }
    if let mismatch = zip(actual, expected).enumerated().first(where: { $0.element.0 != $0.element.1 }) {
        throw CheckFailure(
            description: "\(context): frame \(mismatch.offset) expected \(mismatch.element.1), got \(mismatch.element.0)"
        )
    }
}

private func makeBuffer(_ channelSamples: [[Float]]) -> AVAudioPCMBuffer {
    precondition(!channelSamples.isEmpty)
    let frameCount = channelSamples[0].count
    precondition(channelSamples.allSatisfy { $0.count == frameCount })

    let format = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 48_000,
        channels: AVAudioChannelCount(channelSamples.count),
        interleaved: false
    )!
    let buffer = AVAudioPCMBuffer(
        pcmFormat: format,
        frameCapacity: AVAudioFrameCount(frameCount)
    )!
    buffer.frameLength = AVAudioFrameCount(frameCount)

    let destinations = buffer.floatChannelData!
    for channel in channelSamples.indices {
        channelSamples[channel].withUnsafeBufferPointer { source in
            destinations[channel].update(from: source.baseAddress!, count: frameCount)
        }
    }
    return buffer
}

private func makeOutputBuffer(
    frames: Int,
    channels: Int,
    initialValue: Float = 0
) -> AVAudioPCMBuffer {
    let format: AVAudioFormat
    if channels == 3 {
        let layout = AVAudioChannelLayout(
            layoutTag: kAudioChannelLayoutTag_MPEG_3_0_A
        )!
        format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            interleaved: false,
            channelLayout: layout
        )
    } else {
        format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: AVAudioChannelCount(channels),
            interleaved: false
        )!
    }

    let buffer = AVAudioPCMBuffer(
        pcmFormat: format,
        frameCapacity: AVAudioFrameCount(frames)
    )!
    buffer.frameLength = AVAudioFrameCount(frames)
    let destinations = buffer.floatChannelData!
    for channel in 0..<channels {
        destinations[channel].initialize(repeating: initialValue, count: frames)
    }
    return buffer
}

private func samples(in buffer: AVAudioPCMBuffer, channel: Int) -> [Float] {
    Array(
        UnsafeBufferPointer(
            start: buffer.floatChannelData![channel],
            count: Int(buffer.frameLength)
        )
    )
}

private func integerOutputFormat(
    bitDepth: UInt32,
    containerBitDepth: UInt32,
    interleaved: Bool,
    alignedHigh: Bool = false,
    bigEndian: Bool = false
) -> AudioRuntimeOutputFormat {
    var flags = kAudioFormatFlagIsSignedInteger
    if bitDepth == containerBitDepth { flags |= kAudioFormatFlagIsPacked }
    if !interleaved { flags |= kAudioFormatFlagIsNonInterleaved }
    if alignedHigh { flags |= kAudioFormatFlagIsAlignedHigh }
    if bigEndian { flags |= kAudioFormatFlagIsBigEndian }
    let bytesPerSample = containerBitDepth / 8
    let bytesPerFrame = bytesPerSample * (interleaved ? 2 : 1)
    return AudioRuntimeOutputFormat(
        sampleRate: 48_000,
        encoding: .signedIntegerPCM,
        bitDepth: bitDepth,
        containerBitDepth: containerBitDepth,
        channelCount: 2,
        formatFlags: flags,
        bytesPerPacket: bytesPerFrame,
        framesPerPacket: 1,
        bytesPerFrame: bytesPerFrame
    )
}

private func floatOutputFormat(
    interleaved: Bool,
    bigEndian: Bool = false
) -> AudioRuntimeOutputFormat {
    var flags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked
    if !interleaved { flags |= kAudioFormatFlagIsNonInterleaved }
    if bigEndian { flags |= kAudioFormatFlagIsBigEndian }
    let bytesPerFrame: UInt32 = interleaved ? 8 : 4
    return AudioRuntimeOutputFormat(
        sampleRate: 48_000,
        encoding: .floatPCM,
        bitDepth: 32,
        containerBitDepth: 32,
        channelCount: 2,
        formatFlags: flags,
        bytesPerPacket: bytesPerFrame,
        framesPerPacket: 1,
        bytesPerFrame: bytesPerFrame
    )
}

private func makeRuntimeOutputBuffer(
    format: AudioRuntimeOutputFormat,
    frames: Int,
    initialByte: UInt8 = 0xA5
) -> AVAudioPCMBuffer {
    var streamDescription = format.streamDescription
    let avFormat = AVAudioFormat(streamDescription: &streamDescription)!
    let buffer = AVAudioPCMBuffer(
        pcmFormat: avFormat,
        frameCapacity: AVAudioFrameCount(frames)
    )!
    buffer.frameLength = AVAudioFrameCount(frames)
    let buffers = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
    for audioBuffer in buffers {
        if let data = audioBuffer.mData {
            memset(data, Int32(initialByte), Int(audioBuffer.mDataByteSize))
        }
    }
    return buffer
}

private func floatSamples(
    in buffer: AVAudioPCMBuffer,
    format: AudioRuntimeOutputFormat,
    channel: Int
) -> [Float] {
    let buffers = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
    let bytesPerSample = Int(format.bytesPerSample)
    let bytesPerFrame = Int(format.bytesPerFrame)
    let selectedBuffer = format.isInterleaved ? buffers[0] : buffers[channel]
    let data = selectedBuffer.mData!.assumingMemoryBound(to: UInt8.self)
    return (0..<Int(buffer.frameLength)).map { frame in
        let byteOffset = frame * bytesPerFrame
            + (format.isInterleaved ? channel * bytesPerSample : 0)
        var raw: UInt32 = 0
        for byte in 0..<bytesPerSample {
            let shift = format.isBigEndian
                ? (bytesPerSample - byte - 1) * 8
                : byte * 8
            raw |= UInt32(data[byteOffset + byte]) << shift
        }
        return Float(bitPattern: raw)
    }
}

private func integerSamples(
    in buffer: AVAudioPCMBuffer,
    format: AudioRuntimeOutputFormat,
    channel: Int
) -> [Int64] {
    let buffers = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
    let bytesPerSample = Int(format.bytesPerSample)
    let bytesPerFrame = Int(format.bytesPerFrame)
    let selectedBuffer = format.isInterleaved ? buffers[0] : buffers[channel]
    let data = selectedBuffer.mData!.assumingMemoryBound(to: UInt8.self)
    let validMask = (UInt64(1) << format.bitDepth) - 1
    let signBit = UInt64(1) << (format.bitDepth - 1)

    return (0..<Int(buffer.frameLength)).map { frame in
        let byteOffset = frame * bytesPerFrame
            + (format.isInterleaved ? channel * bytesPerSample : 0)
        var raw: UInt64 = 0
        for byte in 0..<bytesPerSample {
            let shift = format.isBigEndian
                ? (bytesPerSample - byte - 1) * 8
                : byte * 8
            raw |= UInt64(data[byteOffset + byte]) << shift
        }
        if format.isAlignedHigh {
            raw >>= format.containerBitDepth - format.bitDepth
        }
        let valid = raw & validMask
        return valid & signBit == 0
            ? Int64(valid)
            : Int64(valid) - Int64(UInt64(1) << format.bitDepth)
    }
}

private func rawContainerWords(
    in buffer: AVAudioPCMBuffer,
    format: AudioRuntimeOutputFormat,
    channel: Int
) -> [UInt64] {
    let buffers = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
    let bytesPerSample = Int(format.bytesPerSample)
    let bytesPerFrame = Int(format.bytesPerFrame)
    let selectedBuffer = format.isInterleaved ? buffers[0] : buffers[channel]
    let data = selectedBuffer.mData!.assumingMemoryBound(to: UInt8.self)
    return (0..<Int(buffer.frameLength)).map { frame in
        let byteOffset = frame * bytesPerFrame
            + (format.isInterleaved ? channel * bytesPerSample : 0)
        var raw: UInt64 = 0
        for byte in 0..<bytesPerSample {
            let shift = format.isBigEndian
                ? (bytesPerSample - byte - 1) * 8
                : byte * 8
            raw |= UInt64(data[byteOffset + byte]) << shift
        }
        return raw
    }
}

private let harness = Harness()

harness.run("raw ABL stereo fidelity") {
    let ring = AudioRingBuffer(capacity: 32, channels: 2, targetFill: 4)
    let left = (0..<8).map { Float($0) / 10 }
    let right = left.map { -$0 }
    let source = makeBuffer([left, right])

    ring.write(from: source.audioBufferList, frames: Int(source.frameLength))
    let output = makeOutputBuffer(frames: 8, channels: 2, initialValue: 99)
    ring.read(into: output.mutableAudioBufferList, frames: 8)

    try expectSamples(samples(in: output, channel: 0), left, "left channel")
    try expectSamples(samples(in: output, channel: 1), right, "right channel")
    try expectEqual(ring.diagnostics().availableFrames, 0, "available frames")
}

harness.run("32-bit Float interleaved output preserves stereo and underrun silence") {
    let format = floatOutputFormat(interleaved: true)
    try expectEqual(format.isConverterSupported, true, "Float32 converter support")
    let ring = AudioRingBuffer(
        capacity: 32,
        channels: 2,
        targetFill: 4,
        outputFormat: format
    )
    let left: [Float] = [0.25, -0.5, 0.75]
    let right: [Float] = [-0.25, 0.5, -0.75]
    ring.write(from: makeBuffer([left, right]))
    let output = makeRuntimeOutputBuffer(format: format, frames: 5)
    ring.read(into: output.mutableAudioBufferList, frames: 5)

    try expectSamples(
        floatSamples(in: output, format: format, channel: 0),
        left + [0, 0],
        "interleaved Float32 left"
    )
    try expectSamples(
        floatSamples(in: output, format: format, channel: 1),
        right + [0, 0],
        "interleaved Float32 right"
    )
    try expectEqual(ring.diagnostics().underrunFrames, 2, "Float32 underrun count")
}

harness.run("32-bit Float noninterleaved big-endian output preserves samples") {
    let format = floatOutputFormat(interleaved: false, bigEndian: true)
    let ring = AudioRingBuffer(
        capacity: 32,
        channels: 2,
        targetFill: 4,
        outputFormat: format
    )
    let left: [Float] = [0.125, -0.625]
    let right: [Float] = [-0.375, 0.875]
    ring.write(from: makeBuffer([left, right]))
    let output = makeRuntimeOutputBuffer(format: format, frames: 2)
    ring.read(into: output.mutableAudioBufferList, frames: 2)

    try expectSamples(
        floatSamples(in: output, format: format, channel: 0),
        left,
        "big-endian Float32 left"
    )
    try expectSamples(
        floatSamples(in: output, format: format, channel: 1),
        right,
        "big-endian Float32 right"
    )
}

harness.run("underrun preserves audio and zero-fills remainder") {
    let ring = AudioRingBuffer(capacity: 32, channels: 2, targetFill: 8)
    ring.write(from: makeBuffer([[0.1, 0.2, 0.3], [-0.1, -0.2, -0.3]]))

    let output = makeOutputBuffer(frames: 8, channels: 2, initialValue: 99)
    ring.read(into: output.mutableAudioBufferList, frames: 8)

    try expectSamples(
        samples(in: output, channel: 0),
        [0.1, 0.2, 0.3, 0, 0, 0, 0, 0],
        "left underrun"
    )
    try expectSamples(
        samples(in: output, channel: 1),
        [-0.1, -0.2, -0.3, 0, 0, 0, 0, 0],
        "right underrun"
    )
    let diagnostics = ring.diagnostics()
    try expectEqual(diagnostics.availableFrames, 0, "available frames")
    try expectEqual(diagnostics.underrunFrames, 5, "underrun counter")
}

harness.run("empty read silences every output channel") {
    let ring = AudioRingBuffer(capacity: 32, channels: 2, targetFill: 8)
    let output = makeOutputBuffer(frames: 6, channels: 3, initialValue: 42)

    ring.read(into: output.mutableAudioBufferList, frames: 6)

    for channel in 0..<3 {
        try expectSamples(
            samples(in: output, channel: channel),
            [Float](repeating: 0, count: 6),
            "output channel \(channel)"
        )
    }
    try expectEqual(ring.diagnostics().underrunFrames, 6, "underrun counter")
}

harness.run("missing source channel is explicit silence") {
    let ring = AudioRingBuffer(capacity: 32, channels: 2, targetFill: 4)
    let mono: [Float] = [0.2, 0.4, 0.6, 0.8]
    ring.write(from: makeBuffer([mono]))

    let output = makeOutputBuffer(frames: 4, channels: 2, initialValue: 42)
    ring.read(into: output.mutableAudioBufferList, frames: 4)

    try expectSamples(samples(in: output, channel: 0), mono, "mono source")
    try expectSamples(samples(in: output, channel: 1), [0, 0, 0, 0], "missing channel")
}

harness.run("bulk copies remain ordered across physical wrap") {
    let ring = AudioRingBuffer(capacity: 1_024, channels: 2, targetFill: 64)
    let firstLeft = (0..<900).map(Float.init)
    let firstRight = firstLeft.map { -$0 }
    ring.write(from: makeBuffer([firstLeft, firstRight]))

    let discarded = makeOutputBuffer(frames: 800, channels: 2)
    ring.read(into: discarded.mutableAudioBufferList, frames: 800)

    let secondLeft = (0..<500).map { Float(10_000 + $0) }
    let secondRight = secondLeft.map { -$0 }
    ring.write(from: makeBuffer([secondLeft, secondRight]))

    let output = makeOutputBuffer(frames: 600, channels: 2)
    ring.read(into: output.mutableAudioBufferList, frames: 600)

    try expectSamples(
        samples(in: output, channel: 0),
        Array(firstLeft[800..<900]) + secondLeft,
        "wrapped left channel"
    )
    try expectSamples(
        samples(in: output, channel: 1),
        Array(firstRight[800..<900]) + secondRight,
        "wrapped right channel"
    )
    try expectEqual(ring.diagnostics().availableFrames, 0, "available frames")
}

harness.run("oversized write is bounded and counted") {
    let ring = AudioRingBuffer(capacity: 1_024, channels: 2, targetFill: 64)
    let values = (0..<1_100).map(Float.init)
    ring.write(from: makeBuffer([values, values]))

    let diagnostics = ring.diagnostics()
    try expectEqual(diagnostics.capacityFrames, 1_024, "capacity")
    try expectEqual(diagnostics.availableFrames, 1_024, "bounded fill")
    try expectEqual(diagnostics.overrunFrames, 76, "overrun counter")
}

harness.run("capacity geometry honors target fill") {
    let diagnostics = AudioRingBuffer(
        capacity: 1_500,
        channels: 2,
        targetFill: 600
    ).diagnostics()

    // Four target quanta require 2,400 frames, rounded to a power of two.
    try expectEqual(diagnostics.capacityFrames, 4_096, "rounded capacity")
    try expectEqual(diagnostics.targetFillFrames, 600, "target fill")
    try expectEqual(diagnostics.availableFrames, 0, "initial fill")
}

harness.run("high fill activates bounded ppm drift correction") {
    let targetFrames = 512
    let initialFillFrames = 768
    let quantumFrames = 64
    let callbackCount = 2_000
    let ring = AudioRingBuffer(
        capacity: 2_048,
        channels: 2,
        targetFill: targetFrames
    )
    let initial = [Float](repeating: 0.25, count: initialFillFrames)
    ring.write(from: makeBuffer([initial, initial]))

    let quantum = [Float](repeating: 0.25, count: quantumFrames)
    let source = makeBuffer([quantum, quantum])
    let output = makeOutputBuffer(frames: quantumFrames, channels: 2)
    for _ in 0..<callbackCount {
        ring.write(from: source)
        ring.read(
            into: output.mutableAudioBufferList,
            frames: UInt32(quantumFrames)
        )
    }

    let diagnostics = ring.diagnostics()
    let renderedFrames = callbackCount * quantumFrames
    // This deliberately saturated FIFO should request the documented 50 ppm
    // ceiling throughout the run. Cadence is asserted per rendered frame—not
    // per callback—so changing the HAL quantum cannot invalidate the test.
    let expectedCorrections = Int(
        floor(Double(renderedFrames) * 50 / 1_000_000)
    )
    try expectEqual(
        diagnostics.driftCorrectionFrames,
        expectedCorrections,
        "50 ppm correction cadence"
    )
    try expectEqual(
        diagnostics.availableFrames,
        initialFillFrames - diagnostics.driftCorrectionFrames,
        "FIFO displacement after correction"
    )
    try expectEqual(diagnostics.underrunFrames, 0, "underrun counter")
    try expectEqual(diagnostics.overrunFrames, 0, "overrun counter")
}

harness.run("24-bit in 32-bit high-aligned interleaved conversion clips exactly") {
    let format = integerOutputFormat(
        bitDepth: 24,
        containerBitDepth: 32,
        interleaved: true,
        alignedHigh: true
    )
    let ring = AudioRingBuffer(
        capacity: 32,
        channels: 2,
        targetFill: 4,
        outputFormat: format
    )
    let source: [Float] = [-2, -1, -0.5, 0, 0.5, 1, 2, .nan]
    ring.write(from: makeBuffer([source, Array(source.reversed())]))
    let output = makeRuntimeOutputBuffer(format: format, frames: source.count)
    ring.read(into: output.mutableAudioBufferList, frames: UInt32(source.count))

    try expectEqual(
        integerSamples(in: output, format: format, channel: 0),
        [-8_388_608, -8_388_608, -4_194_304, 0, 4_194_304, 8_388_607, 8_388_607, 0],
        "24-bit quantization"
    )
    try expectEqual(
        rawContainerWords(in: output, format: format, channel: 0)[4],
        0x4000_0000,
        "24-in-32 high alignment"
    )
}

harness.run("32-bit packed interleaved conversion preserves full-scale semantics") {
    let format = integerOutputFormat(
        bitDepth: 32,
        containerBitDepth: 32,
        interleaved: true
    )
    let ring = AudioRingBuffer(
        capacity: 32,
        channels: 2,
        targetFill: 4,
        outputFormat: format
    )
    let source: [Float] = [-1, -0.5, 0, 0.5, 1]
    ring.write(from: makeBuffer([source, source]))
    let output = makeRuntimeOutputBuffer(format: format, frames: source.count)
    ring.read(into: output.mutableAudioBufferList, frames: UInt32(source.count))

    try expectEqual(
        integerSamples(in: output, format: format, channel: 0),
        [-2_147_483_648, -1_073_741_824, 0, 1_073_741_824, 2_147_483_647],
        "32-bit quantization"
    )
}

harness.run("integer underrun zero-fills every remaining frame") {
    let format = integerOutputFormat(
        bitDepth: 24,
        containerBitDepth: 32,
        interleaved: true,
        alignedHigh: true
    )
    let ring = AudioRingBuffer(
        capacity: 32,
        channels: 2,
        targetFill: 8,
        outputFormat: format
    )
    ring.write(from: makeBuffer([[0.25, -0.25], [-0.25, 0.25]]))
    let output = makeRuntimeOutputBuffer(format: format, frames: 5)
    ring.read(into: output.mutableAudioBufferList, frames: 5)

    try expectEqual(
        integerSamples(in: output, format: format, channel: 0),
        [2_097_152, -2_097_152, 0, 0, 0],
        "integer underrun samples"
    )
    try expectEqual(ring.diagnostics().underrunFrames, 3, "integer underrun count")
}

harness.run("16-bit packed noninterleaved big-endian conversion") {
    let format = integerOutputFormat(
        bitDepth: 16,
        containerBitDepth: 16,
        interleaved: false,
        bigEndian: true
    )
    let ring = AudioRingBuffer(
        capacity: 32,
        channels: 2,
        targetFill: 4,
        outputFormat: format
    )
    ring.write(from: makeBuffer([[0.5, -0.5], [-1, 1]]))
    let output = makeRuntimeOutputBuffer(format: format, frames: 2)
    ring.read(into: output.mutableAudioBufferList, frames: 2)

    try expectEqual(
        integerSamples(in: output, format: format, channel: 0),
        [16_384, -16_384],
        "16-bit big-endian left"
    )
    try expectEqual(
        integerSamples(in: output, format: format, channel: 1),
        [-32_768, 32_767],
        "16-bit big-endian right"
    )
}

print("\n\(harness.passed) passed, \(harness.failed) failed")
if harness.failed > 0 {
    exit(1)
}
