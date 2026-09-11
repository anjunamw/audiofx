import AVFAudio
import AudioToolbox
import CAudioFXDenormal
import Foundation
import Synchronization

// MARK: - TubeWarmthAudioUnit

/// A deliberately restrained triode-inspired color stage. It uses a biased,
/// normalized soft-saturation curve to introduce mostly low-order harmonics,
/// then optionally blends in a gentle air roll-off. The model is inspired by
/// the asymmetric transfer of a small-signal tube stage; it is not a component
/// simulation or a claim to reproduce a specific amplifier.
///
/// The DC blocker is essential: asymmetric transfer creates a small DC term,
/// which must not reach the output device or consume downstream headroom.
final class TubeWarmthAudioUnit: AUAudioUnit, @unchecked Sendable {
    static let subType: UInt32 = 0x7477_616D  // 'twam'
    static let manufacturer: UInt32 = 0x6166_6678  // 'affx'
    static let componentDescription = AudioComponentDescription(
        componentType: kAudioUnitType_Effect,
        componentSubType: subType,
        componentManufacturer: manufacturer,
        componentFlags: 0,
        componentFlagsMask: 0
    )

    private enum ParamAddress {
        static let driveDB: AUParameterAddress = 0
        static let warmthPercent: AUParameterAddress = 1
        static let airCutoffHz: AUParameterAddress = 2
        static let airSmoothingPercent: AUParameterAddress = 3
        static let mixPercent: AUParameterAddress = 4
        static let outputDB: AUParameterAddress = 5
    }

    private struct LiveParameters {
        var driveDB: Float = 2
        var warmthPercent: Float = 40
        var airCutoffHz: Float = 12_000
        var airSmoothingPercent: Float = 20
        var mixPercent: Float = 100
        var outputDB: Float = 0
    }

    private static let maximumChannels = 8
    private let _inputBus: AUAudioUnitBus
    private let _outputBus: AUAudioUnitBus
    private var _inputBusses: AUAudioUnitBusArray!
    private var _outputBusses: AUAudioUnitBusArray!
    private var _parameterTree: AUParameterTree!

    private let pendingLiveParameters = Mutex(LiveParameters())
    private let liveParametersDirty = Atomic<Bool>(false)

    // Render-owned state. These arrays are allocated exactly once and are only
    // accessed by the render thread after allocation has completed.
    nonisolated(unsafe) private var airState = [Float](
        repeating: 0,
        count: TubeWarmthAudioUnit.maximumChannels
    )
    nonisolated(unsafe) private var dcInputState = [Float](
        repeating: 0,
        count: TubeWarmthAudioUnit.maximumChannels
    )
    nonisolated(unsafe) private var dcOutputState = [Float](
        repeating: 0,
        count: TubeWarmthAudioUnit.maximumChannels
    )
    nonisolated(unsafe) private var driveLinear: Float = 1
    nonisolated(unsafe) private var warmth: Float = 0.4
    nonisolated(unsafe) private var airBlend: Float = 0.08
    nonisolated(unsafe) private var mix: Float = 1
    nonisolated(unsafe) private var outputLinear: Float = 1
    nonisolated(unsafe) private var airPole: Float = 0.2
    nonisolated(unsafe) private var dcPole: Float = 0.999
    nonisolated(unsafe) private var cachedSampleRate: Double = 48_000

    override init(
        componentDescription: AudioComponentDescription,
        options: AudioComponentInstantiationOptions = []
    ) throws {
        guard let defaultFormat = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2) else {
            throw NSError(
                domain: "TubeWarmthAudioUnit",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Failed to construct default stereo format"]
            )
        }
        _inputBus = try AUAudioUnitBus(format: defaultFormat)
        _outputBus = try AUAudioUnitBus(format: defaultFormat)
        try super.init(componentDescription: componentDescription, options: options)

