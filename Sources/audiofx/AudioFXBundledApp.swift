import AppKit
import AudioToolbox
import AVFAudio
import CoreAudio
import Foundation

// MARK: - Resource location without Bundle.module

/// Locates SwiftPM resources through an explicit candidate search instead of
/// the generated `Bundle.module` accessor, whose lookup calls `fatalError`
/// when the resource bundle is absent. A missing resource must degrade the
/// feature that needs it, never abort the process.
enum AudioFXResources {
    static let resourceBundleName = "audiofx_audiofx.bundle"
    static let defaultConfigTemplateName = "default-config.toml"

    static var isBundledApp: Bool {
        Bundle.main.bundleURL.pathExtension == "app"
    }

    static func resourceBundleURL(fileManager: FileManager = .default) -> URL? {
        var candidates: [URL] = []
        if let resourceURL = Bundle.main.resourceURL {
            candidates.append(resourceURL.appendingPathComponent(resourceBundleName))
        }
        candidates.append(Bundle.main.bundleURL.appendingPathComponent(resourceBundleName))
        if let executableURL = Bundle.main.executableURL {
            candidates.append(
                executableURL.deletingLastPathComponent().appendingPathComponent(resourceBundleName)
            )
        }
        return candidates.first { fileManager.fileExists(atPath: $0.path) }
    }

    static func url(forResource name: String, withExtension fileExtension: String) -> URL? {
        guard let bundleURL = resourceBundleURL(), let bundle = Bundle(url: bundleURL) else {
            return nil
        }
        return bundle.url(forResource: name, withExtension: fileExtension)
    }

    /// The packaged app carries the repository's `config.toml` as
    /// `Contents/Resources/default-config.toml`; command-line builds have no
    /// template and never need one.
    static func defaultConfigTemplateURL(fileManager: FileManager = .default) -> URL? {
        guard let resourceURL = Bundle.main.resourceURL else { return nil }
        let candidate = resourceURL.appendingPathComponent(defaultConfigTemplateName)
        return fileManager.fileExists(atPath: candidate.path) ? candidate : nil
    }
}

// MARK: - Bundled configuration store

struct AudioFXBundledConfigResolution: Sendable {
    enum Source: String, Sendable {
        case existing
        case seeded
        case builtin
    }

    let config: Config
    let url: URL
    let source: Source
    let notes: [String]
}

/// Resolves the configuration for a bundled launch, where LaunchServices
/// provides neither a working directory nor arguments. The store never throws
/// and never exits: every failure path resolves to the built-in defaults with
/// an explanatory note, so the app always reaches its window.
enum AudioFXBundledConfigStore {
    static let directoryOverrideVariable = "AUDIOFX_CONFIG_DIR"
    static let configFileName = "config.toml"

