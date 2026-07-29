import AVFAudio
import Accelerate
import AudioToolbox
import CoreAudio
import Foundation
import Synchronization
// Signal-chain order is controlled by the [order] section in config.toml.
// "preamp" refers to the gain stage defined in [preamp]; "eq" refers to the
// parametric bands defined in [[eq.band]]. Every other entry is looked up as
// an [effects.*] key.
private let preampNodeName = "preamp"
private let eqNodeName = "eq"
// MARK: - Level metering point
// Written from audio render threads and read by the AppKit snapshot timer.
// Scalar results are published atomically once per buffer; the real-time path
// never locks and the UI never races an accumulator reset.
private let clipThresholdLinear: Float = 0.9885
private let peakDecayDBPerSecond: Float = 20

enum AudioPipelineLiveUpdateError: Error, LocalizedError, Sendable {
    case graphRebuildRequired(String)
    case effectInstanceUnavailable(String)
    case parameterUnavailable(instance: String, parameter: String)

    var errorDescription: String? {
        switch self {
        case .graphRebuildRequired(let reason):
            return "The audio graph must be rebuilt: \(reason)"
        case .effectInstanceUnavailable(let instance):
            return "Effect instance '\(instance)' is not present in the running graph"
        case .parameterUnavailable(let instance, let parameter):
            return "Parameter '\(parameter)' is unavailable on effect '\(instance)'"
        }
    }
}

private final class MeterPoint: @unchecked Sendable {
    let name: String
    private let rmsBits = Atomic<UInt32>(Float.zero.bitPattern)
    private let peakBits = Atomic<UInt32>(Float.zero.bitPattern)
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

    func update(buffer: AVAudioPCMBuffer) {
        update(bufferList: buffer.audioBufferList, frames: Int(buffer.frameLength))
    }

    func update(bufferList: UnsafePointer<AudioBufferList>, frames: Int) {
        guard frames > 0 else { return }
        let buffers = UnsafeMutableAudioBufferListPointer(
            UnsafeMutablePointer(mutating: bufferList)
        )

        // Accelerate processes whole vectors and is substantially cheaper than
        // Swift nested loops when eight stage taps run at 384 kHz.
        var sumSq: Float = 0
        var pk: Float = 0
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
                channelCount += 1
            }
        }
        guard channelCount > 0 else { return }

        let meanSquare = sumSq / Float(frames * channelCount)
        let rms = meanSquare.isFinite && meanSquare > 0 ? meanSquare.squareRoot() : 0
        rmsBits.store(rms.bitPattern, ordering: .relaxed)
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

    func latestLevels() -> (rms: Float, peak: Float) {
        (
            Float(bitPattern: rmsBits.load(ordering: .relaxed)),
            Float(bitPattern: peakBits.exchange(Float.zero.bitPattern, ordering: .acquiringAndReleasing))
        )
    }
}
// MARK: - Band-split metering for multiband compressor detail
// RBJ cookbook 2nd-order Butterworth; two cascaded per edge form an LR4
// crossover matching the slope family of the multiband compressor bands.
private struct Biquad {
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
private struct LR4Band {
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
private struct BandFilterBank {
    var band0: LR4Band
    var band1: LR4Band
    var band2: LR4Band
    var band3: LR4Band
}
private final class BandSplitMeter: @unchecked Sendable {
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
private final class MultibandDetail {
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
// MARK: - AudioPipeline
final class AudioPipeline: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private var config: Config
    private let isVerbose: Bool
    private let enableMonitor: Bool
    /// The application controller owns this window across graph/route rebuilds.
    /// Legacy CLI monitor mode leaves it nil and the pipeline owns its window.
    private let providedLevelsWindow: NativeLevelsWindow?
    private let ownsLevelsWindow: Bool
    /// Exact IDs resolved by a read-only route preflight. Legacy CLI starts
    /// may omit this and continue resolving the human-readable config names.
    private let deviceRouteOverride: AudioPipelineDeviceRoute?
    private(set) var activeDeviceRoute: AudioPipelineDeviceRoute?
    private var attachedNodes: [AVAudioNode] = []
    private var tappedNodes: [AVAudioNode] = []
    private var nodeLabels: [ObjectIdentifier: String] = [:]
    private var halOutputUnit: AudioComponentInstance?
    private var halRingRefCon: UnsafeMutableRawPointer?
    private var halOutputStarted = false
    private var ioConfiguration: AudioIOConfiguration?
    private var effectiveInputBufferFrames: UInt32 = 512
    private var effectiveOutputBufferFrames: UInt32 = 512
    private var maximumInputSliceFrames: UInt32 = 512
    private var maximumOutputSliceFrames: UInt32 = 512
    private var ringBuffer: AudioRingBuffer?
    private var bridgeSinkNode: AVAudioSinkNode?
    private var preampNode: AVAudioUnitEQ?
    private var mainEQNode: AVAudioUnitEQ?
    private var effectNodes: [String: AVAudioUnitEffect] = [:]
    private var effectPreGainNodes: [String: AVAudioUnitEQ] = [:]
    private var meterPoints: [MeterPoint] = []
    private var monitorTimer: DispatchSourceTimer?
    private var levelsWindow: NativeLevelsWindow?
    private let meteringEnabled = Atomic<Bool>(true)
    private struct MeterDisplayState {
        var rmsDB: Float = -100
        var peakDB: Float = -100
        var heldPeakDB: Float = -100
        var heldSince = Date.distantPast
        var deltaDB: Float = 0
        var deltaValid = false
    }
    private var displayStates: [MeterDisplayState] = []
    private var monitorStart = Date()
    private var monitorLastUpdate = Date()
    private let dynamicsNodeNames: Set<String> = ["multiband_compressor", "true_multiband_compressor", "dynamics_processor", "peak_limiter"]
    private var nodeTypes: [ObjectIdentifier: String] = [:]
    private var meterTypes: [String] = []
    private var multibandDetails: [MultibandDetail] = []
    private var autoGainUnits: [Int: AutoGainAudioUnit] = [:]
    private var trueMultibandUnits: [Int: TrueMultibandCompressorAudioUnit] = [:]
    private var meterStaticGainDB: [Int: Float] = [:]
    private var meterStaticGainInstances: [Int: String] = [:]
    private var meterStageIDs: [String] = []
    private var meterIndexByStageID: [String: Int] = [:]
    private let focusedMeterIndex = Atomic<Int>(-1)
    private var focusedStageID: String?
    private var spectrumWarmupTicksRemaining = 0
    private var preSpectrumRing: SpectrumTapRing?
    private var postSpectrumRing: SpectrumTapRing?
    private var spectrumAnalyzer: AudioFXSpectrumAnalyzer?
    init(
        config: Config,
        verbose: Bool,
        monitor: Bool = false,
        deviceRoute: AudioPipelineDeviceRoute? = nil,
        levelsWindow: NativeLevelsWindow? = nil
    ) {
        self.config = config
        self.isVerbose = verbose
        self.enableMonitor = monitor
        self.deviceRouteOverride = deviceRoute
        providedLevelsWindow = levelsWindow
        ownsLevelsWindow = levelsWindow == nil
    }
    func start() throws {
        do {
            try configureDevices()
            try buildChain()
            engine.prepare()
            try engine.start()
            try startHALOutputAfterPrefill()
            if isVerbose || enableMonitor {
                print("[audiofx] Engine started")
                print("[audiofx] Input format:  \(engine.inputNode.inputFormat(forBus: 0))")
            }
            if enableMonitor {
                startMonitorDisplay()
            }
        } catch {
            stop()
            throw error
        }
    }
    func stop() {
        stopMonitorDisplay()

        // Stop both render sources before removing taps or releasing the ring.
        // The callback refCon owns an explicit retain on the ring. Release it
        // only after successful AudioUnit disposal has quiesced every callback.
        if let unit = halOutputUnit, halOutputStarted {
            let status = AudioOutputUnitStop(unit)
            if status != noErr {
                print("[audiofx] Warning: HAL output stop returned OSStatus \(status)")
            } else {
                halOutputStarted = false
            }
        }
        engine.stop()
        for node in tappedNodes {
            node.removeTap(onBus: 0)
        }
        tappedNodes.removeAll()
        meterPoints.removeAll()
        if let unit = halOutputUnit {
            let uninitializeStatus = AudioUnitUninitialize(unit)
            if uninitializeStatus != noErr {
                print("[audiofx] Warning: HAL output uninitialize returned OSStatus \(uninitializeStatus)")
            }
            let disposeStatus = AudioComponentInstanceDispose(unit)
            if disposeStatus != noErr {
                print("[audiofx] Warning: HAL output dispose returned OSStatus \(disposeStatus)")
            } else {
                halOutputStarted = false
                if let refCon = halRingRefCon {
                    Unmanaged<AudioRingBuffer>.fromOpaque(refCon).release()
                    halRingRefCon = nil
                }
                halOutputUnit = nil
            }
        }
        attachedNodes.removeAll()
        nodeLabels.removeAll()
        nodeTypes.removeAll()
        meterTypes.removeAll()
        multibandDetails.removeAll()
        autoGainUnits.removeAll()
        trueMultibandUnits.removeAll()
        meterStaticGainDB.removeAll()
        meterStaticGainInstances.removeAll()
        meterStageIDs.removeAll()
        meterIndexByStageID.removeAll()
        focusedMeterIndex.store(-1, ordering: .relaxed)
        spectrumWarmupTicksRemaining = 0
        preSpectrumRing = nil
        postSpectrumRing = nil
        spectrumAnalyzer = nil
        bridgeSinkNode = nil
        preampNode = nil
        mainEQNode = nil
        effectNodes.removeAll()
        effectPreGainNodes.removeAll()
        ringBuffer = nil
        ioConfiguration = nil
        if isVerbose {
            print("[audiofx] Engine stopped")
        }
    }

