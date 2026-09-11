import AppKit
import CoreAudio
import Foundation
import UniformTypeIdentifiers

enum AudioFXDeviceRecoveryAction: Sendable, Equatable {
    case keepRunning
    case pauseUntilReconnect
    case rebuild
}

enum AudioFXDeviceRecoveryPlanner {
    static func action(
        activeRoute: AudioPipelineDeviceRoute?,
        connectedDeviceIDs: Set<AudioDeviceID>
    ) -> AudioFXDeviceRecoveryAction {
        guard let activeRoute else { return .rebuild }
        return connectedDeviceIDs.contains(activeRoute.inputDeviceID)
            && connectedDeviceIDs.contains(activeRoute.outputDeviceID)
            ? .keepRunning
            : .pauseUntilReconnect
    }
}

enum AudioFXApplicationControllerError: Error, LocalizedError, Sendable {
    case notRunning
    case replacementInProgress
    case outputDeviceNotFound(String)
    case ambiguousOutputDevice(name: String, matches: [String])
    case startupFailed(String)
    case replacementFailed(String)
    case replacementStopped(String)

    var errorDescription: String? {
        switch self {
        case .notRunning:
            return "The audio pipeline is not running"
        case .replacementInProgress:
            return "Another audio configuration transaction is already in progress"
        case .outputDeviceNotFound(let name):
            return "Output device '\(name)' is not available"
        case .ambiguousOutputDevice(let name, let matches):
            return "Output device '\(name)' is ambiguous: \(matches.joined(separator: ", "))"
        case .startupFailed(let diagnostic):
            return diagnostic
        case .replacementFailed(let diagnostic):
            return diagnostic
        case .replacementStopped(let diagnostic):
            return "The replacement and rollback both failed. Audio is stopped. \(diagnostic)"
        }
    }
}

/// Owns the one persistent native control window and serializes every graph or
/// hardware transaction behind it. Pipeline instances are intentionally
/// replaceable; the editor draft, selected tab, window, and document identity
/// survive those replacements.
@MainActor
final class AudioFXApplicationController {
    private let verbose: Bool
    private var configurationURL: URL
    private var activeConfig: Config
    private var pipeline: AudioPipeline?
    private var levelsWindow: NativeLevelsWindow?
    private var editorSnapshot: AudioFXEditorSnapshot?
    private var replacementInProgress = false
    private var pendingUserStop = false
    private var pendingShutdownSignal: Int32?
    private var stopPromptActive = false
    private var isShuttingDown = false
    private var topologyRecoveryInProgress = false

    init(config: Config, configurationURL: URL, verbose: Bool) {
        activeConfig = config
        self.configurationURL = configurationURL
        self.verbose = verbose
    }

    var currentPipeline: AudioPipeline? { pipeline }
    var currentConfig: Config { activeConfig }

