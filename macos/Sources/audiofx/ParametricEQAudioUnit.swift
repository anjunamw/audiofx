import AVFAudio
import AudioToolbox
import CAudioFXDenormal
import Foundation
import Synchronization

/// Double-precision TPT (linear-trapezoidal SVF) EQ.
///
/// Apple's NBandEQ and cookbook DF2 biquads both fall apart at the edges of
/// 5 Hz…40 kHz once `fs/f` is huge (384 kHz / 30 Hz) or `f` nears Nyquist.
/// TPT keeps `g = tan(π f / fs)` well-conditioned with no oversampling, no
/// extra latency, and the same multiply count as a biquad. 0 dB peaking and
/// shelf bands are skipped so a flat EQ is a multiply (or a no-op).
final class ParametricEQAudioUnit: AUAudioUnit, @unchecked Sendable {
    static let maximumBandCount = 32
    static let subType: UInt32 = 0x7065_6571  // 'peeq'
    static let manufacturer: UInt32 = 0x6166_6678  // 'affx'
    static let componentDescription = AudioComponentDescription(
        componentType: kAudioUnitType_Effect,
        componentSubType: subType,
        componentManufacturer: manufacturer,
        componentFlags: 0,
        componentFlagsMask: 0
    )

    struct Band: Sendable, Equatable {
        var filterType: String
        var frequency: Double
        var gainDB: Double
        var bandwidth: Double
    }

    private struct Pending: Sendable {
        var bands: [Band] = []
        var gainDB: Double = 0
    }

    private let _inputBus: AUAudioUnitBus
    private let _outputBus: AUAudioUnitBus
    private var _inputBusses: AUAudioUnitBusArray!
    private var _outputBusses: AUAudioUnitBusArray!

    private let pending = Mutex(Pending())
    private let pendingDirty = Atomic<Bool>(true)

    nonisolated(unsafe) private var cachedSampleRate: Double = 48_000
    nonisolated(unsafe) private var activeSectionCount = 0
    nonisolated(unsafe) private var outputLinear: Double = 1
    /// Six TPT coefficients per section: a1, a2, a3, m0, m1, m2.
    nonisolated(unsafe) private var coefficients = [Double](
        repeating: 0,
        count: maximumBandCount * 6
    )
    /// Integrator state: section × channel × (ic1, ic2).
    nonisolated(unsafe) private var filterState = [Double](
        repeating: 0,
        count: maximumBandCount * 2 * 2
    )

    var activeBandCount: Int { pending.withLock { $0.bands.count } }

