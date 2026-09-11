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
let preampNodeName = "preamp"
let eqNodeName = "eq"
final class AudioPipeline: @unchecked Sendable {
    let engine = AVAudioEngine()
    var config: Config
    let isVerbose: Bool
    let enableMonitor: Bool
    /// The application controller owns this window across graph/route rebuilds.
    /// Legacy CLI monitor mode leaves it nil and the pipeline owns its window.
    let providedLevelsWindow: NativeLevelsWindow?
    let ownsLevelsWindow: Bool
    /// Exact IDs resolved by a read-only route preflight. Legacy CLI starts
    /// may omit this and continue resolving the human-readable config names.
    let deviceRouteOverride: AudioPipelineDeviceRoute?
    var activeDeviceRoute: AudioPipelineDeviceRoute?
    var attachedNodes: [AVAudioNode] = []
    var tappedNodes: [AVAudioNode] = []
    var nodeLabels: [ObjectIdentifier: String] = [:]
    var halOutputUnit: AudioComponentInstance?
    var halRingRefCon: UnsafeMutableRawPointer?
    var halOutputStarted = false
    var ioConfiguration: AudioIOConfiguration?
    var effectiveInputBufferFrames: UInt32 = 512
    var effectiveOutputBufferFrames: UInt32 = 512
    var maximumInputSliceFrames: UInt32 = 512
    var maximumOutputSliceFrames: UInt32 = 512
    var ringBuffer: AudioRingBuffer?
    var bridgeSinkNode: AVAudioSinkNode?
    var preampNode: AVAudioUnitEffect?
    var preampEQUnit: ParametricEQAudioUnit?
    var mainEQNode: AVAudioUnitEffect?
    var mainEQUnit: ParametricEQAudioUnit?
    var effectNodes: [String: AVAudioUnitEffect] = [:]
    var effectPreGainNodes: [String: AVAudioUnitEffect] = [:]
    var effectPreGainUnits: [String: ParametricEQAudioUnit] = [:]
    var sidechainAutoGainUnits: [String: AutoGainAudioUnit] = [:]
    var sidechainTimer: DispatchSourceTimer?
    var sidechainActiveTargets: Set<AudioFXSidechainTarget> = []
    var sidechainParameterBaselines: [AudioFXSidechainTarget: Double] = [:]
    var sidechainParameterBindings: [String: (nodeID: ObjectIdentifier, addresses: [String: AUParameterAddress], writable: Set<String>)] = [:]
    var sidechainLastOffsets: [AudioFXSidechainTarget: Double] = [:]
    var sidechainSmoothedActivityDBByRoute: [String: Double] = [:]
    var sidechainLastRouteOffsets: [String: Double] = [:]
    var sidechainLastUpdate = Date()
    var meterPoints: [MeterPoint] = []
    var monitorTimer: DispatchSourceTimer?
    var levelsWindow: NativeLevelsWindow?
    let meteringEnabled = Atomic<Bool>(true)
    struct MeterDisplayState {
        var rmsDB: Float = -100
        var rmsLeftDB: Float = -100
        var rmsRightDB: Float = -100
        var peakDB: Float = -100
        var peakLeftDB: Float = -100
        var peakRightDB: Float = -100
        var peakHold = AudioFXPeakHold()
        var peakHoldLeft = AudioFXPeakHold()
        var peakHoldRight = AudioFXPeakHold()
        var deltaDB: Float = 0
        var deltaValid = false
    }
    var displayStates: [MeterDisplayState] = []
    var monitorStart = Date()
    var monitorLastUpdate = Date()
    let dynamicsNodeNames: Set<String> = ["multiband_compressor", "true_multiband_compressor", "dynamics_processor", "peak_limiter"]
    var nodeTypes: [ObjectIdentifier: String] = [:]
    var meterTypes: [String] = []
    var multibandDetails: [MultibandDetail] = []
    var autoGainUnits: [Int: AutoGainAudioUnit] = [:]
    var trueMultibandUnits: [Int: TrueMultibandCompressorAudioUnit] = [:]
    var meterStaticGainDB: [Int: Float] = [:]
    var meterStaticGainInstances: [Int: String] = [:]
    var meterStageIDs: [String] = []
    var meterIndexByStageID: [String: Int] = [:]
    let focusedMeterIndex = Atomic<Int>(-1)
    var focusedStageID: String?
    var spectrumWarmupTicksRemaining = 0
    var preSpectrumRing: SpectrumTapRing?
    var postSpectrumRing: SpectrumTapRing?
    var outputStereoRing: StereoTapRing?
    var tapSampleRate: Double = 48_000
    var spectrumAnalyzer: AudioFXSpectrumAnalyzer?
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
            try validateSidechainParameters(in: config)
            engine.prepare()
            try engine.start()
            try startHALOutputAfterPrefill()
            startSidechainRouting()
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
        stopSidechainRouting()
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
        outputStereoRing = nil
        tapSampleRate = 48_000
        spectrumAnalyzer = nil
        bridgeSinkNode = nil
        preampNode = nil
        preampEQUnit = nil
        mainEQNode = nil
        mainEQUnit = nil
        effectNodes.removeAll()
        effectPreGainNodes.removeAll()
        effectPreGainUnits.removeAll()
        sidechainAutoGainUnits.removeAll()
        sidechainActiveTargets.removeAll()
        sidechainParameterBaselines.removeAll()
        sidechainParameterBindings.removeAll()
        sidechainLastOffsets.removeAll()
        sidechainSmoothedActivityDBByRoute.removeAll()
        sidechainLastRouteOffsets.removeAll()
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
        stopSidechainRouting()
        monitorTimer?.setEventHandler {}
        monitorTimer?.cancel()
        monitorTimer = nil
    }

    /// Complements `suspendMonitoringForReplacement` when read-only preflight
    /// or state capture fails before the old graph is stopped.
    @MainActor
    func resumeMonitoringAfterAbortedReplacement(enabled: Bool) {
        meteringEnabled.store(enabled, ordering: .relaxed)
        reconfigureSidechainRouting(restartTimer: true)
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
            oldDevice.bufferSize == newDevice.bufferSize
        else {
            throw AudioPipelineLiveUpdateError.graphRebuildRequired("the hardware route or stream format changed")
        }
        guard graphTopology(for: config) == graphTopology(for: updated) else {
            throw AudioPipelineLiveUpdateError.graphRebuildRequired("processing order, enabled state, effect type, or band layout changed")
        }

        try validateSidechainParameters(in: updated)

        if let target, let instanceID = target.effectInstanceID {
            guard let effectConfig = updated.effects[instanceID] else {
                throw AudioPipelineLiveUpdateError.effectInstanceUnavailable(instanceID)
            }
            if target.parameterKey == "pre_gain_db" {
                guard let unit = effectPreGainUnits[instanceID] else {
                    throw AudioPipelineLiveUpdateError.graphRebuildRequired("synthetic pre-gain node presence changed")
                }
                unit.setGainDB(effectConfig.preGainDB)
            } else {
                guard let node = effectNodes[instanceID] else {
                    throw AudioPipelineLiveUpdateError.effectInstanceUnavailable(instanceID)
                }
                let usesRegisteredIdentifiers =
                    node.audioComponentDescription.componentManufacturer
                    == EffectCatalog.audioFXManufacturer
                guard
                    let value = effectConfig.parameters[target.parameterKey]
                        ?? (usesRegisteredIdentifiers
                            ? nil
                            : resolvedConfiguredValue(
                                in: effectConfig.parameters,
                                parameterKey: target.parameterKey
                            ))
                else {
                    throw AudioPipelineLiveUpdateError.parameterValueMissing(
                        instance: instanceID,
                        parameter: target.parameterKey
                    )
                }
                guard
                    applyParameter(
                        to: node,
                        instanceName: instanceID,
                        configKey: target.parameterKey,
                        value: value,
                        address: target.auAddress
                    )
                else {
                    throw AudioPipelineLiveUpdateError.parameterUnavailable(
                        instance: instanceID,
                        parameter: target.parameterKey
                    )
                }
            }
        } else {
            preampEQUnit?.setGainDB(updated.preamp.gainDB)
            mainEQUnit?.setBands(updated.eqBands)
            for (instanceID, node) in effectNodes {
                guard let effectConfig = updated.effects[instanceID] else { continue }
                applyParameters(to: node, name: instanceID, parameters: effectConfig.parameters)
                effectPreGainUnits[instanceID]?.setGainDB(effectConfig.preGainDB)
            }
        }

        refreshDynamicsMeterState(with: updated)
        let refreshChanged = config.device.monitorRate != updated.device.monitorRate
        config = updated
        reconfigureSidechainRouting(restartTimer: refreshChanged)
        if refreshChanged, enableMonitor {
            levelsWindow?.updatePresentationConfiguration(currentLevelsConfiguration())
            restartMonitorTimer()
        }
    }

    func graphTopology(for configuration: Config) -> [String] {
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
                if AudioFXSidechainRouting.requiresSyntheticPreGain(instanceID: entry, config: configuration) {
                    topology.append("pregain:\(entry)")
                }
                topology.append("effect:\(entry):\(effect.effectType ?? entry)")
            }
        }
        let sidechainSources = Set(configuration.sidechainRoutes.map(\.source)).sorted()
        topology.append(contentsOf: sidechainSources.map { "sidechain-source:\($0)" })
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

    static func formatParameterListingValue(_ value: Double) -> String {
        value.rounded() == value ? String(format: "%.0f", value) : String(value)
    }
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
func fourCharCodeString(_ code: UInt32) -> String {
    let bytes: [UInt8] = [
        UInt8((code >> 24) & 0xFF),
        UInt8((code >> 16) & 0xFF),
        UInt8((code >> 8) & 0xFF),
        UInt8(code & 0xFF),
    ]
    return String(bytes.map { Character(UnicodeScalar($0)) })
}
// MARK: - HAL Output Render Callback
func halOutputRenderCallback(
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
