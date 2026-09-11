import AVFAudio
import Accelerate
import Foundation
import Synchronization

// MARK: - Level metering point
// Written from audio render threads and read by the AppKit snapshot timer.
// Scalar results are published atomically once per buffer; the real-time path
// never locks and the UI never races an accumulator reset.
private let clipThresholdLinear: Float = 0.9885
let peakDecayDBPerSecond: Float = 20

enum AudioPipelineLiveUpdateError: Error, LocalizedError, Sendable {
    case graphRebuildRequired(String)
    case effectInstanceUnavailable(String)
    case parameterUnavailable(instance: String, parameter: String)
    case parameterValueMissing(instance: String, parameter: String)

    var errorDescription: String? {
        switch self {
        case .graphRebuildRequired(let reason):
            return "The audio graph must be rebuilt: \(reason)"
        case .effectInstanceUnavailable(let instance):
            return "Effect instance '\(instance)' is not present in the running graph"
        case .parameterUnavailable(let instance, let parameter):
            return "Parameter '\(parameter)' is unavailable on effect '\(instance)'"
        case .parameterValueMissing(let instance, let parameter):
            return "No configured value for parameter '\(parameter)' on effect '\(instance)'"
        }
    }
}

final class MeterPoint: @unchecked Sendable {
    let name: String
    private let rmsBits = Atomic<UInt32>(Float.zero.bitPattern)
    private let peakBits = Atomic<UInt32>(Float.zero.bitPattern)
    private let rmsLeftBits = Atomic<UInt32>(Float.zero.bitPattern)
    private let rmsRightBits = Atomic<UInt32>(Float.zero.bitPattern)
    private let peakLeftBits = Atomic<UInt32>(Float.zero.bitPattern)
    private let peakRightBits = Atomic<UInt32>(Float.zero.bitPattern)
    private let sessionPeakBits = Atomic<UInt32>(Float.zero.bitPattern)
    private let clips = Atomic<Int>(0)

    init(name: String) {
        self.name = name
    }

    var sessionPeak: Float {
        Float(bitPattern: sessionPeakBits.load(ordering: .relaxed))
    }

    var clipCount: Int {
        clips.load(ordering: .relaxed)
    }

    var currentRMS: Float {
        Float(bitPattern: rmsBits.load(ordering: .relaxed))
    }

    var currentPeak: Float {
        Float(bitPattern: peakBits.load(ordering: .relaxed))
    }

    func update(buffer: AVAudioPCMBuffer) {
        update(bufferList: buffer.audioBufferList, frames: Int(buffer.frameLength))
    }

