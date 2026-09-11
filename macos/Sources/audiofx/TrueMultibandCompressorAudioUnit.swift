import AVFAudio
import AudioToolbox
import CAudioFXDenormal
import Foundation
import Synchronization

// MARK: - TrueMultibandCompressorAudioUnit

/// A range-addressed multiband compressor. Each active compressor owns an
/// explicit start/end frequency, so gaps remain bit-for-bit dry (apart from
/// the optional global output gain) and no implicit low/high band is forced on
/// the user. The parameter tree is fixed at eight possible bands so hosts can
/// discover it once; `Band Count` controls how many are active at render time.
final class TrueMultibandCompressorAudioUnit: AUAudioUnit, @unchecked Sendable {
    static let maximumBandCount = 8
    static let attackMinimumSeconds: Float = 0.0005
    static let attackMaximumSeconds: Float = 0.5
    static let releaseMinimumSeconds: Float = 0.02
    static let releaseMaximumSeconds: Float = 2
    static let speedMinimum: Float = 0.01
    static let speedMaximum: Float = 40
    static let punchMinimum: Float = 0.01
    static let punchMaximum: Float = 40
    static let subType: UInt32 = 0x746D_6263  // 'tmbc'
    static let manufacturer: UInt32 = 0x6166_6678  // 'affx'
    static let componentDescription = AudioComponentDescription(
        componentType: kAudioUnitType_Effect,
        componentSubType: subType,
        componentManufacturer: manufacturer,
        componentFlags: 0,
        componentFlagsMask: 0
    )

    private enum ParamAddress {
        static let bandCount: AUParameterAddress = 0
        static let knee: AUParameterAddress = 1
        static let outputGain: AUParameterAddress = 2
        static let speed: AUParameterAddress = 3
        static let punch: AUParameterAddress = 4
        static let band1Mono: AUParameterAddress = 5
        static let bandBase: AUParameterAddress = 100
        static let bandStride: AUParameterAddress = 7

        static func start(_ band: Int) -> AUParameterAddress { bandBase + AUParameterAddress(band) * bandStride }
        static func end(_ band: Int) -> AUParameterAddress { start(band) + 1 }
        static func threshold(_ band: Int) -> AUParameterAddress { start(band) + 2 }
        static func ratio(_ band: Int) -> AUParameterAddress { start(band) + 3 }
        static func attack(_ band: Int) -> AUParameterAddress { start(band) + 4 }
        static func release(_ band: Int) -> AUParameterAddress { start(band) + 5 }
        static func makeup(_ band: Int) -> AUParameterAddress { start(band) + 6 }
    }

    struct BandParameters: Sendable {
        var startHz: Double
        var endHz: Double
        var thresholdDB: Float
        var ratio: Float
        var attackSeconds: Float
        var releaseSeconds: Float
        var makeupDB: Float
    }

    /// Fixed-capacity inline storage for the eight band slots. A Swift Array
    /// here made every render-prelude snapshot copy release the previous CoW
    /// buffer on the audio thread — a malloc-lock hazard. The tuple keeps
    /// `Parameters` a trivial (POD) value so the snapshot is a plain memcpy.
    struct BandStorage: Sendable {
        private var slots:
            (
                BandParameters, BandParameters, BandParameters, BandParameters,
                BandParameters, BandParameters, BandParameters, BandParameters
            )

        init(
            _ band1: BandParameters, _ band2: BandParameters,
            _ band3: BandParameters, _ band4: BandParameters,
            _ band5: BandParameters, _ band6: BandParameters,
            _ band7: BandParameters, _ band8: BandParameters
        ) {
            slots = (band1, band2, band3, band4, band5, band6, band7, band8)
        }

        subscript(index: Int) -> BandParameters {
            get {
                switch index {
                case 0: return slots.0
                case 1: return slots.1
                case 2: return slots.2
                case 3: return slots.3
                case 4: return slots.4
                case 5: return slots.5
                case 6: return slots.6
                default: return slots.7
                }
            }
            set {
                switch index {
                case 0: slots.0 = newValue
                case 1: slots.1 = newValue
                case 2: slots.2 = newValue
                case 3: slots.3 = newValue
                case 4: slots.4 = newValue
                case 5: slots.5 = newValue
                case 6: slots.6 = newValue
                default: slots.7 = newValue
                }
            }
        }
    }

