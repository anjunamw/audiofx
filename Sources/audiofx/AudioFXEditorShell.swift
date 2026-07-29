import AppKit
import Foundation
import UniformTypeIdentifiers

@MainActor
protocol AudioFXEditorPage: AnyObject {
    func updateFromModel()
}

/// A page that consumes live meter snapshots while displayed. `focusStageID`
/// names the pipeline stage whose pre/post spectrum the runtime computes for
/// this page (nil when the page needs only row levels).
@MainActor
protocol AudioFXLiveMeteringPage: AnyObject {
    var liveMeterFocusStageID: String? { get }
    func updateLiveMeters(_ snapshot: LevelsWindowSnapshot)
}

enum AudioFXEditorInteractionMode: Sendable {
    case live
    case preview
}

@MainActor
final class AudioFXEditorShellViewController: NSViewController {
    enum PageID: Hashable {
        case levels
        case settings
        case equalizer
        case effect(instanceID: String, typeID: String)
        case processingOrder
    }

    let model: AudioFXEditorModel
    let catalog: EffectCatalog
    private let levelsView: LevelsMeterView
    private let onStop: () -> Void
    private let interactionMode: AudioFXEditorInteractionMode

    var onMeteringVisibilityChanged: ((Bool) -> Void)?
    var onFocusedStageChanged: ((String?) -> Void)?
    private(set) var wantsMeterUpdates = false
    private var reportedFocusStageID: String?
    private var hasReportedFocusStage = false

    private let headerView = NSView()
    private let sidebarScrollView = NSScrollView()
    private let sidebarStack = NSStackView()
    private let contentContainer = NSView()
    private let statusBar = NSView()
    private let routeLabel = NSTextField(labelWithString: "")
    private let sourceLabel = NSTextField(labelWithString: "")
    private let statusLabel = NSTextField(labelWithString: "")
    private let dirtyIndicator = NSView()
    private let openButton = AudioFXControlStyle.button("Open…")
    private let saveButton = AudioFXControlStyle.button("Save")
    private let saveAsButton = AudioFXControlStyle.button("Save As…")
    private let applyButton = AudioFXControlStyle.button("Apply")
    private let stopButton = AudioFXControlStyle.button("Stop")
    private var navigationButtons: [PageID: NSButton] = [:]
    private var pageCache: [PageID: NSViewController] = [:]
    private var lastNavigationSignature = ""
    private var selectedPage: PageID = .levels
    private weak var displayedPageController: NSViewController?

    init(
        model: AudioFXEditorModel,
        catalog: EffectCatalog,
        levelsView: LevelsMeterView,
        interactionMode: AudioFXEditorInteractionMode = .live,
        onStop: @escaping () -> Void
    ) {
        self.model = model
        self.catalog = catalog
        self.levelsView = levelsView
        self.interactionMode = interactionMode
        self.onStop = onStop
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        view = NSView()
        view.wantsLayer = true
        view.layer?.backgroundColor = AudioFXPalette.background.cgColor
        buildHeader()
        buildSidebar()
        buildStatusBar()
        buildContentContainer()
        installShellConstraints()

        model.onChange = { [weak self] in
            self?.modelDidChange()
        }
        rebuildNavigation()
        selectPage(.levels)
        updateChrome()
    }

    func updateMeters(_ snapshot: LevelsWindowSnapshot) {
        guard wantsMeterUpdates else { return }
        if selectedPage == .levels {
            levelsView.update(snapshot)
            if let page = pageCache[.levels] as? AudioFXLevelsPageViewController {
                page.resizeForSnapshot(snapshot)
            }
        } else if let livePage = displayedPageController as? AudioFXLiveMeteringPage {
            livePage.updateLiveMeters(snapshot)
        }
    }

    func updateEditorConfiguration(_ config: Config) {
        model.replace(config: config)
    }