    func start() throws {
        let routeRequest = try Self.makeRouteRequest(for: activeConfig, preferredOutputUID: nil)
        let preflight = try AudioPipelineReplacement.preflight(
            updatedConfig: activeConfig,
            routeRequest: routeRequest
        )
        let expectedHardwareBuffer = preflight.outputCapabilities.bufferFrameSizeRange.map {
            min(max(activeConfig.device.bufferSize, $0.lowerBound), $0.upperBound)
        }
        let touchedDeviceIDs = [
            preflight.deviceRoute.inputDeviceID,
            preflight.deviceRoute.outputDeviceID,
        ].reduce(into: [AudioDeviceID]()) { unique, deviceID in
            if !unique.contains(deviceID) { unique.append(deviceID) }
        }
        // Initial launch receives the same exact rollback guarantee as a later
        // route transaction. AudioPipeline.start() can fail after configureIO
        // has already changed a nominal rate, frame size, or physical ASBD.
        let originalHardwareStates = try touchedDeviceIDs.map {
            try DeviceManager.captureRuntimeState(for: $0)
        }

        let callbacks = AudioFXEditorCallbacks(
            onApplyConfiguration: { [weak self] request in
                guard let self else { throw AudioFXApplicationControllerError.notRunning }
                try await self.apply(request)
            },
            onApplyRoute: { [weak self] config, outputDeviceUID in
                guard let self else { throw AudioFXApplicationControllerError.notRunning }
                try await self.applyRoute(config, preferredOutputUID: outputDeviceUID)
            },
            onDocumentOpened: { [weak self] url, config in
                guard let self else { throw AudioFXApplicationControllerError.notRunning }
                try await self.applyOpenedDocument(config, sourceURL: url)
            },
            onDocumentSaved: { [weak self] url, _ in
                Task { @MainActor in
                    self?.configurationURL = url
                }
            },
            onSnapshotChanged: { [weak self] snapshot in
                self?.editorSnapshot = snapshot
            }
        )

        let window = NativeLevelsWindow(
            configuration: LevelsWindowConfiguration(
                inputDevice: activeConfig.device.inputDevice,
                outputDevice: activeConfig.device.outputDevice,
                sampleRate: activeConfig.device.sampleRate,
                configuredBufferFrames: activeConfig.device.bufferSize,
                hardwareBufferFrames: expectedHardwareBuffer,
                channelCount: preflight.runtimeOutputFormat.channelCount,
                refreshInterval: activeConfig.device.monitorRate
            ),
            editorConfiguration: activeConfig,
            configurationURL: configurationURL,
            editorCallbacks: callbacks,
            initialAppliedOutputDeviceUID: preflight.deviceRoute.outputDeviceUID,
            onMeteringVisibilityChanged: { [weak self] visible in
                Task { @MainActor in
                    self?.pipeline?.setMeteringEnabled(visible)
                }
            },
            onFocusedStageChanged: { [weak self] stageID in
                Task { @MainActor in
                    self?.pipeline?.setFocusedStage(stageID)
                }
            },
            onClose: { [weak self] in
                Task { @MainActor in
                    self?.requestStop()
                }
            }
        )
        levelsWindow = window

        let candidate = AudioPipeline(
            config: activeConfig,
            verbose: verbose,
            monitor: true,
            deviceRoute: preflight.deviceRoute,
            levelsWindow: window
        )
        pipeline = candidate
        do {
            try candidate.start()
        } catch {
            let startupFailure = error.localizedDescription
            let restoreFailures = restoreHardwareStates(originalHardwareStates)
            pipeline = nil
            window.close()
            levelsWindow = nil
            let rollbackNote =
                restoreFailures.isEmpty
                ? "Original CoreAudio hardware state was restored."
                : "Hardware rollback also reported: \(restoreFailures.joined(separator: "; "))"
            throw AudioFXApplicationControllerError.startupFailed(
                "Audio pipeline startup failed: \(startupFailure) \(rollbackNote)"
            )
        }
    }

    func showControlWindow() {
        levelsWindow?.show()
    }

    /// Publishes a session-level diagnostic (for example a device-fallback
    /// note from the bundled launcher) into the editor status bar.
    func reportStatus(_ message: String, isError: Bool = false) {
        levelsWindow?.reportEditorStatus(message, isError: isError)
    }

