import AVFAudio
import AppKit
import AudioToolbox
import CoreAudio
import Foundation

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
        let snapshot = AudioFXRoutePlanner.liveSnapshot(
            sampleRateHint: resolution.config.device.sampleRate
        )
        let plan = AudioFXRoutePlanner.plan(config: resolution.config, snapshot: snapshot)
        if case .waiting(let reason) = plan {
            enterWaiting(reason: reason)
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
        // ffx-start order, which switches the route while the loopback is
        // idle and lets the engine reconfigure underneath the established
        // system stream: default output first, engine second. The reverse
        // order (engine transactions on the loopback, then the default flip)
        // leaves coreaudiod's default-output stream silently wedged — the
        // property reads back correctly while no client audio reaches the
        // capture device.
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
            if let previousDefaultOutput {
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
        guard !retryScheduled else { return }
        retryScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(600)) {
            MainActor.assumeIsolated {
                activeBundledSession?.retryNow()
            }
        }
    }

    private func retryNow() {
        retryScheduled = false
        if let controller {
            Task { @MainActor in
                await controller.reconcileAudioDeviceTopology()
            }
        } else {
            evaluate()
        }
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
                    DispatchQueue.main.async { exit(0) }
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

    /// Applies the macOS system route that `ffx start` performs externally,
    /// in the same pre-engine order: the default output switches into the
    /// capture device so system audio flows through the pipeline, and the
    /// optional `[device] mic` value pins the default input. Notes are
    /// returned for the status bar once the controller window exists; a
    /// refused write degrades the route, never the launch. The explicit Stop
    /// action restores the direct output through the existing controller path.
    private func applySystemRoute(for config: Config) -> [(String, Bool)] {
        var notes: [(String, Bool)] = []
        func record(_ message: String, isError: Bool = false) {
            print("[audiofx] \(message)")
            notes.append((message, isError))
        }
        if let capture = DeviceManager.findDevice(name: config.device.inputDevice) {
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
