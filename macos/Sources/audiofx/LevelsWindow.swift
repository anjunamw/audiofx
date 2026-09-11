import AppKit
import Foundation

// MARK: - Thread-safe presentation API

/// A small, thread-safe facade around the AppKit levels window.
///
/// Meter/control code can publish snapshots from any non-real-time queue.
/// (The render callback should only update its lock-free meter state.) Updates
/// are coalesced and delivered to AppKit at no more than the configured frame
/// rate, so UI work can never accumulate behind the real-time audio path.
final class NativeLevelsWindow: @unchecked Sendable {
    private var configuration: LevelsWindowConfiguration
    private let initialEditorConfiguration: Config
    private let configurationURL: URL?
    private let editorCallbacks: AudioFXEditorCallbacks
    private let editorInteractionMode: AudioFXEditorInteractionMode
    private let initialAppliedOutputDeviceUID: String?
    private let onClose: @Sendable () -> Void
    private let onMeteringVisibilityChanged: (@Sendable (Bool) -> Void)?
    private let onFocusedStageChanged: (@Sendable (String?) -> Void)?
    private let lock = NSLock()
    private var pendingSnapshot: LevelsWindowSnapshot?
    private var latestSnapshot: LevelsWindowSnapshot?
    private var focusedStageID: String?
    private var pendingEditorConfiguration:
        (
            config: Config,
            sourceURL: URL?,
            markSaved: Bool,
            appliedRoute: Config.DeviceConfig?,
            appliedOutputDeviceUID: String?
        )?
    private var deliveryScheduled = false
    private var lastDeliveryNanoseconds: UInt64 = 0
    private var meteringVisible = false
    private var closed = false

    // AppKit objects are created and accessed exclusively in @MainActor
    // methods. The facade itself remains callable from an audio/control queue.
    nonisolated(unsafe) private var coordinator: LevelsWindowCoordinator?

    init(
        configuration: LevelsWindowConfiguration,
        editorConfiguration: Config,
        configurationURL: URL? = nil,
        editorCallbacks: AudioFXEditorCallbacks = AudioFXEditorCallbacks(),
        editorInteractionMode: AudioFXEditorInteractionMode = .live,
        initialAppliedOutputDeviceUID: String? = nil,
        onMeteringVisibilityChanged: (@Sendable (Bool) -> Void)? = nil,
        onFocusedStageChanged: (@Sendable (String?) -> Void)? = nil,
        onClose: @escaping @Sendable () -> Void
    ) {
        self.configuration = configuration
        initialEditorConfiguration = editorConfiguration
        self.configurationURL = configurationURL
        self.editorCallbacks = editorCallbacks
        self.editorInteractionMode = editorInteractionMode
        self.initialAppliedOutputDeviceUID = initialAppliedOutputDeviceUID
        self.onMeteringVisibilityChanged = onMeteringVisibilityChanged
        self.onFocusedStageChanged = onFocusedStageChanged
        self.onClose = onClose
    }

    /// Compatibility initializer for callers that only need meters. Persistent
    /// editor owners should use the full initializer above so every page starts
    /// from the real document state.
    convenience init(
        configuration: LevelsWindowConfiguration,
        onClose: @escaping @Sendable () -> Void
    ) {
        self.init(
            configuration: configuration,
            editorConfiguration: Config(
                device: Config.DeviceConfig(
                    inputDevice: configuration.inputDevice,
                    outputDevice: configuration.outputDevice,
                    sampleRate: configuration.sampleRate,
                    bitDepth: 24,
                    bufferSize: configuration.configuredBufferFrames,
                    monitorRate: configuration.refreshInterval,
                    peakHoldMs: 1_500
                ),
                preamp: Config.PreampConfig(gainDB: 0),
                eqBands: [],
                effects: [:],
                effectOrder: ["preamp", "eq"]
            ),
            onClose: onClose
        )
    }