    /// Stops a graph whose CoreAudio object IDs disappeared, then rebuilds it
    /// in the same persistent window when the configured devices return. USB
    /// devices commonly receive new AudioObjectIDs after reconnect, so a dead
    /// graph can never be reused merely because the display name matches.
    func reconcileAudioDeviceTopology() async {
        guard !isShuttingDown, !topologyRecoveryInProgress else { return }
        topologyRecoveryInProgress = true
        defer { topologyRecoveryInProgress = false }

        let connectedIDs = Set(DeviceManager.listDevices().map(\.id))
        switch AudioFXDeviceRecoveryPlanner.action(
            activeRoute: pipeline?.activeDeviceRoute,
            connectedDeviceIDs: connectedIDs
        ) {
        case .keepRunning:
            return
        case .pauseUntilReconnect:
            pipeline?.stop()
            pipeline = nil
            levelsWindow?.reportEditorStatus(
                "The active audio device went offline. Processing is paused; audiofx will rebuild automatically when the configured route returns.",
                isError: true
            )
            print("[audiofx] Active CoreAudio route disappeared; graph stopped pending reconnect")
        case .rebuild:
            break
        }

        guard pipeline == nil, let persistentWindow = levelsWindow else { return }
        let recoveryConfig = activeConfig
        let verboseLogging = verbose
        do {
            let result = try await Task.detached(priority: .userInitiated) {
                let request = try Self.makeRouteRequest(for: recoveryConfig, preferredOutputUID: nil)
                let preflight = try AudioPipelineReplacement.preflight(
                    updatedConfig: recoveryConfig,
                    routeRequest: request
                )
                let touchedIDs = [
                    preflight.deviceRoute.inputDeviceID,
                    preflight.deviceRoute.outputDeviceID,
                ].reduce(into: [AudioDeviceID]()) { ids, id in
                    if !ids.contains(id) { ids.append(id) }
                }
                let states = try touchedIDs.map { try DeviceManager.captureRuntimeState(for: $0) }
                let candidate = AudioPipeline(
                    config: recoveryConfig,
                    verbose: verboseLogging,
                    monitor: true,
                    deviceRoute: preflight.deviceRoute,
                    levelsWindow: persistentWindow
                )
                do {
                    try candidate.start()
                    return (candidate, preflight)
                } catch {
                    candidate.stop()
                    for state in states.reversed() {
                        try? DeviceManager.restoreRuntimeState(state)
                    }
                    throw error
                }
            }.value

            pipeline = result.0
            result.0.setMeteringEnabled(persistentWindow.wantsMeterUpdates)
            result.0.setFocusedStage(persistentWindow.currentFocusedStageID)
            let expectedBuffer = result.1.outputCapabilities.bufferFrameSizeRange.map {
                min(max(recoveryConfig.device.bufferSize, $0.lowerBound), $0.upperBound)
            }
            persistentWindow.updatePresentationConfiguration(
                LevelsWindowConfiguration(
                    inputDevice: recoveryConfig.device.inputDevice,
                    outputDevice: recoveryConfig.device.outputDevice,
                    sampleRate: recoveryConfig.device.sampleRate,
                    configuredBufferFrames: recoveryConfig.device.bufferSize,
                    hardwareBufferFrames: expectedBuffer,
                    channelCount: result.1.runtimeOutputFormat.channelCount,
                    refreshInterval: recoveryConfig.device.monitorRate
                ))
            persistentWindow.updateEditorConfiguration(
                recoveryConfig,
                appliedRoute: recoveryConfig.device,
                appliedOutputDeviceUID: result.1.deviceRoute.outputDeviceUID
            )
            persistentWindow.reportEditorStatus("Audio device reconnected; the DSP graph resumed automatically.")
            print("[audiofx] CoreAudio route reconnected; graph rebuilt successfully")
        } catch {
            persistentWindow.reportEditorStatus(
                "Waiting for the configured audio route to return: \(error.localizedDescription)",
                isError: true
            )
        }
    }

    func reloadFromDisk() {
        guard editorSnapshot?.isDirty != true else {
            let message = "Reload skipped because the editor has unsaved changes. Save them or open the file again after discarding them."
            levelsWindow?.reportEditorStatus(message, isError: true)
            print("[audiofx] \(message)")
            return
        }
        Task { @MainActor [weak self] in
            await self?.reloadFromDiskNow()
        }
    }

    private func reloadFromDiskNow() async {
        do {
            let reloaded = try TOMLParser.parse(contentsOf: configurationURL.path)
            if routeFieldsDiffer(activeConfig.device, reloaded.device) {
                try await replacePipeline(with: reloaded, routeConfig: reloaded)
            } else {
                let runtimeConfig = withActiveRoute(reloaded)
                try await replacePipeline(with: runtimeConfig, routeConfig: runtimeConfig)
            }
            levelsWindow?.updateEditorConfiguration(
                reloaded,
                sourceURL: configurationURL,
                markSaved: true,
                appliedRoute: activeConfig.device,
                appliedOutputDeviceUID: pipeline?.activeDeviceRoute?.outputDeviceUID
            )
            levelsWindow?.reportEditorStatus("Reloaded \(configurationURL.lastPathComponent)")
            print("[audiofx] Configuration reloaded successfully")
        } catch {
            levelsWindow?.reportEditorStatus(
                "Reload failed; the previous audio graph is still active: \(error.localizedDescription)",
                isError: true
            )
            print("[audiofx] Error reloading config: \(error.localizedDescription)")
        }
    }

