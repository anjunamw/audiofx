import AppKit
import Foundation

// MARK: - Settings (chain order, effect library, appearance)

@MainActor
final class AudioFXProcessingOrderPageViewController: AudioFXScrollablePageViewController, AudioFXEditorPage,
    NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate
{
    private let model: AudioFXEditorModel
    private let catalog: EffectCatalog
    private let table = NSTableView()
    private let upButton = AudioFXControlStyle.button("Move Up")
    private let downButton = AudioFXControlStyle.button("Move Down")
    private let removeButton = AudioFXControlStyle.button("Remove Instance")
    private var libraryStatusLabels: [String: NSTextField] = [:]
    private var rows: [String] = []
    private var selectedRow = 0
    private var isSynchronizing = false
    private var columnField: NSTextField?
    private var columnStepper: NSStepper?
    private var columnPreviewLabel: NSTextField?
    private var accentWells: [String: NSColorWell] = [:]
    private var accentPreviewSwatches: [String: NSView] = [:]
    private var accentHexLabels: [String: NSTextField] = [:]
    private var isSynchronizingUI = false

    init(model: AudioFXEditorModel, catalog: EffectCatalog) {
        self.model = model
        self.catalog = catalog
        super.init(
            title: "Settings",
            subtitle:
                "Configure the processing chain, add effect instances, and dial in editor appearance — column count and accent palette. UI changes rebuild the editor pages so you can see the result immediately."
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        super.loadView()
        addFullWidth(makeAppearanceCard())
        addFullWidth(makeOrderCard())
        addFullWidth(makeEffectLibraryCard())
        updateFromModel()
    }

    func updateFromModel() {
        guard isViewLoaded else { return }
        rows = completeOrder()
        selectedRow = min(max(selectedRow, 0), max(0, rows.count - 1))
        isSynchronizing = true
        table.reloadData()
        if !rows.isEmpty {
            table.selectRowIndexes(IndexSet(integer: selectedRow), byExtendingSelection: false)
        }
        isSynchronizing = false
        updateMoveButtons()
        updateLibraryStatus()
        synchronizeAppearance()
    }

    private func makeOrderCard() -> NSView {
        let card = AudioFXControlStyle.card()
        let scroller = NSScrollView()
        scroller.translatesAutoresizingMaskIntoConstraints = false
        scroller.drawsBackground = true
        scroller.backgroundColor = AudioFXPalette.recessedSurface
        scroller.hasVerticalScroller = true
        scroller.autohidesScrollers = true
        scroller.scrollerStyle = .overlay
        table.backgroundColor = AudioFXPalette.recessedSurface
        table.headerView = NSTableHeaderView()
        table.rowHeight = 30
        table.dataSource = self
        table.delegate = self
        let position = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("position"))
        position.title = "#"
        position.width = 50
        let stage = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("stage"))
        stage.title = "Stage"
        stage.width = 360
        let state = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("state"))
        state.title = "State"
        state.width = 140
        table.addTableColumn(position)
        table.addTableColumn(stage)
        table.addTableColumn(state)
        scroller.documentView = table
        card.addSubview(scroller)

        upButton.translatesAutoresizingMaskIntoConstraints = false
        upButton.target = self
        upButton.action = #selector(moveStageUp)
        downButton.translatesAutoresizingMaskIntoConstraints = false
        downButton.target = self
        downButton.action = #selector(moveStageDown)
        removeButton.translatesAutoresizingMaskIntoConstraints = false
        removeButton.target = self
        removeButton.action = #selector(removeSelectedInstance)
        removeButton.contentTintColor = AudioFXPalette.coral
        let canonical = AudioFXControlStyle.button("Restore Canonical Order")
        canonical.translatesAutoresizingMaskIntoConstraints = false
        canonical.target = self
        canonical.action = #selector(restoreCanonicalOrder)
        canonical.contentTintColor = AudioFXPalette.yellow
        card.addSubview(upButton)
        card.addSubview(downButton)
        card.addSubview(removeButton)
        card.addSubview(canonical)

        NSLayoutConstraint.activate([
            scroller.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
            scroller.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14),
            scroller.topAnchor.constraint(equalTo: card.topAnchor, constant: 14),
            scroller.heightAnchor.constraint(equalToConstant: 510),
            upButton.leadingAnchor.constraint(equalTo: scroller.leadingAnchor),
            upButton.topAnchor.constraint(equalTo: scroller.bottomAnchor, constant: 11),
            downButton.leadingAnchor.constraint(equalTo: upButton.trailingAnchor, constant: 8),
            downButton.centerYAnchor.constraint(equalTo: upButton.centerYAnchor),
            removeButton.leadingAnchor.constraint(equalTo: downButton.trailingAnchor, constant: 8),
            removeButton.centerYAnchor.constraint(equalTo: upButton.centerYAnchor),
            canonical.trailingAnchor.constraint(equalTo: scroller.trailingAnchor),
            canonical.centerYAnchor.constraint(equalTo: upButton.centerYAnchor),
            upButton.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -14),
        ])
        return card
    }

    private func makeEffectLibraryCard() -> NSView {
        let card = AudioFXControlStyle.card()
        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 9
        card.addSubview(stack)

        stack.addArrangedSubview(makeSectionTitle("Effect instances"))
        let explanation = AudioFXControlStyle.label(
            "Add creates and enables a new independent instance, appends it to the processing order, and gives it its own sidebar pane. Rename any instance in the chain table or on its effect page; the sidebar lists stages in the same order as [order].",
            font: .systemFont(ofSize: 11),
            color: AudioFXPalette.secondaryText
        )
        explanation.lineBreakMode = .byWordWrapping
        explanation.maximumNumberOfLines = 0
        stack.addArrangedSubview(explanation)
        explanation.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        for category in EffectCategory.allCases {
            let descriptors = catalog.effects.filter { $0.category == category }
            guard !descriptors.isEmpty else { continue }
            let categoryLabel = AudioFXControlStyle.label(
                category.rawValue.uppercased(),
                font: .systemFont(ofSize: 9, weight: .bold),
                color: AudioFXPalette.mutedText
            )
            stack.addArrangedSubview(categoryLabel)
            for descriptor in descriptors {
                let row = NSStackView()
                row.orientation = .horizontal
                row.alignment = .centerY
                row.spacing = 10
                let name = AudioFXControlStyle.label(
                    descriptor.label,
                    font: .systemFont(ofSize: 11.5, weight: .semibold)
                )
                name.widthAnchor.constraint(equalToConstant: 220).isActive = true
                row.addArrangedSubview(name)
                let status = AudioFXControlStyle.label(
                    "No instances",
                    font: .monospacedDigitSystemFont(ofSize: 10.5, weight: .regular),
                    color: AudioFXPalette.secondaryText
                )
                libraryStatusLabels[descriptor.typeID] = status
                row.addArrangedSubview(status)
                row.addArrangedSubview(NSView())
                let add = AudioFXControlStyle.button("Add")
                add.identifier = NSUserInterfaceItemIdentifier(descriptor.typeID)
                add.target = self
                add.action = #selector(addEffectInstance(_:))
                add.isEnabled = descriptor.availabilityError == nil
                add.toolTip = descriptor.availabilityError
                row.addArrangedSubview(add)
                stack.addArrangedSubview(row)
                row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            }
        }

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -16),
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 15),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -16),
        ])
        return card
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard rows.indices.contains(row), let tableColumn else { return nil }
        let id = rows[row]
        let text: String
        let color: NSColor
        switch tableColumn.identifier.rawValue {
        case "position":
            text = String(format: "%02d", row + 1)
            color = AudioFXPalette.mutedText
        case "state":
            text = stateText(for: id)
            color = text == "Enabled" ? AudioFXPalette.teal : (text == "Disabled" ? AudioFXPalette.mutedText : AudioFXPalette.yellow)
        default:
            text = AudioFXDisplayFormatter.processingStageName(id, config: model.config, catalog: catalog)
            color = AudioFXPalette.primaryText
        }
        let canRename = tableColumn.identifier.rawValue == "stage" && model.config.effects[id] != nil
        let field = canRename ? NSTextField(string: text) : NSTextField(labelWithString: text)
        field.font =
            tableColumn.identifier.rawValue == "position"
            ? .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
            : .systemFont(ofSize: 11.5, weight: .medium)
        field.textColor = color
        field.lineBreakMode = .byTruncatingTail
        if canRename {
            field.isEditable = true
            field.isBezeled = false
            field.drawsBackground = false
            field.focusRingType = .none
            field.identifier = NSUserInterfaceItemIdentifier(id)
            field.delegate = self
            field.target = self
            field.action = #selector(stageNameEdited(_:))
            field.cell?.sendsActionOnEndEditing = true
            field.setAccessibilityLabel("Rename \(text)")
        }
        return field
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !isSynchronizing, table.selectedRow >= 0 else { return }
        selectedRow = table.selectedRow
        updateMoveButtons()
    }

    @objc private func moveStageUp() { moveSelected(by: -1) }
    @objc private func moveStageDown() { moveSelected(by: 1) }

    @objc private func removeSelectedInstance() {
        guard rows.indices.contains(selectedRow) else { return }
        model.removeEffectInstance(rows[selectedRow])
        selectedRow = min(selectedRow, max(rows.count - 2, 0))
    }

    @objc private func addEffectInstance(_ sender: NSButton) {
        guard let typeID = sender.identifier?.rawValue,
            let descriptor = catalog.effect(typeID: typeID)
        else { return }
        let instanceID = model.addEffectInstance(descriptor: descriptor)
        selectedRow = max(0, completeOrder().firstIndex(of: instanceID) ?? 0)
    }

    @objc private func stageNameEdited(_ sender: NSTextField) {
        guard !isSynchronizing, let instanceID = sender.identifier?.rawValue else { return }
        model.setEffectDisplayName(instanceID: instanceID, name: sender.stringValue)
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard !isSynchronizing, let field = obj.object as? NSTextField else { return }
        if field === columnField {
            columnCountFieldEdited(field)
            return
        }
        stageNameEdited(field)
    }

    private func moveSelected(by delta: Int) {
        let destination = selectedRow + delta
        guard rows.indices.contains(selectedRow), rows.indices.contains(destination) else { return }
        var reordered = rows
        reordered.swapAt(selectedRow, destination)
        selectedRow = destination
        model.mutateStructure { $0.effectOrder = reordered }
    }

    @objc private func restoreCanonicalOrder() {
        let order = availableStageIDs()
        selectedRow = 0
        model.mutateStructure { $0.effectOrder = order }
    }

    private func completeOrder() -> [String] {
        model.config.completeProcessingOrder(catalog: catalog)
    }

    private func availableStageIDs() -> [String] {
        var result = ["preamp", "eq"]
        for descriptor in catalog.effects {
            let instances = model.config.effects.compactMap { instanceID, effect -> String? in
                (effect.effectType ?? instanceID) == descriptor.typeID ? instanceID : nil
            }.sorted()
            result.append(contentsOf: instances)
        }
        let consumed = Set(result)
        result.append(contentsOf: model.config.effects.keys.filter { !consumed.contains($0) }.sorted())
        return result
    }

    private func stateText(for id: String) -> String {
        if id == "preamp" { return String(format: "%+.1f dB", model.config.preamp.gainDB) }
        if id == "eq" { return "\(model.config.eqBands.count) bands" }
        if let effect = model.config.effects[id] { return effect.enabled ? "Enabled" : "Disabled" }
        if let descriptor = catalog.effect(typeID: id) {
            let matching = model.config.effects.first { key, effect in (effect.effectType ?? key) == descriptor.typeID }
            return matching?.value.enabled == true ? "Enabled" : "Disabled"
        }
        return "Configured"
    }

    private func updateMoveButtons() {
        upButton.isEnabled = selectedRow > 0 && selectedRow < rows.count
        downButton.isEnabled = selectedRow >= 0 && selectedRow < rows.count - 1
        removeButton.isEnabled =
            rows.indices.contains(selectedRow)
            && model.config.effects[rows[selectedRow]] != nil
    }

    private func updateLibraryStatus() {
        for descriptor in catalog.effects {
            let instances = model.config.effects.filter { instanceID, effect in
                (effect.effectType ?? instanceID) == descriptor.typeID
            }
            let enabled = instances.values.filter(\.enabled).count
            let text: String
            if instances.isEmpty {
                text = "No instances"
            } else {
                text = "\(enabled) enabled / \(instances.count) total"
            }
            libraryStatusLabels[descriptor.typeID]?.stringValue = text
        }
    }

    // MARK: Appearance

    private struct AccentSlot {
        let key: String
        let label: String
        let usage: String
        let get: (Config.UIConfig) -> String
        let set: (inout Config.UIConfig, String) -> Void
    }

    private static let accentSlots: [AccentSlot] = [
        AccentSlot(
            key: "coral",
            label: "Coral",
            usage: "Errors, danger indicators, destructive buttons",
            get: \.accentCoral
        ) { $0.accentCoral = $1 },
        AccentSlot(
            key: "yellow",
            label: "Yellow",
            usage: "Warnings, staged changes, gain reduction bars",
            get: \.accentYellow
        ) { $0.accentYellow = $1 },
        AccentSlot(
            key: "teal",
            label: "Teal",
            usage: "Active items, healthy status, selected chrome",
            get: \.accentTeal
        ) { $0.accentTeal = $1 },
        AccentSlot(
            key: "charcoal",
            label: "Charcoal",
            usage: "Background surfaces (base tone of raised panels)",
            get: \.accentCharcoal
        ) { $0.accentCharcoal = $1 },
        AccentSlot(
            key: "off_white",
            label: "Off White",
            usage: "Primary text, borders, tick marks, peak markers",
            get: \.accentOffWhite
        ) { $0.accentOffWhite = $1 },
        AccentSlot(
            key: "mb_low",
            label: "Multiband Low",
            usage: "True Multiband band meter — low level",
            get: \.multibandMeterLow
        ) { $0.multibandMeterLow = $1 },
        AccentSlot(
            key: "mb_mid",
            label: "Multiband Mid",
            usage: "True Multiband band meter — mid level",
            get: \.multibandMeterMid
        ) { $0.multibandMeterMid = $1 },
        AccentSlot(
            key: "mb_high",
            label: "Multiband High",
            usage: "True Multiband band meter — high level",
            get: \.multibandMeterHigh
        ) { $0.multibandMeterHigh = $1 },
    ]

    private func makeAppearanceCard() -> NSView {
        let card = AudioFXControlStyle.card()
        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        card.addSubview(stack)

        stack.addArrangedSubview(makeSectionTitle("Appearance"))
        let intro = AudioFXControlStyle.label(
            "Layout column count and accent palette. Save the configuration or run Apply to make the change stick between launches.",
            font: .systemFont(ofSize: 11),
            color: AudioFXPalette.secondaryText
        )
        intro.lineBreakMode = .byWordWrapping
        intro.maximumNumberOfLines = 0
        stack.addArrangedSubview(intro)
        intro.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        let columnRow = NSStackView()
        columnRow.orientation = .horizontal
        columnRow.alignment = .centerY
        columnRow.spacing = 12
        let columnHeading = AudioFXControlStyle.label(
            "Editor columns",
            font: .systemFont(ofSize: 12, weight: .semibold)
        )
        columnHeading.widthAnchor.constraint(equalToConstant: 155).isActive = true
        columnRow.addArrangedSubview(columnHeading)
        let field = NSTextField(string: "2")
        field.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        field.alignment = .center
        field.bezelStyle = .roundedBezel
        field.delegate = self
        field.target = self
        field.action = #selector(columnCountFieldEdited(_:))
        field.cell?.sendsActionOnEndEditing = true
        field.setAccessibilityLabel("Effect editor column count")
        field.widthAnchor.constraint(equalToConstant: 52).isActive = true
        columnField = field
        columnRow.addArrangedSubview(field)
        let stepper = NSStepper()
        stepper.minValue = Double(Config.UIConfig.minimumColumns)
        stepper.maxValue = Double(Config.UIConfig.maximumColumns)
        stepper.increment = 1
        stepper.valueWraps = false
        stepper.target = self
        stepper.action = #selector(columnCountStepperChanged(_:))
        stepper.setAccessibilityLabel("Effect editor column count stepper")
        columnStepper = stepper
        columnRow.addArrangedSubview(stepper)
        let preview = AudioFXControlStyle.label(
            "",
            font: .monospacedDigitSystemFont(ofSize: 11, weight: .medium),
            color: AudioFXPalette.mutedText
        )
        columnPreviewLabel = preview
        columnRow.addArrangedSubview(preview)
        columnRow.addArrangedSubview(NSView())
        stack.addArrangedSubview(columnRow)
        columnRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        let palette = AudioFXControlStyle.label(
            "ACCENT PALETTE",
            font: .systemFont(ofSize: 9, weight: .bold),
            color: AudioFXPalette.mutedText
        )
        stack.addArrangedSubview(palette)

        for slot in Self.accentSlots {
            stack.addArrangedSubview(makeAccentRow(slot: slot))
            (stack.arrangedSubviews.last!).widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }

        let actionRow = NSStackView()
        actionRow.orientation = .horizontal
        actionRow.alignment = .centerY
        actionRow.spacing = 10
        let restore = AudioFXControlStyle.button("Restore Default Palette")
        restore.target = self
        restore.action = #selector(restoreDefaultAppearance)
        restore.contentTintColor = AudioFXPalette.yellow
        actionRow.addArrangedSubview(restore)
        actionRow.addArrangedSubview(NSView())
        stack.addArrangedSubview(actionRow)
        actionRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -16),
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 15),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -16),
        ])
        return card
    }

    private func makeAccentRow(slot: AccentSlot) -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 12
        row.toolTip = "\(slot.label) — \(slot.usage)"
        let label = AudioFXControlStyle.label(
            slot.label,
            font: .systemFont(ofSize: 12, weight: .semibold)
        )
        label.widthAnchor.constraint(equalToConstant: 105).isActive = true
        label.toolTip = slot.usage
        row.addArrangedSubview(label)

        let swatch = NSView()
        swatch.translatesAutoresizingMaskIntoConstraints = false
        swatch.wantsLayer = true
        swatch.layer?.cornerRadius = 6
        swatch.layer?.borderWidth = 1
        swatch.layer?.borderColor = AudioFXPalette.strongBorder.cgColor
        swatch.widthAnchor.constraint(equalToConstant: 32).isActive = true
        swatch.heightAnchor.constraint(equalToConstant: 22).isActive = true
        accentPreviewSwatches[slot.key] = swatch
        row.addArrangedSubview(swatch)

        let well = NSColorWell()
        well.translatesAutoresizingMaskIntoConstraints = false
        well.identifier = NSUserInterfaceItemIdentifier(slot.key)
        well.target = self
        well.action = #selector(accentColorChanged(_:))
        well.widthAnchor.constraint(equalToConstant: 60).isActive = true
        well.heightAnchor.constraint(equalToConstant: 24).isActive = true
        well.setAccessibilityLabel("\(slot.label) accent color")
        well.toolTip = slot.usage
        accentWells[slot.key] = well
        row.addArrangedSubview(well)

        let hexLabel = AudioFXControlStyle.label(
            "",
            font: .monospacedDigitSystemFont(ofSize: 11, weight: .medium),
            color: AudioFXPalette.mutedText
        )
        accentHexLabels[slot.key] = hexLabel
        row.addArrangedSubview(hexLabel)

        let usageLabel = AudioFXControlStyle.label(
            slot.usage,
            font: .systemFont(ofSize: 10.5),
            color: AudioFXPalette.mutedText
        )
        usageLabel.lineBreakMode = .byTruncatingTail
        row.addArrangedSubview(usageLabel)
        row.addArrangedSubview(NSView())
        return row
    }

    private func synchronizeAppearance() {
        isSynchronizingUI = true
        defer { isSynchronizingUI = false }
        let ui = model.config.ui
        let clampedColumns = min(
            max(ui.columns, Config.UIConfig.minimumColumns),
            Config.UIConfig.maximumColumns
        )
        columnField?.stringValue = String(clampedColumns)
        columnStepper?.integerValue = clampedColumns
        columnPreviewLabel?.stringValue =
            clampedColumns == 1
            ? "Effects render one wide control per row. Any integer from \(Config.UIConfig.minimumColumns) to \(Config.UIConfig.maximumColumns)."
            : "Effects render \(clampedColumns) controls per row. Any integer from \(Config.UIConfig.minimumColumns) to \(Config.UIConfig.maximumColumns)."
        for slot in Self.accentSlots {
            let hex = slot.get(ui)
            let color = AudioFXPalette.color(hex: hex) ?? .white
            accentWells[slot.key]?.color = color
            accentPreviewSwatches[slot.key]?.layer?.backgroundColor = color.cgColor
            accentHexLabels[slot.key]?.stringValue = hex
        }
    }

    @objc private func columnCountStepperChanged(_ sender: NSStepper) {
        guard !isSynchronizingUI else { return }
        commitColumnCount(sender.integerValue)
    }

    @objc private func columnCountFieldEdited(_ sender: NSTextField) {
        guard !isSynchronizingUI else { return }
        guard let value = Int(sender.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            synchronizeAppearance()
            return
        }
        commitColumnCount(value)
    }

    private func commitColumnCount(_ value: Int) {
        let columns = min(max(value, Config.UIConfig.minimumColumns), Config.UIConfig.maximumColumns)
        model.mutateUI { $0.columns = columns }
    }

    @objc private func accentColorChanged(_ sender: NSColorWell) {
        guard !isSynchronizingUI, let key = sender.identifier?.rawValue,
            let slot = Self.accentSlots.first(where: { $0.key == key })
        else { return }
        let hex = AudioFXPalette.hex(from: sender.color)
        model.mutateUI { slot.set(&$0, hex) }
    }

    @objc private func restoreDefaultAppearance() {
        model.mutateUI { $0 = .default }
    }
}
