import AppKit
import Foundation

// MARK: - Preamp

@MainActor
final class AudioFXPreampPageViewController: AudioFXScrollablePageViewController, AudioFXEditorPage,
    AudioFXLiveMeteringPage
{
    private let model: AudioFXEditorModel
    private let meterStrip = AudioFXStageMeterStripView()
    private let gainControl: AudioFXParameterControl
    private let sidechainLabel = NSTextField(labelWithString: "")
    private var isSynchronizing = false

    var liveMeterFocusStageID: String? { "preamp" }

    override func makeRightDockedMeter() -> AudioFXStageMeterStripView? { meterStrip }

    init(model: AudioFXEditorModel) {
        self.model = model
        gainControl = AudioFXParameterControl(descriptor: Self.gainDescriptor, value: 0)
        super.init(
            title: "Preamp",
            subtitle: "A dedicated gain stage in the processing chain. This is not Synthetic Pre Gain — every other effect still has its own optional pre-gain insert."
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        super.loadView()
        meterStrip.update(nil, unavailableMessage: "Waiting for live audio…")
        addFullWidth(makeGainCard())
        updateFromModel()
    }

    func updateFromModel() {
        guard isViewLoaded else { return }
        isSynchronizing = true
        defer { isSynchronizing = false }
        gainControl.setValue(model.config.preamp.gainDB)
        sidechainLabel.isHidden = true
    }

    func updateLiveMeters(_ snapshot: LevelsWindowSnapshot) {
        updateSidechainVisualization(snapshot)
        guard let index = snapshot.rows.firstIndex(where: { $0.stageID == "preamp" }) else {
            meterStrip.update(
                nil,
                unavailableMessage: "Place Preamp in the processing chain to meter this stage."
            )
            return
        }
        let row = snapshot.rows[index]
        let previous = index > 0 ? snapshot.rows[index - 1] : nil
        meterStrip.update(
            AudioFXStageMeterReading(
                inputRMSDB: previous?.rmsDB,
                inputPeakDB: previous?.peakDB,
                outputRMSDB: row.rmsDB,
                outputPeakDB: row.peakDB,
                changeKind: row.changeKind,
                changeDB: row.changeDB,
                inputRMSLeftDB: previous?.rmsLeftDB,
                inputRMSRightDB: previous?.rmsRightDB,
                inputPeakLeftDB: previous?.peakLeftDB,
                inputPeakRightDB: previous?.peakRightDB,
                outputRMSLeftDB: row.rmsLeftDB,
                outputRMSRightDB: row.rmsRightDB,
                outputPeakLeftDB: row.peakLeftDB,
                outputPeakRightDB: row.peakRightDB,
                gainReductionLeftDB: row.gainReductionLeftDB,
                gainReductionRightDB: row.gainReductionRightDB
            ))
    }

    private func makeGainCard() -> NSView {
        let card = AudioFXControlStyle.card()
        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        card.addSubview(stack)
        stack.addArrangedSubview(makeSectionTitle("Gain"))
        gainControl.onValidationMessage = { [weak self] message in
            if let message { self?.model.setStatus(message, isError: true) }
        }
        gainControl.onChange = { [weak self] value in
            guard let self, !self.isSynchronizing else { return }
            self.model.mutateLive { $0.preamp.gainDB = value }
        }
        stack.addArrangedSubview(gainControl)
        gainControl.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        sidechainLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        sidechainLabel.textColor = AudioFXPalette.teal
        sidechainLabel.setAccessibilityLabel("Live preamp sidechain value")
        sidechainLabel.isHidden = true
        stack.addArrangedSubview(sidechainLabel)
        sidechainLabel.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -16),
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 14),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -15),
        ])
        return card
    }

    private func updateSidechainVisualization(_ snapshot: LevelsWindowSnapshot) {
        let target = AudioFXSidechainTarget.preampGain
        let isTargeted = model.config.sidechainRoutes.contains { AudioFXSidechainRouting.target(for: $0) == target }
        guard isTargeted else {
            gainControl.setValue(model.config.preamp.gainDB)
            sidechainLabel.isHidden = true
            return
        }
        let offset =
            AudioFXSidechainRouting.appliedOffsets(
                routes: model.config.sidechainRoutes,
                offsetsByRoute: snapshot.sidechainOffsetsByRoute
            )[target] ?? 0
        guard let live = AudioFXSidechainRouting.effectiveValue(for: target, offsetDB: offset, config: model.config) else { return }
        gainControl.setValue(live)
        sidechainLabel.stringValue = String(
            format: "SIDECHAIN %+.2f dB   •   BASE %+.2f dB   →   LIVE %+.2f dB",
            offset,
            model.config.preamp.gainDB,
            live
        )
        sidechainLabel.textColor = abs(offset) >= 0.01 ? AudioFXPalette.teal : AudioFXPalette.secondaryText
        sidechainLabel.isHidden = false
    }

    private static let gainDescriptor = EffectParameterDescriptor(
        key: "gain_db", label: "Preamp Gain", auAddress: nil, valueKind: .number,
        minimumValue: -96, maximumValue: 24, defaultValue: 0,
        unit: .decibels, displayScale: .linear, choices: [], aliases: [],
        help: "Gain applied by the dedicated preamp stage in the processing chain.", isWritable: true
    )
}

