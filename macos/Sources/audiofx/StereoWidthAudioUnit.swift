import AVFAudio
import AudioToolbox
import CAudioFXDenormal
import Foundation
import Synchronization

// MARK: - StereoWidthAudioUnit

/// A mid/side width control with a two-pole Butterworth split on the side
/// signal. Width is applied only between `enhancement_low_hz` and
/// `enhancement_high_hz`; outside that window the original stereo image is
/// preserved (unity width). A slow automatic makeup rides the measured
/// width-induced loudness boost back toward unity, with `speed` controlling
/// how quickly that compensation moves.
final class StereoWidthAudioUnit: AUAudioUnit, @unchecked Sendable {
    static let subType: UInt32 = 0x7374_7764  // 'stwd'
    static let manufacturer: UInt32 = 0x6166_6678  // 'affx'
    static let componentDescription = AudioComponentDescription(
        componentType: kAudioUnitType_Effect,
        componentSubType: subType,
        componentManufacturer: manufacturer,
        componentFlags: 0,
        componentFlagsMask: 0
    )

    private enum ParamAddress {
        static let widthPercent: AUParameterAddress = 0
        static let enhancementLowHz: AUParameterAddress = 1
        static let outputDB: AUParameterAddress = 2
        static let enhancementHighHz: AUParameterAddress = 3
        static let speed: AUParameterAddress = 4
    }

    private struct LiveParameters {
        var widthPercent: Float = 125
        var enhancementLowHz: Float = 120
        var enhancementHighHz: Float = 20_000
        var outputDB: Float = -1.5
        var speed: Float = 0.2
    }

    private struct Biquad {
        var b0: Double = 0
        var b1: Double = 0
        var b2: Double = 0
        var a1: Double = 0
        var a2: Double = 0
        var z1: Double = 0
        var z2: Double = 0

        mutating func process(_ input: Double) -> Double {
            let output = b0 * input + z1
            z1 = b1 * input - a1 * output + z2
            z2 = b2 * input - a2 * output
            return output
        }

        mutating func reset() {
            z1 = 0
            z2 = 0
        }
    }

    private let _inputBus: AUAudioUnitBus
    private let _outputBus: AUAudioUnitBus
    private var _inputBusses: AUAudioUnitBusArray!
    private var _outputBusses: AUAudioUnitBusArray!
    private var _parameterTree: AUParameterTree!
    private let pendingLiveParameters = Mutex(LiveParameters())
    private let liveParametersDirty = Atomic<Bool>(false)

    nonisolated(unsafe) private var lowPass = Biquad()
    nonisolated(unsafe) private var highPassSplit = Biquad()
    nonisolated(unsafe) private var width: Float = 1.25
    nonisolated(unsafe) private var outputLinear: Float = 0.84
    nonisolated(unsafe) private var speed: Float = 0.2
    nonisolated(unsafe) private var compensationLinear: Float = 1
    nonisolated(unsafe) private var cachedSampleRate: Double = 48_000
    nonisolated(unsafe) private var cachedBlockFrames: AUAudioFrameCount = 0
    nonisolated(unsafe) private var compensationCoeff: Float = 0

    override init(
        componentDescription: AudioComponentDescription,
        options: AudioComponentInstantiationOptions = []
    ) throws {
        guard let defaultFormat = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2) else {
            throw NSError(
                domain: "StereoWidthAudioUnit",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Failed to construct default stereo format"]
            )
        }
        _inputBus = try AUAudioUnitBus(format: defaultFormat)
        _outputBus = try AUAudioUnitBus(format: defaultFormat)
        try super.init(componentDescription: componentDescription, options: options)

        let definitions: [(String, String, AUParameterAddress, Float, Float, Float, AudioUnitParameterUnit, AudioUnitParameterOptions)] = [
            ("width_percent", "Width", ParamAddress.widthPercent, 0, 200, 125, .percent, []),
            ("enhancement_low_hz", "Enhance From", ParamAddress.enhancementLowHz, 20, 5_000, 120, .hertz, [.flag_DisplayLogarithmic]),
            ("enhancement_high_hz", "Enhance To", ParamAddress.enhancementHighHz, 200, 40_000, 20_000, .hertz, [.flag_DisplayLogarithmic]),
            ("speed", "Speed", ParamAddress.speed, 0.01, 40, 0.2, .generic, [.flag_DisplayLogarithmic]),
            ("output_db", "Output", ParamAddress.outputDB, -12, 12, -1.5, .decibels, []),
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
        cachedBlockFrames = 0
        lowPass.reset()
        highPassSplit.reset()
        compensationLinear = 1
        seedLiveParametersFromTree()
        refreshRenderParameters()
    }