    static func configDirectory(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fileManager: FileManager = .default
    ) -> URL {
        if let override = environment[directoryOverrideVariable], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true).standardizedFileURL
        }
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support", isDirectory: true)
        return base.appendingPathComponent("Audio Effects", isDirectory: true)
    }

    static func builtinFallbackConfig() -> Config {
        Config(
            device: Config.DeviceConfig(
                inputDevice: AudioFXCaptureInput.systemAudio,
                outputDevice: "MacBook Pro Speakers",
                sampleRate: 48_000,
                bitDepth: 32,
                bufferSize: 512,
                monitorRate: 0.1,
                peakHoldMs: 1_500
            ),
            preamp: Config.PreampConfig(gainDB: 0),
            eqBands: [
                31.25, 62.5, 125, 250, 500, 1_000, 2_000, 4_000, 8_000, 16_000,
            ].map {
                Config.EQBand(
                    frequency: $0,
                    gainDB: 0,
                    bandwidth: 1,
                    filterType: "parametric"
                )
            },
            effects: [:],
            effectOrder: ["preamp", "eq"]
        )
    }

    static func resolve(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fileManager: FileManager = .default
    ) -> AudioFXBundledConfigResolution {
        let directory = configDirectory(environment: environment, fileManager: fileManager)
        let url = directory.appendingPathComponent(configFileName)
        var notes: [String] = []
        var source = AudioFXBundledConfigResolution.Source.existing

        if !fileManager.fileExists(atPath: url.path) {
            do {
                try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
                guard let template = AudioFXResources.defaultConfigTemplateURL(fileManager: fileManager) else {
                    notes.append(
                        "The bundled default configuration is missing; running with built-in defaults. Use File > Save As in the editor to create \(url.path)."
                    )
                    return AudioFXBundledConfigResolution(
                        config: builtinFallbackConfig(), url: url, source: .builtin, notes: notes
                    )
                }
                try fileManager.copyItem(at: template, to: url)
                source = .seeded
                notes.append("Created \(url.path) from the bundled default configuration.")
            } catch {
                notes.append(
                    "Configuration at \(url.path) is not writable (\(error.localizedDescription)); running with built-in defaults."
                )
                return AudioFXBundledConfigResolution(
                    config: builtinFallbackConfig(), url: url, source: .builtin, notes: notes
                )
            }
        }

        do {
            let parsed = try TOMLParser.parse(contentsOf: url.path)
            let normalization = AudioFXCaptureInput.normalizedConfig(parsed)
            if normalization.migratedLegacyDefault {
                notes.append(
                    "Migrated the legacy loopback input to the built-in native System Audio capture route."
                )
                do {
                    var document = try ConfigurationDocument.open(url: url)
                    try document.save(normalization.config)
                    notes.append("Saved the portable System Audio route to \(url.path).")
                } catch {
                    notes.append(
                        "Could not persist the portable capture migration (\(error.localizedDescription)); it remains active for this launch."
                    )
                }
            }
            return AudioFXBundledConfigResolution(
                config: normalization.config,
                url: url,
                source: source,
                notes: notes
            )
        } catch {
            notes.append(
                "Configuration at \(url.path) failed to parse (\(error.localizedDescription)); running with built-in defaults until it is fixed."
            )
            return AudioFXBundledConfigResolution(
                config: builtinFallbackConfig(), url: url, source: .builtin, notes: notes
            )
        }
    }
}

// MARK: - Route planning

struct AudioFXPlannerDevice: Sendable, Equatable {
    let name: String
    let uid: String
}

struct AudioFXPlannerOutputDevice: Sendable, Equatable {
    let name: String
    let uid: String
    let currentSampleRate: Double?
    let outputBitDepths: [UInt32]
}

struct AudioFXRoutePlannerSnapshot: Sendable, Equatable {
    let devices: [AudioFXPlannerDevice]
    let outputs: [AudioFXPlannerOutputDevice]
    let defaultOutputUID: String?
}

enum AudioFXRoutePlan: Sendable, Equatable {
    case configuredRoute
    case fallbackRoute(outputName: String, sampleRate: Double, bitDepth: UInt32, note: String)
    case waiting(reason: String)
}

/// Pure device-route decision logic for the bundled app. The configured route
/// always wins when its devices are present. A missing configured output falls
/// back to the current system-default output when that output is a distinct
/// device with a physical format the engine can drive. A missing input
/// never falls back — silently capturing the built-in microphone into a chain
/// with high-gain EQ stages is a feedback hazard — so the app waits instead.
enum AudioFXRoutePlanner {
    /// Mirrors `DeviceManager.findDevice(name:)`: the live device name
    /// contains the configured name, case-insensitively.
    static func matchesDeviceName(_ deviceName: String, query: String) -> Bool {
        deviceName.lowercased().contains(query.lowercased())
    }

