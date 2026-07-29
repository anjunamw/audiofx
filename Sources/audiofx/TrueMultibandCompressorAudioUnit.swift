import AVFAudio
import AudioToolbox
import Foundation
import Synchronization
// MARK: - TrueMultibandCompressorAudioUnit
// Custom v3 AUAudioUnit implementing a textbook four-band compressor, built
// because Apple's AUMultibandCompressor measurably is not one (knee-as-
// headroom instead of ratio, ~26 dB gain-reduction cap with an S-curve
// recovery, over-unity limiting at small headroom, global-only time
// constants, and a static band-split insertion loss even at neutral).
//
// Design:
//   Band split: Linkwitz-Riley 4th-order (24 dB/oct) crossover tree —
//   split at crossover 2, then each branch splits again (crossover 1 low,
//   crossover 3 high). Each branch also passes through the 2nd-order allpass
//   of the crossover it skipped, so the four bands sum to a pure allpass:
//   magnitude-flat reconstruction, which makes ratio 1:1 genuinely
//   transparent.
//   Per band: linked stereo peak detector with independent attack/release
//   ballistics, then the shared StandardCompressorMath soft-knee gain law
//   (threshold, ratio, global knee) plus per-band makeup. Detector dB and
//   gain targets are refreshed every 16 samples with per-sample gain
//   interpolation between refreshes.
//   Parameters: live — an implementorValueObserver publishes edits into a
//   Mutex-protected snapshot with a dirty flag; the render prelude copies the
//   snapshot and re-derives filter/ballistic coefficients only when it
//   changed, so the audio thread never touches Objective-C.
//   Metering: per-band detector level and applied gain reduction are
//   published through atomic bit patterns, giving the UI exact readings
//   instead of display-side estimates.
final class TrueMultibandCompressorAudioUnit: AUAudioUnit, @unchecked Sendable {
    // MARK: - Component identity
    static let subType: UInt32 = 0x746D6263       // 'tmbc'
    static let manufacturer: UInt32 = 0x61666678  // 'affx'
    static let componentDescription = AudioComponentDescription(
        componentType: kAudioUnitType_Effect,
        componentSubType: TrueMultibandCompressorAudioUnit.subType,
        componentManufacturer: TrueMultibandCompressorAudioUnit.manufacturer,
        componentFlags: 0,
        componentFlagsMask: 0
    )

    // MARK: - Parameters
    private enum ParamAddress {
        static let crossover1: AUParameterAddress = 0
        static let crossover2: AUParameterAddress = 1
        static let crossover3: AUParameterAddress = 2
        static func threshold(_ band: Int) -> AUParameterAddress { AUParameterAddress(3 + band * 5) }
        static func ratio(_ band: Int) -> AUParameterAddress { AUParameterAddress(4 + band * 5) }
        static func attack(_ band: Int) -> AUParameterAddress { AUParameterAddress(5 + band * 5) }
        static func release(_ band: Int) -> AUParameterAddress { AUParameterAddress(6 + band * 5) }
        static func makeup(_ band: Int) -> AUParameterAddress { AUParameterAddress(7 + band * 5) }
        static let knee: AUParameterAddress = 23
        static let outputGain: AUParameterAddress = 24
    }

    struct Parameters {
        var crossovers: (Double, Double, Double) = (120, 900, 4000)
        var thresholdDB: (Float, Float, Float, Float) = (-24, -24, -24, -24)
        var ratio: (Float, Float, Float, Float) = (2, 2, 2, 2)
        var attackSeconds: (Float, Float, Float, Float) = (0.020, 0.010, 0.005, 0.002)
        var releaseSeconds: (Float, Float, Float, Float) = (0.200, 0.120, 0.080, 0.060)
        var makeupDB: (Float, Float, Float, Float) = (0, 0, 0, 0)
        var kneeDB: Float = 6
        var outputGainDB: Float = 0
    }