    /// Enables or disables meter math from a non-real-time control thread.
    /// Render callbacks still fire because AVAudioEngine owns their lifecycle,
    /// but hidden/occluded pages reduce them to one relaxed atomic read.
    func setMeteringEnabled(_ enabled: Bool) {
        meteringEnabled.store(enabled, ordering: .relaxed)
    }

    /// Called on AppKit's actor immediately before a graph replacement moves to
    /// the serial control worker. This prevents the old main-queue timer from
    /// reading meter collections while the worker tears the graph down.
    @MainActor
    func suspendMonitoringForReplacement() {
        meteringEnabled.store(false, ordering: .relaxed)
        monitorTimer?.setEventHandler {}
        monitorTimer?.cancel()
        monitorTimer = nil
    }

    /// Complements `suspendMonitoringForReplacement` when read-only preflight
    /// or state capture fails before the old graph is stopped.
    @MainActor
    func resumeMonitoringAfterAbortedReplacement(enabled: Bool) {
        meteringEnabled.store(enabled, ordering: .relaxed)
        if enableMonitor, levelsWindow != nil {
            restartMonitorTimer()
        }
    }

    /// Applies parameter-only changes without interrupting the engine. The
    /// controller falls back to a transactional graph replacement whenever the
    /// node topology differs (band count, enabled effects, order, or synthetic
    /// pre-gain node presence).
    @MainActor
    func applyRealtimeConfiguration(
        _ updated: Config,
        target: AudioFXAUParameterTarget? = nil
    ) throws {
        let oldDevice = config.device
        let newDevice = updated.device
        guard oldDevice.inputDevice == newDevice.inputDevice,
              oldDevice.outputDevice == newDevice.outputDevice,
              oldDevice.sampleRate == newDevice.sampleRate,
              oldDevice.bitDepth == newDevice.bitDepth,
              oldDevice.bufferSize == newDevice.bufferSize else {
            throw AudioPipelineLiveUpdateError.graphRebuildRequired("the hardware route or stream format changed")
        }
        guard graphTopology(for: config) == graphTopology(for: updated) else {
            throw AudioPipelineLiveUpdateError.graphRebuildRequired("processing order, enabled state, effect type, or band layout changed")
        }

        if let target, let instanceID = target.effectInstanceID {
            guard let effectConfig = updated.effects[instanceID] else {
                throw AudioPipelineLiveUpdateError.effectInstanceUnavailable(instanceID)
            }
            if target.parameterKey == "pre_gain_db" {
                guard let node = effectPreGainNodes[instanceID] else {
                    throw AudioPipelineLiveUpdateError.graphRebuildRequired("synthetic pre-gain node presence changed")
                }
                node.globalGain = Float(effectConfig.preGainDB)
            } else {
                guard let node = effectNodes[instanceID] else {
                    throw AudioPipelineLiveUpdateError.effectInstanceUnavailable(instanceID)
                }
                guard applyParameter(
                    to: node,
                    instanceName: instanceID,
                    configKey: target.parameterKey,
                    value: effectConfig.parameters[target.parameterKey]
                        ?? resolvedConfiguredValue(
                            in: effectConfig.parameters,
                            parameterKey: target.parameterKey
                        ),
                    address: target.auAddress
                ) else {
                    throw AudioPipelineLiveUpdateError.parameterUnavailable(
                        instance: instanceID,
                        parameter: target.parameterKey
                    )
                }
            }
        } else {
            preampNode?.globalGain = Float(updated.preamp.gainDB)
            if let eq = mainEQNode {
                for (index, band) in updated.eqBands.enumerated() {
                    let liveBand = eq.bands[index]
                    liveBand.filterType = mapFilterType(band.filterType)
                    liveBand.frequency = Float(band.frequency)
                    liveBand.gain = Float(band.gainDB)
                    liveBand.bandwidth = Float(band.bandwidth)
                    liveBand.bypass = false
                }
            }
            for (instanceID, node) in effectNodes {
                guard let effectConfig = updated.effects[instanceID] else { continue }
                applyParameters(to: node, name: instanceID, parameters: effectConfig.parameters)
                effectPreGainNodes[instanceID]?.globalGain = Float(effectConfig.preGainDB)
            }
        }

        refreshDynamicsMeterState(with: updated)
        let refreshChanged = config.device.monitorRate != updated.device.monitorRate
        config = updated
        if refreshChanged, enableMonitor {
            levelsWindow?.updatePresentationConfiguration(currentLevelsConfiguration())
            restartMonitorTimer()
        }
    }

    private func graphTopology(for configuration: Config) -> [String] {
        var topology: [String] = []
        for entry in configuration.effectOrder {
            switch entry {
            case preampNodeName:
                topology.append("preamp")
            case eqNodeName:
                if !configuration.eqBands.isEmpty {
                    topology.append("eq:\(configuration.eqBands.count)")
                }
            default:
                guard let effect = configuration.effects[entry], effect.enabled else { continue }
                if effect.preGainDB != 0 { topology.append("pregain:\(entry)") }
                topology.append("effect:\(entry):\(effect.effectType ?? entry)")
            }
        }
        return topology
    }
    // MARK: - List parameters for a named effect
    @MainActor
    static func listParameters(effectName: String) {
        print(parameterListing(effectName: effectName, catalog: EffectCatalog.runtime()))
    }

