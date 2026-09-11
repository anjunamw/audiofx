import AppKit
import Foundation

// MARK: - AppKit lifecycle

@MainActor
enum LevelsApplication {
    private static var prepared = false

    static func prepare() {
        guard !prepared else { return }
        prepared = true

        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        app.appearance = NSAppearance(named: .darkAqua)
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
            artwork.size.width > 0, artwork.size.height > 0
        else { return }
        let side = max(artwork.size.width, artwork.size.height)
        let background = backgroundColor(of: artwork)
        let canvas = NSImage(size: NSSize(width: side, height: side), flipped: false) { bounds in
            background.setFill()
            bounds.fill()
            artwork.draw(
                in: NSRect(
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
            let corner = bitmap.colorAt(x: 0, y: 0)
        else {
            return AudioFXPalette.background
        }
        return corner
    }
}

@MainActor
final class LevelsWindowCoordinator: NSObject, NSWindowDelegate, NSApplicationDelegate {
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
        window.contentViewController = AudioFXWindowViewportController(contentController: shellController)
        window.contentMinSize = .zero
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