    struct Parameters: Sendable {
        var bandCount = 4
        var bands = BandStorage(
            BandParameters(startHz: 20, endHz: 120, thresholdDB: -24, ratio: 2, attackSeconds: 0.020, releaseSeconds: 0.200, makeupDB: 0),
            BandParameters(startHz: 120, endHz: 900, thresholdDB: -24, ratio: 2, attackSeconds: 0.010, releaseSeconds: 0.120, makeupDB: 0),
            BandParameters(startHz: 900, endHz: 4_000, thresholdDB: -24, ratio: 2, attackSeconds: 0.005, releaseSeconds: 0.080, makeupDB: 0),
            BandParameters(startHz: 4_000, endHz: 20_000, thresholdDB: -24, ratio: 2, attackSeconds: 0.002, releaseSeconds: 0.060, makeupDB: 0),
            BandParameters(startHz: 10_000, endHz: 20_000, thresholdDB: -24, ratio: 2, attackSeconds: 0.002, releaseSeconds: 0.060, makeupDB: 0),
            BandParameters(startHz: 12_000, endHz: 20_000, thresholdDB: -24, ratio: 2, attackSeconds: 0.002, releaseSeconds: 0.060, makeupDB: 0),
            BandParameters(startHz: 15_000, endHz: 20_000, thresholdDB: -24, ratio: 2, attackSeconds: 0.002, releaseSeconds: 0.060, makeupDB: 0),
            BandParameters(startHz: 18_000, endHz: 20_000, thresholdDB: -24, ratio: 2, attackSeconds: 0.002, releaseSeconds: 0.060, makeupDB: 0)
        )
        var kneeDB: Float = 6
        var outputGainDB: Float = 0
        var speed: Float = 1
        var punch: Float = 1
        var band1Mono: Float = 1
    }

    static func clampedAttack(baseSeconds: Float, punch: Float) -> Float {
        min(max(baseSeconds * min(max(punch, punchMinimum), punchMaximum), attackMinimumSeconds), attackMaximumSeconds)
    }

    static func clampedRelease(baseSeconds: Float, speed: Float) -> Float {
        min(max(baseSeconds * min(max(speed, speedMinimum), speedMaximum), releaseMinimumSeconds), releaseMaximumSeconds)
    }

    private let pendingParameters = Mutex(Parameters())
    private let parametersDirty = Atomic<Bool>(true)

    private let _inputBus: AUAudioUnitBus
    private let _outputBus: AUAudioUnitBus
    private var _inputBusses: AUAudioUnitBusArray!
    private var _outputBusses: AUAudioUnitBusArray!
    private var _parameterTree: AUParameterTree!

    nonisolated(unsafe) private var active = Parameters()
    nonisolated(unsafe) private var cachedSampleRate: Double = 48_000
    /// Four biquads (LR4 high-pass + LR4 low-pass) for each possible band.
    /// Coefficients and recursive state are `Double`: at 384 kHz a 10-40 Hz
    /// band places the biquad poles at radius ~0.9999, where `Float` state
    /// rounding re-excites the resonance into a permanent limit-cycle
    /// self-oscillation (a phantom sub-bass tone). `Double` state pushes the
    /// residual below -800 dBFS, so the filters decay as the math requires.
    nonisolated(unsafe) private var coefficients = [Double](
        repeating: 0,
        count: maximumBandCount * 4 * 5
    )
    nonisolated(unsafe) private var filterState = [Double](
        repeating: 0,
        count: maximumBandCount * 4 * 2 * 2
    )
    nonisolated(unsafe) private var detectorEnvelope = [Float](repeating: 0, count: maximumBandCount * 2)
    nonisolated(unsafe) private var currentGain = [Float](repeating: 1, count: maximumBandCount * 2)
    nonisolated(unsafe) private var gainTarget = [Float](repeating: 1, count: maximumBandCount * 2)
    nonisolated(unsafe) private var attackCoefficient = [Float](repeating: 0, count: maximumBandCount)
    nonisolated(unsafe) private var releaseCoefficient = [Float](repeating: 0, count: maximumBandCount)
    nonisolated(unsafe) private var bandRangeIsValid = [Bool](repeating: true, count: maximumBandCount)
    nonisolated(unsafe) private var lastInputLeftDB = [Float](repeating: -120, count: maximumBandCount)
    nonisolated(unsafe) private var lastInputRightDB = [Float](repeating: -120, count: maximumBandCount)
    nonisolated(unsafe) private var lastReductionLeftDB = [Float](repeating: 0, count: maximumBandCount)
    nonisolated(unsafe) private var lastReductionRightDB = [Float](repeating: 0, count: maximumBandCount)
    nonisolated(unsafe) private var outputLinearGain: Float = 1