    func requestStop() {
        guard !isShuttingDown, !stopPromptActive else { return }
        guard !replacementInProgress else {
            pendingUserStop = true
            levelsWindow?.reportEditorStatus("Finishing the current audio transaction before stopping…")
            return
        }
        guard let snapshot = editorSnapshot, snapshot.isDirty else {
            performStopAndExit()
            return
        }

        stopPromptActive = true
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Save changes before stopping audiofx?"
        alert.informativeText = "Stopping restores the direct output device and closes the DSP service."
        alert.addButton(withTitle: "Save & Stop")
        alert.addButton(withTitle: "Stop Without Saving")
        alert.addButton(withTitle: "Cancel")
        let response = alert.runModal()
        defer { stopPromptActive = false }

        if response == .alertThirdButtonReturn { return }
        if response == .alertFirstButtonReturn {
            do {
                try saveBeforeStop(snapshot)
            } catch let error as CocoaError where error.code == .userCancelled {
                return
            } catch {
                presentError(title: "Could not save configuration", error: error)
                return
            }
        }
        performStopAndExit()
    }

    /// Signal-driven shutdown skips modal UI but still performs the same safe
    /// HAL teardown, direct-output restoration, and PID-file cleanup.
    func shutdownFromSignal(_ signalNumber: Int32) {
        guard !isShuttingDown else { return }
        guard !replacementInProgress else {
            pendingShutdownSignal = signalNumber
            print("\n[audiofx] Received signal \(signalNumber); finishing the current audio transaction before shutdown…")
            return
        }
        print("\n[audiofx] Received signal \(signalNumber), shutting down…")
        performStopAndExit()
    }

    private func apply(_ request: AudioFXConfigurationApplyRequest) async throws {
        // The main actor is reentrant while a detached graph transaction is
        // running. Never let a realtime write reach the old pipeline while the
        // control worker is stopping and clearing its Audio Unit collections.
        while replacementInProgress {
            try Task.checkCancellation()
            try await Task.sleep(for: .milliseconds(20))
        }
        guard pipeline != nil else { throw AudioFXApplicationControllerError.notRunning }
        switch request.impact {
        case .routeRebuild:
            try await applyRoute(request.config)
        case .graphRebuild:
            let runtimeConfig = withActiveRoute(request.config)
            do {
                // Some editor operations are structurally different only in
                // the portable draft (for example reordering disabled effects).
                // Let the live graph prove topology compatibility first so
                // runtime-inert changes never interrupt audio unnecessarily.
                try pipeline?.applyRealtimeConfiguration(runtimeConfig, target: nil)
                activeConfig = runtimeConfig
            } catch AudioPipelineLiveUpdateError.graphRebuildRequired {
                try await replacePipeline(with: runtimeConfig, routeConfig: runtimeConfig)
            }
        case .realtimeParameter:
            let runtimeConfig = withActiveRoute(request.config)
            do {
                try pipeline?.applyRealtimeConfiguration(runtimeConfig, target: request.target)
                activeConfig = runtimeConfig
            } catch AudioPipelineLiveUpdateError.graphRebuildRequired {
                try await replacePipeline(with: runtimeConfig, routeConfig: runtimeConfig)
            }
        }
    }

    private func applyRoute(
        _ config: Config,
        preferredOutputUID: String? = nil
    ) async throws {
        try await replacePipeline(
            with: config,
            routeConfig: config,
            preferredOutputUID: preferredOutputUID
        )
    }

    private func applyOpenedDocument(_ config: Config, sourceURL: URL) async throws {
        let runtimeConfig = withActiveRoute(config)
        try await replacePipeline(with: runtimeConfig, routeConfig: runtimeConfig)
        configurationURL = sourceURL
        let routeNote =
            routeFieldsDiffer(config.device, activeConfig.device)
            ? " DSP is live; hardware format changes are staged until Apply."
            : " DSP is live."
        levelsWindow?.reportEditorStatus("Loaded \(sourceURL.lastPathComponent)." + routeNote)
    }

