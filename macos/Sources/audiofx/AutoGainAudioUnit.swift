import AVFAudio
import Accelerate
import AudioToolbox
import Foundation
import Synchronization

// MARK: - AutoGainAudioUnit
// Custom v3 AUAudioUnit implementing a transparent feed-forward AGC:
// gain follows a loudness target in either direction (bounded by min/max gain)
// and collapses quickly — but smoothly — when louder material arrives.
//
// Detector design:
//   slow:   one-pole mean-square integrator (~3 s) — the musical loudness
//           ride that governs how gain is allowed to rise
//   medium: one-pole mean-square integrator (~0.3 s) — only ever pushes gain
//           DOWN (via max(slow, medium)), so a louder track collapses the
//           boost within ~half a second without letting brief quiet passages
//           pump the gain back up
//   fast:   peak envelope (instant attack, ~200 ms release) — the transient
//           guard that caps peaks at maximum_db immediately
// Gain law (per render buffer, feed-forward so it cannot pump on itself):
//   blockDB < gate_db           -> PID frozen, slow/medium detectors frozen,
//                                  peak ceiling still applied immediately
//   loudness = max(slowDB, mediumDB)
//   output   = loudness + currentGain
//   if output is inside [min(mean_db, target_db), max(mean_db, target_db)]
//                                  -> hold gain (PID state reset)
//   else                           -> desired = clamp(target_db - loudness,
//                                                     min_gain_db, max_gain_db)
//   desired  = min(desired, maximum_db - fastDB)
//   a PID controller on (desired - gain) sets the per-block gain change rate
//   (internally pid_kp/pid_ki/pid_kd derived from the Speed control, with
//   anti-windup on the integral) instead of fixed up/down slew limits; the
//   result is clamped to [min,max] and the peak ceiling and applied as a
//   per-sample linear ramp across the buffer. Averaging Time is the slow
//   loudness detector window (medium = 1/10 of that, peak ~1/15).
//
// Registered under the audiofx component namespace so AVAudioUnitEffect can
// instantiate it through the standard AudioComponent registry.
final class AutoGainAudioUnit: AUAudioUnit, @unchecked Sendable {
    static func desiredGainDB(
        targetDB: Float,
        meanDB: Float,
        loudnessDB: Float,
        currentGainDB: Float,
        minimumGainDB: Float,
        maximumGainDB: Float,
        ceilingDB: Float,
        peakDB: Float
    ) -> Float {
        let windowLow = min(meanDB, targetDB)
        let windowHigh = max(meanDB, targetDB)
        let outputLoudness = loudnessDB + currentGainDB
        let targetGain: Float
        if meanDB != targetDB,
            outputLoudness >= windowLow,
            outputLoudness <= windowHigh
        {
            targetGain = currentGainDB
        } else {
            targetGain = targetDB - loudnessDB
        }
        return clampGainDB(
            proposedGainDB: targetGain,
            minimumGainDB: minimumGainDB,
            maximumGainDB: maximumGainDB,
            ceilingDB: ceilingDB,
            peakDB: peakDB
        )
    }

    static func clampGainDB(
        proposedGainDB: Float,
        minimumGainDB: Float,
        maximumGainDB: Float,
        ceilingDB: Float,
        peakDB: Float
    ) -> Float {
        let bounded = min(max(proposedGainDB, minimumGainDB), maximumGainDB)
        return min(bounded, max(minimumGainDB, ceilingDB - peakDB))
    }
    // MARK: - Component identity
    static let subType: UInt32 = 0x6167_636E  // 'agcn'
    static let manufacturer: UInt32 = 0x6166_6678  // 'affx'
    static let componentDescription = AudioComponentDescription(
        componentType: kAudioUnitType_Effect,
        componentSubType: AutoGainAudioUnit.subType,
        componentManufacturer: AutoGainAudioUnit.manufacturer,
        componentFlags: 0,
        componentFlagsMask: 0
    )
    // MARK: - Parameter addresses
    private enum ParamAddress {
        static let targetDB: AUParameterAddress = 0
        static let maxGainDB: AUParameterAddress = 1
        static let gateDB: AUParameterAddress = 2
        static let maximumDB: AUParameterAddress = 3
        static let minGainDB: AUParameterAddress = 4
        static let speed: AUParameterAddress = 5
        static let averagingTime: AUParameterAddress = 6
        static let meanDB: AUParameterAddress = 8
    }