        let definitions: [(String, String, AUParameterAddress, Float, Float, Float, AudioUnitParameterUnit, AudioUnitParameterOptions)] = [
            ("drive_db", "Drive", ParamAddress.driveDB, -12, 18, 2, .decibels, []),
            ("warmth_percent", "Warmth", ParamAddress.warmthPercent, 0, 100, 40, .percent, []),
            ("air_cutoff_hz", "Air Cutoff", ParamAddress.airCutoffHz, 3_000, 20_000, 12_000, .hertz, [.flag_DisplayLogarithmic]),
            ("air_smoothing_percent", "Air Smoothing", ParamAddress.airSmoothingPercent, 0, 100, 20, .percent, []),
            ("mix_percent", "Mix", ParamAddress.mixPercent, 0, 100, 100, .percent, []),
            ("output_db", "Output", ParamAddress.outputDB, -12, 12, 0, .decibels, []),
        ]
        let parameters = definitions.map { identifier, name, address, minimum, maximum, defaultValue, unit, displayFlags in
            let baseFlags: AudioUnitParameterOptions = [.flag_IsReadable, .flag_IsWritable]
            let parameter = AUParameterTree.createParameter(
                withIdentifier: identifier,
                name: name,
                address: address,
                min: AUValue(minimum),
                max: AUValue(maximum),
                unit: unit,
                unitName: nil,
                flags: baseFlags.union(displayFlags),
                valueStrings: nil,
                dependentParameters: nil
            )
            parameter.value = AUValue(defaultValue)
            return parameter
        }
        _parameterTree = AUParameterTree.createTree(withChildren: parameters)
        _inputBusses = AUAudioUnitBusArray(audioUnit: self, busType: .input, busses: [_inputBus])
        _outputBusses = AUAudioUnitBusArray(audioUnit: self, busType: .output, busses: [_outputBus])
        _parameterTree.implementorValueObserver = { @Sendable [weak self] parameter, value in
            guard let self else { return }
            self.pendingLiveParameters.withLock {
                Self.store(value: value, at: parameter.address, into: &$0)
            }
            self.liveParametersDirty.store(true, ordering: .releasing)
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
        airState = Array(repeating: 0, count: Self.maximumChannels)
        dcInputState = Array(repeating: 0, count: Self.maximumChannels)
        dcOutputState = Array(repeating: 0, count: Self.maximumChannels)
        seedLiveParametersFromTree()
        refreshRenderParameters()
    }

    private static func store(value: AUValue, at address: AUParameterAddress, into parameters: inout LiveParameters) {
        switch address {
        case ParamAddress.driveDB: parameters.driveDB = Float(value)
        case ParamAddress.warmthPercent: parameters.warmthPercent = Float(value)
        case ParamAddress.airCutoffHz: parameters.airCutoffHz = Float(value)
        case ParamAddress.airSmoothingPercent: parameters.airSmoothingPercent = Float(value)
        case ParamAddress.mixPercent: parameters.mixPercent = Float(value)
        case ParamAddress.outputDB: parameters.outputDB = Float(value)
        default: break
        }
    }

    private func seedLiveParametersFromTree() {
        pendingLiveParameters.withLock { parameters in
            for parameter in _parameterTree.allParameters {
                Self.store(value: parameter.value, at: parameter.address, into: &parameters)
            }
        }
        liveParametersDirty.store(false, ordering: .relaxed)
    }

    /// Runs before a render block, never within the per-sample loop.
    private func refreshRenderParameters() {
        let parameters = pendingLiveParameters.withLock { $0 }
        let sampleRate = max(cachedSampleRate, 8_000)
        driveLinear = Float(Foundation.pow(10, Double(parameters.driveDB) / 20))
        warmth = min(max(parameters.warmthPercent / 100, 0), 1)
        // Air smoothing is intentionally modest. At 100% Warmth and 100%
        // smoothing, no more than 40% of the wet signal is low-pass blended.
        airBlend = min(max(parameters.airSmoothingPercent / 100, 0), 1) * warmth * 0.4
        mix = min(max(parameters.mixPercent / 100, 0), 1)
        outputLinear = Float(Foundation.pow(10, Double(parameters.outputDB) / 20))
        let cutoff = min(max(Double(parameters.airCutoffHz), 3_000), sampleRate * 0.45)
        airPole = Float(Foundation.exp(-2 * Double.pi * cutoff / sampleRate))
        dcPole = Float(Foundation.exp(-2 * Double.pi * 5 / sampleRate))
    }