    static func plan(config: Config, snapshot: AudioFXRoutePlannerSnapshot) -> AudioFXRoutePlan {
        guard let input = snapshot.devices.first(where: {
            matchesDeviceName($0.name, query: config.device.inputDevice)
        }) else {
            return .waiting(
                reason: "Input device '\(config.device.inputDevice)' is not connected. The app stays open and starts processing automatically when it appears."
            )
        }
        if snapshot.devices.contains(where: {
            matchesDeviceName($0.name, query: config.device.outputDevice)
        }) {
            return .configuredRoute
        }
        guard let defaultOutputUID = snapshot.defaultOutputUID,
              let fallback = snapshot.outputs.first(where: { $0.uid == defaultOutputUID }) else {
            return .waiting(
                reason: "Output device '\(config.device.outputDevice)' is not connected and no system-default output is available. Connect an output device to start processing."
            )
        }
        guard fallback.uid != input.uid else {
            return .waiting(
                reason: "Output device '\(config.device.outputDevice)' is not connected and the system-default output is the capture device '\(input.name)'. Connect the output device or select a different default output."
            )
        }
        let sampleRate = fallback.currentSampleRate ?? config.device.sampleRate
        let preferredDepths: [UInt32] = [config.device.bitDepth, 32, 24, 16]
        guard let bitDepth = preferredDepths.first(where: { fallback.outputBitDepths.contains($0) }) else {
            return .waiting(
                reason: "Output device '\(config.device.outputDevice)' is not connected and the system-default output '\(fallback.name)' offers no compatible PCM format the DSP engine drives. Connect a compatible output device to start processing."
            )
        }
        return .fallbackRoute(
            outputName: fallback.name,
            sampleRate: sampleRate,
            bitDepth: bitDepth,
            note: "Output '\(config.device.outputDevice)' is not connected — routing to the system-default output '\(fallback.name)' at \(Int(sampleRate)) Hz / \(bitDepth)-bit until it returns."
        )
    }

    static func applying(_ plan: AudioFXRoutePlan, to config: Config) -> Config {
        guard case .fallbackRoute(let outputName, let sampleRate, let bitDepth, _) = plan else {
            return config
        }
        var effective = config
        effective.device.outputDevice = outputName
        effective.device.sampleRate = sampleRate
        effective.device.bitDepth = bitDepth
        return effective
    }

    static func liveSnapshot(sampleRateHint: Double) -> AudioFXRoutePlannerSnapshot {
        let devices = DeviceManager.listDevices()
        let outputs = DeviceManager.listOutputDeviceCapabilities().map { capabilities in
            AudioFXPlannerOutputDevice(
                name: capabilities.device.name,
                uid: capabilities.device.uid,
                currentSampleRate: capabilities.currentNominalSampleRate,
                outputBitDepths: capabilities.selectablePhysicalBitDepths(
                    at: capabilities.currentNominalSampleRate ?? sampleRateHint
                )
            )
        }
        let defaultOutputUID = DeviceManager.getDefaultOutputDevice().flatMap { defaultID in
            devices.first { $0.id == defaultID }?.uid
        }
        return AudioFXRoutePlannerSnapshot(
            devices: devices.map { AudioFXPlannerDevice(name: $0.name, uid: $0.uid) },
            outputs: outputs,
            defaultOutputUID: defaultOutputUID
        )
    }
}

// MARK: - Input capture probe

/// Captures a short window from a named input device and reports the observed
/// peak, running inside the app's own TCC identity (terminal-context capture
/// returns silent zeros without the microphone grant). `AUDIOFX_PROBE_FILE`
/// receives the report when set — `open -n … --args --probe-input <device>`
/// detaches stdout — otherwise the report prints.
enum AudioFXInputProbe {
    static func run(
        deviceName: String,
        seconds: Double = 2.0,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Int32 {
        let report = capture(deviceName: deviceName, seconds: seconds)
        if let path = environment["AUDIOFX_PROBE_FILE"], !path.isEmpty {
            do {
                try Data("\(report)\n".utf8).write(
                    to: URL(fileURLWithPath: path), options: .atomic
                )
            } catch {
                print("probe-write-failed: \(error.localizedDescription)")
                print(report)
                return 1
            }
        } else {
            print(report)
        }
        return report.hasPrefix("probe-error") ? 1 : 0
    }

    private static func capture(deviceName: String, seconds: Double) -> String {
        guard let deviceID = DeviceManager.findDevice(name: deviceName) else {
            return "probe-error: no device matches '\(deviceName)'"
        }
        let engine = AVAudioEngine()
        guard let audioUnit = engine.inputNode.audioUnit else {
            return "probe-error: input node has no audio unit"
        }
        var boundDevice = deviceID
        let bindStatus = AudioUnitSetProperty(
            audioUnit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &boundDevice,
            UInt32(MemoryLayout<AudioDeviceID>.size)
        )
        guard bindStatus == noErr else {
            return "probe-error: binding capture to device \(deviceID) failed with OSStatus \(bindStatus)"
        }
        let format = engine.inputNode.inputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            return "probe-error: empty capture format (rate \(format.sampleRate), channels \(format.channelCount))"
        }

        final class PeakBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value: Float = 0
            func note(_ candidate: Float) {
                lock.lock()
                if candidate > value { value = candidate }
                lock.unlock()
            }
            var peak: Float {
                lock.lock()
                defer { lock.unlock() }
                return value
            }
        }
        let box = PeakBox()
        engine.inputNode.installTap(onBus: 0, bufferSize: 4_096, format: format) { buffer, _ in
            guard let channels = buffer.floatChannelData else { return }
            var localPeak: Float = 0
            for channel in 0..<Int(buffer.format.channelCount) {
                let samples = channels[channel]
                for frame in 0..<Int(buffer.frameLength) {
                    let magnitude = abs(samples[frame])
                    if magnitude > localPeak { localPeak = magnitude }
                }
            }
            box.note(localPeak)
        }
        do {
            try engine.start()
        } catch {
            return "probe-error: capture engine start failed: \(error.localizedDescription)"
        }
        Thread.sleep(forTimeInterval: seconds)
        engine.stop()
        let peak = box.peak
        let level = peak > 0 ? String(format: "%.1f dBFS", 20 * log10(peak)) : "-inf dBFS"
        return String(
            format: "probe device='%@' id=%u rate=%.0f peak=%.6f (%@)",
            deviceName, deviceID, format.sampleRate, peak, level
        )
    }
}