    /// Maps the single Speed knob onto the internal PID. Speed ≈ Kp.
    /// Low speed is integral-dominant (slow transparent ride); high speed is
    /// proportional-dominant (fast limiter). These two endpoints reproduce the
    /// previously hand-tuned Kp/Ki/Kd pairs.
    static func pidGains(speed: Float) -> (kp: Float, ki: Float, kd: Float) {
        let clamped = max(speed, 0)
        let kp = clamped
        let ki = 2.0 + 3.0 / (1.0 + clamped)
        let kd: Float = clamped < 1 ? 0.00001 : 0
        return (kp, ki, kd)
    }

    /// Slow / medium / peak detector windows derived from Averaging Time.
    /// At the default 3 s this is exactly the historical 3 s / 0.3 s / 0.2 s.
    static func detectorTimeConstants(averagingTime: Float) -> (slow: Double, medium: Double, peak: Double) {
        let slow = min(max(Double(averagingTime), 0.02), 10)
        return (slow, max(slow / 10, 0.02), min(max(slow / 15, 0.02), 0.2))
    }
    // MARK: - Buses
    private let _inputBus: AUAudioUnitBus
    private let _outputBus: AUAudioUnitBus
    private var _inputBusses: AUAudioUnitBusArray!
    private var _outputBusses: AUAudioUnitBusArray!
    private var _parameterTree: AUParameterTree!
    // MARK: - DSP state
    // All DSP state is written either (a) at allocateRenderResources time on the
    // configuring thread, or (b) inside the render block on the audio thread.
    // Transitions from (a)→(b) are ordered by AVAudioEngine lifecycle (allocate
    // happens-before start), so no concurrent mutation occurs. The render-owned
    // gain is published separately through an atomic bit pattern for metering.
    nonisolated(unsafe) private var targetDB: Float = -16
    nonisolated(unsafe) private var meanDB: Float = -16
    nonisolated(unsafe) private var maxGainDB: Float = 8
    nonisolated(unsafe) private var minGainDB: Float = -24
    nonisolated(unsafe) private var gateDB: Float = -55
    nonisolated(unsafe) private var ceilingDB: Float = -2
    nonisolated(unsafe) private var speed: Float = 1
    nonisolated(unsafe) private var averagingTime: Float = 3
    nonisolated(unsafe) private var pidKp: Float = 1
    nonisolated(unsafe) private var pidKi: Float = 3.5
    nonisolated(unsafe) private var pidKd: Float = 0.00001
    nonisolated(unsafe) private var pidIntegral: Double = 0
    nonisolated(unsafe) private var pidPrevError: Float = 0
    nonisolated(unsafe) private var pidWasGated = true
    nonisolated(unsafe) private var slowMeanSq: Double = 0
    nonisolated(unsafe) private var mediumMeanSq: Double = 0
    nonisolated(unsafe) private var fastEnv: Double = 0
    nonisolated(unsafe) private var cachedSampleRate: Double = 48000.0
    nonisolated(unsafe) private var cachedBlockFrames: AUAudioFrameCount = 0
    nonisolated(unsafe) private var cachedBlockDuration: Double = 0
    nonisolated(unsafe) private var cachedSlowDecay: Double = 0
    nonisolated(unsafe) private var cachedMediumDecay: Double = 0
    nonisolated(unsafe) private var cachedPeakDecay: Double = 0
    nonisolated(unsafe) private var renderGainDB: Float = 0
    nonisolated(unsafe) private var renderLinearGain: Float = 1
    private let publishedGainBits = Atomic<UInt32>(Float(0).bitPattern)
    var currentGainDB: Float {
        Float(bitPattern: publishedGainBits.load(ordering: .relaxed))
    }