    func update(bufferList: UnsafePointer<AudioBufferList>, frames: Int) {
        guard frames > 0 else { return }
        let buffers = UnsafeMutableAudioBufferListPointer(
            UnsafeMutablePointer(mutating: bufferList)
        )

        var sumSq: Float = 0
        var pk: Float = 0
        var sumSqL: Float = 0
        var sumSqR: Float = 0
        var pkL: Float = 0
        var pkR: Float = 0
        var channelCount = 0
        for buffer in buffers {
            guard let base = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
            let channelsInBuffer = max(1, Int(buffer.mNumberChannels))
            for channel in 0..<channelsInBuffer {
                var channelSumSq: Float = 0
                var channelPeak: Float = 0
                vDSP_svesq(
                    base.advanced(by: channel),
                    vDSP_Stride(channelsInBuffer),
                    &channelSumSq,
                    vDSP_Length(frames)
                )
                vDSP_maxmgv(
                    base.advanced(by: channel),
                    vDSP_Stride(channelsInBuffer),
                    &channelPeak,
                    vDSP_Length(frames)
                )
                sumSq += channelSumSq
                pk = max(pk, channelPeak)
                if channelCount == 0 {
                    sumSqL = channelSumSq
                    pkL = channelPeak
                } else if channelCount == 1 {
                    sumSqR = channelSumSq
                    pkR = channelPeak
                }
                channelCount += 1
            }
        }
        guard channelCount > 0 else { return }
        if channelCount == 1 {
            sumSqR = sumSqL
            pkR = pkL
        }

        let meanSquare = sumSq / Float(frames * channelCount)
        let rms = meanSquare.isFinite && meanSquare > 0 ? meanSquare.squareRoot() : 0
        rmsBits.store(rms.bitPattern, ordering: .relaxed)
        let meanSquareL = sumSqL / Float(frames)
        let rmsL = meanSquareL.isFinite && meanSquareL > 0 ? meanSquareL.squareRoot() : 0
        rmsLeftBits.store(rmsL.bitPattern, ordering: .relaxed)
        let meanSquareR = sumSqR / Float(frames)
        let rmsR = meanSquareR.isFinite && meanSquareR > 0 ? meanSquareR.squareRoot() : 0
        rmsRightBits.store(rmsR.bitPattern, ordering: .relaxed)
        let finitePeak = pk.isFinite ? pk : 0
        var pendingPeak = peakBits.load(ordering: .relaxed)
        while finitePeak > Float(bitPattern: pendingPeak) {
            let result = peakBits.compareExchange(
                expected: pendingPeak,
                desired: finitePeak.bitPattern,
                ordering: .relaxed
            )
            if result.exchanged { break }
            pendingPeak = result.original
        }
        let finitePeakL = pkL.isFinite ? pkL : 0
        var pendingPeakL = peakLeftBits.load(ordering: .relaxed)
        while finitePeakL > Float(bitPattern: pendingPeakL) {
            let result = peakLeftBits.compareExchange(
                expected: pendingPeakL,
                desired: finitePeakL.bitPattern,
                ordering: .relaxed
            )
            if result.exchanged { break }
            pendingPeakL = result.original
        }
        let finitePeakR = pkR.isFinite ? pkR : 0
        var pendingPeakR = peakRightBits.load(ordering: .relaxed)
        while finitePeakR > Float(bitPattern: pendingPeakR) {
            let result = peakRightBits.compareExchange(
                expected: pendingPeakR,
                desired: finitePeakR.bitPattern,
                ordering: .relaxed
            )
            if result.exchanged { break }
            pendingPeakR = result.original
        }

        var observed = sessionPeakBits.load(ordering: .relaxed)
        while pk > Float(bitPattern: observed) {
            let result = sessionPeakBits.compareExchange(
                expected: observed,
                desired: pk.bitPattern,
                ordering: .relaxed
            )
            if result.exchanged { break }
            observed = result.original
        }
        if pk >= clipThresholdLinear {
            clips.wrappingAdd(1, ordering: .relaxed)
        }
    }

