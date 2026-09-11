import AppKit
import Foundation
import Testing

@testable import audiofx

@Suite("Window dimensions belong to the user", .serialized)
@MainActor
struct AudioFXWindowResizeTests {
    @Test func changingPagesNeverResizesTheWindow() async throws {
        let config = try TOMLParser.parse(contentsOf: "config.toml")
        let catalog = EffectCatalog.runtime()
        let model = AudioFXEditorModel(config: config, catalog: catalog)
        let meter = LevelsMeterView(
            configuration: LevelsWindowConfiguration(
                inputDevice: "Input", outputDevice: "Output", sampleRate: 48_000, configuredBufferFrames: 512
            ))
        let shell = AudioFXEditorShellViewController(model: model, catalog: catalog, levelsView: meter, interactionMode: .preview, onStop: {})
        let viewport = AudioFXWindowViewportController(contentController: shell)
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 700, height: 600), styleMask: [.titled, .resizable, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = viewport
        window.contentMinSize = .zero
        window.orderFront(nil)
        defer { window.close() }
        let navigation = Self.views(in: shell.view).compactMap { $0 as? NSButton }.filter { $0.identifier != nil }
        let headerButtons = Self.views(in: shell.view).compactMap { $0 as? NSButton }.filter { ["Open…", "Save", "Save As…", "Apply", "Stop"].contains($0.title) }
        #expect(headerButtons.count == 5)
        #expect(navigation.contains { $0.identifier?.rawValue == "spectrum-analyzer" })
        for size in [NSSize(width: 700, height: 600), NSSize(width: 360, height: 320), NSSize(width: 1_100, height: 750)] {
            window.setContentSize(size)
            window.contentView?.layoutSubtreeIfNeeded()
            let requestedFrame = window.frame
            #expect(abs((window.contentView?.bounds.width ?? 0) - size.width) < 1)
            #expect(abs((window.contentView?.bounds.height ?? 0) - size.height) < 1)
            for button in headerButtons {
                #expect(button.frame.width >= button.intrinsicContentSize.width, "\(button.title) collapsed at width \(size.width)")
            }
            for button in navigation {
                #expect(button.sendAction(button.action, to: button.target))
                window.contentView?.layoutSubtreeIfNeeded()
                #expect(window.frame == requestedFrame, "\(button.title) changed window dimensions")
                #expect(window.contentMinSize.width <= size.width)
                await Task.yield()
                window.contentView?.layoutSubtreeIfNeeded()
                #expect(window.frame == requestedFrame, "\(button.title) resized the window after layout settled")
            }
        }
    }

    @Test func applicationCoordinatorAllowsNarrowAnalyzerWindow() async throws {
        let config = try TOMLParser.parse(contentsOf: "config.toml")
        let existing = Set(NSApplication.shared.windows.map(ObjectIdentifier.init))
        let coordinator = LevelsWindowCoordinator(
            configuration: LevelsWindowConfiguration(inputDevice: "Input", outputDevice: "Output", sampleRate: 48_000, configuredBufferFrames: 512),
            editorConfiguration: config, configurationURL: nil, editorCallbacks: AudioFXEditorCallbacks(), editorInteractionMode: .preview,
            initialAppliedOutputDeviceUID: nil, onMeteringVisibilityChanged: { _ in }, onFocusedStageChanged: { _ in }, onClose: {}
        )
        coordinator.showWindow()
        defer { coordinator.closeWithoutNotification() }
        let window = try #require(NSApplication.shared.windows.first { !existing.contains(ObjectIdentifier($0)) && $0.title == "audiofx" })
        let content = try #require(window.contentView)
        let button = try #require(Self.views(in: content).compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == "spectrum-analyzer" })
        #expect(button.sendAction(button.action, to: button.target))
        window.setContentSize(NSSize(width: 700, height: 700))
        content.layoutSubtreeIfNeeded()
        #expect(abs(content.bounds.width - 700) < 1)
        #expect(window.contentMinSize == .zero)
        let viewport = try #require(content.subviews.first as? NSScrollView)
        let document = try #require(viewport.documentView)
        window.setContentSize(NSSize(width: 360, height: 320))
        content.layoutSubtreeIfNeeded()
        #expect(abs(content.bounds.width - 360) < 1)
        #expect(abs(content.bounds.height - 320) < 1)
        #expect(viewport.frame.size == content.bounds.size)
        #expect(document.frame.width > 0 && document.frame.height > 0)
        #expect(document.frame.width >= viewport.contentSize.width)
        #expect(document.frame.height >= viewport.contentSize.height)
        let maximumX = max(0, document.frame.width - viewport.contentSize.width)
        let maximumY = max(0, document.frame.height - viewport.contentSize.height)
        #expect(maximumX > 0 && maximumY > 0)
        viewport.contentView.scroll(to: NSPoint(x: maximumX, y: maximumY))
        viewport.reflectScrolledClipView(viewport.contentView)
        #expect(abs(viewport.contentView.bounds.minX - maximumX) < 1)
        #expect(abs(viewport.contentView.bounds.minY - maximumY) < 1)
        viewport.contentView.scroll(to: .zero)
        window.setContentSize(NSSize(width: 700, height: 700))
        content.layoutSubtreeIfNeeded()
        if let capturePath = ProcessInfo.processInfo.environment["AUDIOFX_WINDOW_RESIZE_CAPTURE"] {
            try await Task.sleep(for: .milliseconds(200))
            window.displayIfNeeded()
            let capture = Process()
            capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            capture.arguments = ["-x", "-o", "-l", String(window.windowNumber), capturePath]
            try capture.run()
            capture.waitUntilExit()
            #expect(capture.terminationStatus == 0)
        }
    }

    @Test func analyzerReflowsControlsAndPreservesValues() throws {
        var config = try TOMLParser.parse(contentsOf: "config.toml")
        config.ui.columns = 5
        config.ui.xyGain = 3
        let model = AudioFXEditorModel(config: config)
        let page = AudioFXSpectrumAnalyzerPageViewController(model: model)
        page.loadView()
        page.view.setFrameSize(NSSize(width: 1_300, height: 700))
        page.view.layoutSubtreeIfNeeded()
        let wideRows = Self.controlRows(in: page.view)
        #expect(wideRows.contains { $0.arrangedSubviews.count == 5 })
        let controls = Self.views(in: page.view).compactMap { $0 as? AudioFXParameterControl }
        page.view.setFrameSize(NSSize(width: 520, height: 700))
        page.view.layoutSubtreeIfNeeded()
        let narrowRows = Self.controlRows(in: page.view)
        #expect(narrowRows.allSatisfy { $0.arrangedSubviews.count == 1 })
        let narrowControls = Self.views(in: page.view).compactMap { $0 as? AudioFXParameterControl }
        #expect(narrowControls.map(ObjectIdentifier.init) == controls.map(ObjectIdentifier.init))
        #expect(model.config.ui.xyGain == 3)
        #expect(model.config.ui.columns == 5)
    }

    private static func controlRows(in root: NSView) -> [NSStackView] {
        views(in: root).compactMap { $0 as? NSStackView }.filter {
            $0.orientation == .horizontal && $0.arrangedSubviews.contains { $0 is AudioFXParameterControl }
        }
    }

    private static func views(in root: NSView) -> [NSView] {
        [root] + root.subviews.flatMap { views(in: $0) }
    }
}