    /// Live parameter handoff: the tree's implementorValueObserver publishes
    /// UI edits here and the render prelude copies them when dirty, so live
    /// edits reach the running detector without a graph rebuild and without
    /// Objective-C calls on the audio thread.
    private struct LiveParameters {
        var targetDB: Float = -16
        var meanDB: Float = -16
        var maxGainDB: Float = 8
        var minGainDB: Float = -24
        var gateDB: Float = -55
        var ceilingDB: Float = -2
        var speed: Float = 1
        var averagingTime: Float = 3
    }

    private let pendingLiveParameters = Mutex(LiveParameters())
    private let liveParametersDirty = Atomic<Bool>(false)

    private static func store(value: AUValue, at address: AUParameterAddress, into parameters: inout LiveParameters) {
        switch address {
        case ParamAddress.targetDB: parameters.targetDB = Float(value)
        case ParamAddress.meanDB: parameters.meanDB = Float(value)
        case ParamAddress.maxGainDB: parameters.maxGainDB = Float(value)
        case ParamAddress.gateDB: parameters.gateDB = Float(value)
        case ParamAddress.maximumDB: parameters.ceilingDB = Float(value)
        case ParamAddress.minGainDB: parameters.minGainDB = Float(value)
        case ParamAddress.speed: parameters.speed = max(0.0001, Float(value))
        case ParamAddress.averagingTime: parameters.averagingTime = min(max(Float(value), 0.02), 10)
        default: break
        }
    }
    // MARK: - Init
    override init(componentDescription: AudioComponentDescription, options: AudioComponentInstantiationOptions = []) throws {
        guard let defaultFormat = AVAudioFormat(standardFormatWithSampleRate: 48000.0, channels: 2) else {
            throw NSError(
                domain: "AutoGainAudioUnit",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Failed to construct default stereo format"]
            )
        }
        self._inputBus = try AUAudioUnitBus(format: defaultFormat)
        self._outputBus = try AUAudioUnitBus(format: defaultFormat)
        try super.init(componentDescription: componentDescription, options: options)
        let params: [(String, String, AUParameterAddress, Float, Float, Float, AudioUnitParameterUnit, String?)] = [
            ("target_db", "Target dB", ParamAddress.targetDB, -40, 0, -16, .decibels, nil),
            ("mean_db", "Mean dB", ParamAddress.meanDB, -40, 0, -16, .decibels, nil),
            ("maximum_db", "Maximum dB", ParamAddress.maximumDB, -40, 0, -2, .decibels, nil),
            ("max_gain_db", "Max Gain dB", ParamAddress.maxGainDB, 0, 24, 8, .decibels, nil),
            ("min_gain_db", "Min Gain dB", ParamAddress.minGainDB, -60, 0, -24, .decibels, nil),
            ("gate_db", "Gate dB", ParamAddress.gateDB, -80, 0, -55, .decibels, nil),
            ("speed", "Speed", ParamAddress.speed, 0.0001, 40, 1, .generic, nil),
            ("averaging_time", "Averaging Time", ParamAddress.averagingTime, 0.02, 10, 3, .seconds, nil),
        ]
        let auParams = params.map { identifier, name, address, minV, maxV, defV, unit, unitName in
            var flags: AudioUnitParameterOptions = [.flag_IsReadable, .flag_IsWritable]
            if identifier == "speed" || identifier == "averaging_time" {
                flags.insert(.flag_DisplayLogarithmic)
            }
            let p = AUParameterTree.createParameter(
                withIdentifier: identifier,
                name: name,
                address: address,
                min: AUValue(minV),
                max: AUValue(maxV),
                unit: unit,
                unitName: unitName,
                flags: flags,
                valueStrings: nil,
                dependentParameters: nil
            )
            p.value = AUValue(defV)
            return p
        }
        self._parameterTree = AUParameterTree.createTree(withChildren: auParams)
        self._inputBusses = AUAudioUnitBusArray(audioUnit: self, busType: .input, busses: [_inputBus])
        self._outputBusses = AUAudioUnitBusArray(audioUnit: self, busType: .output, busses: [_outputBus])
        self._parameterTree.implementorValueObserver = { @Sendable [weak self] parameter, value in
            guard let self else { return }
            self.pendingLiveParameters.withLock { Self.store(value: value, at: parameter.address, into: &$0) }
            self.liveParametersDirty.store(true, ordering: .releasing)
        }
    }
    // MARK: - Bus / parameter overrides
    override var inputBusses: AUAudioUnitBusArray { _inputBusses }
    override var outputBusses: AUAudioUnitBusArray { _outputBusses }
    override var parameterTree: AUParameterTree? {
        get { _parameterTree }
        set {
            // Read-only: the tree is built once in init.
        }
    }
    // MARK: - Resource allocation
    override func allocateRenderResources() throws {
        try super.allocateRenderResources()
        cachedSampleRate = _outputBus.format.sampleRate
        slowMeanSq = 0
        mediumMeanSq = 0
        fastEnv = 0
        cachedBlockFrames = 0
        cachedBlockDuration = 0
        cachedSlowDecay = 0
        cachedMediumDecay = 0
        cachedPeakDecay = 0
        renderGainDB = 0
        renderLinearGain = 1
        pidIntegral = 0
        pidPrevError = 0
        pidWasGated = true
        publishedGainBits.store(Float(0).bitPattern, ordering: .relaxed)
        cacheParameters()
    }
    override func deallocateRenderResources() {
        super.deallocateRenderResources()
    }
    // Seeds the live snapshot and the render-owned copies from the tree.
    // Startup parameters arrive before the engine runs; later edits arrive
    // through the implementorValueObserver and are copied in the render
    // prelude, so no live change waits for a graph rebuild.
    private func cacheParameters() {
        guard let tree = _parameterTree else { return }
        pendingLiveParameters.withLock { parameters in
            for parameter in tree.allParameters {
                Self.store(value: parameter.value, at: parameter.address, into: &parameters)
            }
        }
        liveParametersDirty.store(false, ordering: .relaxed)
        adoptLiveParameters()
    }