    private let pendingParameters = Mutex(Parameters())
    private let parametersDirty = Atomic<Bool>(true)

    // MARK: - Buses
    private let _inputBus: AUAudioUnitBus
    private let _outputBus: AUAudioUnitBus
    private var _inputBusses: AUAudioUnitBusArray!
    private var _outputBusses: AUAudioUnitBusArray!
    private var _parameterTree: AUParameterTree!

    // MARK: - DSP state
    // Written either at allocateRenderResources time (before the engine
    // starts) or inside the render block; the live-parameter handoff crosses
    // threads only through pendingParameters/parametersDirty above.
    nonisolated(unsafe) private var active = Parameters()
    nonisolated(unsafe) private var cachedSampleRate: Double = 48_000
    /// 14 biquads per channel x 5 coefficients (b0 b1 b2 a1 a2), shared
    /// across channels. Order: c2 LP a/b, c2 HP a/b, AP(c3), c1 LP a/b,
    /// c1 HP a/b, AP(c1), c3 LP a/b, c3 HP a/b.
    nonisolated(unsafe) private var coefficients = [Float](repeating: 0, count: 14 * 5)
    /// Filter memory: 14 biquads x 2 channels x 2 states.
    nonisolated(unsafe) private var filterState = [Float](repeating: 0, count: 14 * 2 * 2)
    nonisolated(unsafe) private var detectorEnvelope: (Float, Float, Float, Float) = (0, 0, 0, 0)
    nonisolated(unsafe) private var currentGain: (Float, Float, Float, Float) = (1, 1, 1, 1)
    nonisolated(unsafe) private var attackCoefficient: (Float, Float, Float, Float) = (0, 0, 0, 0)
    nonisolated(unsafe) private var releaseCoefficient: (Float, Float, Float, Float) = (0, 0, 0, 0)
    nonisolated(unsafe) private var outputLinearGain: Float = 1

    private let publishedInput1 = Atomic<UInt32>(Float(-120).bitPattern)
    private let publishedInput2 = Atomic<UInt32>(Float(-120).bitPattern)
    private let publishedInput3 = Atomic<UInt32>(Float(-120).bitPattern)
    private let publishedInput4 = Atomic<UInt32>(Float(-120).bitPattern)
    private let publishedReduction1 = Atomic<UInt32>(Float(0).bitPattern)
    private let publishedReduction2 = Atomic<UInt32>(Float(0).bitPattern)
    private let publishedReduction3 = Atomic<UInt32>(Float(0).bitPattern)
    private let publishedReduction4 = Atomic<UInt32>(Float(0).bitPattern)

    /// Exact per-band detector levels in dBFS, readable from any thread.
    var bandInputLevelsDB: [Float] {
        [
            Float(bitPattern: publishedInput1.load(ordering: .relaxed)),
            Float(bitPattern: publishedInput2.load(ordering: .relaxed)),
            Float(bitPattern: publishedInput3.load(ordering: .relaxed)),
            Float(bitPattern: publishedInput4.load(ordering: .relaxed)),
        ]
    }

    /// Exact per-band applied gain reduction in dB (0 or negative), readable
    /// from any thread.
    var bandGainReductionsDB: [Float] {
        [
            Float(bitPattern: publishedReduction1.load(ordering: .relaxed)),
            Float(bitPattern: publishedReduction2.load(ordering: .relaxed)),
            Float(bitPattern: publishedReduction3.load(ordering: .relaxed)),
            Float(bitPattern: publishedReduction4.load(ordering: .relaxed)),
        ]
    }

    /// The crossover frequencies the render thread is currently using.
    var currentCrossovers: [Double] {
        pendingParameters.withLock { [$0.crossovers.0, $0.crossovers.1, $0.crossovers.2] }
    }