    func latestLevels() -> (
        rms: Float,
        peak: Float,
        rmsLeft: Float,
        rmsRight: Float,
        peakLeft: Float,
        peakRight: Float
    ) {
        (
            Float(bitPattern: rmsBits.load(ordering: .relaxed)),
            Float(bitPattern: peakBits.exchange(Float.zero.bitPattern, ordering: .acquiringAndReleasing)),
            Float(bitPattern: rmsLeftBits.load(ordering: .relaxed)),
            Float(bitPattern: rmsRightBits.load(ordering: .relaxed)),
            Float(bitPattern: peakLeftBits.exchange(Float.zero.bitPattern, ordering: .acquiringAndReleasing)),
            Float(bitPattern: peakRightBits.exchange(Float.zero.bitPattern, ordering: .acquiringAndReleasing))
        )
    }
}
// MARK: - Band-split metering for multiband compressor detail
// RBJ cookbook 2nd-order Butterworth; two cascaded per edge form an LR4
// crossover matching the slope family of the multiband compressor bands.
struct Biquad {
    let b0: Float
    let b1: Float
    let b2: Float
    let a1: Float
    let a2: Float
    var z1: Float = 0
    var z2: Float = 0
    mutating func process(_ x: Float) -> Float {
        let y = b0 * x + z1
        z1 = b1 * x - a1 * y + z2
        z2 = b2 * x - a2 * y
        return y
    }
    static func butterworth(lowPass: Bool, cutoff: Double, sampleRate: Double) -> Biquad {
        let fs = sampleRate > 0 ? sampleRate : 48000
        let f = max(10.0, min(fs * 0.45, cutoff))
        let w0 = 2.0 * Double.pi * f / fs
        let cosW0 = cos(w0)
        let sinW0 = sin(w0)
        let alpha = sinW0 / (2.0 * 0.7071067811865476)
        let a0Inv = 1.0 / (1.0 + alpha)
        if lowPass {
            return Biquad(
                b0: Float((1 - cosW0) * 0.5 * a0Inv),
                b1: Float((1 - cosW0) * a0Inv),
                b2: Float((1 - cosW0) * 0.5 * a0Inv),
                a1: Float(-2 * cosW0 * a0Inv),
                a2: Float((1 - alpha) * a0Inv)
            )
        }
        return Biquad(
            b0: Float((1 + cosW0) * 0.5 * a0Inv),
            b1: Float(-(1 + cosW0) * a0Inv),
            b2: Float((1 + cosW0) * 0.5 * a0Inv),
            a1: Float(-2 * cosW0 * a0Inv),
            a2: Float((1 - alpha) * a0Inv)
        )
    }
}
// One LR4 crossover band: up to four cascaded biquads in fixed storage.
struct LR4Band {
    var s0: Biquad
    var s1: Biquad
    var s2: Biquad
    var s3: Biquad
    let stages: Int
    mutating func process(_ x: Float) -> Float {
        var y = s1.process(s0.process(x))
        if stages > 2 {
            y = s3.process(s2.process(y))
        }
        return y
    }
}
// One meter's four crossover bands. The filters live behind a Mutex so a live
// crossover edit can swap them without racing the tap thread; published dB
// values remain atomic.
struct BandFilterBank {
    var band0: LR4Band
    var band1: LR4Band
    var band2: LR4Band
    var band3: LR4Band
}
final class BandSplitMeter: @unchecked Sendable {
    private let bank: Mutex<BandFilterBank>
    private let db0Bits = Atomic<UInt32>(Float(-120).bitPattern)
    private let db1Bits = Atomic<UInt32>(Float(-120).bitPattern)
    private let db2Bits = Atomic<UInt32>(Float(-120).bitPattern)
    private let db3Bits = Atomic<UInt32>(Float(-120).bitPattern)
    private let hasData = Atomic<Bool>(false)
    private let sampleStride: Int
    private let meterSampleRate: Double

    init(crossovers: [Double], sampleRate: Double) {
        // These filters drive a display, not the signal path. Evaluating them
        // above 48 kHz adds no useful visible information, so decimate the
        // meter workload (8x at 384 kHz) and design the filters for that rate.
        sampleStride = max(1, Int((sampleRate / 48_000).rounded(.down)))
        let meterSampleRate = sampleRate / Double(sampleStride)
        self.meterSampleRate = meterSampleRate
        bank = Mutex(Self.makeBank(crossovers: crossovers, meterSampleRate: meterSampleRate))
    }

    private static func makeBank(crossovers: [Double], meterSampleRate: Double) -> BandFilterBank {
        let c1 = crossovers.count > 0 ? crossovers[0] : 120
        let c2 = crossovers.count > 1 ? crossovers[1] : 900
        let c3 = crossovers.count > 2 ? crossovers[2] : 4000
        func lp(_ f: Double) -> Biquad {
            Biquad.butterworth(lowPass: true, cutoff: f, sampleRate: meterSampleRate)
        }
        func hp(_ f: Double) -> Biquad {
            Biquad.butterworth(lowPass: false, cutoff: f, sampleRate: meterSampleRate)
        }
        return BandFilterBank(
            band0: LR4Band(s0: lp(c1), s1: lp(c1), s2: lp(c1), s3: lp(c1), stages: 2),
            band1: LR4Band(s0: hp(c1), s1: hp(c1), s2: lp(c2), s3: lp(c2), stages: 4),
            band2: LR4Band(s0: hp(c2), s1: hp(c2), s2: lp(c3), s3: lp(c3), stages: 4),
            // The top band is capped at 20 kHz so ultrasonic content (SRC
            // images, dither, AU band-limiting) never reads as gain reduction.
            band3: LR4Band(s0: hp(c3), s1: hp(c3), s2: lp(20000), s3: lp(20000), stages: 4)
        )
    }