    private let publishedInputLeft = PublishedFloat8(initial: -120)
    private let publishedInputRight = PublishedFloat8(initial: -120)
    private let publishedReductionLeft = PublishedFloat8(initial: 0)
    private let publishedReductionRight = PublishedFloat8(initial: 0)

    var currentBandCount: Int {
        pendingParameters.withLock { min(max($0.bandCount, 1), Self.maximumBandCount) }
    }

    var bandInputLevelsLeftDB: [Float] {
        Array(publishedInputLeft.load().prefix(currentBandCount))
    }

    var bandInputLevelsRightDB: [Float] {
        Array(publishedInputRight.load().prefix(currentBandCount))
    }

    var bandInputLevelsDB: [Float] {
        zip(bandInputLevelsLeftDB, bandInputLevelsRightDB).map { max($0, $1) }
    }

    var bandGainReductionLeftDB: [Float] {
        Array(publishedReductionLeft.load().prefix(currentBandCount))
    }

    var bandGainReductionRightDB: [Float] {
        Array(publishedReductionRight.load().prefix(currentBandCount))
    }

    var bandGainReductionsDB: [Float] {
        zip(bandGainReductionLeftDB, bandGainReductionRightDB).map { min($0, $1) }
    }

    var currentBandRanges: [(startHz: Double, endHz: Double)] {
        pendingParameters.withLock { parameters in
            (0..<min(max(parameters.bandCount, 0), Self.maximumBandCount)).map {
                (parameters.bands[$0].startHz, parameters.bands[$0].endHz)
            }
        }
    }

    var currentBandSettings: [(thresholdDB: Double, ratio: Double, makeupDB: Double)] {
        pendingParameters.withLock { parameters in
            (0..<min(max(parameters.bandCount, 0), Self.maximumBandCount)).map {
                let band = parameters.bands[$0]
                return (Double(band.thresholdDB), Double(band.ratio), Double(band.makeupDB))
            }
        }
    }

    var currentKneeDB: Double { pendingParameters.withLock { Double($0.kneeDB) } }

    override init(
        componentDescription: AudioComponentDescription,
        options: AudioComponentInstantiationOptions = []
    ) throws {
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

        var treeParameters: [AUParameter] = []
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
            treeParameters.append(parameter)
        }