    /// Per-band (threshold, ratio, makeup) as currently configured.
    var currentBandSettings: [(thresholdDB: Double, ratio: Double, makeupDB: Double)] {
        pendingParameters.withLock { parameters in
            [
                (Double(parameters.thresholdDB.0), Double(parameters.ratio.0), Double(parameters.makeupDB.0)),
                (Double(parameters.thresholdDB.1), Double(parameters.ratio.1), Double(parameters.makeupDB.1)),
                (Double(parameters.thresholdDB.2), Double(parameters.ratio.2), Double(parameters.makeupDB.2)),
                (Double(parameters.thresholdDB.3), Double(parameters.ratio.3), Double(parameters.makeupDB.3)),
            ]
        }
    }

    var currentKneeDB: Double {
        pendingParameters.withLock { Double($0.kneeDB) }
    }

    // MARK: - Init
    override init(componentDescription: AudioComponentDescription, options: AudioComponentInstantiationOptions = []) throws {
        guard let defaultFormat = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2) else {
            throw NSError(
                domain: "TrueMultibandCompressorAudioUnit",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Failed to construct default stereo format"]
            )
        }
        _inputBus = try AUAudioUnitBus(format: defaultFormat)
        _outputBus = try AUAudioUnitBus(format: defaultFormat)
        try super.init(componentDescription: componentDescription, options: options)

        var parameters: [AUParameter] = []
        func add(
            _ identifier: String,
            _ name: String,
            _ address: AUParameterAddress,
            _ minimum: Float,
            _ maximum: Float,
            _ defaultValue: Float,
            _ unit: AudioUnitParameterUnit,
            flags extraFlags: AudioUnitParameterOptions = []
        ) {
            let baseFlags: AudioUnitParameterOptions = [.flag_IsReadable, .flag_IsWritable]
            let parameter = AUParameterTree.createParameter(
                withIdentifier: identifier,
                name: name,
                address: address,
                min: AUValue(minimum),
                max: AUValue(maximum),
                unit: unit,
                unitName: nil,
                flags: baseFlags.union(extraFlags),
                valueStrings: nil,
                dependentParameters: nil
            )
            parameter.value = AUValue(defaultValue)
            parameters.append(parameter)
        }

        add("crossover_1", "Crossover 1", ParamAddress.crossover1, 20, 2_000, 120, .hertz, flags: [.flag_DisplayLogarithmic])
        add("crossover_2", "Crossover 2", ParamAddress.crossover2, 100, 8_000, 900, .hertz, flags: [.flag_DisplayLogarithmic])
        add("crossover_3", "Crossover 3", ParamAddress.crossover3, 1_000, 18_000, 4_000, .hertz, flags: [.flag_DisplayLogarithmic])
        let defaults = Parameters()
        let attackDefaults = [defaults.attackSeconds.0, defaults.attackSeconds.1, defaults.attackSeconds.2, defaults.attackSeconds.3]
        let releaseDefaults = [defaults.releaseSeconds.0, defaults.releaseSeconds.1, defaults.releaseSeconds.2, defaults.releaseSeconds.3]
        for band in 0..<4 {
            let number = band + 1
            add("threshold_\(number)", "Threshold \(number)", ParamAddress.threshold(band), -100, 0, -24, .decibels)
            add("ratio_\(number)", "Ratio \(number)", ParamAddress.ratio(band), 1, 30, 2, .ratio, flags: [.flag_DisplayLogarithmic])
            add("attack_\(number)", "Attack \(number)", ParamAddress.attack(band), 0.0005, 0.5, attackDefaults[band], .seconds, flags: [.flag_DisplayLogarithmic])
            add("release_\(number)", "Release \(number)", ParamAddress.release(band), 0.02, 2, releaseDefaults[band], .seconds, flags: [.flag_DisplayLogarithmic])
            add("makeup_\(number)", "Makeup \(number)", ParamAddress.makeup(band), -24, 24, 0, .decibels)
        }
        add("knee", "Knee", ParamAddress.knee, 0, 24, 6, .decibels)
        add("output_gain", "Output Gain", ParamAddress.outputGain, -24, 24, 0, .decibels)

