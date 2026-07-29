import AppKit
import Foundation

// MARK: - Native levels window data contract

/// Immutable configuration displayed above the live meters.
///
/// `hardwareBufferFrames` should be the value read back from CoreAudio after
/// device negotiation. Keeping it separate from `configuredBufferFrames`
/// makes a mismatch visible without coupling the UI to device setup.
struct LevelsWindowConfiguration: Sendable {
    let inputDevice: String
    let outputDevice: String
    let sampleRate: Double
    let configuredBufferFrames: UInt32
    let hardwareBufferFrames: UInt32?
    let channelCount: UInt32
    let refreshInterval: TimeInterval

    init(
        inputDevice: String,
        outputDevice: String,
        sampleRate: Double,
        configuredBufferFrames: UInt32,
        hardwareBufferFrames: UInt32? = nil,
        channelCount: UInt32 = 2,
        refreshInterval: TimeInterval = 0.05
    ) {
        self.inputDevice = inputDevice
        self.outputDevice = outputDevice
        self.sampleRate = sampleRate
        self.configuredBufferFrames = configuredBufferFrames
        self.hardwareBufferFrames = hardwareBufferFrames
        self.channelCount = channelCount
        // Faster redraws are visually wasted for these slow-moving RMS meters.
        // The clamp also prevents a malformed config from creating a hot loop.
        self.refreshInterval = min(max(refreshInterval, 1.0 / 30.0), 1.0)
    }
}

enum LevelsChangeKind: Sendable {
    case none
    case delta
    case gainReduction
    case automaticGain
}

struct LevelsBandSnapshot: Sendable {
    let label: String
    let inputDB: Float?
    let thresholdDB: Float
    let thresholdWasClamped: Bool
    let gainReductionDB: Float?
}

struct LevelsRowSnapshot: Sendable {
    let name: String
    /// Stable stage identity for page-level consumers: "input", "output",
    /// "preamp", "eq", an effect instance ID, or "pregain:<instance>".
    let stageID: String?
    let rmsDB: Float?
    let peakDB: Float?
    let changeKind: LevelsChangeKind
    let changeDB: Float?
    let gainReductionDB: Float?
    let clipCount: Int?
    let bands: [LevelsBandSnapshot]

    init(
        name: String,
        stageID: String? = nil,
        rmsDB: Float?,
        peakDB: Float?,
        changeKind: LevelsChangeKind = .delta,
        changeDB: Float? = nil,
        gainReductionDB: Float? = nil,
        clipCount: Int? = nil,
        bands: [LevelsBandSnapshot] = []
    ) {
        self.name = name
        self.stageID = stageID
        self.rmsDB = rmsDB
        self.peakDB = peakDB
        self.changeKind = changeKind
        self.changeDB = changeDB
        self.gainReductionDB = gainReductionDB
        self.clipCount = clipCount
        self.bands = bands
    }
}

/// Pre/post spectrum of the focused stage, in display bins aligned with
/// `AudioFXSpectrumAnalyzer.displayBinFrequencies`.
struct LevelsSpectrumSnapshot: Sendable {
    let stageID: String
    let preBinsDB: [Float]?
    let postBinsDB: [Float]
    let binFrequencies: [Double]
}

struct LevelsWindowSnapshot: Sendable {
    let rows: [LevelsRowSnapshot]
    let netChainDB: Float?
    let sessionPeakDB: Float?
    let clipCount: Int
    let bufferFillFrames: Int
    let bufferTargetFrames: Int
    let underrunFrames: Int
    let overrunFrames: Int
    let driftCorrectionFrames: Int
    let uptime: TimeInterval
    let focusedStageID: String?
    let spectrum: LevelsSpectrumSnapshot?