    /// Pure formatter shared by the CLI and regression tests. Parameter keys
    /// come from the catalog's canonical address-aware schema, never from an
    /// ad-hoc display-name transform.
    static func parameterListing(effectName: String, catalog: EffectCatalog) -> String {
        guard let effect = catalog.effect(typeID: effectName) else {
            return """
            Unknown effect name: \(effectName)
            Available effects: \(EffectCatalog.knownTypeIDs.sorted().joined(separator: ", "))
            """
        }
        if let availabilityError = effect.availabilityError {
            return "No parameters found for '\(effectName)': \(availabilityError)"
        }

        let keyWidth = max(24, effect.parameters.map(\.key.count).max() ?? 0) + 2
        let nameWidth = max(24, effect.parameters.map(\.label.count).max() ?? 0) + 2
        let addressWidth = 10
        let valueWidth = 12
        let separatorWidth = keyWidth + nameWidth + addressWidth + valueWidth * 3 + 12
        var lines = [
            "Parameters for '\(effectName)' (sub-type: \(fourCharCodeString(effect.componentSubType))):",
            String(repeating: "-", count: separatorWidth),
            "Key".padding(toLength: keyWidth, withPad: " ", startingAt: 0)
                + "Name".padding(toLength: nameWidth, withPad: " ", startingAt: 0)
                + "Address".padding(toLength: addressWidth, withPad: " ", startingAt: 0)
                + "Min".padding(toLength: valueWidth, withPad: " ", startingAt: 0)
                + "Max".padding(toLength: valueWidth, withPad: " ", startingAt: 0)
                + "Default".padding(toLength: valueWidth, withPad: " ", startingAt: 0)
                + "Unit",
            String(repeating: "-", count: separatorWidth),
        ]
        lines += effect.parameters.map { parameter in
            let address = parameter.auAddress.map(String.init) ?? "—"
            let unit = parameter.unit.symbol ?? "—"
            return parameter.key.padding(toLength: keyWidth, withPad: " ", startingAt: 0)
                + parameter.label.padding(toLength: nameWidth, withPad: " ", startingAt: 0)
                + address.padding(toLength: addressWidth, withPad: " ", startingAt: 0)
                + formatParameterListingValue(parameter.minimumValue)
                    .padding(toLength: valueWidth, withPad: " ", startingAt: 0)
                + formatParameterListingValue(parameter.maximumValue)
                    .padding(toLength: valueWidth, withPad: " ", startingAt: 0)
                + formatParameterListingValue(parameter.defaultValue)
                    .padding(toLength: valueWidth, withPad: " ", startingAt: 0)
                + unit
        }
        return lines.joined(separator: "\n")
    }