    /// Thread-safe visibility signal for the runtime. False means the Levels
    /// page is hidden, minimized, or occluded, so meter taps/snapshot work can
    /// be skipped entirely rather than merely dropping AppKit redraws.
    var wantsMeterUpdates: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !closed && meteringVisible
    }

    /// The stage whose page the shell is currently displaying, for the
    /// controller to re-apply after a pipeline replacement.
    var currentFocusedStageID: String? {
        lock.lock()
        defer { lock.unlock() }
        return focusedStageID
    }

    private func noteFocusedStage(_ stageID: String?) {
        lock.lock()
        let changed = focusedStageID != stageID
        focusedStageID = stageID
        lock.unlock()
        if changed { onFocusedStageChanged?(stageID) }
    }

    func show() {
        DispatchQueue.main.async { @MainActor [weak self] in
            guard let self else { return }
            self.lock.lock()
            let isClosed = self.closed
            let presentationConfiguration = self.configuration
            self.lock.unlock()
            guard !isClosed else { return }
            if self.coordinator == nil {
                let controller = LevelsWindowCoordinator(
                    configuration: presentationConfiguration,
                    editorConfiguration: self.initialEditorConfiguration,
                    configurationURL: self.configurationURL,
                    editorCallbacks: self.editorCallbacks,
                    editorInteractionMode: self.editorInteractionMode,
                    initialAppliedOutputDeviceUID: self.initialAppliedOutputDeviceUID,
                    onMeteringVisibilityChanged: { [weak self] visible in
                        self?.setMeteringVisible(visible)
                    },
                    onFocusedStageChanged: { [weak self] stageID in
                        self?.noteFocusedStage(stageID)
                    },
                    onClose: { [weak self] in self?.windowCloseRequested() }
                )
                self.coordinator = controller
            }
            self.coordinator?.showWindow()
            if let snapshot = self.snapshotForPresentation() {
                self.coordinator?.update(snapshot)
            }
        }
    }

    func publish(_ snapshot: LevelsWindowSnapshot) {
        lock.lock()
        guard !closed else {
            lock.unlock()
            return
        }
        latestSnapshot = snapshot
        guard meteringVisible else {
            pendingSnapshot = nil
            lock.unlock()
            return
        }
        pendingSnapshot = snapshot
        guard !deliveryScheduled else {
            lock.unlock()
            return
        }
        deliveryScheduled = true

        let now = DispatchTime.now().uptimeNanoseconds
        let minimumInterval = UInt64(configuration.refreshInterval * 1_000_000_000)
        let elapsed = now >= lastDeliveryNanoseconds ? now - lastDeliveryNanoseconds : minimumInterval
        let delay = elapsed >= minimumInterval ? UInt64(0) : minimumInterval - elapsed
        lock.unlock()

        DispatchQueue.main.asyncAfter(deadline: .now() + .nanoseconds(Int(delay))) { @MainActor [weak self] in
            self?.deliverLatestSnapshot()
        }
    }

    /// Reconciles editor state after a successful runtime transaction, config
    /// reload, or external document open. Only already-created pages update;
    /// unopened heavy effect pages remain lazy.
    func updateEditorConfiguration(
        _ config: Config,
        sourceURL: URL? = nil,
        markSaved: Bool = false,
        appliedRoute: Config.DeviceConfig? = nil,
        appliedOutputDeviceUID: String? = nil
    ) {
        lock.lock()
        guard !closed else {
            lock.unlock()
            return
        }
        pendingEditorConfiguration = (
            config,
            sourceURL,
            markSaved,
            appliedRoute,
            appliedOutputDeviceUID
        )
        lock.unlock()
        DispatchQueue.main.async { @MainActor [weak self] in
            guard let self else { return }
            self.lock.lock()
            let update = self.pendingEditorConfiguration
            self.pendingEditorConfiguration = nil
            let isClosed = self.closed
            self.lock.unlock()
            guard !isClosed, let update else { return }
            self.coordinator?.updateEditorConfiguration(
                update.config,
                sourceURL: update.sourceURL,
                markSaved: update.markSaved,
                appliedRoute: update.appliedRoute,
                appliedOutputDeviceUID: update.appliedOutputDeviceUID
            )
        }
    }

    /// Updates route/format/buffer labels after a successful pipeline
    /// replacement while preserving the same window, selected tab, and draft.
    func updatePresentationConfiguration(_ configuration: LevelsWindowConfiguration) {
        lock.lock()
        guard !closed else {
            lock.unlock()
            return
        }
        self.configuration = configuration
        lock.unlock()
        DispatchQueue.main.async { @MainActor [weak self] in
            self?.coordinator?.updatePresentationConfiguration(configuration)
        }
    }

    /// Publishes a controller/runtime diagnostic into the editor status bar.
    /// This keeps document reload and transactional rollback failures visible
    /// without exposing AppKit-owned model objects across threads.
    func reportEditorStatus(_ message: String, isError: Bool = false) {
        DispatchQueue.main.async { @MainActor [weak self] in
            guard let self else { return }
            self.coordinator?.reportEditorStatus(message, isError: isError)
        }
    }

    /// Saves through the editor's original document baseline so external-edit
    /// conflict detection is identical to the normal Save command.
    @MainActor
    @discardableResult
    func saveEditorForShutdown(to destination: URL? = nil) throws -> URL {
        guard let coordinator else {
            throw CocoaError(
                .fileNoSuchFile,
                userInfo: [
                    NSLocalizedDescriptionKey: "The audiofx editor is not available"
                ])
        }
        return try coordinator.saveEditorForShutdown(to: destination)
    }

    /// Allows the persistent controller to explicitly suspend/resume meter
    /// production in addition to the shell's automatic page/occlusion signal.
    func setMeteringVisible(_ visible: Bool) {
        lock.lock()
        let changed = meteringVisible != visible
        meteringVisible = visible
        if !visible { pendingSnapshot = nil }
        let shouldDeliver = visible && !closed
        lock.unlock()

        if changed { onMeteringVisibilityChanged?(visible) }
        if shouldDeliver, let snapshot = snapshotForPresentation() {
            DispatchQueue.main.async { @MainActor [weak self] in
                self?.coordinator?.update(snapshot)
            }
        }
    }

    /// Closes the window without firing `onClose`; useful during pipeline
    /// teardown or a config reload.
    func close() {
        lock.lock()
        closed = true
        pendingSnapshot = nil
        latestSnapshot = nil
        meteringVisible = false
        lock.unlock()
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                closeOnMain()
            }
        } else {
            // Keep the facade (and therefore its coordinator) alive until the
            // close reaches AppKit. Config reload immediately releases the
            // pipeline's last reference after calling this method.
            DispatchQueue.main.async { @MainActor [self] in
                closeOnMain()
            }
        }
    }

    /// Starts AppKit's event loop for command-line monitor mode. Signal dispatch
    /// sources scheduled on the main queue continue to work inside this loop.
    static func runApplicationEventLoop() {
        precondition(Thread.isMainThread, "AppKit's event loop must run on the main thread")
        MainActor.assumeIsolated {
            LevelsApplication.prepare()
            NSApplication.shared.run()
        }
    }

    @MainActor
    private func deliverLatestSnapshot() {
        lock.lock()
        let snapshot = pendingSnapshot
        pendingSnapshot = nil
        deliveryScheduled = false
        lastDeliveryNanoseconds = DispatchTime.now().uptimeNanoseconds
        let isClosed = closed
        lock.unlock()

        guard !isClosed, let snapshot else { return }
        coordinator?.update(snapshot)
    }

    private func windowCloseRequested() {
        lock.lock()
        let shouldNotify = !closed
        lock.unlock()
        if shouldNotify { onClose() }
    }

    private func snapshotForPresentation() -> LevelsWindowSnapshot? {
        lock.lock()
        defer { lock.unlock() }
        return latestSnapshot
    }

    @MainActor
    private func closeOnMain() {
        coordinator?.closeWithoutNotification()
        coordinator = nil
    }
}