// MARK: - Startup doctor

/// Headless dependency and requirement verification, exposed as `--doctor`.
/// The bundled app runs the identical checks before showing its window; the
/// build pipeline runs this mode against the staged app and the mounted disk
/// image to prove the artifact launches on any host.
enum AudioFXStartupDoctor {
    static func run(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Int32 {
        var lines: [String] = []
        var launchable = true

        if let bundleURL = AudioFXResources.resourceBundleURL() {
            lines.append("resource-bundle: located \(bundleURL.path)")
        } else {
            lines.append("resource-bundle: MISSING (\(AudioFXResources.resourceBundleName))")
            launchable = false
        }
        if let iconURL = AudioFXResources.url(forResource: "AppIcon", withExtension: "png") {
            lines.append("icon: located \(iconURL.path)")
        } else {
            lines.append("icon: MISSING (AppIcon.png inside \(AudioFXResources.resourceBundleName))")
            launchable = false
        }

        let audioUnits: [(String, AudioComponentDescription)] = [
            ("bass_mono", BassMonoAudioUnit.componentDescription),
            ("auto_gain", AutoGainAudioUnit.componentDescription),
            ("true_multiband_compressor", TrueMultibandCompressorAudioUnit.componentDescription),
        ]
        for (label, description) in audioUnits {
            var probe = description
            if AudioComponentFindNext(nil, &probe) != nil {
                lines.append("audio-unit \(label): registered")
            } else {
                lines.append("audio-unit \(label): NOT REGISTERED")
                launchable = false
            }
        }

        if AudioFXResources.isBundledApp {
            if AudioFXResources.defaultConfigTemplateURL() != nil {
                lines.append("default-config: bundled")
            } else {
                lines.append("default-config: MISSING (\(AudioFXResources.defaultConfigTemplateName))")
                launchable = false
            }
            let resolution = AudioFXBundledConfigStore.resolve(environment: environment)
            lines.append("config: \(resolution.source.rawValue) \(resolution.url.path)")
            lines.append(contentsOf: resolution.notes.map { "config-note: \($0)" })
            let checkedConfig: Config
            if AudioFXCaptureInput.isSystemAudio(resolution.config.device.inputDevice) {
                do {
                    checkedConfig = try AudioFXSystemAudioTapRegistry.prepare(resolution.config)
                    if let deviceID = AudioFXSystemAudioTapRegistry.activeAggregateDeviceID {
                        lines.append(
                            "capture: native system-audio tap ready (private device \(deviceID))"
                        )
                    } else {
                        lines.append("capture: native system-audio tap FAILED to publish its input device")
                        launchable = false
                    }
                } catch {
                    checkedConfig = resolution.config
                    lines.append(
                        "capture: native system-audio tap FAILED (\(error.localizedDescription))"
                    )
                    launchable = false
                }
            } else {
                checkedConfig = resolution.config
            }

            let snapshot = AudioFXRoutePlanner.liveSnapshot(
                sampleRateHint: checkedConfig.device.sampleRate
            )
            lines.append("devices: \(snapshot.devices.count) present, \(snapshot.outputs.count) outputs")
            switch AudioFXRoutePlanner.plan(config: checkedConfig, snapshot: snapshot) {
            case .configuredRoute:
                lines.append(
                    "route: configured '\(checkedConfig.device.inputDevice)' -> '\(checkedConfig.device.outputDevice)'"
                )
            case .fallbackRoute(let outputName, let sampleRate, let bitDepth, _):
                lines.append(
                    "route: fallback '\(checkedConfig.device.inputDevice)' -> '\(outputName)' at \(Int(sampleRate)) Hz / \(bitDepth)-bit"
                )
            case .waiting(let reason):
                lines.append("route: waiting — \(reason)")
            }
            if let micName = checkedConfig.device.micDevice {
                if let microphone = DeviceManager.findInputDevice(named: micName) {
                    lines.append("mic-device: '\(microphone.name)' present")
                } else {
                    lines.append("mic-device: '\(micName)' absent (system input stays unchanged)")
                }
            }
            if AudioFXCaptureInput.isSystemAudio(checkedConfig.device.inputDevice) {
                lines.append(
                    "capture-permission: managed by macOS on first native system-audio read"
                )
            } else {
                lines.append("record-permission: \(recordPermissionLabel())")
            }
            AudioFXSystemAudioTapRegistry.stop()
        } else {
            lines.append("config: command-line mode reads --config or config.toml beside the binary")
        }

        lines.append("launchable: \(launchable ? "yes" : "no")")
        print(lines.joined(separator: "\n"))
        return launchable ? 0 : 1
    }

    private static func recordPermissionLabel() -> String {
        switch AVAudioApplication.shared.recordPermission {
        case .granted: return "granted"
        case .denied: return "denied"
        case .undetermined: return "undetermined"
        @unknown default: return "unknown"
        }
    }
}

// MARK: - Bundled app delegate

/// Defers the bundled session's startup until AppKit finishes launching, so
/// the control window is never ordered front while the LaunchServices zoom
/// animation is still constructing — the window transform animation's cleanup
/// races a mid-launch presentation. Cmd-Q takes the same graceful path as the
/// window close button.
final class AudioFXBundledAppDelegate: NSObject, NSApplicationDelegate {
    @MainActor
    func install() {
        NSApplication.shared.delegate = self
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        MainActor.assumeIsolated {
            activeBundledSession?.begin()
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated {
            activeBundledSession?.handleTerminationRequest() ?? .terminateNow
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        AudioFXSystemAudioTapRegistry.stop()
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
        true
    }
}

// MARK: - Bundled app session

/// Owns the lifecycle of a double-clicked `Audio Effects.app` launch. The
/// session always reaches a visible window: a resolvable route starts the
/// full live controller, and every other condition — missing devices, denied
/// input permission, unparseable configuration, engine start failure — enters
/// a read-only waiting state that retries automatically whenever the audio
/// topology or default output changes, or on SIGHUP.
@MainActor
final class AudioFXBundledAppSession {
    static let permissionDeniedReason =
        "Audio-input permission is denied. Enable it for Audio Effects in System Settings > Privacy & Security > Microphone, then relaunch."
    static let systemAudioFailurePrefix =
        "Native system-audio capture could not start. Allow Audio Effects in System Settings > Privacy & Security > Screen & System Audio Recording, then relaunch if macOS requests it."

    private let verbose: Bool
    private var resolution: AudioFXBundledConfigResolution
    private var controller: AudioFXApplicationController?
    private var waitingWindow: NativeLevelsWindow?
    private var listenersInstalled = false
    private var retryScheduled = false

    init(verbose: Bool) {
        self.verbose = verbose
        resolution = AudioFXBundledConfigStore.resolve()
    }

    func begin() {
        for note in resolution.notes {
            print("[audiofx] \(note)")
        }
        installTopologyListeners()
        evaluate()
    }

    /// Plans the route first and asks for record permission only when a
    /// viable route exists: a host without the configured devices never
    /// triggers the TCC microphone prompt, it just waits.
    func evaluate() {
        guard controller == nil else { return }
        do {
            let preparedConfig = try AudioFXSystemAudioTapRegistry.prepare(resolution.config)
            if preparedConfig != resolution.config {
                resolution = AudioFXBundledConfigResolution(
                    config: preparedConfig,
                    url: resolution.url,
                    source: resolution.source,
                    notes: resolution.notes
                )
            }
        } catch {
            enterWaiting(reason: "\(Self.systemAudioFailurePrefix) \(error.localizedDescription)")
            return
        }
        let snapshot = AudioFXRoutePlanner.liveSnapshot(
            sampleRateHint: resolution.config.device.sampleRate
        )
        let plan = AudioFXRoutePlanner.plan(config: resolution.config, snapshot: snapshot)
        if case .waiting(let reason) = plan {
            enterWaiting(reason: reason)
            return
        }
        if AudioFXCaptureInput.isSystemAudio(resolution.config.device.inputDevice) {
            activate(with: plan)
            return
        }
        switch AVAudioApplication.shared.recordPermission {
        case .granted:
            activate(with: plan)
        case .denied:
            enterWaiting(reason: Self.permissionDeniedReason)
        case .undetermined:
            enterWaiting(reason: "Waiting for audio-input permission…")
            AVAudioApplication.requestRecordPermission { granted in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let session = activeBundledSession else { return }
                        if granted {
                            session.evaluate()
                        } else {
                            session.enterWaiting(reason: Self.permissionDeniedReason)
                        }
                    }
                }
            }
        @unknown default:
            activate(with: plan)
        }
    }