    func refreshMeterVisibility() {
        let window = view.window
        let livePage = displayedPageController as? AudioFXLiveMeteringPage
        let windowVisible = window?.isVisible == true
            && window?.isMiniaturized == false
            && window?.occlusionState.contains(.visible) == true
        let visible = windowVisible && (selectedPage == .levels || livePage != nil)
        if visible != wantsMeterUpdates {
            wantsMeterUpdates = visible
            onMeteringVisibilityChanged?(visible)
        }
        let focusStageID = visible ? livePage?.liveMeterFocusStageID : nil
        if !hasReportedFocusStage || focusStageID != reportedFocusStageID {
            hasReportedFocusStage = true
            reportedFocusStageID = focusStageID
            onFocusedStageChanged?(focusStageID)
        }
    }

    private func buildHeader() {
        headerView.translatesAutoresizingMaskIntoConstraints = false
        headerView.wantsLayer = true
        headerView.layer?.backgroundColor = AudioFXPalette.recessedSurface.cgColor
        view.addSubview(headerView)

        let mark = NSTextField(labelWithString: "AFX")
        mark.translatesAutoresizingMaskIntoConstraints = false
        mark.font = .monospacedSystemFont(ofSize: 15, weight: .black)
        mark.textColor = AudioFXPalette.charcoal
        mark.alignment = .center
        mark.wantsLayer = true
        mark.layer?.backgroundColor = AudioFXPalette.teal.cgColor
        mark.layer?.cornerRadius = 7
        mark.setAccessibilityLabel("audiofx")

        let title = AudioFXControlStyle.label(
            "audiofx",
            font: .systemFont(ofSize: 16, weight: .bold)
        )
        title.translatesAutoresizingMaskIntoConstraints = false

        routeLabel.translatesAutoresizingMaskIntoConstraints = false
        routeLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        routeLabel.textColor = AudioFXPalette.secondaryText
        routeLabel.lineBreakMode = .byTruncatingMiddle
        routeLabel.setAccessibilityLabel("Current audio route")

        sourceLabel.translatesAutoresizingMaskIntoConstraints = false
        sourceLabel.font = .systemFont(ofSize: 10)
        sourceLabel.textColor = AudioFXPalette.mutedText
        sourceLabel.lineBreakMode = .byTruncatingMiddle

        openButton.translatesAutoresizingMaskIntoConstraints = false
        openButton.target = self
        openButton.action = #selector(openDocument)
        openButton.keyEquivalent = "o"
        openButton.keyEquivalentModifierMask = [.command]

        dirtyIndicator.translatesAutoresizingMaskIntoConstraints = false
        dirtyIndicator.wantsLayer = true
        dirtyIndicator.layer?.backgroundColor = AudioFXPalette.yellow.cgColor
        dirtyIndicator.layer?.cornerRadius = 4
        dirtyIndicator.setAccessibilityElement(false)

        saveButton.translatesAutoresizingMaskIntoConstraints = false
        saveButton.target = self
        saveButton.action = #selector(saveDocument)
        saveButton.keyEquivalent = "s"
        saveButton.keyEquivalentModifierMask = [.command]

        saveAsButton.translatesAutoresizingMaskIntoConstraints = false
        saveAsButton.target = self
        saveAsButton.action = #selector(saveDocumentAs)
        saveAsButton.keyEquivalent = "S"
        saveAsButton.keyEquivalentModifierMask = [.command, .shift]

        applyButton.translatesAutoresizingMaskIntoConstraints = false
        applyButton.target = self
        applyButton.action = #selector(applyRoute)
        applyButton.contentTintColor = AudioFXPalette.teal
        applyButton.setAccessibilityLabel("Apply staged hardware settings")

        stopButton.translatesAutoresizingMaskIntoConstraints = false
        stopButton.target = self
        stopButton.action = #selector(stopAudio)
        stopButton.contentTintColor = AudioFXPalette.coral
        stopButton.wantsLayer = true
        stopButton.layer?.backgroundColor = AudioFXPalette.coral.withAlphaComponent(0.10).cgColor
        stopButton.layer?.cornerRadius = 6
        stopButton.setAccessibilityLabel("Stop audiofx")

        [mark, title, routeLabel, sourceLabel, openButton, dirtyIndicator, saveButton, saveAsButton, applyButton, stopButton]
            .forEach(headerView.addSubview)

        NSLayoutConstraint.activate([
            // Full-size content runs beneath the transparent title bar. Leave
            // the native traffic-light controls their own hit-test region.
            mark.leadingAnchor.constraint(equalTo: headerView.leadingAnchor, constant: 84),
            mark.centerYAnchor.constraint(equalTo: headerView.centerYAnchor),
            mark.widthAnchor.constraint(equalToConstant: 42),
            mark.heightAnchor.constraint(equalToConstant: 30),

            title.leadingAnchor.constraint(equalTo: mark.trailingAnchor, constant: 11),
            title.topAnchor.constraint(equalTo: headerView.topAnchor, constant: 12),

            routeLabel.leadingAnchor.constraint(equalTo: title.trailingAnchor, constant: 13),
            routeLabel.centerYAnchor.constraint(equalTo: title.centerYAnchor),
            routeLabel.trailingAnchor.constraint(lessThanOrEqualTo: openButton.leadingAnchor, constant: -18),

            sourceLabel.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            sourceLabel.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 4),
            sourceLabel.trailingAnchor.constraint(lessThanOrEqualTo: openButton.leadingAnchor, constant: -18),

            openButton.trailingAnchor.constraint(equalTo: saveButton.leadingAnchor, constant: -8),
            openButton.centerYAnchor.constraint(equalTo: headerView.centerYAnchor),
            dirtyIndicator.centerXAnchor.constraint(equalTo: saveButton.trailingAnchor, constant: -1),
            dirtyIndicator.centerYAnchor.constraint(equalTo: saveButton.topAnchor, constant: 1),
            dirtyIndicator.widthAnchor.constraint(equalToConstant: 8),
            dirtyIndicator.heightAnchor.constraint(equalToConstant: 8),
            saveButton.trailingAnchor.constraint(equalTo: saveAsButton.leadingAnchor, constant: -8),
            saveButton.centerYAnchor.constraint(equalTo: openButton.centerYAnchor),
            saveAsButton.trailingAnchor.constraint(equalTo: applyButton.leadingAnchor, constant: -8),
            saveAsButton.centerYAnchor.constraint(equalTo: openButton.centerYAnchor),
            applyButton.trailingAnchor.constraint(equalTo: stopButton.leadingAnchor, constant: -10),
            applyButton.centerYAnchor.constraint(equalTo: openButton.centerYAnchor),
            stopButton.trailingAnchor.constraint(equalTo: headerView.trailingAnchor, constant: -16),
            stopButton.centerYAnchor.constraint(equalTo: openButton.centerYAnchor),
            stopButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 66),
        ])
    }

    private func buildSidebar() {
        sidebarScrollView.translatesAutoresizingMaskIntoConstraints = false
        sidebarScrollView.drawsBackground = true
        sidebarScrollView.backgroundColor = AudioFXPalette.raisedSurface
        sidebarScrollView.hasVerticalScroller = true
        sidebarScrollView.hasHorizontalScroller = false
        sidebarScrollView.autohidesScrollers = true
        sidebarScrollView.scrollerStyle = .overlay

        sidebarStack.orientation = .vertical
        sidebarStack.alignment = .leading
        sidebarStack.spacing = 3
        sidebarStack.edgeInsets = NSEdgeInsets(top: 12, left: 10, bottom: 12, right: 10)
        sidebarStack.translatesAutoresizingMaskIntoConstraints = false

        let document = AudioFXFlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(sidebarStack)
        NSLayoutConstraint.activate([
            sidebarStack.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            sidebarStack.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            sidebarStack.topAnchor.constraint(equalTo: document.topAnchor),
            sidebarStack.bottomAnchor.constraint(equalTo: document.bottomAnchor),
            document.widthAnchor.constraint(equalToConstant: 214),
        ])
        sidebarScrollView.documentView = document
        view.addSubview(sidebarScrollView)
    }

    private func buildStatusBar() {
        statusBar.translatesAutoresizingMaskIntoConstraints = false
        statusBar.wantsLayer = true
        statusBar.layer?.backgroundColor = AudioFXPalette.recessedSurface.cgColor
        view.addSubview(statusBar)

        let statusDot = NSView()
        statusDot.translatesAutoresizingMaskIntoConstraints = false
        statusDot.wantsLayer = true
        statusDot.layer?.backgroundColor = AudioFXPalette.teal.cgColor
        statusDot.layer?.cornerRadius = 3
        statusDot.identifier = NSUserInterfaceItemIdentifier("status-dot")

        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.font = .systemFont(ofSize: 10.5, weight: .medium)
        statusLabel.textColor = AudioFXPalette.secondaryText
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.setAccessibilityLabel("Status")

        let liveLabel = AudioFXControlStyle.label(
            "DSP  FLOAT32",
            font: .monospacedSystemFont(ofSize: 9.5, weight: .semibold),
            color: AudioFXPalette.teal
        )
        liveLabel.translatesAutoresizingMaskIntoConstraints = false
        liveLabel.setAccessibilityLabel("DSP processing format Float 32-bit")

        statusBar.addSubview(statusDot)
        statusBar.addSubview(statusLabel)
        statusBar.addSubview(liveLabel)
        NSLayoutConstraint.activate([
            statusDot.leadingAnchor.constraint(equalTo: statusBar.leadingAnchor, constant: 13),
            statusDot.centerYAnchor.constraint(equalTo: statusBar.centerYAnchor),
            statusDot.widthAnchor.constraint(equalToConstant: 6),
            statusDot.heightAnchor.constraint(equalToConstant: 6),
            statusLabel.leadingAnchor.constraint(equalTo: statusDot.trailingAnchor, constant: 8),
            statusLabel.centerYAnchor.constraint(equalTo: statusBar.centerYAnchor),
            statusLabel.trailingAnchor.constraint(lessThanOrEqualTo: liveLabel.leadingAnchor, constant: -12),
            liveLabel.trailingAnchor.constraint(equalTo: statusBar.trailingAnchor, constant: -13),
            liveLabel.centerYAnchor.constraint(equalTo: statusBar.centerYAnchor),
        ])
    }

    private func buildContentContainer() {
        contentContainer.translatesAutoresizingMaskIntoConstraints = false
        contentContainer.wantsLayer = true
        contentContainer.layer?.backgroundColor = AudioFXPalette.background.cgColor
        view.addSubview(contentContainer)
    }

    private func installShellConstraints() {
        NSLayoutConstraint.activate([
            headerView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            headerView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            headerView.topAnchor.constraint(equalTo: view.topAnchor),
            headerView.heightAnchor.constraint(equalToConstant: 60),

            statusBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            statusBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            statusBar.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            statusBar.heightAnchor.constraint(equalToConstant: 28),

            sidebarScrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            sidebarScrollView.topAnchor.constraint(equalTo: headerView.bottomAnchor),
            sidebarScrollView.bottomAnchor.constraint(equalTo: statusBar.topAnchor),
            sidebarScrollView.widthAnchor.constraint(equalToConstant: 214),

            contentContainer.leadingAnchor.constraint(equalTo: sidebarScrollView.trailingAnchor),
            contentContainer.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            contentContainer.topAnchor.constraint(equalTo: headerView.bottomAnchor),
            contentContainer.bottomAnchor.constraint(equalTo: statusBar.topAnchor),
        ])
    }

    private func rebuildNavigation() {
        let previousSelection = selectedPage
        let previousDisplayedController = displayedPageController

        sidebarStack.arrangedSubviews.forEach {
            sidebarStack.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }
        navigationButtons.removeAll(keepingCapacity: true)

        addSectionLabel("MONITOR")
        addNavigationButton("Levels", symbol: "waveform.path", page: .levels)
        addNavigationButton("Audio I/O", symbol: "cable.connector", page: .settings)
        addNavigationButton("Parametric EQ", symbol: "slider.horizontal.3", page: .equalizer)

        for category in EffectCategory.allCases {
            let effects = catalog.effects.filter { $0.category == category }
            guard !effects.isEmpty else { continue }
            addSectionLabel(categoryTitle(category))
            for effect in effects {
                let instances = configuredInstances(of: effect)
                if instances.isEmpty {
                    // A configured instance may reuse another catalog effect's
                    // type ID as its instance ID. Do not create a placeholder
                    // page that would target that differently-typed instance.
                    guard model.config.effects[effect.typeID] == nil else { continue }
                    addNavigationButton(
                        effect.label,
                        symbol: nil,
                        page: .effect(instanceID: effect.typeID, typeID: effect.typeID)
                    )
                } else {
                    for instanceID in instances {
                        let label = instanceID == effect.typeID
                            ? effect.label
                            : AudioFXDisplayFormatter.stageName(instanceID)
                        addNavigationButton(
                            label,
                            symbol: nil,
                            page: .effect(instanceID: instanceID, typeID: effect.typeID)
                        )
                    }
                }
            }
        }

        let knownTypes = Set(catalog.effects.map(\.typeID))
        let unknownInstances = model.config.effects.keys.filter { instanceID in
            let effect = model.config.effects[instanceID]
            return !knownTypes.contains(effect?.effectType ?? instanceID)
        }.sorted()
        if !unknownInstances.isEmpty {
            addSectionLabel("CONFIGURED")
            for instanceID in unknownInstances {
                let typeID = model.config.effects[instanceID]?.effectType ?? instanceID
                addNavigationButton(
                    AudioFXDisplayFormatter.stageName(instanceID),
                    symbol: nil,
                    page: .effect(instanceID: instanceID, typeID: typeID)
                )
            }
        }

        addSectionLabel("CHAIN")
        addNavigationButton("Processing Order", symbol: "list.number", page: .processingOrder)
        lastNavigationSignature = navigationSignature

        let availablePages = Set(navigationButtons.keys)
        let stalePages = pageCache.keys.filter {
            !cachedPageIsCurrent($0, availablePages: availablePages)
        }
        for page in stalePages {
            pageCache.removeValue(forKey: page)
        }

        let resolvedSelection = replacementSelection(
            for: previousSelection,
            availablePages: availablePages
        )
        selectedPage = resolvedSelection

        // If the selected effect was deleted or retyped, replace its controller
        // immediately. Leaving it displayed would allow an edit to recreate the
        // removed instance using stale Audio Unit metadata.
        if previousDisplayedController != nil,
           previousSelection != resolvedSelection || pageCache[resolvedSelection] == nil {
            selectPage(resolvedSelection)
            return
        }
        updateNavigationSelection()
    }

    private func cachedPageIsCurrent(_ page: PageID, availablePages: Set<PageID>) -> Bool {
        guard availablePages.contains(page) else { return false }
        guard case .effect(let instanceID, let typeID) = page else { return true }

        if let effect = model.config.effects[instanceID] {
            return (effect.effectType ?? instanceID) == typeID
        }
        return instanceID == typeID && catalog.effect(typeID: typeID) != nil
    }

    private func replacementSelection(
        for previous: PageID,
        availablePages: Set<PageID>
    ) -> PageID {
        if case .effect(let instanceID, _) = previous,
           let effect = model.config.effects[instanceID] {
            let replacement = PageID.effect(
                instanceID: instanceID,
                typeID: effect.effectType ?? instanceID
            )
            if availablePages.contains(replacement) { return replacement }
        }
        if availablePages.contains(previous) { return previous }
        return availablePages.contains(.levels) ? .levels : availablePages.first ?? .levels
    }

    private func addSectionLabel(_ title: String) {
        let label = AudioFXControlStyle.label(
            title,
            font: .systemFont(ofSize: 9, weight: .bold),
            color: AudioFXPalette.mutedText
        )
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setAccessibilityElement(false)
        sidebarStack.addArrangedSubview(label)
        label.widthAnchor.constraint(equalToConstant: 194).isActive = true
        if sidebarStack.arrangedSubviews.count > 1 {
            sidebarStack.setCustomSpacing(9, after: label)
        }
    }

    private func addNavigationButton(_ title: String, symbol: String?, page: PageID) {
        let button = NSButton(title: title, target: self, action: #selector(navigationPressed(_:)))
        button.translatesAutoresizingMaskIntoConstraints = false
        button.identifier = NSUserInterfaceItemIdentifier(page.identifier)
        button.tag = navigationButtons.count
        button.bezelStyle = .inline
        button.isBordered = false
        button.alignment = .left
        button.font = .systemFont(ofSize: 11.5, weight: .medium)
        button.contentTintColor = AudioFXPalette.secondaryText
        button.wantsLayer = true
        button.layer?.cornerRadius = 6
        if let symbol, #available(macOS 11.0, *) {
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            button.imagePosition = .imageLeading
        }
        button.setAccessibilityLabel(title)
        sidebarStack.addArrangedSubview(button)
        button.widthAnchor.constraint(equalToConstant: 194).isActive = true
        button.heightAnchor.constraint(equalToConstant: 29).isActive = true
        navigationButtons[page] = button
    }

    @objc private func navigationPressed(_ sender: NSButton) {
        guard let identifier = sender.identifier?.rawValue,
              let page = navigationButtons.first(where: { $0.value.identifier?.rawValue == identifier })?.key else {
            return
        }
        selectPage(page)
    }

    private func selectPage(_ page: PageID) {
        selectedPage = page
        let controller = pageCache[page] ?? makePage(page)
        pageCache[page] = controller

        if let old = displayedPageController, old !== controller {
            old.view.removeFromSuperview()
            old.removeFromParent()
        }
        if controller.parent !== self {
            addChild(controller)
        }
        if controller.view.superview == nil {
            controller.view.translatesAutoresizingMaskIntoConstraints = false
            contentContainer.addSubview(controller.view)
            NSLayoutConstraint.activate([
                controller.view.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor),
                controller.view.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor),
                controller.view.topAnchor.constraint(equalTo: contentContainer.topAnchor),
                controller.view.bottomAnchor.constraint(equalTo: contentContainer.bottomAnchor),
            ])
        }
        displayedPageController = controller
        (controller as? AudioFXEditorPage)?.updateFromModel()
        updateNavigationSelection()
        refreshMeterVisibility()
    }

    private func makePage(_ page: PageID) -> NSViewController {
        switch page {
        case .levels:
            return AudioFXLevelsPageViewController(levelsView: levelsView)
        case .settings:
            return AudioFXSettingsPageViewController(model: model)
        case .equalizer:
            return AudioFXEQPageViewController(model: model)
        case .effect(let instanceID, let typeID):
            let descriptor = catalog.effect(typeID: typeID)
                ?? inferredDescriptor(instanceID: instanceID, typeID: typeID)
            // Effect parameter trees can be very large (Graphic EQ, N-Band EQ,
            // Pitch). Reaching this factory is the first and only eager work:
            // the page is created on selection, then retained in pageCache.
            return AudioFXEffectPageViewController(
                model: model,
                instanceID: instanceID,
                descriptor: descriptor
            )
        case .processingOrder:
            return AudioFXProcessingOrderPageViewController(model: model, catalog: catalog)
        }
    }

    private func modelDidChange() {
        updateChrome()
        let previouslyDisplayed = displayedPageController
        if navigationSignature != lastNavigationSignature {
            rebuildNavigation()
        }

        // Continuous slider events should never make hidden Graphic EQ or large
        // Audio Unit pages rebuild. A page refreshes from the model when selected.
        // If navigation replacement selected a new page, selectPage already did
        // the refresh and there is no reason to do it twice.
        if displayedPageController === previouslyDisplayed {
            (displayedPageController as? AudioFXEditorPage)?.updateFromModel()
        }
    }

    private func updateChrome() {
        routeLabel.stringValue = model.config.device.inputDevice
            + "  →  " + model.config.device.outputDevice
            + "  ·  " + String(format: "%.1f kHz", model.config.device.sampleRate / 1_000)
            + "  ·  \(model.config.device.bitDepth)-bit output"
        sourceLabel.stringValue = model.sourceURL?.path ?? "Unsaved configuration"
        sourceLabel.toolTip = model.sourceURL?.path
        dirtyIndicator.isHidden = !model.isDirty
        let allowsMutation = interactionMode == .live
        openButton.isEnabled = allowsMutation
        saveButton.isEnabled = allowsMutation && model.sourceURL != nil && model.isDirty
        saveAsButton.isEnabled = allowsMutation
        applyButton.isEnabled = allowsMutation && model.routeNeedsApply
        stopButton.isEnabled = allowsMutation
        applyButton.title = allowsMutation && model.routeNeedsApply ? "Apply •" : "Apply"
        if interactionMode == .preview, !model.statusIsError {
            statusLabel.stringValue = "Preview only • controls stay in memory; audio, devices, and files are untouched."
            statusLabel.textColor = AudioFXPalette.teal
        } else {
            statusLabel.stringValue = model.statusMessage
            statusLabel.textColor = model.statusIsError ? AudioFXPalette.coral : AudioFXPalette.secondaryText
        }
        if let dot = statusBar.subviews.first(where: { $0.identifier?.rawValue == "status-dot" }) {
            dot.layer?.backgroundColor = (model.statusIsError ? AudioFXPalette.coral : AudioFXPalette.teal).cgColor
        }
        updateNavigationSelection()
    }

    private func updateNavigationSelection() {
        for (page, button) in navigationButtons {
            let selected = page == selectedPage
            button.layer?.backgroundColor = selected
                ? AudioFXPalette.selectedSurface.cgColor
                : NSColor.clear.cgColor
            button.contentTintColor = selected ? AudioFXPalette.teal : AudioFXPalette.secondaryText
            button.font = .systemFont(ofSize: 11.5, weight: selected ? .semibold : .medium)

            if case .effect(let instanceID, let typeID) = page,
               let descriptor = catalog.effect(typeID: typeID) {
                let enabled = model.effectConfiguration(instanceID: instanceID, descriptor: descriptor).enabled
                let base = instanceID == descriptor.typeID
                    ? descriptor.label
                    : AudioFXDisplayFormatter.stageName(instanceID)
                button.title = base + (enabled ? "  •" : "")
                button.setAccessibilityValue(enabled ? "Enabled" : "Disabled")
            } else if case .effect(let instanceID, _) = page {
                let enabled = model.config.effects[instanceID]?.enabled == true
                button.title = AudioFXDisplayFormatter.stageName(instanceID) + (enabled ? "  •" : "")
                button.setAccessibilityValue(enabled ? "Enabled" : "Disabled")
            }
        }
    }

    private func configuredInstances(of descriptor: EffectDescriptor) -> [String] {
        model.config.effects.compactMap { instanceID, effect in
            (effect.effectType ?? instanceID) == descriptor.typeID ? instanceID : nil
        }.sorted { lhs, rhs in
            if lhs == descriptor.typeID { return true }
            if rhs == descriptor.typeID { return false }
            return lhs.localizedCaseInsensitiveCompare(rhs) == .orderedAscending
        }
    }

    private var navigationSignature: String {
        model.config.effects.map { instanceID, effect in
            "\(instanceID)=\(effect.effectType ?? instanceID)"
        }.sorted().joined(separator: "|")
    }

    private func inferredDescriptor(instanceID: String, typeID: String) -> EffectDescriptor {
        let parameters = model.config.effects[instanceID]?.parameters.keys.sorted().map { key in
            EffectParameterDescriptor(
                key: key,
                label: AudioFXDisplayFormatter.parameterName(key),
                auAddress: nil,
                valueKind: .number,
                minimumValue: -120,
                maximumValue: 120,
                defaultValue: model.config.effects[instanceID]?.parameters[key] ?? 0,
                unit: key.hasSuffix("_db") ? .decibels : .generic,
                displayScale: .linear,
                choices: [],
                aliases: [],
                help: "Configuration parameter. Audio Unit metadata is unavailable for this effect type.",
                isWritable: true
            )
        } ?? []
        return EffectDescriptor(
            typeID: typeID,
            label: AudioFXDisplayFormatter.stageName(typeID),
            category: .utility,
            summary: "Configured effect instance with no matching runtime catalog entry.",
            componentSubType: 0,
            componentManufacturer: 0,
            parameters: parameters,
            availabilityError: "No canonical Audio Unit metadata is available for type “\(typeID)”."
        )
    }

    private func categoryTitle(_ category: EffectCategory) -> String {
        switch category {
        case .filter: return "FILTERS"
        case .equalizer: return "EQUALIZERS"
        case .dynamics: return "DYNAMICS"
        case .time: return "TIME"
        case .pitch: return "PITCH"
        case .spatial: return "SPACE"
        case .utility: return "UTILITY"
        }
    }

    @objc private func openDocument() {
        guard interactionMode == .live, let window = view.window else { return }
        let panel = NSOpenPanel()
        panel.title = "Open audiofx Configuration"
        panel.prompt = "Open"
        panel.allowedContentTypes = [.plainText]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            MainActor.assumeIsolated {
                self?.prepareToOpen(url, in: window)
            }
        }
    }

    private func prepareToOpen(_ url: URL, in window: NSWindow) {
        guard model.isDirty else {
            model.open(url: url)
            return
        }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Save changes before opening another configuration?"
        alert.informativeText = "Opening \(url.lastPathComponent) will replace the current unsaved editor changes."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Discard Changes")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            MainActor.assumeIsolated {
                guard let self else { return }
                switch response {
                case .alertFirstButtonReturn:
                    self.saveCurrentDocumentBeforeOpen(url, in: window)
                case .alertSecondButtonReturn:
                    self.model.open(url: url)
                default:
                    // Cancel is deliberately a no-op: no save, document swap,
                    // runtime callback, or editor-state mutation occurs.
                    break
                }
            }
        }
    }

    private func saveCurrentDocumentBeforeOpen(_ url: URL, in window: NSWindow) {
        if model.sourceURL != nil {
            do {
                try model.saveForShutdown()
                model.open(url: url)
            } catch {
                // saveForShutdown publishes the actionable persistence error.
            }
            return
        }

        let panel = NSSavePanel()
        panel.title = "Save Current audiofx Configuration"
        panel.prompt = "Save"
        panel.allowedContentTypes = [.plainText]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = "config.toml"
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let destination = panel.url else { return }
            MainActor.assumeIsolated {
                guard let self else { return }
                do {
                    try self.model.saveForShutdown(to: destination)
                    self.model.open(url: url)
                } catch {
                    // Keep the current document active when persistence fails.
                }
            }
        }
    }

    @objc private func saveDocument() {
        guard interactionMode == .live else { return }
        model.save()
    }

    @objc private func saveDocumentAs() {
        guard interactionMode == .live, let window = view.window else { return }
        let panel = NSSavePanel()
        panel.title = "Save audiofx Configuration As"
        panel.prompt = "Save"
        panel.allowedContentTypes = [.plainText]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = model.sourceURL?.lastPathComponent ?? "config.toml"
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            MainActor.assumeIsolated {
                self?.model.saveAs(url: url)
            }
        }
    }

    @objc private func applyRoute() {
        guard interactionMode == .live else { return }
        model.applyRoute()
    }

    @objc private func stopAudio() {
        guard interactionMode == .live else { return }
        onStop()
    }
}

private extension AudioFXEditorShellViewController.PageID {
    var identifier: String {
        switch self {
        case .levels: return "levels"
        case .settings: return "settings"
        case .equalizer: return "equalizer"
        case .effect(let instanceID, let typeID): return "effect:\(typeID):\(instanceID)"
        case .processingOrder: return "processing-order"
        }
    }
}
