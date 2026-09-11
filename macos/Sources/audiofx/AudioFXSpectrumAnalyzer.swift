import AVFAudio
import Accelerate
import Foundation
import Synchronization

/// Lock-free single-producer/single-consumer ring of decimated mono samples
/// feeding the focused-stage spectrum display.
///
/// Exactly one audio tap (the focused stage, or the stage before it for the
/// pre-effect ring) appends per ring, and only the main-queue snapshot timer
/// reads. Data cells are published before the monotonic write index with a
/// releasing store and read after an acquiring load, following the same SPSC
/// discipline as `RealtimeAudioRingBuffer`. A consumer copy is discarded when
/// the producer lapped it, so a torn window is never displayed.
final class SpectrumTapRing: @unchecked Sendable {
    static let analysisSampleCount = 4096

    private let capacity: Int
    private let mask: UInt64
    private let storage: UnsafeMutableBufferPointer<Float>
    private let writeIndex = Atomic<UInt64>(0)
    let sampleStride: Int
    let effectiveSampleRate: Double

    init(sampleRate: Double) {
        capacity = Self.analysisSampleCount * 4
        mask = UInt64(capacity - 1)
        storage = UnsafeMutableBufferPointer<Float>.allocate(capacity: capacity)
        storage.initialize(repeating: 0)
        // The display never needs content above 20 kHz, so decimate the meter
        // workload exactly like the band-split meters (8x at 384 kHz).
        sampleStride = max(1, Int((sampleRate / 48_000).rounded(.down)))
        effectiveSampleRate = sampleRate / Double(sampleStride)
    }

    deinit {
        storage.deallocate()
    }

    func append(buffer: AVAudioPCMBuffer) {
        guard let channelData = buffer.floatChannelData else { return }
        let frames = Int(buffer.frameLength)
        let channels = Int(buffer.format.channelCount)
        guard frames > 0, channels > 0 else { return }
        var write = writeIndex.load(ordering: .relaxed)
        for frame in Swift.stride(from: 0, to: frames, by: sampleStride) {
            var mono: Float = 0
            for channel in 0..<channels {
                mono += channelData[channel][frame]
            }
            storage[Int(write & mask)] = mono / Float(channels)
            write &+= 1
        }
        writeIndex.store(write, ordering: .releasing)
    }

    func append(bufferList: UnsafePointer<AudioBufferList>, frames: Int) {
        guard frames > 0 else { return }
        let buffers = UnsafeMutableAudioBufferListPointer(
            UnsafeMutablePointer(mutating: bufferList)
        )
        var channelBases: [UnsafeMutablePointer<Float>] = []
        channelBases.reserveCapacity(buffers.count)
        for buffer in buffers {
            guard buffer.mNumberChannels == 1,
                let base = buffer.mData?.assumingMemoryBound(to: Float.self)
            else { continue }
            channelBases.append(base)
        }
        guard !channelBases.isEmpty else { return }
        var write = writeIndex.load(ordering: .relaxed)
        for frame in Swift.stride(from: 0, to: frames, by: sampleStride) {
            var mono: Float = 0
            for base in channelBases {
                mono += base[frame]
            }
            storage[Int(write & mask)] = mono / Float(channelBases.count)
            write &+= 1
        }
        writeIndex.store(write, ordering: .releasing)
    }

    /// Copies the most recent `analysisSampleCount` samples into `output`.
    /// Returns false while the ring has not yet filled once, or when the
    /// producer overwrote the window mid-copy.
    func copyLatest(into output: inout [Float]) -> Bool {
        let count = Self.analysisSampleCount
        guard output.count == count else { return false }
        let write = writeIndex.load(ordering: .acquiring)
        guard write >= UInt64(count) else { return false }
        let start = write &- UInt64(count)
        for offset in 0..<count {
            output[offset] = storage[Int((start &+ UInt64(offset)) & mask)]
        }
        let writeAfter = writeIndex.load(ordering: .acquiring)
        return writeAfter &- start <= UInt64(capacity)
    }
}

/// Main-thread FFT over a spectrum ring, producing log-spaced display bins.
///
/// Calibration: a full-scale sine (peak 1.0) at a bin center reads 0 dBFS.
/// The forward `vDSP_fft_zrip` output is 2x the DFT, a real sine of amplitude
/// A contributes N*A/2 per one-sided DFT bin, and the Hann window's coherent
/// gain is 0.5, so |X| = N*A/2 and amplitude = 2 * magnitude / N.
final class AudioFXSpectrumAnalyzer {
    static let displayBinCount = 120
    static let displayMinimumHz = 20.0
    static let displayMaximumHz = 20_000.0
    static let floorDB: Float = -100