    private func activate(with plan: AudioFXRoutePlan) {
        guard controller == nil else { return }
        let effectiveConfig = AudioFXRoutePlanner.applying(plan, to: resolution.config)
        // Legacy external capture devices need the system output routed into
        // them before the engine starts. Native System Audio uses a process tap
        // and deliberately leaves the user's direct output selection alone.
        let previousDefaultOutput = DeviceManager.getDefaultOutputDevice()
        let routeNotes = applySystemRoute(for: effectiveConfig)
        let candidate = AudioFXApplicationController(
            config: effectiveConfig,
            configurationURL: resolution.url,
            verbose: verbose
        )
        dismissWaitingWindow()
        do {
            try candidate.start()
            controller = candidate
            activeApplicationController = candidate
            markServiceReady()
            if case .fallbackRoute(_, _, _, let note) = plan {
                print("[audiofx] \(note)")
                candidate.reportStatus(note)
            }
            for note in resolution.notes {
                candidate.reportStatus(note)
            }
            for (message, isError) in routeNotes {
                candidate.reportStatus(message, isError: isError)
            }
            print(
                "[audiofx] Running — routing '\(effectiveConfig.device.inputDevice)' → '\(effectiveConfig.device.outputDevice)' @ \(effectiveConfig.device.sampleRate) Hz"
            )
        } catch {
            controller = nil
            activeApplicationController = nil
            if !AudioFXCaptureInput.isSystemAudio(effectiveConfig.device.inputDevice),
               let previousDefaultOutput {
                DeviceManager.setDefaultOutputDeviceBestEffort(previousDefaultOutput)
            }
            enterWaiting(
                reason: "Audio engine start failed: \(error.localizedDescription) The previous output route was restored. Retrying automatically when audio devices change."
            )
        }
    }

