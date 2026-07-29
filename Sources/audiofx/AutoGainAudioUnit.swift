import Accelerate
import AVFAudio
import AudioToolbox
import Foundation
import Synchronization
// MARK: - AutoGainAudioUnit
// Custom v3 AUAudioUnit implementing a transparent feed-forward AGC:
// gain rises slowly toward a loudness target (capped at max_gain_db) and
// collapses quickly — but smoothly — when louder program material arrives.
//
// Detector design:
//   slow:   one-pole mean-square integrator (~3 s) — the musical loudness
//           ride that governs how gain is allowed to rise
//   medium: one-pole mean-square integrator (~0.3 s) — only ever pushes gain
//           DOWN (via max(slow, medium)), so a louder track collapses the
//           boost within ~half a second without letting brief quiet passages
//           pump the gain back up
//   fast:   peak envelope (instant attack, ~200 ms release) — the transient
//           guard that caps boosted peaks at guard_ceiling_db immediately
// Gain law (per render buffer, feed-forward so it cannot pump on itself):
//   slowDB < gate_db            -> gain frozen (silence must not creep up)
//   loudness = max(slowDB, mediumDB)
//   desired = clamp(target_db - loudness, 0, max_gain_db)
//   desired = min(desired, max(0, guard_ceiling_db - fastDB))
//   gain slews toward desired at up_db_per_s rising / down_db_per_s falling,
//   applied as a per-sample linear ramp across the buffer.
//
// Registered under the audiofx component namespace so AVAudioUnitEffect can
// instantiate it through the standard AudioComponent registry.
final class AutoGainAudioUnit: AUAudioUnit, @unchecked Sendable {
    // MARK: - Component identity
    static let subType: UInt32 = 0x6167636E       // 'agcn'
    static let manufacturer: UInt32 = 0x61666678  // 'affx'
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
        static let upDBPerS: AUParameterAddress = 3
        static let downDBPerS: AUParameterAddress = 4
        static let guardCeilingDB: AUParameterAddress = 5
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
    nonisolated(unsafe) private var maxGainDB: Float = 8
    nonisolated(unsafe) private var gateDB: Float = -55
    nonisolated(unsafe) private var upDBPerS: Float = 1.5
    nonisolated(unsafe) private var downDBPerS: Float = 60
    nonisolated(unsafe) private var guardCeilingDB: Float = -2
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
        var maxGainDB: Float = 8
        var gateDB: Float = -55
        var upDBPerS: Float = 1.5
        var downDBPerS: Float = 60
        var guardCeilingDB: Float = -2
    }

    private let pendingLiveParameters = Mutex(LiveParameters())
    private let liveParametersDirty = Atomic<Bool>(false)

    private static func store(value: AUValue, at address: AUParameterAddress, into parameters: inout LiveParameters) {
        switch address {
        case ParamAddress.targetDB: parameters.targetDB = Float(value)
        case ParamAddress.maxGainDB: parameters.maxGainDB = Float(value)
        case ParamAddress.gateDB: parameters.gateDB = Float(value)
        case ParamAddress.upDBPerS: parameters.upDBPerS = max(0.1, Float(value))
        case ParamAddress.downDBPerS: parameters.downDBPerS = max(1.0, Float(value))
        case ParamAddress.guardCeilingDB: parameters.guardCeilingDB = Float(value)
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
            ("max_gain_db", "Max Gain dB", ParamAddress.maxGainDB, 0, 24, 8, .decibels, nil),
            ("gate_db", "Gate dB", ParamAddress.gateDB, -80, -20, -55, .decibels, nil),
            ("up_db_per_s", "Up dB Per S", ParamAddress.upDBPerS, 0.1, 12, 1.5, .customUnit, "dB/s"),
            ("down_db_per_s", "Down dB Per S", ParamAddress.downDBPerS, 6, 200, 60, .customUnit, "dB/s"),
            ("guard_ceiling_db", "Guard Ceiling dB", ParamAddress.guardCeilingDB, -20, 0, -2, .decibels, nil),
        ]
        let auParams = params.map { identifier, name, address, minV, maxV, defV, unit, unitName in
            let p = AUParameterTree.createParameter(
                withIdentifier: identifier,
                name: name,
                address: address,
                min: AUValue(minV),
                max: AUValue(maxV),
                unit: unit,
                unitName: unitName,
                flags: [.flag_IsReadable, .flag_IsWritable],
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
        set { /* read-only: tree is built once in init */ }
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
        maxGainDB = parameters.maxGainDB
        gateDB = parameters.gateDB
        upDBPerS = parameters.upDBPerS
        downDBPerS = parameters.downDBPerS
        guardCeilingDB = parameters.guardCeilingDB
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
                slowDecay = Foundation.exp(-blockDuration / 3.0)
                mediumDecay = Foundation.exp(-blockDuration / 0.3)
                peakDecay = Foundation.exp(-blockDuration / 0.2)
                self.cachedBlockFrames = frameCount
                self.cachedBlockDuration = blockDuration
                self.cachedSlowDecay = slowDecay
                self.cachedMediumDecay = mediumDecay
                self.cachedPeakDecay = peakDecay
            }
            let slowMs = self.slowMeanSq * slowDecay + blockMeanSq * (1.0 - slowDecay)
            let mediumMs = self.mediumMeanSq * mediumDecay + blockMeanSq * (1.0 - mediumDecay)
            let fast = max(Double(blockPeak), self.fastEnv * peakDecay)
            self.slowMeanSq = slowMs
            self.mediumMeanSq = mediumMs
            self.fastEnv = fast
            let slowDB: Float = slowMs > 1e-12 ? Float(10.0 * Foundation.log10(slowMs)) : -120
            let mediumDB: Float = mediumMs > 1e-12 ? Float(10.0 * Foundation.log10(mediumMs)) : -120
            let fastDB: Float = fast > 1e-9 ? Float(20.0 * Foundation.log10(fast)) : -120
            let gain = self.renderGainDB
            var desired: Float
            if slowDB < self.gateDB {
                desired = gain
            } else {
                let loudness = max(slowDB, mediumDB)
                desired = min(max(self.targetDB - loudness, 0), self.maxGainDB)
                let allowed = self.guardCeilingDB - fastDB
                if allowed < desired {
                    desired = max(0, allowed)
                }
            }
            let dt = Float(blockDuration)
            let newGain = min(max(desired, gain - self.downDBPerS * dt), gain + self.upDBPerS * dt)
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
               let data1 = bufferList[1].mData?.assumingMemoryBound(to: Float.self) {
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
    nonisolated(unsafe) private static var didRegister = false
    static func register() {
        guard !didRegister else { return }
        didRegister = true
        AUAudioUnit.registerSubclass(
            AutoGainAudioUnit.self,
            as: componentDescription,
            name: "audiofx: AutoGain",
            version: 1
        )
    }
}
