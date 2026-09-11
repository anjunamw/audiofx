import AVFAudio
import AudioToolbox
import Foundation
import Synchronization

// MARK: - BassMonoAudioUnit
// Custom v3 AUAudioUnit that mono-sums frequencies below a configurable cutoff.
// The low-band is extracted via a 2nd-order Butterworth biquad LPF per channel,
// averaged into a single mono bass signal, then re-injected equally into both
// channels while leaving the high-band stereo image untouched.
//
// Algebraic form:
//   L_lp = LPF(L); R_lp = LPF(R)
//   bass = (L_lp + R_lp) * 0.5
//   L_out = (L - L_lp) + bass
//   R_out = (R - R_lp) + bass
//
// Registered under the audiofx component namespace so AVAudioUnitEffect can
// instantiate it through the standard AudioComponent registry.
final class BassMonoAudioUnit: AUAudioUnit, @unchecked Sendable {
    // MARK: - Component identity
    static let subType: UInt32 = 0x626D_6E6F  // 'bmno'
    static let manufacturer: UInt32 = 0x6166_6678  // 'affx'
    static let componentDescription = AudioComponentDescription(
        componentType: kAudioUnitType_Effect,
        componentSubType: BassMonoAudioUnit.subType,
        componentManufacturer: BassMonoAudioUnit.manufacturer,
        componentFlags: 0,
        componentFlagsMask: 0
    )
    // MARK: - Parameter addresses
    private enum ParamAddress {
        static let cutoffFrequency: AUParameterAddress = 0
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
    // happens-before start), so no concurrent mutation occurs.
    nonisolated(unsafe) private var b0: Double = 0
    nonisolated(unsafe) private var b1: Double = 0
    nonisolated(unsafe) private var b2: Double = 0
    nonisolated(unsafe) private var a1: Double = 0
    nonisolated(unsafe) private var a2: Double = 0
    nonisolated(unsafe) private var zL1: Double = 0
    nonisolated(unsafe) private var zL2: Double = 0
    nonisolated(unsafe) private var zR1: Double = 0
    nonisolated(unsafe) private var zR2: Double = 0
    nonisolated(unsafe) private var cachedSampleRate: Double = 48000.0
    nonisolated(unsafe) private var cutoffHz: Float = 120
    private let pendingCutoff = Mutex(Float(120))
    private let cutoffDirty = Atomic<Bool>(false)
    // MARK: - Init
    override init(componentDescription: AudioComponentDescription, options: AudioComponentInstantiationOptions = []) throws {
        guard let defaultFormat = AVAudioFormat(standardFormatWithSampleRate: 48000.0, channels: 2) else {
            throw NSError(
                domain: "BassMonoAudioUnit",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Failed to construct default stereo format"]
            )
        }
        self._inputBus = try AUAudioUnitBus(format: defaultFormat)
        self._outputBus = try AUAudioUnitBus(format: defaultFormat)
        try super.init(componentDescription: componentDescription, options: options)
        let cutoff = AUParameterTree.createParameter(
            withIdentifier: "cutoff_frequency",
            name: "Cutoff Frequency",
            address: ParamAddress.cutoffFrequency,
            min: 20.0,
            max: 500.0,
            unit: .hertz,
            unitName: nil,
            flags: [.flag_IsReadable, .flag_IsWritable],
            valueStrings: nil,
            dependentParameters: nil
        )
        cutoff.value = 120.0
        self._parameterTree = AUParameterTree.createTree(withChildren: [cutoff])
        self._inputBusses = AUAudioUnitBusArray(audioUnit: self, busType: .input, busses: [_inputBus])
        self._outputBusses = AUAudioUnitBusArray(audioUnit: self, busType: .output, busses: [_outputBus])
        self._parameterTree.implementorValueObserver = { @Sendable [weak self] _, value in
            guard let self else { return }
            self.pendingCutoff.withLock { $0 = Float(value) }
            self.cutoffDirty.store(true, ordering: .releasing)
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
        zL1 = 0
        zL2 = 0
        zR1 = 0
        zR2 = 0
        if let cutoffParam = _parameterTree.parameter(withAddress: ParamAddress.cutoffFrequency) {
            pendingCutoff.withLock { $0 = Float(cutoffParam.value) }
        }
        cutoffDirty.store(false, ordering: .relaxed)
        updateCoefficients()
    }
    override func deallocateRenderResources() {
        super.deallocateRenderResources()
    }
    // MARK: - Biquad coefficient computation
    // Standard RBJ cookbook 2nd-order Butterworth LPF.
    private func updateCoefficients() {
        let sampleRate = cachedSampleRate > 0 ? cachedSampleRate : 48000.0
        cutoffHz = pendingCutoff.withLock { $0 }
        let nyquistLimit = sampleRate * 0.45
        let cutoff = max(20.0, min(nyquistLimit, Double(cutoffHz)))
        let w0 = 2.0 * Double.pi * cutoff / sampleRate
        let cosW0 = Foundation.cos(w0)
        let sinW0 = Foundation.sin(w0)
        let q = 1.0 / Foundation.sqrt(2.0)
        let alpha = sinW0 / (2.0 * q)
        let a0Inv = 1.0 / (1.0 + alpha)
        b0 = (1.0 - cosW0) * 0.5 * a0Inv
        b1 = (1.0 - cosW0) * a0Inv
        b2 = (1.0 - cosW0) * 0.5 * a0Inv
        a1 = -2.0 * cosW0 * a0Inv
        a2 = (1.0 - alpha) * a0Inv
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
            if self.cutoffDirty.exchange(false, ordering: .acquiring) {
                self.updateCoefficients()
            }
            let bufferList = UnsafeMutableAudioBufferListPointer(outputData)
            guard bufferList.count >= 2,
                let lPtr = bufferList[0].mData?.assumingMemoryBound(to: Float.self),
                let rPtr = bufferList[1].mData?.assumingMemoryBound(to: Float.self)
            else {
                // Mono or unexpected channel layout — nothing meaningful to mono-sum.
                return noErr
            }
            // Snapshot coefficients + filter state into locals to keep the inner
            // loop in registers and avoid per-sample property accesses.
            let cb0 = self.b0
            let cb1 = self.b1
            let cb2 = self.b2
            let ca1 = self.a1
            let ca2 = self.a2
            var sL1 = self.zL1
            var sL2 = self.zL2
            var sR1 = self.zR1
            var sR2 = self.zR2
            let frames = Int(frameCount)
            for i in 0..<frames {
                let l = Double(lPtr[i])
                let r = Double(rPtr[i])
                // Direct Form II Transposed biquad — numerically stable.
                let lLp = cb0 * l + sL1
                sL1 = cb1 * l - ca1 * lLp + sL2
                sL2 = cb2 * l - ca2 * lLp
                let rLp = cb0 * r + sR1
                sR1 = cb1 * r - ca1 * rLp + sR2
                sR2 = cb2 * r - ca2 * rLp
                let bass = (lLp + rLp) * 0.5
                lPtr[i] = Float((l - lLp) + bass)
                rPtr[i] = Float((r - rLp) + bass)
            }
            self.zL1 = sL1
            self.zL2 = sL2
            self.zR1 = sR1
            self.zR2 = sR2
            return noErr
        }
    }
    // MARK: - Registration
    private static let registration = Mutex(false)
    static func register() {
        registration.withLock { registered in
            guard !registered else { return }
            AUAudioUnit.registerSubclass(
                BassMonoAudioUnit.self,
                as: componentDescription,
                name: "audiofx: BassMono",
                version: 1
            )
            registered = true
        }
    }
}