        add("band_count", "Band Count", ParamAddress.bandCount, 1, Float(Self.maximumBandCount), 4, .indexed)
        add("knee", "Knee", ParamAddress.knee, 0, 24, 6, .decibels)
        add("output_gain", "Output Gain", ParamAddress.outputGain, -24, 24, 0, .decibels)
        add("speed", "Speed", ParamAddress.speed, Self.speedMinimum, Self.speedMaximum, 1, .generic, flags: [.flag_DisplayLogarithmic])
        add("punch", "Punch", ParamAddress.punch, Self.punchMinimum, Self.punchMaximum, 1, .generic, flags: [.flag_DisplayLogarithmic])
        add("band_1_mono", "Band 1 Mono", ParamAddress.band1Mono, 0, 1, 1, .boolean)
        let defaults = Parameters()
        for band in 0..<Self.maximumBandCount {
            let number = band + 1
            let initial = defaults.bands[band]
            add("start_\(number)", "Band \(number) Start", ParamAddress.start(band), 5, 40_000, Float(initial.startHz), .hertz, flags: [.flag_DisplayLogarithmic])
            add("end_\(number)", "Band \(number) End", ParamAddress.end(band), 5, 40_000, Float(initial.endHz), .hertz, flags: [.flag_DisplayLogarithmic])
            add("threshold_\(number)", "Band \(number) Threshold", ParamAddress.threshold(band), -100, 0, initial.thresholdDB, .decibels)
            add("ratio_\(number)", "Band \(number) Ratio", ParamAddress.ratio(band), 1, 30, initial.ratio, .ratio, flags: [.flag_DisplayLogarithmic])
            add("attack_\(number)", "Band \(number) Attack", ParamAddress.attack(band), 0.0005, 0.5, initial.attackSeconds, .seconds, flags: [.flag_DisplayLogarithmic])
            add("release_\(number)", "Band \(number) Release", ParamAddress.release(band), 0.02, 2, initial.releaseSeconds, .seconds, flags: [.flag_DisplayLogarithmic])
            add("makeup_\(number)", "Band \(number) Makeup", ParamAddress.makeup(band), -24, 24, initial.makeupDB, .decibels)
        }