// MARK: - Parametric EQ editor

@MainActor
final class AudioFXEQPageViewController: AudioFXScrollablePageViewController, AudioFXEditorPage,
    AudioFXLiveMeteringPage, NSTableViewDataSource, NSTableViewDelegate
{
    private let model: AudioFXEditorModel
    private let graph = AudioFXEQResponseGraphView()
    private let meterStrip = AudioFXStageMeterStripView()
    private let table = NSTableView()
    private let selectedLabel = NSTextField(labelWithString: "")
    private let sidechainLabel = NSTextField(labelWithString: "")
    private let filterPopup = NSPopUpButton()
    private let frequencyControl: AudioFXParameterControl
    private let gainControl: AudioFXParameterControl
    private let bandwidthControl: AudioFXParameterControl
    private var selectedBand = 0
    private var isSynchronizing = false

    var liveMeterFocusStageID: String? { "eq" }

    override func makeRightDockedMeter() -> AudioFXStageMeterStripView? { meterStrip }

    func updateLiveMeters(_ snapshot: LevelsWindowSnapshot) {
        updateSidechainVisualization(snapshot)
        guard let index = snapshot.rows.firstIndex(where: { $0.stageID == "eq" }) else {
            meterStrip.update(
                nil,
                unavailableMessage: "Add an EQ band to place the parametric EQ in the running chain."
            )
            graph.updateSpectrum(preBinsDB: nil, postBinsDB: nil, binFrequencies: [])
            return
        }
        let row = snapshot.rows[index]
        let previous = index > 0 ? snapshot.rows[index - 1] : nil
        meterStrip.update(
            AudioFXStageMeterReading(
                inputRMSDB: previous?.rmsDB,
                inputPeakDB: previous?.peakDB,
                outputRMSDB: row.rmsDB,
                outputPeakDB: row.peakDB,
                changeKind: row.changeKind,
                changeDB: row.changeDB,
                inputRMSLeftDB: previous?.rmsLeftDB,
                inputRMSRightDB: previous?.rmsRightDB,
                inputPeakLeftDB: previous?.peakLeftDB,
                inputPeakRightDB: previous?.peakRightDB,
                outputRMSLeftDB: row.rmsLeftDB,
                outputRMSRightDB: row.rmsRightDB,
                outputPeakLeftDB: row.peakLeftDB,
                outputPeakRightDB: row.peakRightDB,
                gainReductionLeftDB: row.gainReductionLeftDB,
                gainReductionRightDB: row.gainReductionRightDB
            ))
        if let spectrum = snapshot.spectrum, spectrum.stageID == "eq" {
            graph.updateSpectrum(
                preBinsDB: spectrum.preBinsDB,
                postBinsDB: spectrum.postBinsDB,
                binFrequencies: spectrum.binFrequencies
            )
        }
    }

    init(model: AudioFXEditorModel) {
        self.model = model
        frequencyControl = AudioFXParameterControl(descriptor: Self.frequencyDescriptor, value: 1_000)
        gainControl = AudioFXParameterControl(descriptor: Self.gainDescriptor, value: 0)
        bandwidthControl = AudioFXParameterControl(descriptor: Self.bandwidthDescriptor, value: 1)
        super.init(
            title: "Parametric EQ",
            subtitle: "Drag a numbered handle to change frequency and gain. Hold Option while dragging horizontally to change bandwidth, or use the precise controls below."
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        super.loadView()
        graph.translatesAutoresizingMaskIntoConstraints = false
        graph.heightAnchor.constraint(equalToConstant: 340).isActive = true
        graph.onSelectBand = { [weak self] index in self?.selectBand(index) }
        graph.onEditBand = { [weak self] index, band, kind in self?.applyGraphEdit(index: index, band: band, kind: kind) }
        meterStrip.update(nil, unavailableMessage: "Waiting for live audio…")
        addFullWidth(graph)
        addFullWidth(
            AudioFXDisclosureSection(
                title: "Bands",
                expanded: false,
                content: makeBandListCard()
            ))
        addFullWidth(makeSelectedBandCard())
        updateFromModel()
    }

    func updateFromModel() {
        guard isViewLoaded else { return }
        isSynchronizing = true
        defer { isSynchronizing = false }
        let bands = model.config.eqBands
        if bands.isEmpty { selectedBand = 0 } else { selectedBand = min(max(selectedBand, 0), bands.count - 1) }
        graph.sampleRate = model.config.device.sampleRate
        graph.preampGainDB = 0
        graph.bands = bands.map {
            AudioFXEQGraphBand(filterType: $0.filterType, frequency: $0.frequency, gainDB: $0.gainDB, bandwidth: $0.bandwidth)
        }
        graph.selectedBandIndex = bands.isEmpty ? nil : selectedBand
        table.reloadData()
        if bands.indices.contains(selectedBand) {
            table.selectRowIndexes(IndexSet(integer: selectedBand), byExtendingSelection: false)
            let band = bands[selectedBand]
            selectedLabel.stringValue = "Band \(selectedBand + 1)"
            filterPopup.selectItem(withTitle: filterTitle(band.filterType))
            frequencyControl.setValue(band.frequency)
            gainControl.setValue(band.gainDB)
            bandwidthControl.setValue(band.bandwidth)
            setBandControlsEnabled(true)
        } else {
            selectedLabel.stringValue = "No band selected"
            setBandControlsEnabled(false)
        }
        sidechainLabel.isHidden = true
    }

    private func makeBandListCard() -> NSView {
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
        table.rowHeight = 27
        table.intercellSpacing = NSSize(width: 4, height: 1)
        table.selectionHighlightStyle = .regular
        table.dataSource = self
        table.delegate = self
        table.usesAlternatingRowBackgroundColors = false
        for (id, heading, width) in [
            ("band", "Band", 60.0),
            ("type", "Filter", 180.0),
            ("frequency", "Frequency", 120.0),
            ("gain", "Gain", 100.0),
            ("bandwidth", "Bandwidth", 110.0),
        ] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            column.title = heading
            column.width = width
            column.minWidth = min(width, 70)
            table.addTableColumn(column)
        }
        scroller.documentView = table
        card.addSubview(scroller)

        let add = AudioFXControlStyle.button("Add Band")
        add.translatesAutoresizingMaskIntoConstraints = false
        add.target = self
        add.action = #selector(addBand)
        add.contentTintColor = AudioFXPalette.teal
        let remove = AudioFXControlStyle.button("Remove")
        remove.translatesAutoresizingMaskIntoConstraints = false
        remove.target = self
        remove.action = #selector(removeBand)
        remove.contentTintColor = AudioFXPalette.coral
        card.addSubview(add)
        card.addSubview(remove)

        NSLayoutConstraint.activate([
            scroller.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
            scroller.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14),
            scroller.topAnchor.constraint(equalTo: card.topAnchor, constant: 14),
            scroller.heightAnchor.constraint(equalToConstant: 210),
            add.leadingAnchor.constraint(equalTo: scroller.leadingAnchor),
            add.topAnchor.constraint(equalTo: scroller.bottomAnchor, constant: 10),
            remove.leadingAnchor.constraint(equalTo: add.trailingAnchor, constant: 8),
            remove.centerYAnchor.constraint(equalTo: add.centerYAnchor),
            add.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -14),
        ])
        return card
    }

    private func makeSelectedBandCard() -> NSView {
        let card = AudioFXControlStyle.card()
        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 11
        card.addSubview(stack)

        selectedLabel.font = .systemFont(ofSize: 16, weight: .bold)
        selectedLabel.textColor = AudioFXPalette.primaryText
        stack.addArrangedSubview(selectedLabel)

        sidechainLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        sidechainLabel.textColor = AudioFXPalette.teal
        sidechainLabel.setAccessibilityLabel("Live selected EQ band sidechain value")
        sidechainLabel.isHidden = true
        stack.addArrangedSubview(sidechainLabel)
        sidechainLabel.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        filterPopup.removeAllItems()
        filterPopup.addItems(withTitles: ["Parametric", "Low Shelf", "High Shelf", "Low Pass", "High Pass", "Band Pass", "Notch"])
        filterPopup.target = self
        filterPopup.action = #selector(filterTypeChanged)
        filterPopup.setAccessibilityLabel("Selected EQ band filter type")
        stack.addArrangedSubview(filterPopup)

        for control in [frequencyControl, gainControl, bandwidthControl] {
            control.onValidationMessage = { [weak self] message in
                if let message { self?.model.setStatus(message, isError: true) }
            }
            stack.addArrangedSubview(control)
            control.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        frequencyControl.onChange = { [weak self] value in self?.editSelected { $0.frequency = value } }
        gainControl.onChange = { [weak self] value in self?.editSelected { $0.gainDB = value } }
        bandwidthControl.onChange = { [weak self] value in self?.editSelected { $0.bandwidth = value } }

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -16),
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 15),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -16),
        ])
        return card
    }

    private func updateSidechainVisualization(_ snapshot: LevelsWindowSnapshot) {
        let offsets = AudioFXSidechainRouting.appliedOffsets(
            routes: model.config.sidechainRoutes,
            offsetsByRoute: snapshot.sidechainOffsetsByRoute
        )
        let targets = Set(model.config.sidechainRoutes.compactMap(AudioFXSidechainRouting.target(for:)))
        var liveBands = model.config.eqBands
        for target in targets {
            guard let control = target.equalizerControl, liveBands.indices.contains(control.index),
                let live = snapshot.sidechainTargetValues?[target.key]
                    ?? AudioFXSidechainRouting.effectiveValue(
                        for: target,
                        offsetDB: offsets[target] ?? 0,
                        config: model.config
                    )
            else { continue }
            control.parameter.apply(live, to: &liveBands[control.index])
        }
        graph.bands = liveBands.map {
            AudioFXEQGraphBand(filterType: $0.filterType, frequency: $0.frequency, gainDB: $0.gainDB, bandwidth: $0.bandwidth)
        }

        guard liveBands.indices.contains(selectedBand) else {
            sidechainLabel.isHidden = true
            return
        }
        let liveBand = liveBands[selectedBand]
        frequencyControl.setValue(liveBand.frequency)
        gainControl.setValue(liveBand.gainDB)
        bandwidthControl.setValue(liveBand.bandwidth)
        filterPopup.selectItem(withTitle: filterTitle(liveBand.filterType))
        let selectedTargets = targets.filter { $0.equalizerControl?.index == selectedBand }.sorted { $0.key < $1.key }
        sidechainLabel.stringValue = selectedTargets.compactMap { target in
            guard let control = target.equalizerControl else { return nil }
            let base = control.parameter.value(in: model.config.eqBands[selectedBand])
            let live = control.parameter.value(in: liveBand)
            return "\(control.parameter.label)   BASE \(AudioFXSidechainRouting.formattedValue(base, unit: control.parameter.unit))"
                + "   →   LIVE \(AudioFXSidechainRouting.formattedValue(live, unit: control.parameter.unit))"
        }.joined(separator: "   •   ")
        sidechainLabel.textColor = AudioFXPalette.teal
        sidechainLabel.isHidden = selectedTargets.isEmpty
    }

    func numberOfRows(in tableView: NSTableView) -> Int {
        model.config.eqBands.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard model.config.eqBands.indices.contains(row), let tableColumn else { return nil }
        let band = model.config.eqBands[row]
        let text: String
        switch tableColumn.identifier.rawValue {
        case "band": text = "\(row + 1)"
        case "type": text = filterTitle(band.filterType)
        case "frequency":
            text =
                band.frequency >= 1_000
                ? String(format: "%.2f kHz", band.frequency / 1_000)
                : String(format: "%.0f Hz", band.frequency)
        case "gain": text = String(format: "%+.2f dB", band.gainDB)
        case "bandwidth": text = String(format: "%.2f oct", band.bandwidth)
        default: text = ""
        }
        let field = NSTextField(labelWithString: text)
        field.font =
            tableColumn.identifier.rawValue == "band"
            ? .monospacedDigitSystemFont(ofSize: 11, weight: .bold)
            : .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        field.textColor =
            tableColumn.identifier.rawValue == "band"
            ? handleColor(row)
            : AudioFXPalette.primaryText
        field.lineBreakMode = .byTruncatingTail
        return field
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !isSynchronizing, table.selectedRow >= 0 else { return }
        selectBand(table.selectedRow)
    }

    private func selectBand(_ index: Int) {
        guard model.config.eqBands.indices.contains(index) else { return }
        selectedBand = index
        updateFromModel()
    }

    private func applyGraphEdit(index: Int, band: AudioFXEQGraphBand, kind: AudioFXEQGraphEditKind) {
        guard !isSynchronizing, model.config.eqBands.indices.contains(index) else { return }
        selectedBand = index
        model.mutateLive { config in
            switch kind {
            case .frequencyAndGain:
                config.eqBands[index].frequency = band.frequency
                config.eqBands[index].gainDB = band.gainDB
            case .bandwidth:
                config.eqBands[index].bandwidth = band.bandwidth
            }
        }
    }

    private func editSelected(_ body: @escaping (inout Config.EQBand) -> Void) {
        guard !isSynchronizing, model.config.eqBands.indices.contains(selectedBand) else { return }
        let index = selectedBand
        model.mutateLive { config in body(&config.eqBands[index]) }
    }

    @objc private func filterTypeChanged() {
        guard !isSynchronizing, let title = filterPopup.selectedItem?.title else { return }
        editSelected { $0.filterType = self.filterID(title) }
    }

    @objc private func addBand() {
        let previous = model.config.eqBands.last?.frequency ?? 500
        let frequency = min(max(previous * 2, AudioFXBiquadResponse.passbandMinimumHz), AudioFXBiquadResponse.passbandMaximumHz)
        model.mutateStructure { config in
            config.eqBands.append(Config.EQBand(frequency: frequency, gainDB: 0, bandwidth: 1, filterType: "parametric"))
        }
        selectedBand = max(0, model.config.eqBands.count - 1)
        updateFromModel()
    }

    @objc private func removeBand() {
        guard model.config.eqBands.indices.contains(selectedBand) else { return }
        let index = selectedBand
        model.mutateStructure { $0.eqBands.remove(at: index) }
        selectedBand = min(index, max(0, model.config.eqBands.count - 1))
        updateFromModel()
    }

    private func setBandControlsEnabled(_ enabled: Bool) {
        filterPopup.isEnabled = enabled
        frequencyControl.isHidden = !enabled
        gainControl.isHidden = !enabled
        bandwidthControl.isHidden = !enabled
    }

    private func filterTitle(_ id: String) -> String {
        switch id.lowercased().replacingOccurrences(of: "-", with: "_") {
        case "low_shelf", "resonant_low_shelf": return "Low Shelf"
        case "high_shelf", "resonant_high_shelf": return "High Shelf"
        case "low_pass", "resonant_low_pass": return "Low Pass"
        case "high_pass", "resonant_high_pass": return "High Pass"
        case "band_pass": return "Band Pass"
        case "band_stop", "notch": return "Notch"
        default: return "Parametric"
        }
    }

    private func filterID(_ title: String) -> String {
        switch title {
        case "Low Shelf": return "low_shelf"
        case "High Shelf": return "high_shelf"
        case "Low Pass": return "low_pass"
        case "High Pass": return "high_pass"
        case "Band Pass": return "band_pass"
        case "Notch": return "band_stop"
        default: return "parametric"
        }
    }

    private func handleColor(_ index: Int) -> NSColor {
        switch index % 3 {
        case 0: return AudioFXPalette.coral
        case 1: return AudioFXPalette.yellow
        default: return AudioFXPalette.teal
        }
    }

    private static let frequencyDescriptor = EffectParameterDescriptor(
        key: "frequency", label: "Frequency", auAddress: nil, valueKind: .number,
        minimumValue: AudioFXBiquadResponse.passbandMinimumHz, maximumValue: AudioFXBiquadResponse.passbandMaximumHz, defaultValue: 1_000,
        unit: .hertz, displayScale: .logarithmic, choices: [], aliases: [],
        help: "Center or corner frequency on a logarithmic scale.", isWritable: true
    )
    private static let gainDescriptor = EffectParameterDescriptor(
        key: "gain_db", label: "Gain", auAddress: nil, valueKind: .number,
        minimumValue: -24, maximumValue: 24, defaultValue: 0,
        unit: .decibels, displayScale: .linear, choices: [], aliases: [],
        help: "Boost or cut at this band's center frequency.", isWritable: true
    )
    private static let bandwidthDescriptor = EffectParameterDescriptor(
        key: "bandwidth", label: "Bandwidth / Q", auAddress: nil, valueKind: .number,
        minimumValue: 0.05, maximumValue: 10, defaultValue: 1,
        unit: .octaves, displayScale: .logarithmic, choices: [], aliases: [],
        help: "Bandwidth in octaves. Narrower bandwidth corresponds to a higher Q.", isWritable: true
    )
}