        _parameterTree = AUParameterTree.createTree(withChildren: parameters)
        _inputBusses = AUAudioUnitBusArray(audioUnit: self, busType: .input, busses: [_inputBus])
        _outputBusses = AUAudioUnitBusArray(audioUnit: self, busType: .output, busses: [_outputBus])

        _parameterTree.implementorValueObserver = { @Sendable [weak self] parameter, value in
            guard let self else { return }
            self.pendingParameters.withLock { Self.store(value: value, at: parameter.address, into: &$0) }
            self.parametersDirty.store(true, ordering: .releasing)
        }
    }

    private static func store(value: AUValue, at address: AUParameterAddress, into parameters: inout Parameters) {
        let floatValue = Float(value)
        switch address {
        case ParamAddress.crossover1: parameters.crossovers.0 = Double(floatValue)
        case ParamAddress.crossover2: parameters.crossovers.1 = Double(floatValue)
        case ParamAddress.crossover3: parameters.crossovers.2 = Double(floatValue)
        case ParamAddress.knee: parameters.kneeDB = floatValue
        case ParamAddress.outputGain: parameters.outputGainDB = floatValue
        default:
            let band = (Int(address) - 3) / 5
            let slot = (Int(address) - 3) % 5
            switch (band, slot) {
            case (0, 0): parameters.thresholdDB.0 = floatValue
            case (1, 0): parameters.thresholdDB.1 = floatValue
            case (2, 0): parameters.thresholdDB.2 = floatValue
            case (3, 0): parameters.thresholdDB.3 = floatValue
            case (0, 1): parameters.ratio.0 = floatValue
            case (1, 1): parameters.ratio.1 = floatValue
            case (2, 1): parameters.ratio.2 = floatValue
            case (3, 1): parameters.ratio.3 = floatValue
            case (0, 2): parameters.attackSeconds.0 = floatValue
            case (1, 2): parameters.attackSeconds.1 = floatValue
            case (2, 2): parameters.attackSeconds.2 = floatValue
            case (3, 2): parameters.attackSeconds.3 = floatValue
            case (0, 3): parameters.releaseSeconds.0 = floatValue
            case (1, 3): parameters.releaseSeconds.1 = floatValue
            case (2, 3): parameters.releaseSeconds.2 = floatValue
            case (3, 3): parameters.releaseSeconds.3 = floatValue
            case (0, 4): parameters.makeupDB.0 = floatValue
            case (1, 4): parameters.makeupDB.1 = floatValue
            case (2, 4): parameters.makeupDB.2 = floatValue
            case (3, 4): parameters.makeupDB.3 = floatValue
            default: break
            }
        }
    }

    // MARK: - Bus / parameter overrides
    override var inputBusses: AUAudioUnitBusArray { _inputBusses }
    override var outputBusses: AUAudioUnitBusArray { _outputBusses }
    override var parameterTree: AUParameterTree? {
        get { _parameterTree }
        set { }
    }

    // MARK: - Resource allocation
    override func allocateRenderResources() throws {
        try super.allocateRenderResources()
        cachedSampleRate = _outputBus.format.sampleRate
        filterState = [Float](repeating: 0, count: 14 * 2 * 2)
        detectorEnvelope = (0, 0, 0, 0)
        currentGain = (1, 1, 1, 1)
        for parameter in _parameterTree.allParameters {
            pendingParameters.withLock { Self.store(value: parameter.value, at: parameter.address, into: &$0) }
        }
        parametersDirty.store(true, ordering: .releasing)
        refreshDerivedState()
    }

    /// Copies the pending parameter snapshot and re-derives filter and
    /// ballistic coefficients. Called at allocation time and from the render
    /// prelude when the dirty flag is set.
    private func refreshDerivedState() {
        active = pendingParameters.withLock { $0 }
        let sampleRate = cachedSampleRate > 0 ? cachedSampleRate : 48_000
        let nyquistLimit = sampleRate * 0.45
        let c1 = min(max(active.crossovers.0, 20), nyquistLimit)
        var c2 = min(max(active.crossovers.1, 20), nyquistLimit)
        var c3 = min(max(active.crossovers.2, 20), nyquistLimit)
        if c2 <= c1 { c2 = min(c1 * 1.05, nyquistLimit) }
        if c3 <= c2 { c3 = min(c2 * 1.05, nyquistLimit) }

        // The coefficient buffer is written in place: the render thread calls
        // this on parameter changes and must not allocate.
        var cursor = 0
        func writeButterworth(lowPass: Bool, cutoff: Double) {
            let w0 = 2.0 * Double.pi * cutoff / sampleRate
            let cosW0 = Foundation.cos(w0)
            let sinW0 = Foundation.sin(w0)
            let alpha = sinW0 / (2.0 * 0.7071067811865476)
            let a0Inv = 1.0 / (1.0 + alpha)
            if lowPass {
                coefficients[cursor] = Float((1 - cosW0) * 0.5 * a0Inv)
                coefficients[cursor + 1] = Float((1 - cosW0) * a0Inv)
                coefficients[cursor + 2] = Float((1 - cosW0) * 0.5 * a0Inv)
            } else {
                coefficients[cursor] = Float((1 + cosW0) * 0.5 * a0Inv)
                coefficients[cursor + 1] = Float(-(1 + cosW0) * a0Inv)
                coefficients[cursor + 2] = Float((1 + cosW0) * 0.5 * a0Inv)
            }
            coefficients[cursor + 3] = Float(-2 * cosW0 * a0Inv)
            coefficients[cursor + 4] = Float((1 - alpha) * a0Inv)
            cursor += 5
        }
        func writeAllpass(cutoff: Double) {
            let w0 = 2.0 * Double.pi * cutoff / sampleRate
            let cosW0 = Foundation.cos(w0)
            let sinW0 = Foundation.sin(w0)
            let alpha = sinW0 / (2.0 * 0.7071067811865476)
            let a0Inv = 1.0 / (1.0 + alpha)
            coefficients[cursor] = Float((1 - alpha) * a0Inv)
            coefficients[cursor + 1] = Float(-2 * cosW0 * a0Inv)
            coefficients[cursor + 2] = 1
            coefficients[cursor + 3] = Float(-2 * cosW0 * a0Inv)
            coefficients[cursor + 4] = Float((1 - alpha) * a0Inv)
            cursor += 5
        }
        writeButterworth(lowPass: true, cutoff: c2)
        writeButterworth(lowPass: true, cutoff: c2)
        writeButterworth(lowPass: false, cutoff: c2)
        writeButterworth(lowPass: false, cutoff: c2)
        writeAllpass(cutoff: c3)
        writeButterworth(lowPass: true, cutoff: c1)
        writeButterworth(lowPass: true, cutoff: c1)
        writeButterworth(lowPass: false, cutoff: c1)
        writeButterworth(lowPass: false, cutoff: c1)
        writeAllpass(cutoff: c1)
        writeButterworth(lowPass: true, cutoff: c3)
        writeButterworth(lowPass: true, cutoff: c3)
        writeButterworth(lowPass: false, cutoff: c3)
        writeButterworth(lowPass: false, cutoff: c3)

        func ballistic(_ seconds: Float) -> Float {
            let bounded = max(Double(seconds), 0.0001)
            return Float(1.0 - Foundation.exp(-1.0 / (bounded * sampleRate)))
        }
        attackCoefficient = (
            ballistic(active.attackSeconds.0),
            ballistic(active.attackSeconds.1),
            ballistic(active.attackSeconds.2),
            ballistic(active.attackSeconds.3)
        )
        releaseCoefficient = (
            ballistic(active.releaseSeconds.0),
            ballistic(active.releaseSeconds.1),
            ballistic(active.releaseSeconds.2),
            ballistic(active.releaseSeconds.3)
        )
        outputLinearGain = Foundation.pow(10, active.outputGainDB / 20)
    }

    // MARK: - Render block
    override var internalRenderBlock: AUInternalRenderBlock {
        // [unowned self] is safe: AUAudioUnit outlives its render block because
        // it is retained by the owning AVAudioUnitEffect attached to the engine.
        return { [unowned self] _, timestamp, frameCount, _, outputData, _, pullInputBlock in
            guard let pullInputBlock else {
                return kAudioUnitErr_NoConnection
            }
            var pullFlags: AudioUnitRenderActionFlags = []
            let pullStatus = pullInputBlock(&pullFlags, timestamp, frameCount, 0, outputData)
            guard pullStatus == noErr else {
                return pullStatus
            }
            if self.parametersDirty.exchange(false, ordering: .acquiring) {
                self.refreshDerivedState()
            }
            let bufferList = UnsafeMutableAudioBufferListPointer(outputData)
            guard bufferList.count >= 2,
                  let leftPointer = bufferList[0].mData?.assumingMemoryBound(to: Float.self),
                  let rightPointer = bufferList[1].mData?.assumingMemoryBound(to: Float.self)
            else {
                return noErr
            }
            let frames = Int(frameCount)
            guard frames > 0 else { return noErr }
            self.process(left: leftPointer, right: rightPointer, frames: frames)
            return noErr
        }
    }

    private func process(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frames: Int) {
        var envelopes = detectorEnvelope
        var gains = currentGain
        let attack = attackCoefficient
        let release = releaseCoefficient
        let thresholds = active.thresholdDB
        let ratios = active.ratio
        let makeups = active.makeupDB
        let knee = Double(active.kneeDB)
        let outputGain = outputLinearGain
        var gainTargets = gains
        var lastReduction: (Float, Float, Float, Float) = (0, 0, 0, 0)
        var lastEnvelopeDB: (Float, Float, Float, Float) = (-120, -120, -120, -120)

        coefficients.withUnsafeBufferPointer { coefficientBuffer in
            filterState.withUnsafeMutableBufferPointer { stateBuffer in
                guard let c = coefficientBuffer.baseAddress, let z = stateBuffer.baseAddress else { return }
                func biquad(_ index: Int, _ channel: Int, _ x: Float) -> Float {
                    let cBase = index * 5
                    let zBase = (index * 2 + channel) * 2
                    let y = c[cBase] * x + z[zBase]
                    z[zBase] = c[cBase + 1] * x - c[cBase + 3] * y + z[zBase + 1]
                    z[zBase + 1] = c[cBase + 2] * x - c[cBase + 4] * y
                    return y
                }

                func gainTarget(_ envelope: Float, _ thresholdDB: Float, _ ratio: Float, _ makeupDB: Float) -> (gain: Float, reductionDB: Float, envelopeDB: Float) {
                    let envelopeDB = envelope > 1e-6 ? 20 * Foundation.log10(envelope) : -120
                    let reduction = Float(StandardCompressorMath.gainReductionDB(
                        overshootDB: Double(envelopeDB) - Double(thresholdDB),
                        ratio: Double(ratio),
                        kneeWidthDB: knee
                    ))
                    let gain = Foundation.pow(10, (reduction + makeupDB) / 20)
                    return (gain, reduction, envelopeDB)
                }

                for frame in 0..<frames {
                    let inputL = left[frame]
                    let inputR = right[frame]

                    let lowL = biquad(1, 0, biquad(0, 0, inputL))
                    let lowR = biquad(1, 1, biquad(0, 1, inputR))
                    let highL = biquad(3, 0, biquad(2, 0, inputL))
                    let highR = biquad(3, 1, biquad(2, 1, inputR))
                    let lowCompL = biquad(4, 0, lowL)
                    let lowCompR = biquad(4, 1, lowR)
                    let band1L = biquad(6, 0, biquad(5, 0, lowCompL))
                    let band1R = biquad(6, 1, biquad(5, 1, lowCompR))
                    let band2L = biquad(8, 0, biquad(7, 0, lowCompL))
                    let band2R = biquad(8, 1, biquad(7, 1, lowCompR))
                    let highCompL = biquad(9, 0, highL)
                    let highCompR = biquad(9, 1, highR)
                    let band3L = biquad(11, 0, biquad(10, 0, highCompL))
                    let band3R = biquad(11, 1, biquad(10, 1, highCompR))
                    let band4L = biquad(13, 0, biquad(12, 0, highCompL))
                    let band4R = biquad(13, 1, biquad(12, 1, highCompR))

                    let level1 = max(abs(band1L), abs(band1R))
                    let level2 = max(abs(band2L), abs(band2R))
                    let level3 = max(abs(band3L), abs(band3R))
                    let level4 = max(abs(band4L), abs(band4R))
                    envelopes.0 += (level1 > envelopes.0 ? attack.0 : release.0) * (level1 - envelopes.0)
                    envelopes.1 += (level2 > envelopes.1 ? attack.1 : release.1) * (level2 - envelopes.1)
                    envelopes.2 += (level3 > envelopes.2 ? attack.2 : release.2) * (level3 - envelopes.2)
                    envelopes.3 += (level4 > envelopes.3 ? attack.3 : release.3) * (level4 - envelopes.3)

                    if frame % 16 == 0 {
                        let t1 = gainTarget(envelopes.0, thresholds.0, ratios.0, makeups.0)
                        let t2 = gainTarget(envelopes.1, thresholds.1, ratios.1, makeups.1)
                        let t3 = gainTarget(envelopes.2, thresholds.2, ratios.2, makeups.2)
                        let t4 = gainTarget(envelopes.3, thresholds.3, ratios.3, makeups.3)
                        gainTargets = (t1.gain, t2.gain, t3.gain, t4.gain)
                        lastReduction = (t1.reductionDB, t2.reductionDB, t3.reductionDB, t4.reductionDB)
                        lastEnvelopeDB = (t1.envelopeDB, t2.envelopeDB, t3.envelopeDB, t4.envelopeDB)
                    }
                    gains.0 += 0.2 * (gainTargets.0 - gains.0)
                    gains.1 += 0.2 * (gainTargets.1 - gains.1)
                    gains.2 += 0.2 * (gainTargets.2 - gains.2)
                    gains.3 += 0.2 * (gainTargets.3 - gains.3)

                    left[frame] = (band1L * gains.0 + band2L * gains.1 + band3L * gains.2 + band4L * gains.3) * outputGain
                    right[frame] = (band1R * gains.0 + band2R * gains.1 + band3R * gains.2 + band4R * gains.3) * outputGain
                }
            }
        }

        detectorEnvelope = envelopes
        currentGain = gains
        publishedInput1.store(lastEnvelopeDB.0.bitPattern, ordering: .relaxed)
        publishedInput2.store(lastEnvelopeDB.1.bitPattern, ordering: .relaxed)
        publishedInput3.store(lastEnvelopeDB.2.bitPattern, ordering: .relaxed)
        publishedInput4.store(lastEnvelopeDB.3.bitPattern, ordering: .relaxed)
        publishedReduction1.store(lastReduction.0.bitPattern, ordering: .relaxed)
        publishedReduction2.store(lastReduction.1.bitPattern, ordering: .relaxed)
        publishedReduction3.store(lastReduction.2.bitPattern, ordering: .relaxed)
        publishedReduction4.store(lastReduction.3.bitPattern, ordering: .relaxed)
    }

    // MARK: - Registration
    nonisolated(unsafe) private static var didRegister = false
    static func register() {
        guard !didRegister else { return }
        didRegister = true
        AUAudioUnit.registerSubclass(
            TrueMultibandCompressorAudioUnit.self,
            as: componentDescription,
            name: "audiofx: TrueMultiband",
            version: 1
        )
    }
}