    /// Rebuilds the crossover filters for a live crossover edit. Filter state
    /// restarts from silence, which settles within a few display frames.
    func reconfigure(crossovers: [Double]) {
        let fresh = Self.makeBank(crossovers: crossovers, meterSampleRate: meterSampleRate)
        bank.withLock { $0 = fresh }
    }

    func process(buffer: AVAudioPCMBuffer) {
        guard let channelData = buffer.floatChannelData else { return }
        let frames = Int(buffer.frameLength)
        let channels = Int(buffer.format.channelCount)
        guard frames > 0, channels > 0 else { return }
        var sum0: Double = 0
        var sum1: Double = 0
        var sum2: Double = 0
        var sum3: Double = 0
        var samples = 0
        bank.withLock { bank in
            for i in Swift.stride(from: 0, to: frames, by: sampleStride) {
                var mono: Float = 0
                for ch in 0..<channels {
                    mono += channelData[ch][i]
                }
                mono /= Float(channels)
                let y0 = bank.band0.process(mono)
                let y1 = bank.band1.process(mono)
                let y2 = bank.band2.process(mono)
                let y3 = bank.band3.process(mono)
                sum0 += Double(y0 * y0)
                sum1 += Double(y1 * y1)
                sum2 += Double(y2 * y2)
                sum3 += Double(y3 * y3)
                samples += 1
            }
        }
        guard samples > 0 else { return }
        func db(_ sum: Double) -> Float {
            let meanSquare = sum / Double(samples)
            return meanSquare.isFinite && meanSquare > 1e-12
                ? Float(10.0 * log10(meanSquare))
                : -120
        }
        db0Bits.store(db(sum0).bitPattern, ordering: .relaxed)
        db1Bits.store(db(sum1).bitPattern, ordering: .relaxed)
        db2Bits.store(db(sum2).bitPattern, ordering: .relaxed)
        db3Bits.store(db(sum3).bitPattern, ordering: .relaxed)
        hasData.store(true, ordering: .releasing)
    }

    func latest() -> [Float]? {
        guard hasData.load(ordering: .acquiring) else { return nil }
        return [
            Float(bitPattern: db0Bits.load(ordering: .relaxed)),
            Float(bitPattern: db1Bits.load(ordering: .relaxed)),
            Float(bitPattern: db2Bits.load(ordering: .relaxed)),
            Float(bitPattern: db3Bits.load(ordering: .relaxed)),
        ]
    }
}
// Display-side detail rows for one multiband compressor node. Thresholds are
// the AU-effective (clamped) values; thresholdFlags marks entries where the
// configured value fell outside the AU range. Parameter fields are refreshed
// on every live edit so the GR derivation never uses stale static gains.
final class MultibandDetail {
    let meterIndex: Int
    let instanceLabel: String
    var crossovers: [Double]
    var thresholds: [Float]
    var thresholdFlags: [Bool]
    var eqGains: [Float]
    var staticOffset: Float
    /// The AU's measured static band-split insertion loss for the configured
    /// crossovers. Subtracted from the GR derivation so a neutral compressor
    /// reads zero gain reduction instead of its own plumbing loss.
    var bandInsertionLossDB: [Float]
    let inMeter: BandSplitMeter
    let outMeter: BandSplitMeter
    var inDB: [Float] = [-100, -100, -100, -100]
    var outDB: [Float] = [-100, -100, -100, -100]
    var grDB: [Float] = [0, 0, 0, 0]
    var grValid: [Bool] = [false, false, false, false]
    init(meterIndex: Int, instanceLabel: String, crossovers: [Double], thresholds: [Float], thresholdFlags: [Bool], eqGains: [Float], staticOffset: Float, sampleRate: Double) {
        self.meterIndex = meterIndex
        self.instanceLabel = instanceLabel
        self.crossovers = crossovers
        self.thresholds = thresholds
        self.thresholdFlags = thresholdFlags
        self.eqGains = eqGains
        self.staticOffset = staticOffset
        bandInsertionLossDB = MultibandInsertionLoss.bandAverageLossDB(crossovers: crossovers).map { Float($0) }
        self.inMeter = BandSplitMeter(crossovers: crossovers, sampleRate: sampleRate)
        self.outMeter = BandSplitMeter(crossovers: crossovers, sampleRate: sampleRate)
    }
}