    static let displayBinFrequencies: [Double] = {
        let logMinimum = log10(displayMinimumHz)
        let logMaximum = log10(displayMaximumHz)
        return (0..<displayBinCount).map { index in
            let t = (Double(index) + 0.5) / Double(displayBinCount)
            return pow(10, logMinimum + (logMaximum - logMinimum) * t)
        }
    }()

    private let sampleCount = SpectrumTapRing.analysisSampleCount
    private let log2Count: vDSP_Length = 12
    private let fftSetup: FFTSetup
    private let window: [Float]
    private var timeSamples: [Float]
    private var windowed: [Float]
    private var realPart: [Float]
    private var imaginaryPart: [Float]
    private var magnitudes: [Float]

    init() {
        guard let setup = vDSP_create_fftsetup(log2Count, FFTRadix(kFFTRadix2)) else {
            preconditionFailure("vDSP FFT setup failed for 2^\(log2Count) points")
        }
        fftSetup = setup
        var hann = [Float](repeating: 0, count: sampleCount)
        vDSP_hann_window(&hann, vDSP_Length(sampleCount), Int32(vDSP_HANN_DENORM))
        window = hann
        timeSamples = [Float](repeating: 0, count: sampleCount)
        windowed = [Float](repeating: 0, count: sampleCount)
        realPart = [Float](repeating: 0, count: sampleCount / 2)
        imaginaryPart = [Float](repeating: 0, count: sampleCount / 2)
        magnitudes = [Float](repeating: 0, count: sampleCount / 2)
    }

    deinit {
        vDSP_destroy_fftsetup(fftSetup)
    }

    /// Reads the ring and returns display bins in dBFS, or nil while the ring
    /// is not yet readable.
    func magnitudeBins(from ring: SpectrumTapRing) -> [Float]? {
        guard ring.copyLatest(into: &timeSamples) else { return nil }
        vDSP_vmul(timeSamples, 1, window, 1, &windowed, 1, vDSP_Length(sampleCount))
        let halfCount = sampleCount / 2
        windowed.withUnsafeBufferPointer { windowedPointer in
            realPart.withUnsafeMutableBufferPointer { realPointer in
                imaginaryPart.withUnsafeMutableBufferPointer { imaginaryPointer in
                    guard let realBase = realPointer.baseAddress,
                        let imaginaryBase = imaginaryPointer.baseAddress,
                        let windowedBase = windowedPointer.baseAddress
                    else { return }
                    var split = DSPSplitComplex(realp: realBase, imagp: imaginaryBase)
                    windowedBase.withMemoryRebound(to: DSPComplex.self, capacity: halfCount) {
                        vDSP_ctoz($0, 2, &split, 1, vDSP_Length(halfCount))
                    }
                    vDSP_fft_zrip(fftSetup, &split, 1, log2Count, FFTDirection(FFT_FORWARD))
                    vDSP_zvabs(&split, 1, &magnitudes, 1, vDSP_Length(halfCount))
                }
            }
        }
        magnitudes[0] = 0

        let binHz = ring.effectiveSampleRate / Double(sampleCount)
        let amplitudeScale = Float(2.0) / Float(sampleCount)
        let logMinimum = log10(Self.displayMinimumHz)
        let logMaximum = log10(Self.displayMaximumHz)
        var bins = [Float](repeating: Self.floorDB, count: Self.displayBinCount)
        for index in 0..<Self.displayBinCount {
            let lowT = Double(index) / Double(Self.displayBinCount)
            let highT = Double(index + 1) / Double(Self.displayBinCount)
            let lowHz = pow(10, logMinimum + (logMaximum - logMinimum) * lowT)
            let highHz = pow(10, logMinimum + (logMaximum - logMinimum) * highT)
            let centerHz = Self.displayBinFrequencies[index]
            var magnitude = interpolatedMagnitude(atHz: centerHz, binHz: binHz)
            // Both bounds are clamped: display bins above Nyquist (device
            // rates below 40 kHz) otherwise produce an inverted range.
            let firstBin = max(1, Int((lowHz / binHz).rounded(.up)))
            let lastBin = min(Int((highHz / binHz).rounded(.down)), magnitudes.count - 1)
            if firstBin <= lastBin {
                for fftBin in firstBin...lastBin {
                    magnitude = max(magnitude, magnitudes[fftBin])
                }
            }
            let amplitude = magnitude * amplitudeScale
            bins[index] =
                amplitude > 1e-7
                ? max(Self.floorDB, 20 * log10(amplitude))
                : Self.floorDB
        }
        return bins
    }