    /// Cmd-Q routing: a live controller runs its graceful stop (restore the
    /// direct output, then exit); a waiting session changed nothing and exits.
    func handleTerminationRequest() -> NSApplication.TerminateReply {
        if let controller {
            controller.requestStop()
            return .terminateCancel
        }
        return .terminateNow
    }

    func reloadFromDisk() {
        if let controller {
            controller.reloadFromDisk()
            return
        }
        resolution = AudioFXBundledConfigStore.resolve()
        for note in resolution.notes {
            print("[audiofx] \(note)")
        }
        waitingWindow?.updateEditorConfiguration(
            resolution.config,
            sourceURL: resolution.source == .builtin ? nil : resolution.url,
            markSaved: true
        )
        retryNow()
    }

    func deviceTopologyChanged() {
        guard controller == nil, !retryScheduled else { return }
        retryScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(600)) {
            MainActor.assumeIsolated {
                activeBundledSession?.retryNow()
            }
        }
    }

    private func retryNow() {
        retryScheduled = false
        evaluate()
    }

    private func enterWaiting(reason: String) {
        print("[audiofx] Waiting: \(reason)")
        if waitingWindow == nil {
            let config = resolution.config
            let window = NativeLevelsWindow(
                configuration: LevelsWindowConfiguration(
                    inputDevice: config.device.inputDevice,
                    outputDevice: config.device.outputDevice,
                    sampleRate: config.device.sampleRate,
                    configuredBufferFrames: config.device.bufferSize,
                    hardwareBufferFrames: nil,
                    channelCount: 2,
                    refreshInterval: config.device.monitorRate
                ),
                editorConfiguration: config,
                configurationURL: resolution.source == .builtin ? nil : resolution.url,
                editorInteractionMode: .preview,
                onClose: {
                    DispatchQueue.main.async {
                        AudioFXSystemAudioTapRegistry.stop()
                        exit(0)
                    }
                }
            )
            waitingWindow = window
            window.show()
            window.publish(AudioFXUIPreview.previewSnapshot(config: config))
        }
        waitingWindow?.reportEditorStatus(reason, isError: true)
    }