    private static func store(value: AUValue, at address: AUParameterAddress, into parameters: inout LiveParameters) {
        switch address {
        case ParamAddress.widthPercent: parameters.widthPercent = Float(value)
        case ParamAddress.enhancementLowHz: parameters.enhancementLowHz = Float(value)
        case ParamAddress.enhancementHighHz: parameters.enhancementHighHz = Float(value)
        case ParamAddress.outputDB: parameters.outputDB = Float(value)
        case ParamAddress.speed: parameters.speed = Float(value)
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

    private static func butterworthLowPass(cutoff requested: Double, sampleRate: Double) -> Biquad {
        let nyquistLimit = sampleRate * 0.45
        let cutoff = min(max(requested, 20), nyquistLimit)
        let w0 = 2 * Double.pi * cutoff / sampleRate
        let cosW0 = Foundation.cos(w0)
        let sinW0 = Foundation.sin(w0)
        let alpha = sinW0 / (2 * 0.7071067811865476)
        let a0Inverse = 1 / (1 + alpha)
        var filter = Biquad()
        filter.b0 = (1 - cosW0) * 0.5 * a0Inverse
        filter.b1 = (1 - cosW0) * a0Inverse
        filter.b2 = (1 - cosW0) * 0.5 * a0Inverse
        filter.a1 = -2 * cosW0 * a0Inverse
        filter.a2 = (1 - alpha) * a0Inverse
        return filter
    }

    private func refreshRenderParameters() {
        let parameters = pendingLiveParameters.withLock { $0 }
        let sampleRate = max(cachedSampleRate, 8_000)
        let lowCutoff = min(max(Double(parameters.enhancementLowHz), 20), sampleRate * 0.45)
        let highCutoff = min(max(Double(parameters.enhancementHighHz), lowCutoff * 1.05), sampleRate * 0.45)
        var nextLow = Self.butterworthLowPass(cutoff: lowCutoff, sampleRate: sampleRate)
        nextLow.z1 = lowPass.z1
        nextLow.z2 = lowPass.z2
        var nextHigh = Self.butterworthLowPass(cutoff: highCutoff, sampleRate: sampleRate)
        nextHigh.z1 = highPassSplit.z1
        nextHigh.z2 = highPassSplit.z2
        lowPass = nextLow
        highPassSplit = nextHigh
        width = min(max(parameters.widthPercent / 100, 0), 2)
        outputLinear = Float(Foundation.pow(10, Double(parameters.outputDB) / 20))
        speed = min(max(parameters.speed, 0.01), 40)
        cachedBlockFrames = 0
    }

    /// Compensation time constant: speed 0.2 ≈ 30 s, speed 1 ≈ 6 s, speed 10 ≈ 0.6 s.
    static func compensationTau(speed: Float) -> Double {
        6.0 / Double(max(speed, 0.01))
    }

    /// Pure mid/side reconstruction used by the render loop and unit tests.
    /// `unenhancedSide` is the side energy outside the enhancement window
    /// (passed at unity width); `enhancedSide` is the in-band side energy.
    static func widened(
        left: Float,
        right: Float,
        unenhancedSide: Float,
        enhancedSide: Float,
        width: Float
    ) -> (left: Float, right: Float) {
        let mid = (left + right) * 0.5
        let outSide = unenhancedSide + enhancedSide * width
        return (mid + outSide, mid - outSide)
    }

    /// Legacy helper used by older tests: `lowSide` is discarded (forced mono
    /// below the split). Prefer `widened(left:right:unenhancedSide:enhancedSide:width:)`.
    static func widened(left: Float, right: Float, lowSide: Float, width: Float) -> (left: Float, right: Float) {
        let side = (left - right) * 0.5
        return widened(
            left: left,
            right: right,
            unenhancedSide: 0,
            enhancedSide: side - lowSide,
            width: width
        )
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
            let left: UnsafeMutablePointer<Float>?
            let right: UnsafeMutablePointer<Float>?
            let leftStride: Int
            let rightStride: Int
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
            } else {
                return noErr
            }
            guard let left, let right else { return noErr }

            let width = self.width
            let outputLinear = self.outputLinear
            var lowPass = self.lowPass
            var highPassSplit = self.highPassSplit
            var inEnergy = 0.0
            var wetEnergy = 0.0

            for frame in 0..<frames {
                let leftIndex = frame * leftStride
                let rightIndex = frame * rightStride
                let inputLeft = left[leftIndex]
                let inputRight = right[rightIndex]
                guard inputLeft.isFinite, inputRight.isFinite else { continue }
                inEnergy += Double(inputLeft) * Double(inputLeft) + Double(inputRight) * Double(inputRight)
                let side = Double(inputLeft - inputRight) * 0.5
                let lowSide = lowPass.process(side)
                let belowHigh = highPassSplit.process(side)
                let enhancedSide = Float(belowHigh - lowSide)
                let unenhancedSide = Float(side - (belowHigh - lowSide))
                let result = Self.widened(
                    left: inputLeft,
                    right: inputRight,
                    unenhancedSide: unenhancedSide,
                    enhancedSide: enhancedSide,
                    width: width
                )
                wetEnergy += Double(result.left) * Double(result.left) + Double(result.right) * Double(result.right)
                left[leftIndex] = result.left
                right[rightIndex] = result.right
            }
            self.lowPass = lowPass
            self.highPassSplit = highPassSplit

            if self.cachedBlockFrames != frameCount {
                let sampleRate = self.cachedSampleRate > 0 ? self.cachedSampleRate : 48_000
                let blockDuration = Double(frames) / sampleRate
                let tau = Self.compensationTau(speed: self.speed)
                self.compensationCoeff = Float(1 - Foundation.exp(-blockDuration / tau))
                self.cachedBlockFrames = frameCount
            }
            if inEnergy > 1e-12, wetEnergy > 1e-12 {
                let boostDB = max(0, 10 * Foundation.log10(wetEnergy / inEnergy))
                let targetLinear = Float(Foundation.pow(10, -boostDB / 20))
                self.compensationLinear += self.compensationCoeff * (targetLinear - self.compensationLinear)
            }
            let makeup = self.compensationLinear * outputLinear
            if makeup != 1 {
                for frame in 0..<frames {
                    let leftIndex = frame * leftStride
                    let rightIndex = frame * rightStride
                    left[leftIndex] *= makeup
                    right[rightIndex] *= makeup
                }
            }
            return noErr
        }
    }

    private static let registration = Mutex(false)
    static func register() {
        registration.withLock { registered in
            guard !registered else { return }
            AUAudioUnit.registerSubclass(
                StereoWidthAudioUnit.self,
                as: componentDescription,
                name: "audiofx: Stereo Width",
                version: 1
            )
            registered = true
        }
    }
}