    private func interpolatedMagnitude(atHz frequency: Double, binHz: Double) -> Float {
        let position = frequency / binHz
        guard position > 0 else { return 0 }
        let lowerIndex = Int(position)
        guard lowerIndex + 1 < magnitudes.count else {
            return lowerIndex < magnitudes.count ? magnitudes[lowerIndex] : 0
        }
        let fraction = Float(position - Double(lowerIndex))
        return magnitudes[lowerIndex] + fraction * (magnitudes[lowerIndex + 1] - magnitudes[lowerIndex])
    }
}

/// Lock-free SPSC ring of interleaved stereo frames for the XY oscilloscope.
/// Producer is the output sink on the audio thread; consumer is the snapshot
/// timer on the main queue. Same publication order as `SpectrumTapRing`.
final class StereoTapRing: @unchecked Sendable {
    static let analysisFrameCount = 8_192

    private let capacity: Int
    private let mask: UInt64
    private let storage: UnsafeMutableBufferPointer<Float>
    private let writeIndex = Atomic<UInt64>(0)

    init() {
        capacity = Self.analysisFrameCount * 4
        mask = UInt64(capacity - 1)
        storage = UnsafeMutableBufferPointer<Float>.allocate(capacity: capacity * 2)
        storage.initialize(repeating: 0)
    }

    deinit {
        storage.deallocate()
    }

    func append(bufferList: UnsafePointer<AudioBufferList>, frames: Int) {
        guard frames > 0 else { return }
        let buffers = UnsafeMutableAudioBufferListPointer(
            UnsafeMutablePointer(mutating: bufferList)
        )
        var left: UnsafeMutablePointer<Float>?
        var right: UnsafeMutablePointer<Float>?
        var leftStride = 1
        var rightStride = 1
        if buffers.count >= 2,
            let leftData = buffers[0].mData?.assumingMemoryBound(to: Float.self),
            let rightData = buffers[1].mData?.assumingMemoryBound(to: Float.self)
        {
            left = leftData
            right = rightData
            leftStride = max(Int(buffers[0].mNumberChannels), 1)
            rightStride = max(Int(buffers[1].mNumberChannels), 1)
        } else if buffers.count == 1,
            buffers[0].mNumberChannels >= 2,
            let interleaved = buffers[0].mData?.assumingMemoryBound(to: Float.self)
        {
            left = interleaved
            right = interleaved.advanced(by: 1)
            leftStride = Int(buffers[0].mNumberChannels)
            rightStride = Int(buffers[0].mNumberChannels)
        } else if buffers.count >= 1,
            let mono = buffers[0].mData?.assumingMemoryBound(to: Float.self)
        {
            left = mono
            right = mono
            leftStride = max(Int(buffers[0].mNumberChannels), 1)
            rightStride = leftStride
        }
        guard let left, let right else { return }
        var write = writeIndex.load(ordering: .relaxed)
        for frame in 0..<frames {
            let slot = Int(write & mask)
            storage[slot * 2] = left[frame * leftStride]
            storage[slot * 2 + 1] = right[frame * rightStride]
            write &+= 1
        }
        writeIndex.store(write, ordering: .releasing)
    }

    func copyLatest(left: inout [Float], right: inout [Float]) -> Bool {
        let count = Self.analysisFrameCount
        guard left.count == count, right.count == count else { return false }
        let write = writeIndex.load(ordering: .acquiring)
        guard write >= UInt64(count) else { return false }
        let start = write &- UInt64(count)
        for offset in 0..<count {
            let slot = Int((start &+ UInt64(offset)) & mask)
            left[offset] = storage[slot * 2]
            right[offset] = storage[slot * 2 + 1]
        }
        let writeAfter = writeIndex.load(ordering: .acquiring)
        return writeAfter &- start <= UInt64(capacity)
    }
}