    private static func formatParameterListingValue(_ value: Double) -> String {
        value.rounded() == value ? String(format: "%.0f", value) : String(value)
    }
    // MARK: - Private: Device configuration
    private func configureDevices() throws {
        let availableDevices = DeviceManager.listDevices()
        let inputDeviceID: AudioDeviceID
        let outputDeviceID: AudioDeviceID
        let resolvedRoute: AudioPipelineDeviceRoute
        if let route = deviceRouteOverride {
            guard let input = availableDevices.first(where: { $0.id == route.inputDeviceID }) else {
                throw PipelineError.deviceNotFound(route.inputDeviceName)
            }
            guard let output = availableDevices.first(where: {
                $0.id == route.outputDeviceID && $0.uid == route.outputDeviceUID
            }) else {
                throw PipelineError.deviceNotFound(route.outputDeviceName)
            }
            inputDeviceID = input.id
            outputDeviceID = output.id
            resolvedRoute = AudioPipelineDeviceRoute(
                inputDeviceID: input.id,
                outputDeviceID: output.id,
                inputDeviceName: input.name,
                outputDeviceName: output.name,
                outputDeviceUID: output.uid
            )
        } else {
            guard let input = availableDevices.first(where: {
                $0.name.localizedCaseInsensitiveContains(config.device.inputDevice)
            }) else {
                printAvailableDevices()
                throw PipelineError.deviceNotFound(config.device.inputDevice)
            }
            guard let output = availableDevices.first(where: {
                $0.name.localizedCaseInsensitiveContains(config.device.outputDevice)
            }) else {
                printAvailableDevices()
                throw PipelineError.deviceNotFound(config.device.outputDevice)
            }
            inputDeviceID = input.id
            outputDeviceID = output.id
            resolvedRoute = AudioPipelineDeviceRoute(
                inputDeviceID: input.id,
                outputDeviceID: output.id,
                inputDeviceName: input.name,
                outputDeviceName: output.name,
                outputDeviceUID: output.uid
            )
        }
        let io = try DeviceManager.configureIO(
            inputDeviceID: inputDeviceID,
            outputDeviceID: outputDeviceID,
            sampleRate: config.device.sampleRate,
            bufferFrameSize: config.device.bufferSize,
            physicalOutputBitDepth: config.device.bitDepth
        )
        ioConfiguration = io
        activeDeviceRoute = resolvedRoute
        effectiveInputBufferFrames = io.input.bufferFrameSize
        effectiveOutputBufferFrames = io.output.bufferFrameSize
        maximumInputSliceFrames = io.input.bufferFrameSizeRange.upperBound
        maximumOutputSliceFrames = io.output.bufferFrameSizeRange.upperBound

        if isVerbose || enableMonitor {
            print("[audiofx] Input:  \(config.device.inputDevice) (ID: \(inputDeviceID), rate: \(io.input.sampleRate), buffer: \(io.input.bufferFrameSize) frames)")
            let physicalDepths = io.output.physicalStreamFormats.map(\.bitDepth)
            let depthText = physicalDepths.isEmpty
                ? "driver-managed"
                : physicalDepths.map { "\($0)-bit" }.joined(separator: ", ")
            print("[audiofx] Output: \(config.device.outputDevice) (ID: \(outputDeviceID), rate: \(io.output.sampleRate), buffer: \(io.output.bufferFrameSize) frames, physical: \(depthText), HAL client: \(io.runtimeOutputFormat.summary), DSP: Float32 planar)")
        }
        for (label, endpoint) in [("input", io.input), ("output", io.output)] where endpoint.bufferFrameSizeWasClamped {
            print("[audiofx] Buffer request for \(label) was \(endpoint.requestedBufferFrameSize) frames; CoreAudio supports \(endpoint.bufferFrameSizeRange.lowerBound)...\(endpoint.bufferFrameSizeRange.upperBound), using \(endpoint.bufferFrameSize)")
        }

        guard let inputAU = engine.inputNode.audioUnit else {
            throw PipelineError.audioUnitNotAvailable("inputNode")
        }
        var bhID = inputDeviceID
        let inputStatus = AudioUnitSetProperty(inputAU, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &bhID, UInt32(MemoryLayout<AudioDeviceID>.size))
        guard inputStatus == noErr else {
            throw PipelineError.osStatus(inputStatus, "setting \(config.device.inputDevice) on input node")
        }

        var maximumInputFrames = maximumInputSliceFrames
        let maximumInputStatus = AudioUnitSetProperty(
            inputAU,
            kAudioUnitProperty_MaximumFramesPerSlice,
            kAudioUnitScope_Global,
            0,
            &maximumInputFrames,
            UInt32(MemoryLayout<UInt32>.size)
        )
        guard maximumInputStatus == noErr else {
            throw PipelineError.osStatus(maximumInputStatus, "setting input maximum frames per slice")
        }

        try createHALOutput(
            deviceID: outputDeviceID,
            runtimeOutputFormat: io.runtimeOutputFormat
        )
    }
    private func createHALOutput(
        deviceID: AudioDeviceID,
        runtimeOutputFormat: AudioRuntimeOutputFormat
    ) throws {
        let outputFrames = Int(effectiveOutputBufferFrames)
        let maximumSliceFrames = Int(max(maximumInputSliceFrames, maximumOutputSliceFrames))
        ringBuffer = AudioRingBuffer(
            capacity: max(outputFrames * 32, maximumSliceFrames * 8),
            channels: 2,
            targetFill: outputFrames * 3,
            outputFormat: runtimeOutputFormat
        )
        var halDesc = AudioComponentDescription(componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput, componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        guard let comp = AudioComponentFindNext(nil, &halDesc) else {
            throw PipelineError.audioUnitNotAvailable("HALOutput component not found")
        }
        var unit: AudioComponentInstance?
        var status = AudioComponentInstanceNew(comp, &unit)
        guard status == noErr, let halUnit = unit else {
            throw PipelineError.osStatus(status, "creating HAL output unit")
        }
        var keepUnit = false
        var retainedRingRefCon: UnsafeMutableRawPointer?
        defer {
            if !keepUnit {
                AudioComponentInstanceDispose(halUnit)
                if let refCon = retainedRingRefCon {
                    Unmanaged<AudioRingBuffer>.fromOpaque(refCon).release()
                }
            }
        }
        var enableIO: UInt32 = 1
        status = AudioUnitSetProperty(halUnit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &enableIO, UInt32(MemoryLayout<UInt32>.size))
        guard status == noErr else { throw PipelineError.osStatus(status, "enabling HAL output") }
        var disableInput: UInt32 = 0
        status = AudioUnitSetProperty(halUnit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &disableInput, UInt32(MemoryLayout<UInt32>.size))
        guard status == noErr else { throw PipelineError.osStatus(status, "disabling HAL input") }
        var devID = deviceID
        status = AudioUnitSetProperty(halUnit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &devID, UInt32(MemoryLayout<AudioDeviceID>.size))
        guard status == noErr else { throw PipelineError.osStatus(status, "setting \(config.device.outputDevice) on HAL output") }
        var maximumOutputFrames = maximumOutputSliceFrames
        status = AudioUnitSetProperty(
            halUnit,
            kAudioUnitProperty_MaximumFramesPerSlice,
            kAudioUnitScope_Global,
            0,
            &maximumOutputFrames,
            UInt32(MemoryLayout<UInt32>.size)
        )
        guard status == noErr else { throw PipelineError.osStatus(status, "setting HAL maximum frames per slice") }
        var streamFormat = runtimeOutputFormat.streamDescription
        status = AudioUnitSetProperty(halUnit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &streamFormat, UInt32(MemoryLayout<AudioStreamBasicDescription>.size))
        guard status == noErr else { throw PipelineError.osStatus(status, "setting HAL input stream format") }
        var acceptedFormat = AudioStreamBasicDescription()
        var acceptedFormatSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        status = AudioUnitGetProperty(
            halUnit,
            kAudioUnitProperty_StreamFormat,
            kAudioUnitScope_Input,
            0,
            &acceptedFormat,
            &acceptedFormatSize
        )
        guard status == noErr else {
            throw PipelineError.osStatus(status, "reading back HAL input stream format")
        }
        guard runtimeOutputFormat.exactlyMatches(acceptedFormat) else {
            throw PipelineError.halClientFormatMismatch(
                requested: runtimeOutputFormat.summary,
                actual: "\(acceptedFormat.mBitsPerChannel)-bit, \(acceptedFormat.mBytesPerFrame) bytes/frame, flags 0x\(String(format: "%X", acceptedFormat.mFormatFlags))"
            )
        }
        guard let rb = ringBuffer else {
            throw PipelineError.audioUnitNotAvailable("ring buffer not created")
        }
        let ringBufPtr = Unmanaged.passRetained(rb).toOpaque()
        retainedRingRefCon = ringBufPtr
        var renderCallback = AURenderCallbackStruct(inputProc: halOutputRenderCallback, inputProcRefCon: ringBufPtr)
        status = AudioUnitSetProperty(halUnit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &renderCallback, UInt32(MemoryLayout<AURenderCallbackStruct>.size))
        guard status == noErr else { throw PipelineError.osStatus(status, "setting render callback on HAL output") }
        status = AudioUnitInitialize(halUnit)
        guard status == noErr else { throw PipelineError.osStatus(status, "initializing HAL output") }
        halOutputUnit = halUnit
        halRingRefCon = ringBufPtr
        keepUnit = true
        if isVerbose || enableMonitor {
            print("[audiofx] HAL output unit initialized for device \(deviceID) with \(runtimeOutputFormat.summary)")
        }
    }

    private func startHALOutputAfterPrefill() throws {
        guard let unit = halOutputUnit, let ringBuffer else {
            throw PipelineError.audioUnitNotAvailable("HAL output or ring buffer")
        }

        // Starting the consumer before AVAudioEngine has produced its first
        // buffers guarantees a startup underrun. Prime three output quanta so
        // ordinary scheduling jitter and the two independent device clocks do
        // not immediately drain the bridge.
        let deadline = DispatchTime.now().uptimeNanoseconds + 1_000_000_000
        var diagnostics = ringBuffer.diagnostics()
        while diagnostics.availableFrames < diagnostics.targetFillFrames,
              DispatchTime.now().uptimeNanoseconds < deadline {
            usleep(1_000)
            diagnostics = ringBuffer.diagnostics()
        }
        guard diagnostics.availableFrames >= diagnostics.targetFillFrames else {
            throw PipelineError.ringPrefillTimedOut(
                available: diagnostics.availableFrames,
                target: diagnostics.targetFillFrames
            )
        }

        let status = AudioOutputUnitStart(unit)
        guard status == noErr else {
            throw PipelineError.osStatus(status, "starting HAL output")
        }
        halOutputStarted = true
        if isVerbose || enableMonitor {
            print("[audiofx] HAL output started with \(diagnostics.availableFrames)/\(diagnostics.targetFillFrames) prefilled frames")
        }
    }
    // MARK: - Private: Build effect chain
    private func buildChain() throws {
        var nodes: [AVAudioNode] = []
        for entry in config.effectOrder {
            switch entry {
            case preampNodeName:
                let preamp = AVAudioUnitEQ(numberOfBands: 0)
                preamp.globalGain = Float(config.preamp.gainDB)
                engine.attach(preamp)
                preampNode = preamp
                nodeTypes[ObjectIdentifier(preamp)] = "preamp"
                nodes.append(preamp)
                if isVerbose || enableMonitor {
                    print("[audiofx] Preamp: \(config.preamp.gainDB) dB")
                }
            case eqNodeName:
                guard !config.eqBands.isEmpty else { continue }
                let eq = AVAudioUnitEQ(numberOfBands: config.eqBands.count)
                eq.globalGain = 0
                for (i, band) in config.eqBands.enumerated() {
                    let eqBand = eq.bands[i]
                    eqBand.filterType = mapFilterType(band.filterType)
                    eqBand.frequency = Float(band.frequency)
                    eqBand.gain = Float(band.gainDB)
                    eqBand.bandwidth = Float(band.bandwidth)
                    eqBand.bypass = false
                }
                engine.attach(eq)
                mainEQNode = eq
                nodeTypes[ObjectIdentifier(eq)] = "eq"
                nodes.append(eq)
                if isVerbose || enableMonitor {
                    print("[audiofx] EQ: \(config.eqBands.count) bands")
                    for (i, band) in config.eqBands.enumerated() {
                        print("[audiofx]   Band \(i): \(band.frequency) Hz, \(band.gainDB) dB, Q=\(band.bandwidth)")
                    }
                }
            default:
                if let node = try makeEffectNode(name: entry) {
                    if let cfg = config.effects[entry], cfg.preGainDB != 0 {
                        let preGain = AVAudioUnitEQ(numberOfBands: 0)
                        preGain.globalGain = Float(cfg.preGainDB)
                        engine.attach(preGain)
                        effectPreGainNodes[entry] = preGain
                        nodeLabels[ObjectIdentifier(preGain)] = "\(entry) pre-gain"
                        nodeTypes[ObjectIdentifier(preGain)] = "pre_gain"
                        nodes.append(preGain)
                        if isVerbose || enableMonitor {
                            print("[audiofx] \(entry) pre-gain: \(cfg.preGainDB) dB")
                        }
                    }
                    nodes.append(node)
                }
            }
        }
        attachedNodes = nodes
        for case let unit as AVAudioUnit in nodes {
            unit.auAudioUnit.maximumFramesToRender = maximumInputSliceFrames
        }
        let inputNode = engine.inputNode
        let inputFormat = inputNode.inputFormat(forBus: 0)
        let stereoFormat = AVAudioFormat(standardFormatWithSampleRate: config.device.sampleRate, channels: 2)
        let connectFormat = inputFormat.channelCount > 0 ? inputFormat : stereoFormat
        if isVerbose || enableMonitor {
            print("[audiofx] Connect format: \(String(describing: connectFormat))")
        }
        guard let rb = ringBuffer else {
            throw PipelineError.audioUnitNotAvailable("ring buffer not created")
        }

        let outputMeter = enableMonitor
            ? MeterPoint(name: "output → \(config.device.outputDevice)")
            : nil
        let spectrumRings: (pre: SpectrumTapRing, post: SpectrumTapRing)? = enableMonitor
            ? (
                SpectrumTapRing(sampleRate: config.device.sampleRate),
                SpectrumTapRing(sampleRate: config.device.sampleRate)
            )
            : nil
        preSpectrumRing = spectrumRings?.pre
        postSpectrumRing = spectrumRings?.post
        if enableMonitor {
            spectrumAnalyzer = AudioFXSpectrumAnalyzer()
        }
        let outputMeterIndex = nodes.count + 1

        // AVAudioEngine taps are delivered through AVFAudio's shared
        // RealtimeMessenger service queue. Using one as the FIFO producer made
        // physical output deadlines compete with every visual meter callback.
        // AVAudioSinkNode invokes this block on the input audio I/O thread, so
        // the only work between the processed graph and the lock-free bridge is
        // a bulk copy plus (in monitor mode) one vectorized output measurement.
        let sinkNode = AVAudioSinkNode { [weak self] _, frameCount, inputData in
            rb.write(from: inputData, frames: Int(frameCount))
            if let self, self.meteringEnabled.load(ordering: .relaxed) {
                outputMeter?.update(bufferList: inputData, frames: Int(frameCount))
                if let spectrumRings,
                   self.focusedMeterIndex.load(ordering: .relaxed) == outputMeterIndex {
                    spectrumRings.post.append(bufferList: inputData, frames: Int(frameCount))
                }
            }
            return noErr
        }
        engine.attach(sinkNode)
        bridgeSinkNode = sinkNode

        if nodes.isEmpty {
            engine.connect(inputNode, to: sinkNode, format: connectFormat)
        } else {
            engine.connect(inputNode, to: nodes[0], format: connectFormat)
            for i in 0..<nodes.count - 1 {
                engine.connect(nodes[i], to: nodes[i + 1], format: connectFormat)
            }
            engine.connect(nodes[nodes.count - 1], to: sinkNode, format: connectFormat)
        }

        // Install metering taps when monitoring is enabled
        if enableMonitor {
            meterTypes = ["input"] + nodes.map { nodeTypes[ObjectIdentifier($0)] ?? "node" } + ["output"]
            meterStageIDs = ["input"] + nodes.map { node in
                let id = ObjectIdentifier(node)
                if nodeTypes[id] == "pre_gain" {
                    if let entry = effectPreGainNodes.first(where: { $0.value === node })?.key {
                        return "pregain:" + entry
                    }
                    return "pregain"
                }
                if let label = nodeLabels[id] { return label }
                return nodeTypes[id] ?? "node"
            } + ["output"]
            meterIndexByStageID = Dictionary(
                meterStageIDs.enumerated().map { ($0.element, $0.offset) },
                uniquingKeysWith: { first, _ in first }
            )
            multibandDetails = []
            autoGainUnits = [:]
            for (i, node) in nodes.enumerated() {
                let id = ObjectIdentifier(node)
                let meterIndex = i + 1
                if nodeTypes[id] == "multiband_compressor", let label = nodeLabels[id], let cfg = config.effects[label] {
                    let crossovers = [
                        cfg.parameters["crossover_1"] ?? 120.0,
                        cfg.parameters["crossover_2"] ?? 900.0,
                        cfg.parameters["crossover_3"] ?? 4000.0,
                    ]
                    var thresholds: [Float] = []
                    var thresholdFlags: [Bool] = []
                    for n in 1...4 {
                        let configured = cfg.parameters["threshold_\(n)"].map { Float($0) }
                        let effective = effectiveParameterValue(node, named: "threshold \(n)") ?? configured ?? 0
                        thresholds.append(effective)
                        thresholdFlags.append(configured.map { abs($0 - effective) > 0.05 } ?? false)
                    }
                    let eqGains = (1...4).map { Float(cfg.parameters["eq_\($0)"] ?? 0) }
                    let staticOffset = Float(
                        (cfg.parameters["pre-gain"] ?? cfg.parameters["pre_gain"] ?? 0)
                        + (cfg.parameters["post-gain"] ?? cfg.parameters["post_gain"] ?? 0)
                    )
                    multibandDetails.append(MultibandDetail(
                        meterIndex: meterIndex,
                        instanceLabel: label,
                        crossovers: crossovers,
                        thresholds: thresholds,
                        thresholdFlags: thresholdFlags,
                        eqGains: eqGains,
                        staticOffset: staticOffset,
                        sampleRate: config.device.sampleRate
                    ))
                }
                if nodeTypes[id] == "auto_gain", let effect = node as? AVAudioUnitEffect,
                   let agUnit = effect.auAudioUnit as? AutoGainAudioUnit {
                    autoGainUnits[meterIndex] = agUnit
                }
                if nodeTypes[id] == "true_multiband_compressor", let effect = node as? AVAudioUnitEffect,
                   let trueUnit = effect.auAudioUnit as? TrueMultibandCompressorAudioUnit {
                    trueMultibandUnits[meterIndex] = trueUnit
                }
                // Static gain baked into a dynamics node's measured stage
                // delta; subtracted so the GR cell reads dynamic reduction.
                if let label = nodeLabels[id], let cfg = config.effects[label] {
                    if nodeTypes[id] == "peak_limiter" {
                        meterStaticGainDB[meterIndex] = Float(cfg.parameters["pre-gain"] ?? cfg.parameters["pre_gain"] ?? 0)
                        meterStaticGainInstances[meterIndex] = label
                    } else if nodeTypes[id] == "dynamics_processor" {
                        meterStaticGainDB[meterIndex] = Float(cfg.parameters["master_gain"] ?? 0)
                        meterStaticGainInstances[meterIndex] = label
                    }
                }
            }
            // A multiband node's input signal is the tap of the element before
            // it (meter index - 1, where 0 is the input tap); its output signal
            // is its own tap. Both feed matched band-split meters.
            var inFeeds: [Int: [BandSplitMeter]] = [:]
            var outFeeds: [Int: [BandSplitMeter]] = [:]
            for detail in multibandDetails {
                inFeeds[detail.meterIndex - 1, default: []].append(detail.inMeter)
                outFeeds[detail.meterIndex, default: []].append(detail.outMeter)
            }
            // Input metering — observe raw audio from the capture device
            let inputMeter = MeterPoint(name: "input")
            meterPoints.append(inputMeter)
            let inputFeeds = inFeeds[0] ?? []
            inputNode.installTap(onBus: 0, bufferSize: effectiveInputBufferFrames, format: connectFormat) { [weak self] buffer, _ in
                guard let self, self.meteringEnabled.load(ordering: .relaxed) else { return }
                inputMeter.update(buffer: buffer)
                for feed in inputFeeds {
                    feed.process(buffer: buffer)
                }
                if let spectrumRings {
                    let focused = self.focusedMeterIndex.load(ordering: .relaxed)
                    if focused == 0 {
                        spectrumRings.post.append(buffer: buffer)
                    } else if focused == 1 {
                        spectrumRings.pre.append(buffer: buffer)
                    }
                }
            }
            tappedNodes.append(inputNode)
            // Per-node metering — observe output of each processing node
            for (i, node) in nodes.enumerated() {
                let meter = MeterPoint(name: self.nodeName(node))
                meterPoints.append(meter)
                let feeds = (inFeeds[i + 1] ?? []) + (outFeeds[i + 1] ?? [])
                let stageIndex = i + 1
                node.installTap(onBus: 0, bufferSize: effectiveInputBufferFrames, format: connectFormat) { [weak self] buffer, _ in
                    guard let self, self.meteringEnabled.load(ordering: .relaxed) else { return }
                    meter.update(buffer: buffer)
                    for feed in feeds {
                        feed.process(buffer: buffer)
                    }
                    if let spectrumRings {
                        let focused = self.focusedMeterIndex.load(ordering: .relaxed)
                        if focused == stageIndex {
                            spectrumRings.post.append(buffer: buffer)
                        } else if focused == stageIndex + 1 {
                            spectrumRings.pre.append(buffer: buffer)
                        }
                    }
                }
                tappedNodes.append(node)
            }
            if let outputMeter {
                meterPoints.append(outputMeter)
            }
        }

        if isVerbose || enableMonitor {
            let stages = ["input"]
                + nodes.map { self.nodeName($0) }
                + ["real-time sink", "\(config.device.outputDevice) (HAL output)"]
            print("[audiofx] Chain: " + stages.joined(separator: " → "))
        }
    }
    // MARK: - Native monitor window
    private func startMonitorDisplay() {
        guard !meterPoints.isEmpty else { return }

        displayStates = Array(repeating: MeterDisplayState(), count: meterPoints.count)
        monitorStart = Date()
        monitorLastUpdate = monitorStart

        let presentationConfiguration = currentLevelsConfiguration()
        let window = providedLevelsWindow ?? NativeLevelsWindow(
            configuration: presentationConfiguration,
            editorConfiguration: config,
            onMeteringVisibilityChanged: { [weak self] visible in
                self?.setMeteringEnabled(visible)
            },
            onClose: { [weak self] in
                DispatchQueue.main.async {
                    self?.stop()
                    exit(0)
                }
            }
        )
        levelsWindow = window
        window.updatePresentationConfiguration(presentationConfiguration)
        window.show()

        publishMeterSnapshot()
        restartMonitorTimer()
    }

    private func restartMonitorTimer() {
        monitorTimer?.setEventHandler {}
        monitorTimer?.cancel()
        monitorTimer = nil

        let refreshInterval = min(max(config.device.monitorRate, 1.0 / 30.0), 1.0)
        let intervalMilliseconds = max(34, Int((refreshInterval * 1_000).rounded()))
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(
            deadline: .now() + .milliseconds(100),
            repeating: .milliseconds(intervalMilliseconds),
            leeway: .milliseconds(min(8, max(1, intervalMilliseconds / 6)))
        )
        timer.setEventHandler { [weak self] in
            self?.publishMeterSnapshot()
        }
        timer.resume()
        monitorTimer = timer
    }

    private func currentLevelsConfiguration() -> LevelsWindowConfiguration {
        LevelsWindowConfiguration(
            inputDevice: config.device.inputDevice,
            outputDevice: config.device.outputDevice,
            sampleRate: ioConfiguration?.output.sampleRate ?? config.device.sampleRate,
            configuredBufferFrames: config.device.bufferSize,
            hardwareBufferFrames: effectiveOutputBufferFrames,
            channelCount: 2,
            refreshInterval: min(max(config.device.monitorRate, 1.0 / 30.0), 1.0)
        )
    }

    private func stopMonitorDisplay() {
        monitorTimer?.setEventHandler {}
        monitorTimer?.cancel()
        monitorTimer = nil
        if ownsLevelsWindow {
            levelsWindow?.close()
        }
        levelsWindow = nil
    }

    private func publishMeterSnapshot() {
        guard meteringEnabled.load(ordering: .relaxed),
              levelsWindow?.wantsMeterUpdates == true else { return }
        guard !meterPoints.isEmpty, displayStates.count == meterPoints.count else { return }

        let now = Date()
        let elapsed = min(max(now.timeIntervalSince(monitorLastUpdate), 0.001), 1.0)
        monitorLastUpdate = now
        let holdSeconds = max(0, config.device.peakHoldMs) / 1_000
        let deltaAlpha = Float(1 - Foundation.exp(-elapsed / 0.3))

        for (index, meter) in meterPoints.enumerated() {
            let levels = meter.latestLevels()
            displayStates[index].rmsDB = levels.rms > 1e-10 ? 20 * log10(levels.rms) : -100
            displayStates[index].peakDB = levels.peak > 1e-10 ? 20 * log10(levels.peak) : -100

            let peakDB = displayStates[index].peakDB
            if peakDB >= displayStates[index].heldPeakDB {
                displayStates[index].heldPeakDB = peakDB
                displayStates[index].heldSince = now
            } else if now.timeIntervalSince(displayStates[index].heldSince) > holdSeconds {
                let decayed = displayStates[index].heldPeakDB - peakDecayDBPerSecond * Float(elapsed)
                displayStates[index].heldPeakDB = max(peakDB, decayed)
            }

            guard index > 0 else { continue }
            let previous = displayStates[index - 1].rmsDB
            let current = displayStates[index].rmsDB
            if previous > -99, current > -99 {
                let delta = current - previous
                displayStates[index].deltaDB = displayStates[index].deltaValid
                    ? displayStates[index].deltaDB + deltaAlpha * (delta - displayStates[index].deltaDB)
                    : delta
                displayStates[index].deltaValid = true
            } else {
                displayStates[index].deltaValid = false
            }
        }

        for detail in multibandDetails {
            if let input = detail.inMeter.latest() {
                detail.inDB = input
            }
            if let output = detail.outMeter.latest() {
                detail.outDB = output
            }
            for band in 0..<4 {
                if detail.inDB[band] > -99, detail.outDB[band] > -99 {
                    let reduction = detail.outDB[band]
                        - detail.inDB[band]
                        - detail.eqGains[band]
                        - detail.staticOffset
                        - detail.bandInsertionLossDB[band]
                    detail.grDB[band] = detail.grValid[band]
                        ? detail.grDB[band] + deltaAlpha * (reduction - detail.grDB[band])
                        : reduction
                    detail.grValid[band] = true
                } else {
                    detail.grValid[band] = false
                }
            }
        }

        func displayedDB(_ value: Float) -> Float? {
            value.isFinite && value > -99 ? value : nil
        }

        var rows: [LevelsRowSnapshot] = []
        rows.reserveCapacity(meterPoints.count)
        for (index, meter) in meterPoints.enumerated() {
            let state = displayStates[index]
            let meterType = index < meterTypes.count ? meterTypes[index] : ""
            let isDynamics = dynamicsNodeNames.contains(meterType)

            var changeKind: LevelsChangeKind = .delta
            var changeDB: Float?
            var gainReductionDB: Float?

            if index == 0 {
                changeKind = .none
            } else if meterType == "auto_gain", let autoGain = autoGainUnits[index] {
                changeKind = .automaticGain
                changeDB = min(max(autoGain.currentGainDB, -99.9), 99.9)
            } else if isDynamics {
                changeKind = .gainReduction
                var reduction: Float?
                if meterType == "multiband_compressor" {
                    for detail in multibandDetails where detail.meterIndex == index {
                        let valid = zip(detail.grDB, detail.grValid)
                            .filter(\.1)
                            .map(\.0)
                        if let deepest = valid.min() {
                            reduction = reduction.map { min($0, deepest) } ?? deepest
                        }
                    }
                } else if meterType == "true_multiband_compressor", let unit = trueMultibandUnits[index] {
                    reduction = unit.bandGainReductionsDB.min()
                } else if state.deltaValid {
                    reduction = state.deltaDB - (meterStaticGainDB[index] ?? 0)
                }
                changeDB = reduction.map { min(max($0, -99.9), 99.9) }
                gainReductionDB = reduction
            } else if state.deltaValid {
                changeDB = min(max(state.deltaDB, -99.9), 99.9)
            }

            var bands: [LevelsBandSnapshot] = []
            for detail in multibandDetails where detail.meterIndex == index {
                let ranges = bandRangeLabels(crossovers: detail.crossovers)
                for band in 0..<4 {
                    bands.append(
                        LevelsBandSnapshot(
                            label: "B\(band + 1)  \(ranges[band])",
                            inputDB: displayedDB(detail.inDB[band]),
                            thresholdDB: detail.thresholds[band],
                            thresholdWasClamped: detail.thresholdFlags[band],
                            gainReductionDB: detail.grValid[band] ? detail.grDB[band] : nil
                        )
                    )
                }
            }
            if let unit = trueMultibandUnits[index] {
                let ranges = bandRangeLabels(crossovers: unit.currentCrossovers)
                let inputs = unit.bandInputLevelsDB
                let reductions = unit.bandGainReductionsDB
                let settings = unit.currentBandSettings
                for band in 0..<4 {
                    bands.append(
                        LevelsBandSnapshot(
                            label: "B\(band + 1)  \(ranges[band])",
                            inputDB: displayedDB(inputs[band]),
                            thresholdDB: Float(settings[band].thresholdDB),
                            thresholdWasClamped: false,
                            gainReductionDB: reductions[band]
                        )
                    )
                }
            }

            rows.append(
                LevelsRowSnapshot(
                    name: meter.name,
                    stageID: index < meterStageIDs.count ? meterStageIDs[index] : nil,
                    rmsDB: displayedDB(state.rmsDB),
                    peakDB: displayedDB(state.heldPeakDB),
                    changeKind: changeKind,
                    changeDB: changeDB,
                    gainReductionDB: gainReductionDB,
                    clipCount: index == meterPoints.count - 1 ? meter.clipCount : nil,
                    bands: bands
                )
            )
        }

        var spectrumSnapshot: LevelsSpectrumSnapshot?
        let focusedIndex = focusedMeterIndex.load(ordering: .relaxed)
        if focusedIndex >= 0, let analyzer = spectrumAnalyzer, let focusedStageID {
            if spectrumWarmupTicksRemaining > 0 {
                spectrumWarmupTicksRemaining -= 1
            } else if let postRing = postSpectrumRing,
                      let postBins = analyzer.magnitudeBins(from: postRing) {
                let preBins = focusedIndex > 0
                    ? preSpectrumRing.flatMap { analyzer.magnitudeBins(from: $0) }
                    : nil
                spectrumSnapshot = LevelsSpectrumSnapshot(
                    stageID: focusedStageID,
                    preBinsDB: preBins,
                    postBinsDB: postBins,
                    binFrequencies: AudioFXSpectrumAnalyzer.displayBinFrequencies
                )
            }
        }

        let netChainDB: Float?
        if let first = displayStates.first,
           let last = displayStates.last,
           first.rmsDB > -99,
           last.rmsDB > -99 {
            netChainDB = min(max(last.rmsDB - first.rmsDB, -99.9), 99.9)
        } else {
            netChainDB = nil
        }

        let sessionPeakLinear = meterPoints.map(\.sessionPeak).max() ?? 0
        let sessionPeakDB = sessionPeakLinear > 1e-10
            ? 20 * log10(sessionPeakLinear)
            : nil
        let clipCount = meterPoints.last?.clipCount ?? 0
        let bridge = ringBuffer?.diagnostics()

        levelsWindow?.publish(
            LevelsWindowSnapshot(
                rows: rows,
                netChainDB: netChainDB,
                sessionPeakDB: sessionPeakDB,
                clipCount: clipCount,
                bufferFillFrames: bridge?.availableFrames ?? 0,
                bufferTargetFrames: bridge?.targetFillFrames ?? 0,
                underrunFrames: bridge?.underrunFrames ?? 0,
                overrunFrames: bridge?.overrunFrames ?? 0,
                driftCorrectionFrames: bridge?.driftCorrectionFrames ?? 0,
                uptime: now.timeIntervalSince(monitorStart),
                focusedStageID: focusedStageID,
                spectrum: spectrumSnapshot
            )
        )
    }

    /// Selects which stage's pre/post spectrum the snapshot timer publishes.
    /// An unknown or nil stage disables spectrum analysis entirely, so the
    /// audio taps pay nothing while no page displays it.
    @MainActor
    func setFocusedStage(_ stageID: String?) {
        focusedStageID = stageID
        let resolved = stageID.flatMap { meterIndexByStageID[$0] } ?? -1
        let previous = focusedMeterIndex.exchange(resolved, ordering: .relaxed)
        if previous != resolved {
            spectrumWarmupTicksRemaining = 2
        }
    }

    /// Re-derives display-side dynamics state (multiband thresholds, band EQ
    /// gains, static offsets, crossover meter filters, and dynamics static
    /// gains) after a live parameter apply so the GR display never uses stale
    /// values.
    @MainActor
    private func refreshDynamicsMeterState(with updated: Config) {
        for detail in multibandDetails {
            guard let cfg = updated.effects[detail.instanceLabel],
                  let node = effectNodes[detail.instanceLabel] else { continue }
            var thresholds: [Float] = []
            var thresholdFlags: [Bool] = []
            for n in 1...4 {
                let configured = cfg.parameters["threshold_\(n)"].map { Float($0) }
                let effective = effectiveParameterValue(node, named: "threshold \(n)") ?? configured ?? 0
                thresholds.append(effective)
                thresholdFlags.append(configured.map { abs($0 - effective) > 0.05 } ?? false)
            }
            detail.thresholds = thresholds
            detail.thresholdFlags = thresholdFlags
            detail.eqGains = (1...4).map { Float(cfg.parameters["eq_\($0)"] ?? 0) }
            detail.staticOffset = Float(
                (cfg.parameters["pre-gain"] ?? cfg.parameters["pre_gain"] ?? 0)
                + (cfg.parameters["post-gain"] ?? cfg.parameters["post_gain"] ?? 0)
            )
            let crossovers = [
                cfg.parameters["crossover_1"] ?? 120.0,
                cfg.parameters["crossover_2"] ?? 900.0,
                cfg.parameters["crossover_3"] ?? 4000.0,
            ]
            if crossovers != detail.crossovers {
                detail.crossovers = crossovers
                detail.bandInsertionLossDB = MultibandInsertionLoss
                    .bandAverageLossDB(crossovers: crossovers)
                    .map { Float($0) }
                detail.inMeter.reconfigure(crossovers: crossovers)
                detail.outMeter.reconfigure(crossovers: crossovers)
            }
        }
        for (meterIndex, label) in meterStaticGainInstances {
            guard let cfg = updated.effects[label] else { continue }
            let typeName = cfg.effectType ?? label
            if typeName == "peak_limiter" {
                meterStaticGainDB[meterIndex] = Float(cfg.parameters["pre-gain"] ?? cfg.parameters["pre_gain"] ?? 0)
            } else if typeName == "dynamics_processor" {
                meterStaticGainDB[meterIndex] = Float(cfg.parameters["master_gain"] ?? 0)
            }
        }
    }

    private func bandRangeLabels(crossovers: [Double]) -> [String] {
        func formatFrequency(_ hertz: Double) -> String {
            if hertz >= 1_000 {
                let kilohertz = hertz / 1_000
                return kilohertz.truncatingRemainder(dividingBy: 1) == 0
                    ? String(format: "%.0fk", kilohertz)
                    : String(format: "%.1fk", kilohertz)
            }
            return String(format: "%.0f", hertz)
        }

        let c1 = formatFrequency(crossovers.count > 0 ? crossovers[0] : 120)
        let c2 = formatFrequency(crossovers.count > 1 ? crossovers[1] : 900)
        let c3 = formatFrequency(crossovers.count > 2 ? crossovers[2] : 4_000)
        return ["20–\(c1) Hz", "\(c1)–\(c2) Hz", "\(c2)–\(c3) Hz", "\(c3)–20k Hz"]
    }
    // MARK: - Private: Effect node factory
    // Returns nil when the effect is missing from config, disabled, or has no
    // sub-type mapping. Emits the same verbose logging the inline loop used to.
    private func makeEffectNode(name: String) throws -> AVAudioUnitEffect? {
        guard let effectConfig = config.effects[name] else { return nil }
        guard effectConfig.enabled else {
            if isVerbose || enableMonitor {
                print("[audiofx] Effect '\(name)': disabled, skipping")
            }
            return nil
        }
        let typeName = effectConfig.effectType ?? name
        guard var desc = EffectCatalog.componentDescription(for: typeName) else { return nil }
        // AVAudioUnitEffect raises an uncatchable Objective-C exception ("required
        // condition is false: comp != nullptr") when the component is not in the
        // registry, which aborts the process instead of surfacing a Swift error.
        guard AudioComponentFindNext(nil, &desc) != nil else {
            throw PipelineError.audioUnitNotAvailable(
                "effect '\(name)' (type: \(typeName), component '\(fourCharCodeString(desc.componentSubType))'/'\(fourCharCodeString(desc.componentManufacturer))')"
            )
        }
        let effect = AVAudioUnitEffect(audioComponentDescription: desc)
        engine.attach(effect)
        effectNodes[name] = effect
        nodeLabels[ObjectIdentifier(effect)] = name
        nodeTypes[ObjectIdentifier(effect)] = typeName
        applyParameters(to: effect, name: name, parameters: effectConfig.parameters)
        if isVerbose || enableMonitor {
            let typeNote = typeName == name ? "" : " (type: \(typeName))"
            print("[audiofx] Effect '\(name)'\(typeNote): enabled (\(effectConfig.parameters.count) params)")
        }
        return effect
    }
    // MARK: - Private: Parameter application
    private func applyParameters(to effect: AVAudioUnitEffect, name: String, parameters: [String: Double]) {
        guard !parameters.isEmpty else { return }
        guard effect.auAudioUnit.parameterTree != nil else {
            if isVerbose {
                print("[audiofx] Warning: no parameter tree for '\(name)'")
            }
            return
        }
        for (configKey, value) in parameters {
            if !applyParameter(
                to: effect,
                instanceName: name,
                configKey: configKey,
                value: value,
                address: nil
            ), isVerbose {
                print("[audiofx] Warning: no matching parameter for '\(name).\(configKey)'")
            }
        }
    }

    @discardableResult
    private func applyParameter(
        to effect: AVAudioUnitEffect,
        instanceName: String,
        configKey: String,
        value: Double?,
        address: UInt64?
    ) -> Bool {
        guard var value, value.isFinite,
              let tree = effect.auAudioUnit.parameterTree else { return false }
        // Measured AUMultibandCompressor defect: a band EQ of exactly -1.0 dB
        // silences that band (internal sentinel collision) — any neighboring
        // value behaves correctly. Guarding here covers both graph builds and
        // live parameter writes.
        if effect.audioComponentDescription.componentSubType == 0x6D636D70,
           EffectCatalog.normalizeKey(configKey).hasPrefix("eq"),
           abs(value + 1.0) < 0.0001 {
            print("[audiofx] Warning: '\(instanceName).\(configKey)' = -1.0 triggers an AUMultibandCompressor defect that silences the band — using -0.99 instead")
            value = -0.99
        }
        let parameter: AUParameter?
        if let address {
            parameter = tree.parameter(withAddress: AUParameterAddress(address))
        } else {
            parameter = resolvedParameter(configKey: configKey, in: tree.allParameters)
        }
        guard let parameter, parameter.flags.contains(.flag_IsWritable) else { return false }
        let requested = AUValue(value)
        let clamped = min(max(requested, parameter.minValue), parameter.maxValue)
        if abs(clamped - requested) > 0.0001 {
            print("[audiofx] Warning: '\(instanceName).\(configKey)' = \(value) is outside the AU range [\(parameter.minValue), \(parameter.maxValue)] — clamped to \(clamped)")
        }
        parameter.value = clamped
        if isVerbose {
            print("[audiofx]   \(instanceName).\(parameter.displayName) = \(clamped)")
        }
        return true
    }

    private func resolvedParameter(
        configKey: String,
        in parameters: [AUParameter]
    ) -> AUParameter? {
        let baseKeys = parameters.map { EffectCatalog.normalizeKey($0.displayName) }
        let counts = Dictionary(grouping: baseKeys, by: { $0 }).mapValues(\.count)
        var occurrences: [String: Int] = [:]
        let requestedKeys = equivalentParameterKeys(configKey)
        for (parameter, baseKey) in zip(parameters, baseKeys) {
            occurrences[baseKey, default: 0] += 1
            let canonical = (counts[baseKey] ?? 0) > 1
                ? "\(baseKey)_\(occurrences[baseKey] ?? 1)"
                : baseKey
            if requestedKeys.contains(canonical)
                || ((counts[baseKey] ?? 0) == 1 && requestedKeys.contains(baseKey)) {
                return parameter
            }
        }
        return nil
    }

    private func resolvedConfiguredValue(
        in parameters: [String: Double],
        parameterKey: String
    ) -> Double? {
        let equivalent = equivalentParameterKeys(parameterKey)
        return parameters.first { equivalent.contains(EffectCatalog.normalizeKey($0.key)) }?.value
    }

    private func equivalentParameterKeys(_ key: String) -> Set<String> {
        let normalized = EffectCatalog.normalizeKey(key)
        var keys: Set<String> = [normalized]
        let aliases: [[String]] = [
            ["dry_wet_mix", "wet_dry_mix"],
            ["lowpass_cutoff_frequency", "lowpass_cutoff", "lopass_cutoff"],
            ["in_to_out_delay", "delay_frames"],
            ["small_large_mix"],
        ]
        for group in aliases where group.contains(normalized) {
            keys.formUnion(group)
        }
        return keys
    }
    // MARK: - Helpers
    private func printAvailableDevices() {
        print("Available audio devices:")
        for device in DeviceManager.listDevices() {
            let rate = DeviceManager.getDeviceSampleRate(device.id).map { String(format: "%.0f Hz", $0) } ?? "unknown"
            print("  [\(device.id)] \(device.name) (\(device.uid)) @ \(rate)")
        }
    }
    private func effectiveParameterValue(_ node: AVAudioNode, named normalizedName: String) -> Float? {
        guard let effect = node as? AVAudioUnitEffect, let tree = effect.auAudioUnit.parameterTree else { return nil }
        for param in tree.allParameters where normalizeParameterName(param.displayName) == normalizedName {
            return Float(param.value)
        }
        return nil
    }
    private func nodeName(_ node: AVAudioNode) -> String {
        if let label = nodeLabels[ObjectIdentifier(node)] {
            return AudioFXDisplayFormatter.stageName(label)
        }
        if let eq = node as? AVAudioUnitEQ {
            return eq.bands.isEmpty ? "Preamp" : "EQ(\(eq.bands.count)-band)"
        }
        if let effect = node as? AVAudioUnitEffect {
            let description = effect.audioComponentDescription
            if let identity = EffectCatalog.componentIdentities.first(where: {
                $0.componentSubType == description.componentSubType
                    && $0.componentManufacturer == description.componentManufacturer
            }) {
                return AudioFXDisplayFormatter.stageName(identity.typeID)
            }
            return "Effect (\(fourCharCodeString(description.componentSubType)))"
        }
        return String(describing: type(of: node))
    }
}
// MARK: - EQ Filter Type Mapping
private func mapFilterType(_ name: String) -> AVAudioUnitEQFilterType {
    switch name.lowercased() {
    case "parametric": return .parametric
    case "low_shelf", "lowshelf": return .lowShelf
    case "high_shelf", "highshelf": return .highShelf
    case "low_pass", "lowpass": return .lowPass
    case "high_pass", "highpass": return .highPass
    case "band_pass", "bandpass": return .bandPass
    case "band_stop", "bandstop": return .bandStop
    case "resonant_low_shelf": return .resonantLowShelf
    case "resonant_high_shelf": return .resonantHighShelf
    case "resonant_low_pass": return .resonantLowPass
    case "resonant_high_pass": return .resonantHighPass
    default: return .parametric
    }
}
// MARK: - Parameter Name Normalization
private func normalizeParameterName(_ name: String) -> String {
    var result = name.lowercased()
    result = result.replacingOccurrences(of: "_", with: " ")
    result = result.replacingOccurrences(of: "/", with: " ")
    result = result.replacingOccurrences(of: "-", with: " ")
    while result.contains("  ") {
        result = result.replacingOccurrences(of: "  ", with: " ")
    }
    return result.trimmingCharacters(in: .whitespaces)
}
// MARK: - Pipeline Errors
enum PipelineError: Error, LocalizedError {
    case deviceNotFound(String)
    case audioUnitNotAvailable(String)
    case osStatus(OSStatus, String)
    case halClientFormatMismatch(requested: String, actual: String)
    case ringPrefillTimedOut(available: Int, target: Int)
    var errorDescription: String? {
        switch self {
        case .deviceNotFound(let name):
            return "Audio device not found: '\(name)'"
        case .audioUnitNotAvailable(let node):
            return "AudioUnit not available on \(node)"
        case .osStatus(let status, let context):
            return "CoreAudio error \(status) while \(context)"
        case .halClientFormatMismatch(let requested, let actual):
            return "AUHAL did not retain the requested client format (requested: \(requested); actual: \(actual))"
        case .ringPrefillTimedOut(let available, let target):
            return "Audio bridge did not prefill before startup (\(available)/\(target) frames)"
        }
    }
}
// MARK: - Utility
private func fourCharCodeString(_ code: UInt32) -> String {
    let bytes: [UInt8] = [
        UInt8((code >> 24) & 0xFF),
        UInt8((code >> 16) & 0xFF),
        UInt8((code >> 8) & 0xFF),
        UInt8(code & 0xFF),
    ]
    return String(bytes.map { Character(UnicodeScalar($0)) })
}
// MARK: - HAL Output Render Callback
private func halOutputRenderCallback(
    inRefCon: UnsafeMutableRawPointer,
    ioActionFlags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
    inTimeStamp: UnsafePointer<AudioTimeStamp>,
    inBusNumber: UInt32,
    inNumberFrames: UInt32,
    ioData: UnsafeMutablePointer<AudioBufferList>?
) -> OSStatus {
    guard let bufferList = ioData else { return noErr }
    let ringBuf = Unmanaged<AudioRingBuffer>.fromOpaque(inRefCon).takeUnretainedValue()
    ringBuf.read(into: bufferList, frames: inNumberFrames)
    return noErr
}