    init(
        rows: [LevelsRowSnapshot],
        netChainDB: Float?,
        sessionPeakDB: Float?,
        clipCount: Int,
        bufferFillFrames: Int,
        bufferTargetFrames: Int,
        underrunFrames: Int,
        overrunFrames: Int,
        driftCorrectionFrames: Int,
        uptime: TimeInterval,
        focusedStageID: String? = nil,
        spectrum: LevelsSpectrumSnapshot? = nil
    ) {
        self.rows = rows
        self.netChainDB = netChainDB
        self.sessionPeakDB = sessionPeakDB
        self.clipCount = clipCount
        self.bufferFillFrames = bufferFillFrames
        self.bufferTargetFrames = bufferTargetFrames
        self.underrunFrames = underrunFrames
        self.overrunFrames = overrunFrames
        self.driftCorrectionFrames = driftCorrectionFrames
        self.uptime = uptime
        self.focusedStageID = focusedStageID
        self.spectrum = spectrum
    }
}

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
    private var pendingEditorConfiguration: (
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
            throw CocoaError(.fileNoSuchFile, userInfo: [
                NSLocalizedDescriptionKey: "The audiofx editor is not available",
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

// MARK: - AppKit lifecycle

@MainActor
private enum LevelsApplication {
    private static var prepared = false

    static func prepare() {
        guard !prepared else { return }
        prepared = true

        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        installDockIcon(app)

        let mainMenu = NSMenu()
        let applicationItem = NSMenuItem()
        mainMenu.addItem(applicationItem)

        let applicationMenu = NSMenu()
        applicationMenu.addItem(withTitle: "About audiofx", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        applicationMenu.addItem(.separator())
        applicationMenu.addItem(withTitle: "Quit audiofx", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        applicationItem.submenu = applicationMenu
        app.mainMenu = mainMenu
    }

    /// The bare SwiftPM executable has no app bundle, so macOS gives it the
    /// generic exec Dock tile. Install the bundled artwork instead, centered
    /// on a square canvas filled with the artwork's own background color so
    /// the non-square source keeps its full framing. A bundled launch skips
    /// this: `CFBundleIconFile` already supplies the same artwork, and
    /// replacing the Dock tile while the LaunchServices zoom animation is in
    /// flight destabilizes the animation's cleanup.
    private static func installDockIcon(_ app: NSApplication) {
        guard !AudioFXResources.isBundledApp else { return }
        guard let url = AudioFXResources.url(forResource: "AppIcon", withExtension: "png"),
              let artwork = NSImage(contentsOf: url),
              artwork.size.width > 0, artwork.size.height > 0 else { return }
        let side = max(artwork.size.width, artwork.size.height)
        let background = backgroundColor(of: artwork)
        let canvas = NSImage(size: NSSize(width: side, height: side), flipped: false) { bounds in
            background.setFill()
            bounds.fill()
            artwork.draw(in: NSRect(
                x: (side - artwork.size.width) / 2,
                y: (side - artwork.size.height) / 2,
                width: artwork.size.width,
                height: artwork.size.height
            ))
            return true
        }
        app.applicationIconImage = canvas
    }

    private static func backgroundColor(of image: NSImage) -> NSColor {
        guard let tiff = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff),
              let corner = bitmap.colorAt(x: 0, y: 0) else {
            return AudioFXPalette.background
        }
        return corner
    }
}

@MainActor
private final class LevelsWindowCoordinator: NSObject, NSWindowDelegate, NSApplicationDelegate {
    private let window: NSWindow
    private let meterView: LevelsMeterView
    private let editorModel: AudioFXEditorModel
    private let shellController: AudioFXEditorShellViewController
    private let onClose: () -> Void
    private var suppressCloseNotification = false

    init(
        configuration: LevelsWindowConfiguration,
        editorConfiguration: Config,
        configurationURL: URL?,
        editorCallbacks: AudioFXEditorCallbacks,
        editorInteractionMode: AudioFXEditorInteractionMode,
        initialAppliedOutputDeviceUID: String?,
        onMeteringVisibilityChanged: @escaping (Bool) -> Void,
        onFocusedStageChanged: @escaping (String?) -> Void,
        onClose: @escaping () -> Void
    ) {
        self.onClose = onClose
        meterView = LevelsMeterView(configuration: configuration)
        let catalog = EffectCatalog.runtime()
        editorModel = AudioFXEditorModel(
            config: editorConfiguration,
            sourceURL: configurationURL,
            catalog: catalog,
            initialAppliedOutputDeviceUID: initialAppliedOutputDeviceUID,
            callbacks: editorCallbacks
        )
        shellController = AudioFXEditorShellViewController(
            model: editorModel,
            catalog: catalog,
            levelsView: meterView,
            interactionMode: editorInteractionMode,
            onStop: onClose
        )

        let visibleFrame = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1_440, height: 900)
        let availableSize = NSSize(
            width: max(1, visibleFrame.width - 48),
            height: max(1, visibleFrame.height - 48)
        )
        let initialSize = NSSize(
            width: min(1_260, availableSize.width),
            height: min(840, availableSize.height)
        )
        let minimumSize = NSSize(
            width: min(860, availableSize.width),
            height: min(600, availableSize.height)
        )
        window = NSWindow(
            contentRect: NSRect(origin: .zero, size: initialSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        super.init()

        // ARC owns this window through the coordinator. The AppKit default
        // (release-when-closed) adds a second release on close, which
        // surfaces later as an over-release during autorelease-pool drain.
        window.isReleasedWhenClosed = false
        shellController.onMeteringVisibilityChanged = onMeteringVisibilityChanged
        shellController.onFocusedStageChanged = onFocusedStageChanged
        window.title = "audiofx"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.backgroundColor = AudioFXPalette.background
        window.contentViewController = shellController
        window.contentMinSize = minimumSize
        window.setContentSize(initialSize)
        window.collectionBehavior = [.fullScreenPrimary]
        window.delegate = self
        window.center()
    }

    func showWindow() {
        LevelsApplication.prepare()
        // A persistent app controller owns the application delegate when one
        // is installed. Standalone `ffx levels` falls back to this coordinator
        // so Cmd-Q still takes the graceful stop path.
        if NSApplication.shared.delegate == nil {
            NSApplication.shared.delegate = self
        }
        window.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
        shellController.refreshMeterVisibility()
    }

    func update(_ snapshot: LevelsWindowSnapshot) {
        shellController.updateMeters(snapshot)
    }

    func updateEditorConfiguration(
        _ config: Config,
        sourceURL: URL?,
        markSaved: Bool,
        appliedRoute: Config.DeviceConfig?,
        appliedOutputDeviceUID: String?
    ) {
        editorModel.replace(
            config: config,
            sourceURL: sourceURL,
            markSaved: markSaved,
            appliedRoute: appliedRoute,
            appliedOutputDeviceUID: appliedOutputDeviceUID
        )
    }

    func updatePresentationConfiguration(_ configuration: LevelsWindowConfiguration) {
        meterView.updateConfiguration(configuration)
    }

    func reportEditorStatus(_ message: String, isError: Bool) {
        editorModel.setStatus(message, isError: isError)
    }

    @discardableResult
    func saveEditorForShutdown(to destination: URL?) throws -> URL {
        try editorModel.saveForShutdown(to: destination)
    }

    func closeWithoutNotification() {
        suppressCloseNotification = true
        if (NSApplication.shared.delegate as AnyObject?) === self {
            NSApplication.shared.delegate = nil
        }
        window.close()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if suppressCloseNotification { return true }
        onClose()
        return false
    }

    func windowDidMiniaturize(_ notification: Notification) {
        shellController.refreshMeterVisibility()
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        shellController.refreshMeterVisibility()
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        shellController.refreshMeterVisibility()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        shellController.refreshMeterVisibility()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Cmd-Q and the application menu take the same graceful path as the
        // window close button: stop taps/HAL first, then the owner exits.
        onClose()
        return .terminateCancel
    }
}

// MARK: - Meter canvas

@MainActor
final class LevelsMeterView: NSView {
    private var configuration: LevelsWindowConfiguration
    private var snapshot: LevelsWindowSnapshot?

    private let titleFont = NSFont.monospacedSystemFont(ofSize: 17, weight: .bold)
    private let routeFont = NSFont.systemFont(ofSize: 13, weight: .medium)
    private let headerFont = NSFont.systemFont(ofSize: 10, weight: .semibold)
    private let nameFont = NSFont.systemFont(ofSize: 12.5, weight: .medium)
    private let valueFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
    private let smallFont = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
    private let meterGradient = NSGradient(colors: [
        AudioFXPalette.teal,
        AudioFXPalette.yellow,
        AudioFXPalette.coral,
    ])!

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    init(configuration: LevelsWindowConfiguration) {
        self.configuration = configuration
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = LevelsPalette.background.cgColor
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("audiofx live levels")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(_ snapshot: LevelsWindowSnapshot) {
        self.snapshot = snapshot
        setAccessibilityValue(accessibilitySummary(snapshot))
        needsDisplay = true
    }

    func updateConfiguration(_ configuration: LevelsWindowConfiguration) {
        self.configuration = configuration
        needsDisplay = true
    }

    func preferredContentHeight(for snapshot: LevelsWindowSnapshot) -> CGFloat {
        let bandCount = snapshot.rows.reduce(into: 0) { $0 += $1.bands.count }
        return 282 + CGFloat(snapshot.rows.count * 49 + bandCount * 32)
            + max(0, summaryHeight(for: bounds.width) - 58)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        LevelsPalette.background.setFill()
        dirtyRect.fill()

        let width = bounds.width
        guard width > 200 else { return }
        drawHeader(width: width)

        guard let snapshot else {
            drawText(
                "Waiting for audio meter data…",
                in: NSRect(x: 28, y: 180, width: width - 56, height: 30),
                font: routeFont,
                color: LevelsPalette.secondaryText
            )
            return
        }

        drawMeters(snapshot, width: width)
    }

    private func drawHeader(width: CGFloat) {
        let headerRect = NSRect(x: 0, y: 0, width: width, height: 132)
        LevelsPalette.header.setFill()
        headerRect.fill()

        let dotRect = NSRect(x: 25, y: 36, width: 9, height: 9)
        LevelsPalette.good.setFill()
        NSBezierPath(ovalIn: dotRect).fill()

        drawText(
            "AUDIOFX  /  LEVELS",
            in: NSRect(x: 44, y: 28, width: 300, height: 25),
            font: titleFont,
            color: LevelsPalette.primaryText
        )

        drawText(
            configuration.inputDevice + "   →   " + configuration.outputDevice,
            in: NSRect(x: 25, y: 63, width: max(260, width - 50), height: 20),
            font: routeFont,
            color: LevelsPalette.secondaryText
        )

        var chipX: CGFloat = 25
        chipX = drawChip(sampleRateText(), x: chipX, y: 94, color: LevelsPalette.accent)
        chipX = drawChip("\(configuration.channelCount) CHANNEL", x: chipX, y: 94, color: LevelsPalette.secondaryText)

        let actualFrames = configuration.hardwareBufferFrames ?? configuration.configuredBufferFrames
        let durationMS = configuration.sampleRate > 0
            ? Double(actualFrames) / configuration.sampleRate * 1_000
            : 0
        chipX = drawChip(
            "BUFFER \(actualFrames) FRAMES  ·  " + String(format: "%.2f MS", durationMS),
            x: chipX,
            y: 94,
            color: LevelsPalette.secondaryText
        )

        if let actual = configuration.hardwareBufferFrames,
           actual != configuration.configuredBufferFrames {
            _ = drawChip(
                "CONFIG \(configuration.configuredBufferFrames) ≠ HAL \(actual)",
                x: chipX,
                y: 94,
                color: LevelsPalette.warning
            )
        }

        LevelsPalette.separator.setFill()
        NSRect(x: 0, y: 131, width: width, height: 1).fill()
    }

    private func drawMeters(_ snapshot: LevelsWindowSnapshot, width: CGFloat) {
        let columns = MeterColumns(width: width)
        var y: CGFloat = 145

        drawColumnHeader("STAGE", x: columns.nameX, width: columns.nameWidth, y: y)
        drawColumnHeader("RMS LEVEL", x: columns.meterX, width: columns.meterWidth, y: y)
        drawColumnHeader("RMS DB", x: columns.rmsX, width: columns.rmsWidth, y: y, alignment: .right)
        drawColumnHeader("CHANGE", x: columns.changeX, width: columns.changeWidth, y: y, alignment: .right)
        drawColumnHeader("PEAK", x: columns.peakX, width: columns.peakWidth, y: y, alignment: .right)
        drawColumnHeader("GAIN REDUCTION", x: columns.reductionX, width: columns.reductionWidth, y: y)
        drawColumnHeader("CLIPS", x: columns.clipX, width: columns.clipWidth, y: y, alignment: .right)
        y += 25

        for (index, row) in snapshot.rows.enumerated() {
            let rowRect = NSRect(x: 14, y: y, width: width - 28, height: 47)
            if index.isMultiple(of: 2) {
                LevelsPalette.alternateRow.setFill()
                NSBezierPath(roundedRect: rowRect, xRadius: 7, yRadius: 7).fill()
            }

            drawText(
                AudioFXDisplayFormatter.stageName(row.name),
                in: NSRect(x: columns.nameX, y: y + 14, width: columns.nameWidth, height: 19),
                font: nameFont,
                color: index == snapshot.rows.count - 1 ? LevelsPalette.accent : LevelsPalette.primaryText,
                truncating: true
            )

            drawLevelBar(row: row, rect: NSRect(x: columns.meterX, y: y + 14, width: columns.meterWidth, height: 17))
            drawDB(row.rmsDB, x: columns.rmsX, width: columns.rmsWidth, y: y + 13, color: rmsColor(row.rmsDB))
            drawChange(row, x: columns.changeX, width: columns.changeWidth, y: y + 13)
            drawDB(row.peakDB, x: columns.peakX, width: columns.peakWidth, y: y + 13, color: peakColor(row.peakDB))
            drawReductionBar(row.gainReductionDB, rect: NSRect(x: columns.reductionX, y: y + 15, width: columns.reductionWidth, height: 14))
            drawClips(row.clipCount, x: columns.clipX, width: columns.clipWidth, y: y + 13)
            y += 49

            for band in row.bands {
                drawBandRow(band, columns: columns, y: y)
                y += 32
            }
        }

        drawRulers(columns: columns, y: y + 2)
        y += 34
        drawSummary(snapshot, width: width, y: y)
    }

    private func drawBandRow(_ band: LevelsBandSnapshot, columns: MeterColumns, y: CGFloat) {
        let guideX = columns.nameX + 7
        LevelsPalette.separator.setFill()
        NSRect(x: guideX, y: y - 3, width: 1, height: 27).fill()

        drawText(
            band.label,
            in: NSRect(x: guideX + 12, y: y + 3, width: columns.nameWidth - 19, height: 17),
            font: smallFont,
            color: LevelsPalette.secondaryText,
            truncating: true
        )

        let inputText = "IN " + dbText(band.inputDB)
        drawText(inputText, in: NSRect(x: columns.meterX, y: y + 3, width: columns.meterWidth * 0.42, height: 17), font: smallFont, color: LevelsPalette.secondaryText)

        let thresholdText = "THR " + String(format: "%+.1f", band.thresholdDB) + (band.thresholdWasClamped ? " ⚠" : "")
        drawText(
            thresholdText,
            in: NSRect(x: columns.meterX + columns.meterWidth * 0.43, y: y + 3, width: columns.meterWidth * 0.55, height: 17),
            font: smallFont,
            color: band.thresholdWasClamped ? LevelsPalette.warning : LevelsPalette.secondaryText,
            alignment: .right
        )

        let reduction = band.gainReductionDB
        drawText(
            "GR " + dbText(reduction),
            in: NSRect(x: columns.changeX, y: y + 3, width: columns.peakX + columns.peakWidth - columns.changeX, height: 17),
            font: smallFont,
            color: changeColor(reduction),
            alignment: .right
        )
        drawReductionBar(reduction, rect: NSRect(x: columns.reductionX, y: y + 5, width: columns.reductionWidth, height: 11))
    }

    private func drawLevelBar(row: LevelsRowSnapshot, rect: NSRect) {
        let path = NSBezierPath(roundedRect: rect, xRadius: rect.height / 2, yRadius: rect.height / 2)
        LevelsPalette.meterTrack.setFill()
        path.fill()

        if let rmsDB = finiteDB(row.rmsDB) {
            let proportion = levelProportion(rmsDB)
            if proportion > 0 {
                let fillRect = NSRect(x: rect.minX, y: rect.minY, width: max(rect.height, rect.width * proportion), height: rect.height)
                NSGraphicsContext.saveGraphicsState()
                path.addClip()
                NSBezierPath(rect: fillRect).addClip()
                // Keep colors tied to absolute dB position. Drawing a complete
                // gradient inside only the filled width would make every RMS
                // value terminate in red, even a quiet -40 dB signal.
                meterGradient.draw(in: rect, angle: 0)
                NSGraphicsContext.restoreGraphicsState()
            }
        }

        if let peakDB = finiteDB(row.peakDB) {
            let peakX = rect.minX + rect.width * levelProportion(peakDB)
            LevelsPalette.peakMarker.setFill()
            NSRect(x: min(max(peakX - 1, rect.minX), rect.maxX - 2), y: rect.minY - 2, width: 2, height: rect.height + 4).fill()
        }
    }

    private func drawReductionBar(_ reductionDB: Float?, rect: NSRect) {
        let path = NSBezierPath(roundedRect: rect, xRadius: rect.height / 2, yRadius: rect.height / 2)
        LevelsPalette.meterTrack.setFill()
        path.fill()

        guard let reductionDB, reductionDB.isFinite else { return }
        let amount = CGFloat(min(max(-reductionDB, 0), 12) / 12)
        guard amount > 0 else { return }
        let fillRect = NSRect(x: rect.maxX - rect.width * amount, y: rect.minY, width: rect.width * amount, height: rect.height)
        NSGraphicsContext.saveGraphicsState()
        path.addClip()
        LevelsPalette.reduction.setFill()
        fillRect.fill()
        NSGraphicsContext.restoreGraphicsState()
    }

    private func drawChange(_ row: LevelsRowSnapshot, x: CGFloat, width: CGFloat, y: CGFloat) {
        if row.changeKind == .none {
            drawText("Δ —", in: NSRect(x: x, y: y, width: width, height: 19), font: valueFont, color: LevelsPalette.mutedText, alignment: .right)
            return
        }
        let prefix: String
        switch row.changeKind {
        case .none: prefix = "Δ"
        case .delta: prefix = "Δ"
        case .gainReduction: prefix = "GR"
        case .automaticGain: prefix = "AG"
        }
        let text = prefix + " " + dbText(row.changeDB)
        drawText(text, in: NSRect(x: x, y: y, width: width, height: 19), font: valueFont, color: changeColor(row.changeDB), alignment: .right)
    }

    private func drawDB(_ value: Float?, x: CGFloat, width: CGFloat, y: CGFloat, color: NSColor) {
        drawText(dbText(value), in: NSRect(x: x, y: y, width: width, height: 19), font: valueFont, color: color, alignment: .right)
    }

    private func drawClips(_ value: Int?, x: CGFloat, width: CGFloat, y: CGFloat) {
        let count = max(0, value ?? 0)
        let text = count > 9_999_999 ? "9.9M+" : count.formatted()
        drawText(
            value == nil ? "—" : text,
            in: NSRect(x: x, y: y, width: width, height: 19),
            font: valueFont,
            color: count > 0 ? LevelsPalette.danger : LevelsPalette.secondaryText,
            alignment: .right
        )
    }

    private func drawRulers(columns: MeterColumns, y: CGFloat) {
        drawScale(labels: [(-60, "−60"), (-40, "−40"), (-20, "−20"), (-6, "−6"), (0, "0")], min: -60, max: 0, rect: NSRect(x: columns.meterX, y: y, width: columns.meterWidth, height: 18))
        drawScale(labels: [(-12, "−12"), (-6, "−6"), (-3, "−3"), (0, "0")], min: -12, max: 0, rect: NSRect(x: columns.reductionX, y: y, width: columns.reductionWidth, height: 18))
    }

    private func drawScale(labels: [(Float, String)], min minimum: Float, max maximum: Float, rect: NSRect) {
        LevelsPalette.separator.setFill()
        NSRect(x: rect.minX, y: rect.minY + 2, width: rect.width, height: 1).fill()
        for (value, label) in labels {
            let t = CGFloat((value - minimum) / (maximum - minimum))
            let x = rect.minX + rect.width * t
            NSRect(x: x, y: rect.minY, width: 1, height: 5).fill()
            let labelWidth: CGFloat = 32
            drawText(
                label,
                in: NSRect(x: min(max(x - labelWidth / 2, rect.minX), rect.maxX - labelWidth), y: rect.minY + 6, width: labelWidth, height: 13),
                font: NSFont.monospacedDigitSystemFont(ofSize: 8.5, weight: .regular),
                color: LevelsPalette.mutedText,
                alignment: .center
            )
        }
    }

    private func drawSummary(_ snapshot: LevelsWindowSnapshot, width: CGFloat, y: CGFloat) {
        let height = summaryHeight(for: width)
        let rect = NSRect(x: 14, y: y, width: width - 28, height: height)
        LevelsPalette.header.setFill()
        NSBezierPath(roundedRect: rect, xRadius: 9, yRadius: 9).fill()

        let items: [(String, String, NSColor)] = [
            ("NET CHAIN", dbText(snapshot.netChainDB), changeColor(snapshot.netChainDB)),
            ("SESSION PEAK", dbText(snapshot.sessionPeakDB), peakColor(snapshot.sessionPeakDB)),
            ("CLIPS", snapshot.clipCount.formatted(), snapshot.clipCount > 0 ? LevelsPalette.danger : LevelsPalette.good),
            ("FIFO", "\(compactFrameCount(snapshot.bufferFillFrames)) / \(compactFrameCount(snapshot.bufferTargetFrames))", fifoColor(snapshot)),
            ("XRUN FRAMES", "U \(compactFrameCount(snapshot.underrunFrames)) · O \(compactFrameCount(snapshot.overrunFrames))", (snapshot.underrunFrames + snapshot.overrunFrames) > 0 ? LevelsPalette.danger : LevelsPalette.good),
            ("DRIFT", "\(snapshot.driftCorrectionFrames >= 0 ? "+" : "")\(compactFrameCount(snapshot.driftCorrectionFrames)) fr", LevelsPalette.secondaryText),
            ("UPTIME", uptimeText(snapshot.uptime), LevelsPalette.primaryText),
        ]

        let groups: [[(String, String, NSColor)]]
        if height > 58 {
            groups = [Array(items.prefix(4)), Array(items.dropFirst(4))]
        } else {
            groups = [items]
        }
        let rowHeight: CGFloat = 58
        for (rowIndex, group) in groups.enumerated() {
            let rowY = rect.minY + CGFloat(rowIndex) * rowHeight
            if rowIndex > 0 {
                LevelsPalette.separator.setFill()
                NSRect(x: rect.minX + 12, y: rowY, width: rect.width - 24, height: 1).fill()
            }
            let itemWidth = rect.width / CGFloat(group.count)
            for (index, item) in group.enumerated() {
                let itemX = rect.minX + CGFloat(index) * itemWidth
                if index > 0 {
                    LevelsPalette.separator.setFill()
                    NSRect(x: itemX, y: rowY + 11, width: 1, height: rowHeight - 22).fill()
                }
                drawText(item.0, in: NSRect(x: itemX + 15, y: rowY + 10, width: itemWidth - 30, height: 13), font: headerFont, color: LevelsPalette.mutedText, truncating: true)
                drawText(item.1, in: NSRect(x: itemX + 15, y: rowY + 28, width: itemWidth - 30, height: 20), font: valueFont, color: item.2, truncating: true)
            }
        }
    }

    private func drawColumnHeader(_ text: String, x: CGFloat, width: CGFloat, y: CGFloat, alignment: NSTextAlignment = .left) {
        drawText(text, in: NSRect(x: x, y: y, width: width, height: 15), font: headerFont, color: LevelsPalette.mutedText, alignment: alignment)
    }

    @discardableResult
    private func drawChip(_ text: String, x: CGFloat, y: CGFloat, color: NSColor) -> CGFloat {
        let textSize = (text as NSString).size(withAttributes: [.font: headerFont])
        let width = ceil(textSize.width) + 18
        let rect = NSRect(x: x, y: y, width: width, height: 23)
        color.withAlphaComponent(0.10).setFill()
        NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6).fill()
        drawText(text, in: NSRect(x: x + 9, y: y + 5, width: width - 18, height: 13), font: headerFont, color: color)
        return rect.maxX + 8
    }

    private func drawText(
        _ text: String,
        in rect: NSRect,
        font: NSFont,
        color: NSColor,
        alignment: NSTextAlignment = .left,
        truncating: Bool = false
    ) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = alignment
        paragraph.lineBreakMode = truncating ? .byTruncatingTail : .byClipping
        (text as NSString).draw(
            in: rect,
            withAttributes: [
                .font: font,
                .foregroundColor: color,
                .paragraphStyle: paragraph,
            ]
        )
    }

    private func sampleRateText() -> String {
        if configuration.sampleRate >= 1_000 {
            let kHz = configuration.sampleRate / 1_000
            return kHz.rounded() == kHz ? String(format: "%.0f KHZ", kHz) : String(format: "%.1f KHZ", kHz)
        }
        return String(format: "%.0f HZ", configuration.sampleRate)
    }

    private func dbText(_ value: Float?) -> String {
        guard let value = finiteDB(value), value > -99 else { return "−∞" }
        return String(format: "%+.1f dB", value)
    }

    private func finiteDB(_ value: Float?) -> Float? {
        guard let value, value.isFinite else { return nil }
        return value
    }

    private func levelProportion(_ db: Float) -> CGFloat {
        CGFloat(min(max((db + 60) / 60, 0), 1))
    }

    private func rmsColor(_ value: Float?) -> NSColor {
        guard let value else { return LevelsPalette.mutedText }
        if value > -6 { return LevelsPalette.danger }
        if value > -12 { return LevelsPalette.warning }
        return LevelsPalette.good
    }

    private func peakColor(_ value: Float?) -> NSColor {
        guard let value else { return LevelsPalette.mutedText }
        if value > -3 { return LevelsPalette.danger }
        if value > -6 { return LevelsPalette.warning }
        return LevelsPalette.good
    }

    private func changeColor(_ value: Float?) -> NSColor {
        guard let value else { return LevelsPalette.mutedText }
        if abs(value) < 0.05 { return LevelsPalette.secondaryText }
        if value <= -6 { return LevelsPalette.danger }
        if value < 0 { return LevelsPalette.warning }
        return LevelsPalette.good
    }

    private func fifoColor(_ snapshot: LevelsWindowSnapshot) -> NSColor {
        guard snapshot.bufferTargetFrames > 0 else { return LevelsPalette.mutedText }
        let ratio = Double(snapshot.bufferFillFrames) / Double(snapshot.bufferTargetFrames)
        return (0.4...2.0).contains(ratio) ? LevelsPalette.good : LevelsPalette.warning
    }

    private func uptimeText(_ interval: TimeInterval) -> String {
        let seconds = max(0, Int(interval))
        return String(format: "%02d:%02d:%02d", seconds / 3_600, (seconds % 3_600) / 60, seconds % 60)
    }

    private func summaryHeight(for width: CGFloat) -> CGFloat {
        width < 1_100 ? 116 : 58
    }

    private func compactFrameCount(_ value: Int) -> String {
        let magnitude = Double(value.magnitude)
        let sign = value < 0 ? "−" : ""
        if magnitude >= 1_000_000 {
            return sign + String(format: "%.1fM", magnitude / 1_000_000)
        }
        if magnitude >= 1_000 {
            return sign + String(format: "%.1fk", magnitude / 1_000)
        }
        return sign + String(Int(magnitude))
    }

    private func accessibilitySummary(_ snapshot: LevelsWindowSnapshot) -> String {
        let output = snapshot.rows.last
        return "Output RMS \(dbText(output?.rmsDB)), peak \(dbText(output?.peakDB)), \(snapshot.clipCount) clips, \(snapshot.underrunFrames) underrun frames, \(snapshot.overrunFrames) overrun frames, uptime \(uptimeText(snapshot.uptime))"
    }
}

private struct MeterColumns {
    let nameX: CGFloat
    let nameWidth: CGFloat
    let meterX: CGFloat
    let meterWidth: CGFloat
    let rmsX: CGFloat
    let rmsWidth: CGFloat
    let changeX: CGFloat
    let changeWidth: CGFloat
    let peakX: CGFloat
    let peakWidth: CGFloat
    let reductionX: CGFloat
    let reductionWidth: CGFloat
    let clipX: CGFloat
    let clipWidth: CGFloat

    init(width: CGFloat) {
        let margin: CGFloat = 25
        let gap: CGFloat = 12
        nameX = margin
        nameWidth = min(max(width * 0.16, 145), 195)
        rmsWidth = 72
        changeWidth = 84
        peakWidth = 72
        clipWidth = 62
        reductionWidth = min(max(width * 0.14, 115), 180)

        meterX = nameX + nameWidth + gap
        let fixed = margin * 2 + nameWidth + rmsWidth + changeWidth + peakWidth + reductionWidth + clipWidth + gap * 6
        meterWidth = max(100, width - fixed)
        rmsX = meterX + meterWidth + gap
        changeX = rmsX + rmsWidth + gap
        peakX = changeX + changeWidth + gap
        reductionX = peakX + peakWidth + gap
        clipX = reductionX + reductionWidth + gap
    }
}

private enum LevelsPalette {
    static let background = AudioFXPalette.background
    static let header = AudioFXPalette.recessedSurface
    static let alternateRow = AudioFXPalette.raisedSurface.withAlphaComponent(0.72)
    static let meterTrack = AudioFXPalette.recessedSurface
    static let separator = AudioFXPalette.border
    static let primaryText = AudioFXPalette.primaryText
    static let secondaryText = AudioFXPalette.secondaryText
    static let mutedText = AudioFXPalette.mutedText
    static let accent = AudioFXPalette.teal
    static let good = AudioFXPalette.teal
    static let warning = AudioFXPalette.yellow
    static let danger = AudioFXPalette.coral
    static let reduction = AudioFXPalette.yellow
    static let peakMarker = AudioFXPalette.offWhite
}