        _parameterTree = AUParameterTree.createTree(withChildren: treeParameters)
        _inputBusses = AUAudioUnitBusArray(audioUnit: self, busType: .input, busses: [_inputBus])
        _outputBusses = AUAudioUnitBusArray(audioUnit: self, busType: .output, busses: [_outputBus])
        _parameterTree.implementorValueObserver = { @Sendable [weak self] parameter, value in
            guard let self else { return }
            self.pendingParameters.withLock {
                Self.store(value: value, at: parameter.address, into: &$0)
            }
            self.parametersDirty.store(true, ordering: .releasing)
        }
    }

    private static func store(
        value: AUValue,
        at address: AUParameterAddress,
        into parameters: inout Parameters
    ) {
        let floatValue = Float(value)
        switch address {
        case ParamAddress.bandCount:
            parameters.bandCount = min(max(Int(floatValue.rounded()), 1), maximumBandCount)
        case ParamAddress.knee:
            parameters.kneeDB = floatValue
        case ParamAddress.outputGain:
            parameters.outputGainDB = floatValue
        case ParamAddress.speed:
            parameters.speed = min(max(floatValue, speedMinimum), speedMaximum)
        case ParamAddress.punch:
            parameters.punch = min(max(floatValue, punchMinimum), punchMaximum)
        case ParamAddress.band1Mono:
            parameters.band1Mono = floatValue >= 0.5 ? 1 : 0
        default:
            let relative = address >= ParamAddress.bandBase ? address - ParamAddress.bandBase : .max
            let band = Int(relative / ParamAddress.bandStride)
            let slot = Int(relative % ParamAddress.bandStride)
            guard band >= 0, band < maximumBandCount else { return }
            switch slot {
            case 0: parameters.bands[band].startHz = Double(floatValue)
            case 1: parameters.bands[band].endHz = Double(floatValue)
            case 2: parameters.bands[band].thresholdDB = floatValue
            case 3: parameters.bands[band].ratio = floatValue
            case 4: parameters.bands[band].attackSeconds = floatValue
            case 5: parameters.bands[band].releaseSeconds = floatValue
            case 6: parameters.bands[band].makeupDB = floatValue
            default: break
            }
        }
    }

    override var inputBusses: AUAudioUnitBusArray { _inputBusses }
    override var outputBusses: AUAudioUnitBusArray { _outputBusses }
    override var parameterTree: AUParameterTree? {
        get { _parameterTree }
        set {}
    }

    override func allocateRenderResources() throws {
        try super.allocateRenderResources()
        cachedSampleRate = _outputBus.format.sampleRate
        filterState = [Double](repeating: 0, count: Self.maximumBandCount * 4 * 2 * 2)
        detectorEnvelope = [Float](repeating: 0, count: Self.maximumBandCount * 2)
        currentGain = [Float](repeating: 1, count: Self.maximumBandCount * 2)
        gainTarget = [Float](repeating: 1, count: Self.maximumBandCount * 2)
        lastInputLeftDB = [Float](repeating: -120, count: Self.maximumBandCount)
        lastInputRightDB = [Float](repeating: -120, count: Self.maximumBandCount)
        lastReductionLeftDB = [Float](repeating: 0, count: Self.maximumBandCount)
        lastReductionRightDB = [Float](repeating: 0, count: Self.maximumBandCount)
        bandRangeIsValid = [Bool](repeating: true, count: Self.maximumBandCount)
        for parameter in _parameterTree.allParameters {
            pendingParameters.withLock {
                Self.store(value: parameter.value, at: parameter.address, into: &$0)
            }
        }
        parametersDirty.store(true, ordering: .releasing)
        refreshDerivedState()
    }

    /// Runs only at allocation or in the render prelude after an AU parameter
    /// edit. All buffers are pre-sized and the parameter snapshot is a trivial
    /// value copy; the refresh performs no allocation and no ARC traffic.
    private func refreshDerivedState() {
        active = pendingParameters.withLock { $0 }
        let sampleRate = cachedSampleRate > 0 ? cachedSampleRate : 48_000
        let nyquistLimit = AudioFXBiquadResponse.nyquistLimitedMaximumHz(sampleRate: sampleRate)

        func writeButterworth(
            band: Int,
            section: Int,
            lowPass: Bool,
            cutoff requestedCutoff: Double
        ) {
            let cutoff = min(max(requestedCutoff, AudioFXBiquadResponse.passbandMinimumHz), nyquistLimit)
            let w0 = 2.0 * Double.pi * cutoff / sampleRate
            let cosW0 = Foundation.cos(w0)
            let sinW0 = Foundation.sin(w0)
            let alpha = sinW0 / (2.0 * 0.7071067811865476)
            let a0Inv = 1.0 / (1.0 + alpha)
            let cursor = (band * 4 + section) * 5
            if lowPass {
                coefficients[cursor] = (1 - cosW0) * 0.5 * a0Inv
                coefficients[cursor + 1] = (1 - cosW0) * a0Inv
                coefficients[cursor + 2] = (1 - cosW0) * 0.5 * a0Inv
            } else {
                coefficients[cursor] = (1 + cosW0) * 0.5 * a0Inv
                coefficients[cursor + 1] = -(1 + cosW0) * a0Inv
                coefficients[cursor + 2] = (1 + cosW0) * 0.5 * a0Inv
            }
            coefficients[cursor + 3] = -2 * cosW0 * a0Inv
            coefficients[cursor + 4] = (1 - alpha) * a0Inv
        }

        func ballistic(_ seconds: Float) -> Float {
            Float(1.0 - Foundation.exp(-1.0 / (max(Double(seconds), 0.0001) * sampleRate)))
        }

        for band in 0..<Self.maximumBandCount {
            let settings = active.bands[band]
            let isActive = band < active.bandCount
            let isOrdered = settings.startHz < settings.endHz
            bandRangeIsValid[band] = !isActive || isOrdered
            let start = isOrdered ? settings.startHz : 20
            let end = isOrdered ? settings.endHz : 21
            writeButterworth(band: band, section: 0, lowPass: false, cutoff: start)
            writeButterworth(band: band, section: 1, lowPass: false, cutoff: start)
            writeButterworth(band: band, section: 2, lowPass: true, cutoff: end)
            writeButterworth(band: band, section: 3, lowPass: true, cutoff: end)
            attackCoefficient[band] = ballistic(Self.clampedAttack(baseSeconds: settings.attackSeconds, punch: active.punch))
            releaseCoefficient[band] = ballistic(Self.clampedRelease(baseSeconds: settings.releaseSeconds, speed: active.speed))
        }
        outputLinearGain = Foundation.pow(10, active.outputGainDB / 20)
    }

    override var internalRenderBlock: AUInternalRenderBlock {
        { [unowned self] _, timestamp, frameCount, _, outputData, _, pullInputBlock in
            guard let pullInputBlock else { return kAudioUnitErr_NoConnection }
            audiofx_enable_denormal_flush()
            var pullFlags: AudioUnitRenderActionFlags = []
            let pullStatus = pullInputBlock(&pullFlags, timestamp, frameCount, 0, outputData)
            guard pullStatus == noErr else { return pullStatus }
            if self.parametersDirty.exchange(false, ordering: .acquiring) {
                self.refreshDerivedState()
            }
            let buffers = UnsafeMutableAudioBufferListPointer(outputData)
            guard buffers.count >= 2,
                let left = buffers[0].mData?.assumingMemoryBound(to: Float.self),
                let right = buffers[1].mData?.assumingMemoryBound(to: Float.self)
            else { return noErr }
            let frames = Int(frameCount)
            guard frames > 0 else { return noErr }
            self.process(left: left, right: right, frames: frames)
            return noErr
        }
    }

    /// Applies only each band's filtered delta to the dry input. Bands above
    /// 1 are dual-mono (`dryCh + bandCh × (gainCh − 1)`). Band 1 optionally
    /// mid-sums (`dryCh − bandCh + mid × gain`) when `band_1_mono` is on, which
    /// is the default. Ratio 1:1 with zero makeup stays transparent for matched
    /// L/R and for every uncovered frequency.
    private func process(
        left: UnsafeMutablePointer<Float>,
        right: UnsafeMutablePointer<Float>,
        frames: Int
    ) {
        let bandCount = min(max(active.bandCount, 1), Self.maximumBandCount)
        let knee = Double(active.kneeDB)

        coefficients.withUnsafeBufferPointer { coefficientBuffer in
            filterState.withUnsafeMutableBufferPointer { stateBuffer in
                guard let coefficients = coefficientBuffer.baseAddress,
                    let states = stateBuffer.baseAddress
                else { return }

                func biquad(_ section: Int, _ channel: Int, _ sample: Double) -> Double {
                    let coefficientBase = section * 5
                    let stateBase = (section * 2 + channel) * 2
                    let output = coefficients[coefficientBase] * sample + states[stateBase]
                    states[stateBase] =
                        coefficients[coefficientBase + 1] * sample
                        - coefficients[coefficientBase + 3] * output
                        + states[stateBase + 1]
                    states[stateBase + 1] =
                        coefficients[coefficientBase + 2] * sample
                        - coefficients[coefficientBase + 4] * output
                    return output
                }

                func detect(band: Int, channel: Int, level: Float, frame: Int) {
                    let index = band * 2 + channel
                    let coefficient =
                        level > detectorEnvelope[index]
                        ? attackCoefficient[band]
                        : releaseCoefficient[band]
                    detectorEnvelope[index] += coefficient * (level - detectorEnvelope[index])
                    if frame.isMultiple(of: 16) {
                        let envelopeDB =
                            detectorEnvelope[index] > 1e-6
                            ? 20 * Foundation.log10(detectorEnvelope[index])
                            : -120
                        let settings = active.bands[band]
                        let reduction = Float(
                            StandardCompressorMath.gainReductionDB(
                                overshootDB: Double(envelopeDB - settings.thresholdDB),
                                ratio: Double(settings.ratio),
                                kneeWidthDB: knee
                            ))
                        gainTarget[index] = Foundation.pow(10, (reduction + settings.makeupDB) / 20)
                        if channel == 0 {
                            lastInputLeftDB[band] = envelopeDB
                            lastReductionLeftDB[band] = reduction
                        } else {
                            lastInputRightDB[band] = envelopeDB
                            lastReductionRightDB[band] = reduction
                        }
                    }
                    currentGain[index] += 0.2 * (gainTarget[index] - currentGain[index])
                }

                for frame in 0..<frames {
                    let dryL = left[frame]
                    let dryR = right[frame]
                    var outputL = Double(dryL)
                    var outputR = Double(dryR)

                    for band in 0..<bandCount {
                        guard bandRangeIsValid[band] else { continue }
                        let section = band * 4
                        let highL = biquad(section + 1, 0, biquad(section, 0, Double(dryL)))
                        let highR = biquad(section + 1, 1, biquad(section, 1, Double(dryR)))
                        let bandL = biquad(section + 3, 0, biquad(section + 2, 0, highL))
                        let bandR = biquad(section + 3, 1, biquad(section + 2, 1, highR))
                        if band == 0, self.active.band1Mono >= 0.5 {
                            let mid = (bandL + bandR) * 0.5
                            detect(band: band, channel: 0, level: Float(abs(mid)), frame: frame)
                            let gain = Double(currentGain[band * 2])
                            outputL += mid * gain - bandL
                            outputR += mid * gain - bandR
                            if frame.isMultiple(of: 16) {
                                lastInputRightDB[band] = lastInputLeftDB[band]
                                lastReductionRightDB[band] = lastReductionLeftDB[band]
                            }
                        } else {
                            detect(band: band, channel: 0, level: Float(abs(bandL)), frame: frame)
                            detect(band: band, channel: 1, level: Float(abs(bandR)), frame: frame)
                            outputL += bandL * Double(currentGain[band * 2] - 1)
                            outputR += bandR * Double(currentGain[band * 2 + 1] - 1)
                        }
                    }
                    left[frame] = Float(outputL) * outputLinearGain
                    right[frame] = Float(outputR) * outputLinearGain
                }
            }
        }

        publishedInputLeft.store(lastInputLeftDB)
        publishedInputRight.store(lastInputRightDB)
        publishedReductionLeft.store(lastReductionLeftDB)
        publishedReductionRight.store(lastReductionRightDB)
    }

    private static let registration = Mutex(false)
    static func register() {
        registration.withLock { registered in
            guard !registered else { return }
            AUAudioUnit.registerSubclass(
                TrueMultibandCompressorAudioUnit.self,
                as: componentDescription,
                name: "audiofx: TrueMultiband",
                version: 2
            )
            registered = true
        }
    }
}