    override init(
        componentDescription: AudioComponentDescription,
        options: AudioComponentInstantiationOptions = []
    ) throws {
        guard let defaultFormat = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2) else {
            throw NSError(
                domain: "ParametricEQAudioUnit",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Failed to construct default stereo format"]
            )
        }
        _inputBus = try AUAudioUnitBus(format: defaultFormat)
        _outputBus = try AUAudioUnitBus(format: defaultFormat)
        try super.init(componentDescription: componentDescription, options: options)
        _inputBusses = AUAudioUnitBusArray(audioUnit: self, busType: .input, busses: [_inputBus])
        _outputBusses = AUAudioUnitBusArray(audioUnit: self, busType: .output, busses: [_outputBus])
    }

    override var inputBusses: AUAudioUnitBusArray { _inputBusses }
    override var outputBusses: AUAudioUnitBusArray { _outputBusses }

    override func allocateRenderResources() throws {
        try super.allocateRenderResources()
        cachedSampleRate = _outputBus.format.sampleRate
        filterState = [Double](repeating: 0, count: Self.maximumBandCount * 2 * 2)
        pendingDirty.store(true, ordering: .releasing)
        refreshDerivedState()
    }

    func setGainDB(_ gainDB: Double) {
        pending.withLock { $0.gainDB = gainDB }
        pendingDirty.store(true, ordering: .releasing)
    }

    func setBands(_ bands: [Band]) {
        pending.withLock { $0.bands = Array(bands.prefix(Self.maximumBandCount)) }
        pendingDirty.store(true, ordering: .releasing)
    }

    func setBands(_ bands: [Config.EQBand]) {
        setBands(
            bands.map {
                Band(
                    filterType: $0.filterType,
                    frequency: $0.frequency,
                    gainDB: $0.gainDB,
                    bandwidth: $0.bandwidth
                )
            })
    }

    private func refreshDerivedState() {
        let snapshot = pending.withLock { $0 }
        let sampleRate = cachedSampleRate > 0 ? cachedSampleRate : 48_000
        outputLinear = Foundation.pow(10, snapshot.gainDB / 20)
        var section = 0
        for band in snapshot.bands {
            if AudioFXBiquadResponse.isGainIdentity(filterType: band.filterType, gainDB: band.gainDB) {
                continue
            }
            let tpt = AudioFXBiquadResponse.tptSection(
                filterType: band.filterType,
                frequency: band.frequency,
                gainDB: band.gainDB,
                bandwidth: band.bandwidth,
                sampleRate: sampleRate
            )
            let cursor = section * 6
            coefficients[cursor] = tpt.a1
            coefficients[cursor + 1] = tpt.a2
            coefficients[cursor + 2] = tpt.a3
            coefficients[cursor + 3] = tpt.m0
            coefficients[cursor + 4] = tpt.m1
            coefficients[cursor + 5] = tpt.m2
            section += 1
        }
        activeSectionCount = section
    }

    override var internalRenderBlock: AUInternalRenderBlock {
        { [unowned self] _, timestamp, frameCount, _, outputData, _, pullInputBlock in
            guard let pullInputBlock else { return kAudioUnitErr_NoConnection }
            audiofx_enable_denormal_flush()
            var pullFlags: AudioUnitRenderActionFlags = []
            let pullStatus = pullInputBlock(&pullFlags, timestamp, frameCount, 0, outputData)
            guard pullStatus == noErr else { return pullStatus }
            if self.pendingDirty.exchange(false, ordering: .acquiring) {
                self.refreshDerivedState()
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
            } else if buffers.count == 1,
                let mono = buffers[0].mData?.assumingMemoryBound(to: Float.self)
            {
                self.processMono(mono, frames: frames, stride: max(Int(buffers[0].mNumberChannels), 1))
                return noErr
            } else {
                return noErr
            }
            guard let left, let right else { return noErr }
            self.processStereo(
                left: left,
                right: right,
                frames: frames,
                leftStride: leftStride,
                rightStride: rightStride
            )
            return noErr
        }
    }

    private func processStereo(
        left: UnsafeMutablePointer<Float>,
        right: UnsafeMutablePointer<Float>,
        frames: Int,
        leftStride: Int,
        rightStride: Int
    ) {
        let gain = outputLinear
        let sections = activeSectionCount
        if sections == 0 {
            if gain == 1 { return }
            let g = Float(gain)
            for frame in 0..<frames {
                left[frame * leftStride] *= g
                right[frame * rightStride] *= g
            }
            return
        }
        coefficients.withUnsafeBufferPointer { coefficientBuffer in
            filterState.withUnsafeMutableBufferPointer { stateBuffer in
                guard let coefficients = coefficientBuffer.baseAddress,
                    let states = stateBuffer.baseAddress
                else { return }
                for frame in 0..<frames {
                    var sampleL = Double(left[frame * leftStride])
                    var sampleR = Double(right[frame * rightStride])
                    for section in 0..<sections {
                        let c = section * 6
                        let sL = section * 4
                        let sR = sL + 2
                        let a1 = coefficients[c]
                        let a2 = coefficients[c + 1]
                        let a3 = coefficients[c + 2]
                        let m0 = coefficients[c + 3]
                        let m1 = coefficients[c + 4]
                        let m2 = coefficients[c + 5]
                        let v3L = sampleL - states[sL + 1]
                        let v1L = a1 * states[sL] + a2 * v3L
                        let v2L = states[sL + 1] + a2 * states[sL] + a3 * v3L
                        states[sL] = 2 * v1L - states[sL]
                        states[sL + 1] = 2 * v2L - states[sL + 1]
                        sampleL = m0 * sampleL + m1 * v1L + m2 * v2L
                        let v3R = sampleR - states[sR + 1]
                        let v1R = a1 * states[sR] + a2 * v3R
                        let v2R = states[sR + 1] + a2 * states[sR] + a3 * v3R
                        states[sR] = 2 * v1R - states[sR]
                        states[sR + 1] = 2 * v2R - states[sR + 1]
                        sampleR = m0 * sampleR + m1 * v1R + m2 * v2R
                    }
                    left[frame * leftStride] = Float(sampleL * gain)
                    right[frame * rightStride] = Float(sampleR * gain)
                }
            }
        }
    }

    private func processMono(_ samples: UnsafeMutablePointer<Float>, frames: Int, stride: Int) {
        let gain = outputLinear
        let sections = activeSectionCount
        if sections == 0 {
            if gain == 1 { return }
            let g = Float(gain)
            for frame in 0..<frames {
                samples[frame * stride] *= g
            }
            return
        }
        coefficients.withUnsafeBufferPointer { coefficientBuffer in
            filterState.withUnsafeMutableBufferPointer { stateBuffer in
                guard let coefficients = coefficientBuffer.baseAddress,
                    let states = stateBuffer.baseAddress
                else { return }
                for frame in 0..<frames {
                    var sample = Double(samples[frame * stride])
                    for section in 0..<sections {
                        let c = section * 6
                        let s = section * 4
                        let a1 = coefficients[c]
                        let a2 = coefficients[c + 1]
                        let a3 = coefficients[c + 2]
                        let v3 = sample - states[s + 1]
                        let v1 = a1 * states[s] + a2 * v3
                        let v2 = states[s + 1] + a2 * states[s] + a3 * v3
                        states[s] = 2 * v1 - states[s]
                        states[s + 1] = 2 * v2 - states[s + 1]
                        sample = coefficients[c + 3] * sample + coefficients[c + 4] * v1 + coefficients[c + 5] * v2
                    }
                    samples[frame * stride] = Float(sample * gain)
                }
            }
        }
    }

    private static let registration = Mutex(false)
    static func register() {
        registration.withLock { registered in
            guard !registered else { return }
            AUAudioUnit.registerSubclass(
                ParametricEQAudioUnit.self,
                as: componentDescription,
                name: "audiofx: Parametric EQ",
                version: 1
            )
            registered = true
        }
    }
}