    private func replacePipeline(
        with updatedConfig: Config,
        routeConfig: Config,
        preferredOutputUID requestedOutputUID: String? = nil
    ) async throws {
        // Main-actor tasks are reentrant while suspended, so waiting here keeps
        // rapid structural edits serialized without blocking AppKit or rejecting
        // the user's newer change merely because a prior transaction is active.
        while replacementInProgress {
            try Task.checkCancellation()
            try await Task.sleep(for: .milliseconds(20))
        }
        guard let existing = pipeline else {
            throw AudioFXApplicationControllerError.notRunning
        }
        replacementInProgress = true
        defer {
            replacementInProgress = false
            if let signalNumber = pendingShutdownSignal {
                pendingShutdownSignal = nil
                shutdownFromSignal(signalNumber)
            } else if pendingUserStop {
                pendingUserStop = false
                requestStop()
            }
        }

        let preferredUID: String?
        if let requestedOutputUID {
            preferredUID = requestedOutputUID
        } else if routeConfig.device.outputDevice.compare(
            activeConfig.device.outputDevice,
            options: [.caseInsensitive, .diacriticInsensitive]
        ) == .orderedSame {
            preferredUID = existing.activeDeviceRoute?.outputDeviceUID
        } else {
            preferredUID = nil
        }
        // Device enumeration and driver capability queries can block while a
        // USB interface wakes. Keep all of that work off AppKit's actor too.
        let routeRequest = try await Task.detached(priority: .userInitiated) {
            try Self.makeRouteRequest(
                for: routeConfig,
                preferredOutputUID: preferredUID
            )
        }.value
        let previousConfig = activeConfig
        let persistentWindow = levelsWindow
        let verboseLogging = verbose
        // Quiesce the old main-queue meter timer before its graph is torn down
        // on the control worker. The new pipeline installs a fresh timer only
        // after its HAL output has safely prefilled and started.
        existing.suspendMonitoringForReplacement()
        let result: AudioPipelineReplacementResult
        do {
            result = try await Task.detached(priority: .userInitiated) {
                try AudioPipelineReplacement.transactionallyReplace(
                    activePipeline: existing,
                    activeConfig: previousConfig,
                    updatedConfig: updatedConfig,
                    routeRequest: routeRequest,
                    verbose: verboseLogging,
                    monitor: true,
                    levelsWindow: persistentWindow
                )
            }.value
        } catch {
            // Preflight/snapshot errors occur before the transaction stops the
            // old graph, so restore the meter timer we deliberately quiesced.
            existing.resumeMonitoringAfterAbortedReplacement(
                enabled: persistentWindow?.wantsMeterUpdates ?? false
            )
            throw error
        }

        switch result.disposition {
        case .applied:
            guard let replacement = result.pipeline, let runningConfig = result.activeConfig else {
                throw AudioFXApplicationControllerError.replacementStopped(
                    result.diagnostic ?? "Replacement returned no running pipeline"
                )
            }
            pipeline = replacement
            activeConfig = runningConfig
            replacement.setMeteringEnabled(levelsWindow?.wantsMeterUpdates ?? false)
            replacement.setFocusedStage(levelsWindow?.currentFocusedStageID)
        case .rolledBack:
            pipeline = result.pipeline
            if let restored = result.activeConfig { activeConfig = restored }
            pipeline?.setMeteringEnabled(levelsWindow?.wantsMeterUpdates ?? false)
            pipeline?.setFocusedStage(levelsWindow?.currentFocusedStageID)
            throw AudioFXApplicationControllerError.replacementFailed(
                result.diagnostic ?? "The requested change failed; the previous graph was restored"
            )
        case .stopped:
            pipeline = nil
            throw AudioFXApplicationControllerError.replacementStopped(
                result.diagnostic ?? "No pipeline is running"
            )
        }
    }