private final class PublishedFloat8: @unchecked Sendable {
    private let s0 = Atomic<UInt32>(0)
    private let s1 = Atomic<UInt32>(0)
    private let s2 = Atomic<UInt32>(0)
    private let s3 = Atomic<UInt32>(0)
    private let s4 = Atomic<UInt32>(0)
    private let s5 = Atomic<UInt32>(0)
    private let s6 = Atomic<UInt32>(0)
    private let s7 = Atomic<UInt32>(0)

    init(initial: Float) {
        let bits = initial.bitPattern
        s0.store(bits, ordering: .relaxed)
        s1.store(bits, ordering: .relaxed)
        s2.store(bits, ordering: .relaxed)
        s3.store(bits, ordering: .relaxed)
        s4.store(bits, ordering: .relaxed)
        s5.store(bits, ordering: .relaxed)
        s6.store(bits, ordering: .relaxed)
        s7.store(bits, ordering: .relaxed)
    }

    func store(_ values: [Float]) {
        s0.store(values[0].bitPattern, ordering: .relaxed)
        s1.store(values[1].bitPattern, ordering: .relaxed)
        s2.store(values[2].bitPattern, ordering: .relaxed)
        s3.store(values[3].bitPattern, ordering: .relaxed)
        s4.store(values[4].bitPattern, ordering: .relaxed)
        s5.store(values[5].bitPattern, ordering: .relaxed)
        s6.store(values[6].bitPattern, ordering: .relaxed)
        s7.store(values[7].bitPattern, ordering: .relaxed)
    }

    func load() -> [Float] {
        [
            Float(bitPattern: s0.load(ordering: .relaxed)),
            Float(bitPattern: s1.load(ordering: .relaxed)),
            Float(bitPattern: s2.load(ordering: .relaxed)),
            Float(bitPattern: s3.load(ordering: .relaxed)),
            Float(bitPattern: s4.load(ordering: .relaxed)),
            Float(bitPattern: s5.load(ordering: .relaxed)),
            Float(bitPattern: s6.load(ordering: .relaxed)),
            Float(bitPattern: s7.load(ordering: .relaxed)),
        ]
    }
}