    private func dismissWaitingWindow() {
        waitingWindow?.close()
        waitingWindow = nil
    }

    /// Applies only the route changes the configured capture mode needs.
    /// Native System Audio is already a private input source and never replaces
    /// the user's system output. An explicitly configured external loopback
    /// retains the legacy routing behavior. The optional `[device] mic` value
    /// pins the default input independently.
    private func applySystemRoute(for config: Config) -> [(String, Bool)] {
        var notes: [(String, Bool)] = []
        func record(_ message: String, isError: Bool = false) {
            print("[audiofx] \(message)")
            notes.append((message, isError))
        }
        if AudioFXCaptureInput.isSystemAudio(config.device.inputDevice) {
            record(
                "Native System Audio capture is active; no virtual driver was installed and the direct output route was preserved."
            )
        } else if let capture = DeviceManager.findDevice(name: config.device.inputDevice) {
            do {
                try DeviceManager.setDefaultOutputDevice(capture)
                record("System output routed into '\(config.device.inputDevice)'.")
            } catch {
                record(
                    "System output could not be routed into '\(config.device.inputDevice)': \(error.localizedDescription)",
                    isError: true
                )
            }
        } else {
            record(
                "System output was not rerouted: capture device '\(config.device.inputDevice)' disappeared during startup.",
                isError: true
            )
        }
        guard let micName = config.device.micDevice else { return notes }
        guard let microphone = DeviceManager.findInputDevice(named: micName) else {
            record("System input unchanged: microphone '\(micName)' is not connected.")
            return notes
        }
        do {
            try DeviceManager.setDefaultInputDevice(microphone.id)
            record("System input pinned to '\(microphone.name)'.")
        } catch {
            record(
                "System input could not be pinned to '\(microphone.name)': \(error.localizedDescription)",
                isError: true
            )
        }
        return notes
    }

    private func installTopologyListeners() {
        guard !listenersInstalled else { return }
        listenersInstalled = true
        let selectors: [AudioObjectPropertySelector] = [
            kAudioHardwarePropertyDevices,
            kAudioHardwarePropertyDefaultOutputDevice,
        ]
        for selector in selectors {
            var address = AudioObjectPropertyAddress(
                mSelector: selector,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            let status = AudioObjectAddPropertyListener(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                bundledTopologyChanged,
                nil
            )
            if status != noErr {
                print("[audiofx] Warning: audio-topology listener registration failed: OSStatus \(status)")
            }
        }
    }
}

private func bundledTopologyChanged(
    objectID: AudioObjectID,
    numberAddresses: UInt32,
    addresses: UnsafePointer<AudioObjectPropertyAddress>,
    clientData: UnsafeMutableRawPointer?
) -> OSStatus {
    DispatchQueue.main.async {
        MainActor.assumeIsolated {
            activeBundledSession?.deviceTopologyChanged()
        }
    }
    return noErr
}