    private nonisolated static func makeRouteRequest(
        for config: Config,
        preferredOutputUID: String?
    ) throws -> AudioPipelineRouteRequest {
        let outputDeviceUID: String
        if let preferredOutputUID {
            // The read-only transaction preflight resolves and validates this
            // UID. Avoid enumerating every device for ordinary DSP rebuilds on
            // an already-running route.
            outputDeviceUID = preferredOutputUID
        } else {
            let capabilities = DeviceManager.listOutputDeviceCapabilities()
            let requestedName = normalizedDeviceName(config.device.outputDevice)
            let exact = capabilities.filter {
                normalizedDeviceName($0.device.name).compare(
                    requestedName,
                    options: [.caseInsensitive, .diacriticInsensitive]
                ) == .orderedSame
            }
            let candidates =
                exact.isEmpty
                ? capabilities.filter {
                    normalizedDeviceName($0.device.name).localizedCaseInsensitiveContains(requestedName)
                }
                : exact
            guard !candidates.isEmpty else {
                throw AudioFXApplicationControllerError.outputDeviceNotFound(config.device.outputDevice)
            }
            guard candidates.count == 1, let only = candidates.first else {
                throw AudioFXApplicationControllerError.ambiguousOutputDevice(
                    name: config.device.outputDevice,
                    matches: candidates.map { "\($0.device.name) [\($0.device.uid)]" }
                )
            }
            outputDeviceUID = only.device.uid
        }

        return AudioPipelineRouteRequest(
            inputDeviceConfigName: config.device.inputDevice,
            outputDeviceUID: outputDeviceUID,
            outputDeviceConfigName: config.device.outputDevice,
            sampleRate: config.device.sampleRate,
            physicalOutputBitDepth: config.device.bitDepth,
            bufferFrameSize: config.device.bufferSize
        )
    }

    private func routeFieldsDiffer(_ lhs: Config.DeviceConfig, _ rhs: Config.DeviceConfig) -> Bool {
        lhs.inputDevice != rhs.inputDevice
            || lhs.outputDevice != rhs.outputDevice
            || lhs.sampleRate != rhs.sampleRate
            || lhs.bitDepth != rhs.bitDepth
            || lhs.bufferSize != rhs.bufferSize
    }

    private nonisolated static func normalizedDeviceName(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func withActiveRoute(_ draft: Config) -> Config {
        var result = draft
        result.device.inputDevice = activeConfig.device.inputDevice
        result.device.outputDevice = activeConfig.device.outputDevice
        result.device.sampleRate = activeConfig.device.sampleRate
        result.device.bitDepth = activeConfig.device.bitDepth
        result.device.bufferSize = activeConfig.device.bufferSize
        return result
    }

    private func restoreHardwareStates(_ states: [AudioDeviceRuntimeState]) -> [String] {
        var failures: [String] = []
        for state in states.reversed() {
            do {
                try DeviceManager.restoreRuntimeState(state)
            } catch {
                failures.append(error.localizedDescription)
            }
        }
        return failures
    }

    private func saveBeforeStop(_ snapshot: AudioFXEditorSnapshot) throws {
        guard let levelsWindow else {
            throw AudioFXApplicationControllerError.notRunning
        }
        if snapshot.sourceURL != nil {
            try levelsWindow.saveEditorForShutdown()
        } else {
            let panel = NSSavePanel()
            panel.title = "Save audiofx Configuration"
            panel.allowedContentTypes = [.audiofxConfiguration]
            panel.allowsOtherFileTypes = true
            panel.nameFieldStringValue = "config.toml"
            panel.canCreateDirectories = true
            guard panel.runModal() == .OK, let url = panel.url else {
                throw CocoaError(.userCancelled)
            }
            try levelsWindow.saveEditorForShutdown(to: url)
        }
    }

    private func presentError(title: String, error: Error) {
        let alert = NSAlert(error: error)
        alert.messageText = title
        alert.runModal()
    }

    private func performStopAndExit() {
        guard !isShuttingDown else { return }
        isShuttingDown = true
        let directOutputName = activeConfig.device.outputDevice
        pipeline?.stop()
        pipeline = nil

        do {
            let restored = try DeviceManager.restoreDirectOutput(named: directOutputName)
            print("[audiofx] Restored direct output to \(restored.name)")
        } catch {
            print("[audiofx] Warning: could not restore direct output: \(error.localizedDescription)")
        }

        levelsWindow?.close()
        levelsWindow = nil
        if let pidPath = ProcessInfo.processInfo.environment["AUDIOFX_PID_FILE"], !pidPath.isEmpty {
            try? FileManager.default.removeItem(atPath: pidPath)
        }
        if let readyPath = ProcessInfo.processInfo.environment["AUDIOFX_READY_FILE"], !readyPath.isEmpty {
            try? FileManager.default.removeItem(atPath: readyPath)
        }
        exit(0)
    }
}