    /// A normalized, biased triode-like soft clip. The normalization holds the
    /// small-signal gain at unity around the operating point, while the bias
    /// creates the asymmetric (even-harmonic) component associated with a
    /// single-ended tube stage.
    static func normalizedTriode(_ input: Float, bias: Float) -> Float {
        func curve(_ value: Float) -> Float {
            value / Foundation.sqrt(1 + value * value)
        }
        let clampedBias = min(max(bias, -0.45), 0.45)
        let operatingPoint = curve(clampedBias)
        let slopeNormalization = Foundation.pow(1 + clampedBias * clampedBias, 1.5)
        return (curve(input + clampedBias) - operatingPoint) * slopeNormalization
    }

    static func triodeResponse(input: Float, driveDB: Float, warmthPercent: Float) -> Float {
        let drive = Float(Foundation.pow(10, Double(driveDB) / 20))
        let warmth = min(max(warmthPercent / 100, 0), 1)
        let bias = 0.22 * warmth
        let shaped = normalizedTriode(input * drive, bias: bias) / max(drive, 0.001)
        return input + warmth * (shaped - input)
    }

    override var internalRenderBlock: AUInternalRenderBlock {
        { [unowned self] _, timestamp, frameCount, _, outputData, _, pullInputBlock in
            guard let pullInputBlock else { return kAudioUnitErr_NoConnection }
            audiofx_enable_denormal_flush()
            var pullFlags: AudioUnitRenderActionFlags = []
            let pullStatus = pullInputBlock(&pullFlags, timestamp, frameCount, 0, outputData)
            guard pullStatus == noErr else { return pullStatus }
            if self.liveParametersDirty.exchange(false, ordering: .acquiring) {
                self.refreshRenderParameters()
            }

            let buffers = UnsafeMutableAudioBufferListPointer(outputData)
            let frames = Int(frameCount)
            guard frames > 0 else { return noErr }
            let bias: Float = 0.22 * self.warmth
            let drive = max(self.driveLinear, 0.001)
            let warmth = self.warmth
            let airPole = self.airPole
            let airBlend = self.airBlend
            let mix = self.mix
            let outputLinear = self.outputLinear
            let dcPole = self.dcPole
            var channelOffset = 0

            for buffer in buffers {
                let channels = max(Int(buffer.mNumberChannels), 1)
                guard let data = buffer.mData?.assumingMemoryBound(to: Float.self) else {
                    channelOffset += channels
                    continue
                }
                for channel in 0..<channels {
                    let stateIndex = channelOffset + channel
                    guard stateIndex < Self.maximumChannels else { continue }
                    var air = self.airState[stateIndex]
                    var previousInput = self.dcInputState[stateIndex]
                    var previousOutput = self.dcOutputState[stateIndex]
                    for frame in 0..<frames {
                        let index = frame * channels + channel
                        let dry = data[index]
                        guard dry.isFinite else { continue }
                        let saturated = Self.normalizedTriode(dry * drive, bias: bias) / drive
                        let shaped = dry + warmth * (saturated - dry)
                        air += (1 - airPole) * (shaped - air)
                        let softened = shaped + airBlend * (air - shaped)
                        let dcBlocked = softened - previousInput + dcPole * previousOutput
                        previousInput = softened
                        previousOutput = dcBlocked
                        data[index] = (dry + mix * (dcBlocked - dry)) * outputLinear
                    }
                    self.airState[stateIndex] = air
                    self.dcInputState[stateIndex] = previousInput
                    self.dcOutputState[stateIndex] = previousOutput
                }
                channelOffset += channels
            }
            return noErr
        }
    }

    private static let registration = Mutex(false)
    static func register() {
        registration.withLock { registered in
            guard !registered else { return }
            AUAudioUnit.registerSubclass(
                TubeWarmthAudioUnit.self,
                as: componentDescription,
                name: "audiofx: Tube Warmth",
                version: 1
            )
            registered = true
        }
    }
}