    private func adoptLiveParameters() {
        let parameters = pendingLiveParameters.withLock { $0 }
        targetDB = parameters.targetDB
        meanDB = parameters.meanDB
        maxGainDB = parameters.maxGainDB
        minGainDB = min(parameters.minGainDB, parameters.maxGainDB)
        gateDB = parameters.gateDB
        ceilingDB = parameters.ceilingDB
        speed = parameters.speed
        averagingTime = parameters.averagingTime
        let gains = Self.pidGains(speed: speed)
        pidKp = gains.kp
        pidKi = gains.ki
        pidKd = gains.kd
        cachedBlockFrames = 0
    }
    // MARK: - Render block
    override var internalRenderBlock: AUInternalRenderBlock {
        // [unowned self] is safe: AUAudioUnit outlives its render block because
        // it is retained by the owning AVAudioUnitEffect attached to the engine.
        return { [unowned self] _, timestamp, frameCount, _, outputData, _, pullInputBlock in
            guard let pullInputBlock = pullInputBlock else {
                return kAudioUnitErr_NoConnection
            }
            var pullFlags: AudioUnitRenderActionFlags = []
            let pullStatus = pullInputBlock(&pullFlags, timestamp, frameCount, 0, outputData)
            guard pullStatus == noErr else {
                return pullStatus
            }
            if self.liveParametersDirty.exchange(false, ordering: .acquiring) {
                self.adoptLiveParameters()
            }
            let bufferList = UnsafeMutableAudioBufferListPointer(outputData)
            let channelCount = bufferList.count
            let frames = Int(frameCount)
            guard frames > 0, channelCount >= 1 else { return noErr }

            // Analyze each deinterleaved channel independently. Squaring a
            // mono sum makes equal-and-opposite stereo cancel to silence,
            // causing the old detector to add gain to strongly anti-phase
            // material. Mean channel energy and the greatest channel peak are
            // phase-independent and are also cheaper to compute with vDSP.
            let vectorLength = vDSP_Length(frames)
            var energySum = 0.0
            var validSamples = 0
            var blockPeak: Float = 0
            for ch in 0..<channelCount {
                guard let data = bufferList[ch].mData?.assumingMemoryBound(to: Float.self) else { continue }
                var channelEnergy: Float = 0
                var channelPeak: Float = 0
                vDSP_svesq(data, 1, &channelEnergy, vectorLength)
                vDSP_maxmgv(data, 1, &channelPeak, vectorLength)
                if channelEnergy.isFinite, channelPeak.isFinite {
                    energySum += Double(channelEnergy)
                    validSamples += frames
                    blockPeak = max(blockPeak, channelPeak)
                    continue
                }

                // Non-finite audio is exceptional. Keep the normal path fully
                // vectorized, but retain the old poison-proof behavior here by
                // excluding individual NaN/Inf samples from both detectors.
                var finiteEnergy = 0.0
                var finiteCount = 0
                var finitePeak: Float = 0
                for i in 0..<frames {
                    let sample = data[i]
                    guard sample.isFinite else { continue }
                    let sampleDouble = Double(sample)
                    finiteEnergy += sampleDouble * sampleDouble
                    finiteCount += 1
                    finitePeak = max(finitePeak, abs(sample))
                }
                energySum += finiteEnergy
                validSamples += finiteCount
                blockPeak = max(blockPeak, finitePeak)
            }

            guard validSamples > 0 else { return noErr }
            let blockMeanSq = energySum / Double(validSamples)
            let sampleRate = self.cachedSampleRate > 0 ? self.cachedSampleRate : 48000.0

            // The former sample loop implemented these same one-pole time
            // constants. Applying the closed-form decay once to the block mean
            // removes two scalar recurrences per sample while retaining the
            // 3 s / 0.3 s detector timing. The peak release is conservative:
            // a peak anywhere in this short block is held through its end.
            let blockDuration: Double
            let slowDecay: Double
            let mediumDecay: Double
            let peakDecay: Double
            if self.cachedBlockFrames == frameCount {
                blockDuration = self.cachedBlockDuration
                slowDecay = self.cachedSlowDecay
                mediumDecay = self.cachedMediumDecay
                peakDecay = self.cachedPeakDecay
            } else {
                blockDuration = Double(frames) / sampleRate
                let windows = Self.detectorTimeConstants(averagingTime: self.averagingTime)
                slowDecay = Foundation.exp(-blockDuration / windows.slow)
                mediumDecay = Foundation.exp(-blockDuration / windows.medium)
                peakDecay = Foundation.exp(-blockDuration / windows.peak)
                self.cachedBlockFrames = frameCount
                self.cachedBlockDuration = blockDuration
                self.cachedSlowDecay = slowDecay
                self.cachedMediumDecay = mediumDecay
                self.cachedPeakDecay = peakDecay
            }
            let blockDB: Float =
                blockMeanSq > 1e-12
                ? Float(10.0 * Foundation.log10(blockMeanSq))
                : -120
            let gated = blockDB < self.gateDB
            if !gated {
                self.slowMeanSq = self.slowMeanSq * slowDecay + blockMeanSq * (1.0 - slowDecay)
                self.mediumMeanSq = self.mediumMeanSq * mediumDecay + blockMeanSq * (1.0 - mediumDecay)
            }
            let fast = max(Double(blockPeak), self.fastEnv * peakDecay)
            self.fastEnv = fast
            let slowMs = self.slowMeanSq
            let mediumMs = self.mediumMeanSq
            let slowDB: Float = slowMs > 1e-12 ? Float(10.0 * Foundation.log10(slowMs)) : -120
            let mediumDB: Float = mediumMs > 1e-12 ? Float(10.0 * Foundation.log10(mediumMs)) : -120
            let fastDB: Float = fast > 1e-9 ? Float(20.0 * Foundation.log10(fast)) : -120
            let gain = self.renderGainDB
            let dt = Float(blockDuration)
            let newGain: Float
            if gated {
                self.pidIntegral = 0
                self.pidPrevError = 0
                self.pidWasGated = true
                newGain = Self.clampGainDB(
                    proposedGainDB: gain,
                    minimumGainDB: self.minGainDB,
                    maximumGainDB: self.maxGainDB,
                    ceilingDB: self.ceilingDB,
                    peakDB: fastDB
                )
            } else {
                let loudness = max(slowDB, mediumDB)
                let desired = Self.desiredGainDB(
                    targetDB: self.targetDB,
                    meanDB: self.meanDB,
                    loudnessDB: loudness,
                    currentGainDB: gain,
                    minimumGainDB: self.minGainDB,
                    maximumGainDB: self.maxGainDB,
                    ceilingDB: self.ceilingDB,
                    peakDB: fastDB
                )
                if desired == gain {
                    self.pidIntegral = 0
                    self.pidPrevError = 0
                    newGain = desired
                } else {
                    let error = desired - gain
                    let integralLimit = 24.0
                    self.pidIntegral = min(max(self.pidIntegral + Double(error) * blockDuration, -integralLimit), integralLimit)
                    let derivative: Float = (self.pidWasGated || dt <= 0) ? 0 : (error - self.pidPrevError) / dt
                    self.pidWasGated = false
                    let rate = self.pidKp * error + self.pidKi * Float(self.pidIntegral) + self.pidKd * derivative
                    var candidate = gain + rate * dt
                    candidate = Self.clampGainDB(
                        proposedGainDB: candidate,
                        minimumGainDB: self.minGainDB,
                        maximumGainDB: self.maxGainDB,
                        ceilingDB: self.ceilingDB,
                        peakDB: fastDB
                    )
                    self.pidPrevError = error
                    newGain = candidate
                }
            }
            self.renderGainDB = newGain
            self.publishedGainBits.store(newGain.bitPattern, ordering: .relaxed)
            if gain == 0 && newGain == 0 {
                return noErr
            }
            let g0 = self.renderLinearGain
            let g1 = Foundation.pow(10.0, newGain / 20.0)
            self.renderLinearGain = g1
            var step = (g1 - g0) / Float(frames)

            // Match the existing ramp exactly: sample zero receives g0+step
            // and the final sample receives g1. The stereo primitive advances
            // one shared ramp; additional channels each use an identical copy.
            var firstUnprocessedChannel = 0
            if channelCount >= 2,
                let data0 = bufferList[0].mData?.assumingMemoryBound(to: Float.self),
                let data1 = bufferList[1].mData?.assumingMemoryBound(to: Float.self)
            {
                var start = g0 + step
                vDSP_vrampmul2(data0, data1, 1, &start, &step, data0, data1, 1, vectorLength)
                firstUnprocessedChannel = 2
            }
            for ch in firstUnprocessedChannel..<channelCount {
                guard let data = bufferList[ch].mData?.assumingMemoryBound(to: Float.self) else { continue }
                var start = g0 + step
                vDSP_vrampmul(data, 1, &start, &step, data, 1, vectorLength)
            }
            return noErr
        }
    }
    // MARK: - Registration
    private static let registration = Mutex(false)
    static func register() {
        registration.withLock { registered in
            guard !registered else { return }
            AUAudioUnit.registerSubclass(
                AutoGainAudioUnit.self,
                as: componentDescription,
                name: "audiofx: AutoGain",
                version: 1
            )
            registered = true
        }
    }
}
