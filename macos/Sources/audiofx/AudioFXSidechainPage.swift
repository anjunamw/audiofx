import AppKit
import Foundation

@MainActor
final class AudioFXSidechainPageViewController: AudioFXScrollablePageViewController, AudioFXEditorPage,
    AudioFXLiveMeteringPage
{
    private let model: AudioFXEditorModel
    private let catalog: EffectCatalog
    private let routesStack = NSStackView()
    private var cards: [AudioFXSidechainRouteCard] = []
    private var structureSignature = ""
    private var latestSnapshot: LevelsWindowSnapshot?

    var liveMeterFocusStageID: String? { nil }

    init(model: AudioFXEditorModel, catalog: EffectCatalog) {
        self.model = model
        self.catalog = catalog
        super.init(
            title: "Sidechains",
            subtitle:
                "Route any live effect parameter or meter signal into writable controls. Sends add source × amount to the saved destination value; Invert reverses the sign. Parameters send their current setting; meters send measured activity. The main path stays at 100%."
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        super.loadView()
        routesStack.orientation = .vertical
        routesStack.alignment = .leading
        routesStack.spacing = 14
        addFullWidth(routesStack)

        let addButton = AudioFXControlStyle.button("Add Sidechain")
        addButton.target = self
        addButton.action = #selector(addRoute)
        addButton.contentTintColor = AudioFXPalette.teal
        addButton.setAccessibilityLabel("Add sidechain route")
        addFullWidth(addButton)
        updateFromModel()
    }

    func updateFromModel() {
        guard isViewLoaded else { return }
        let routeSignature = model.config.sidechainRoutes.map {
            "\($0.source)|\($0.target)|\($0.parameter)"
        }.joined(separator: ";")
        let effectSignature = model.config.effects.keys.sorted().map { key in
            "\(key)|\(model.config.effects[key]?.effectType ?? key)|\(model.config.effects[key]?.name ?? "")|\(model.config.effects[key]?.enabled == true)"
        }.joined(separator: ";")
        let signature = routeSignature + effectSignature + model.config.effectOrder.joined(separator: "|") + "|\(model.config.eqBands.count)"
        if signature != structureSignature || cards.count != model.config.sidechainRoutes.count {
            rebuildCards()
            structureSignature = signature
        } else {
            for (index, card) in cards.enumerated() where model.config.sidechainRoutes.indices.contains(index) {
                card.synchronize(
                    route: model.config.sidechainRoutes[index],
                    config: model.config
                )
            }
        }
        updateLiveCards()
    }

    func updateLiveMeters(_ snapshot: LevelsWindowSnapshot) {
        latestSnapshot = snapshot
        updateLiveCards()
    }

    private func rebuildCards() {
        for child in routesStack.arrangedSubviews {
            routesStack.removeArrangedSubview(child)
            child.removeFromSuperview()
        }
        cards.removeAll(keepingCapacity: true)

        if model.config.sidechainRoutes.isEmpty {
            let empty = AudioFXControlStyle.card()
            let label = AudioFXControlStyle.label(
                "No sidechains configured. Add one, then select its source signal, destination effect, destination control, and send amount.",
                font: .systemFont(ofSize: 12),
                color: AudioFXPalette.secondaryText
            )
            label.translatesAutoresizingMaskIntoConstraints = false
            label.lineBreakMode = .byWordWrapping
            label.maximumNumberOfLines = 0
            empty.addSubview(label)
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: empty.leadingAnchor, constant: 16),
                label.trailingAnchor.constraint(equalTo: empty.trailingAnchor, constant: -16),
                label.topAnchor.constraint(equalTo: empty.topAnchor, constant: 15),
                label.bottomAnchor.constraint(equalTo: empty.bottomAnchor, constant: -15),
            ])
            routesStack.addArrangedSubview(empty)
            empty.widthAnchor.constraint(equalTo: routesStack.widthAnchor).isActive = true
            return
        }

        for (index, route) in model.config.sidechainRoutes.enumerated() {
            let card = AudioFXSidechainRouteCard(
                index: index,
                route: route,
                config: model.config,
                catalog: catalog
            )
            card.onSourceChanged = { [weak self] source in
                self?.setSource(
                    source,
                    metric: AudioFXSidechainRouting.defaultSourceMetric(
                        sourceID: source,
                        effects: self?.model.config.effects ?? [:]
                    ), at: index)
            }
            card.onSourceMetricChanged = { [weak self] metric in
                self?.setSourceMetric(metric, at: index)
            }
            card.onTargetChanged = { [weak self] target, parameter in
                self?.setTarget(target, parameter: parameter, at: index)
            }
            card.onParameterChanged = { [weak self] parameter in
                self?.setParameter(parameter, at: index)
            }
            card.onAmountChanged = { [weak self] amount in
                self?.setAmount(amount, at: index)
            }
            card.onInvertChanged = { [weak self] inverted in
                guard let self, self.model.config.sidechainRoutes.indices.contains(index) else { return }
                self.model.mutateLive { $0.sidechainRoutes[index].inverted = inverted }
            }
            card.onAttackChanged = { [weak self] attack in
                self?.setAttack(attack, at: index)
            }
            card.onReleaseChanged = { [weak self] release in
                self?.setRelease(release, at: index)
            }
            card.onRemove = { [weak self] in
                self?.removeRoute(at: index)
            }
            cards.append(card)
            routesStack.addArrangedSubview(card)
            card.widthAnchor.constraint(equalTo: routesStack.widthAnchor).isActive = true
        }
    }

    private func updateLiveCards() {
        var activityDBBySource: [String: Double] = [:]
        var activityDBByRoute: [String: Double] = [:]
        for route in model.config.sidechainRoutes {
            let row = latestSnapshot?.rows.first { $0.stageID == route.source }
            if let activityDB = latestSnapshot?.sidechainSourceValuesByRoute[AudioFXSidechainRouting.routeKey(route)]
                ?? AudioFXSidechainRouting.activityDB(row: row, metric: route.sourceMetric)
            {
                activityDBBySource[route.source] = activityDB
                activityDBByRoute[AudioFXSidechainRouting.routeKey(route)] = activityDB
            }
        }
        let totalOffsets = AudioFXSidechainRouting.offsets(
            routes: model.config.sidechainRoutes,
            activityDBBySource: activityDBBySource,
            activityDBByRoute: activityDBByRoute
        )
        for (index, card) in cards.enumerated() where model.config.sidechainRoutes.indices.contains(index) {
            let route = model.config.sidechainRoutes[index]
            let target = AudioFXSidechainRouting.target(for: route)
            let routeKey = AudioFXSidechainRouting.routeKey(route)
            let appliedRouteOffset = latestSnapshot?.sidechainOffsetsByRoute[routeKey].map(Double.init)
            let matchingAppliedOffsets =
                latestSnapshot?.sidechainOffsetsByRoute.filter { key, _ in
                    model.config.sidechainRoutes.contains { candidate in
                        AudioFXSidechainRouting.routeKey(candidate) == key
                            && candidate.target == route.target
                            && candidate.parameter == route.parameter
                    }
                } ?? [:]
            let appliedTargetOffset =
                matchingAppliedOffsets.isEmpty
                ? nil
                : matchingAppliedOffsets.values.map(Double.init).reduce(0, +)
            card.updateLive(
                route: route,
                sourceActivityDB: activityDBByRoute[routeKey],
                routeOffsetDB: appliedRouteOffset
                    ?? activityDBByRoute[routeKey].map {
                        $0 * route.amountMultiplier * (route.inverted ? -1 : 1)
                    },
                totalOffsetDB: appliedTargetOffset ?? target.flatMap { totalOffsets[$0] },
                runtimeValue: target.flatMap { latestSnapshot?.sidechainTargetValues?[$0.key] },
                runtimeReported: latestSnapshot?.sidechainTargetValues != nil
            )
        }
    }

    private func setSource(_ source: String, metric: String, at index: Int) {
        guard model.config.sidechainRoutes.indices.contains(index) else { return }
        model.mutateStructure {
            $0.sidechainRoutes[index].source = source
            $0.sidechainRoutes[index].sourceMetric = metric
        }
    }

    private func setSourceMetric(_ metric: String, at index: Int) {
        guard model.config.sidechainRoutes.indices.contains(index) else { return }
        model.mutateLive { $0.sidechainRoutes[index].sourceMetric = metric }
    }

    private func setTarget(_ target: String, parameter: String, at index: Int) {
        guard model.config.sidechainRoutes.indices.contains(index) else { return }
        model.mutateStructure { config in
            config.sidechainRoutes[index].target = target
            config.sidechainRoutes[index].parameter = parameter
        }
    }

    private func setParameter(_ parameter: String, at index: Int) {
        guard model.config.sidechainRoutes.indices.contains(index) else { return }
        model.mutateStructure { $0.sidechainRoutes[index].parameter = parameter }
    }

    private func setAmount(_ amount: Double, at index: Int) {
        guard model.config.sidechainRoutes.indices.contains(index) else { return }
        guard Config.SidechainRoute.isValidMultiplier(amount) else {
            model.setStatus(Config.SidechainRoute.amountValidationMessage, isError: true)
            return
        }
        model.mutateLive { $0.sidechainRoutes[index].amountMultiplier = amount }
    }

    private func setAttack(_ attack: Double, at index: Int) {
        guard model.config.sidechainRoutes.indices.contains(index) else { return }
        model.mutateLive {
            $0.sidechainRoutes[index].attackMs = min(
                max(attack, Config.SidechainRoute.minimumAttackMs),
                Config.SidechainRoute.maximumAttackMs
            )
        }
    }

    private func setRelease(_ release: Double, at index: Int) {
        guard model.config.sidechainRoutes.indices.contains(index) else { return }
        model.mutateLive {
            $0.sidechainRoutes[index].releaseMs = min(
                max(release, Config.SidechainRoute.minimumReleaseMs),
                Config.SidechainRoute.maximumReleaseMs
            )
        }
    }

    private func removeRoute(at index: Int) {
        guard model.config.sidechainRoutes.indices.contains(index) else { return }
        model.mutateStructure { $0.sidechainRoutes.remove(at: index) }
    }

    @objc private func addRoute() {
        guard let route = AudioFXSidechainRouting.defaultRoute(config: model.config, catalog: catalog) else {
            model.setStatus("Add at least one enabled source stage and one writable destination before creating a sidechain.", isError: true)
            return
        }
        model.mutateStructure { $0.sidechainRoutes.append(route) }
    }
}

@MainActor
final class AudioFXSidechainRouteCard: NSView {
    private let routeIndex: Int
    private var config: Config
    private let catalog: EffectCatalog
    private let sourcePopup = NSPopUpButton()
    private let sourceMetricPopup = NSPopUpButton()
    private let targetPopup = NSPopUpButton()
    private let parameterPopup = NSPopUpButton()
    private let invertButton = NSButton(checkboxWithTitle: "Invert", target: nil, action: nil)
    private let mappingLabel = NSTextField(wrappingLabelWithString: "")
    private let attackControl: AudioFXParameterControl
    private let releaseControl: AudioFXParameterControl
    private let amountControl: AudioFXParameterControl
    private let amountLabel = NSTextField(labelWithString: "")
    private let validationLabel = NSTextField(labelWithString: "")
    private let liveLabel = NSTextField(labelWithString: "")
    private var isSynchronizing = false

    var onSourceChanged: ((String) -> Void)?
    var onSourceMetricChanged: ((String) -> Void)?
    var onTargetChanged: ((String, String) -> Void)?
    var onParameterChanged: ((String) -> Void)?
    var onAmountChanged: ((Double) -> Void)?
    var onInvertChanged: ((Bool) -> Void)?
    var onAttackChanged: ((Double) -> Void)?
    var onReleaseChanged: ((Double) -> Void)?
    var onRemove: (() -> Void)?

    init(index: Int, route: Config.SidechainRoute, config: Config, catalog: EffectCatalog) {
        routeIndex = index
        self.config = config
        self.catalog = catalog
        attackControl = AudioFXParameterControl(descriptor: Self.attackDescriptor, value: route.attackMs)
        releaseControl = AudioFXParameterControl(descriptor: Self.releaseDescriptor, value: route.releaseMs)
        amountControl = AudioFXParameterControl(descriptor: Self.amountDescriptor, value: route.amountMultiplier)
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = AudioFXPalette.raisedSurface.cgColor
        layer?.cornerRadius = 10
        layer?.borderWidth = 1
        layer?.borderColor = AudioFXPalette.border.cgColor
        build(route: route)
        synchronize(route: route, config: config)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func synchronize(route: Config.SidechainRoute, config: Config) {
        self.config = config
        isSynchronizing = true
        configureSourceMetricPopup(selected: route.sourceMetric)
        attackControl.setValue(route.attackMs)
        releaseControl.setValue(route.releaseMs)
        amountControl.setValue(route.amountMultiplier)
        invertButton.state = route.inverted ? .on : .off
        let sourceUnit = AudioFXSidechainRouting.sourceUnit(route: route, config: config, catalog: catalog).symbol ?? "source unit"
        let targetUnit = AudioFXSidechainRouting.targetUnit(route: route, config: config, catalog: catalog).symbol ?? "destination unit"
        let signedAmount = route.amountMultiplier * (route.inverted ? -1 : 1)
        mappingLabel.stringValue = "1 \(sourceUnit) → \(String(format: "%+.4g", signedAmount)) \(targetUnit), added to the saved destination value. Destination ranges and discrete steps apply."
        amountLabel.stringValue = String(format: "%.4g× = %.4g%%", route.amountMultiplier, route.amountPercent)
        isSynchronizing = false
    }

    func updateLive(
        route: Config.SidechainRoute,
        sourceActivityDB: Double?,
        routeOffsetDB: Double?,
        totalOffsetDB: Double?,
        runtimeValue: Double? = nil,
        runtimeReported: Bool = false
    ) {
        if runtimeReported, runtimeValue == nil {
            liveLabel.stringValue = "Destination unavailable in the effect's current mode. No live value is being applied."
            liveLabel.textColor = AudioFXPalette.mutedText
            return
        }
        if runtimeReported, sourceActivityDB == nil, case .parameter = AudioFXSidechainSourceMetric(rawValue: route.sourceMetric) {
            liveLabel.stringValue = "Source parameter currently unavailable; the send releases toward zero."
            liveLabel.textColor = AudioFXPalette.mutedText
            return
        }
        guard let sourceActivityDB,
            let target = AudioFXSidechainRouting.target(for: route),
            let totalOffsetDB
        else {
            liveLabel.stringValue = "Waiting for live source activity…"
            liveLabel.textColor = AudioFXPalette.mutedText
            return
        }
        let offsets = AudioFXSidechainRouting.offsets(
            routes: [route],
            activityDBBySource: [route.source: sourceActivityDB],
            activityDBByRoute: [AudioFXSidechainRouting.routeKey(route): sourceActivityDB]
        )
        let routeOffset = routeOffsetDB ?? offsets[target] ?? 0
        guard let base = AudioFXSidechainRouting.baseValue(for: target, config: config, catalog: catalog),
            let effective = runtimeValue
                ?? AudioFXSidechainRouting.effectiveValue(
                    for: target,
                    offsetDB: totalOffsetDB,
                    config: config,
                    catalog: catalog
                )
        else {
            liveLabel.stringValue = "The selected target is unavailable."
            liveLabel.textColor = AudioFXPalette.coral
            return
        }
        let sourceUnit = AudioFXSidechainRouting.sourceUnit(route: route, config: config, catalog: catalog)
        let targetUnit = AudioFXSidechainRouting.targetUnit(route: route, config: config, catalog: catalog)
        liveLabel.stringValue =
            "SOURCE \(AudioFXSidechainRouting.formattedValue(sourceActivityDB, unit: sourceUnit, signed: true))"
            + "   •   SEND \(AudioFXSidechainRouting.formattedValue(routeOffset, unit: targetUnit, signed: true))"
            + "   •   TOTAL \(AudioFXSidechainRouting.formattedValue(effective - base, unit: targetUnit, signed: true))"
            + "   •   BASE \(AudioFXSidechainRouting.formattedValue(base, unit: targetUnit))"
            + "   →   LIVE \(AudioFXSidechainRouting.formattedValue(effective, unit: targetUnit))"
        liveLabel.textColor = abs(effective - base) >= 0.01 ? AudioFXPalette.teal : AudioFXPalette.secondaryText
    }

    private func build(route: Config.SidechainRoute) {
        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        addSubview(stack)

        let header = NSStackView()
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 8
        header.addArrangedSubview(
            AudioFXControlStyle.label(
                "SIDECHAIN \(routeIndex + 1)",
                font: .systemFont(ofSize: 10, weight: .bold),
                color: AudioFXPalette.yellow
            ))
        header.addArrangedSubview(NSView())
        let removeButton = AudioFXControlStyle.button("Remove")
        removeButton.target = self
        removeButton.action = #selector(removePressed)
        removeButton.contentTintColor = AudioFXPalette.coral
        removeButton.setAccessibilityLabel("Remove sidechain \(routeIndex + 1)")
        header.addArrangedSubview(removeButton)
        stack.addArrangedSubview(header)
        header.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        configureSourcePopup(selected: route.source)
        stack.addArrangedSubview(formRow(label: "Source effect", control: sourcePopup))
        configureSourceMetricPopup(selected: route.sourceMetric)
        stack.addArrangedSubview(formRow(label: "Source signal", control: sourceMetricPopup))
        stack.addArrangedSubview(
            formRow(
                label: "Main activity",
                control: AudioFXControlStyle.label("100% · unchanged", font: .monospacedDigitSystemFont(ofSize: 12, weight: .semibold), color: AudioFXPalette.teal)
            ))
        configureTargetPopup(selected: route.target)
        stack.addArrangedSubview(formRow(label: "Target effect", control: targetPopup))
        configureParameterPopup(targetID: route.target, selected: route.parameter)
        stack.addArrangedSubview(formRow(label: "Target control", control: parameterPopup))
        invertButton.target = self
        invertButton.action = #selector(invertChanged)
        invertButton.setAccessibilityLabel("Invert sidechain direction")
        invertButton.toolTip = "Reverse this send: positive source values lower the destination; negative source values raise it."
        stack.addArrangedSubview(invertButton)
        mappingLabel.font = .systemFont(ofSize: 11)
        mappingLabel.textColor = AudioFXPalette.secondaryText
        stack.addArrangedSubview(mappingLabel)
        mappingLabel.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        attackControl.onChange = { [weak self] value in
            guard let self, !self.isSynchronizing else { return }
            self.onAttackChanged?(value)
        }
        releaseControl.onChange = { [weak self] value in
            guard let self, !self.isSynchronizing else { return }
            self.onReleaseChanged?(value)
        }
        stack.addArrangedSubview(attackControl)
        stack.addArrangedSubview(releaseControl)
        attackControl.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        releaseControl.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        amountControl.onChange = { [weak self] value in
            guard let self, !self.isSynchronizing else { return }
            self.onAmountChanged?(value)
        }
        amountControl.onValidationMessage = { [weak self] message in
            guard let self else { return }
            self.validationLabel.stringValue = message ?? ""
            self.validationLabel.isHidden = message == nil
        }
        amountControl.validateValue = { value in
            Config.SidechainRoute.isValidMultiplier(value) ? nil : Config.SidechainRoute.amountValidationMessage
        }
        stack.addArrangedSubview(amountControl)
        amountControl.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        amountLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        amountLabel.textColor = AudioFXPalette.teal
        stack.addArrangedSubview(amountLabel)
        validationLabel.font = .systemFont(ofSize: 11)
        validationLabel.textColor = AudioFXPalette.coral
        validationLabel.isHidden = true
        stack.addArrangedSubview(validationLabel)

        liveLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        liveLabel.textColor = AudioFXPalette.mutedText
        liveLabel.lineBreakMode = .byTruncatingTail
        liveLabel.setAccessibilityLabel("Live sidechain activity")
        stack.addArrangedSubview(liveLabel)
        liveLabel.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 14),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -15),
        ])
    }

    private func configureSourcePopup(selected: String) {
        sourcePopup.removeAllItems()
        for option in AudioFXSidechainRouting.sourceOptions(config: config, catalog: catalog) {
            sourcePopup.addItem(withTitle: option.label)
            sourcePopup.lastItem?.representedObject = option.id
        }
        select(popup: sourcePopup, id: selected)
        sourcePopup.target = self
        sourcePopup.action = #selector(sourceChanged)
        sourcePopup.setAccessibilityLabel("Sidechain source effect")
    }

    private func configureSourceMetricPopup(selected: String) {
        sourceMetricPopup.removeAllItems()
        for option in AudioFXSidechainRouting.sourceMetricOptions(
            sourceID: sourcePopup.selectedItem?.representedObject as? String ?? "",
            config: config,
            catalog: catalog
        ) {
            sourceMetricPopup.addItem(withTitle: option.label)
            sourceMetricPopup.lastItem?.representedObject = option.id
        }
        let selectedSource = sourcePopup.selectedItem?.representedObject as? String ?? ""
        let resolvedSelection: String
        if case .parameter(let key) = AudioFXSidechainSourceMetric(rawValue: selected),
            let descriptor = AudioFXSidechainRouting.parameterDescriptor(stageID: selectedSource, key: key, config: config, catalog: catalog)
        {
            resolvedSelection = AudioFXSidechainSourceMetric.parameter(descriptor.key).rawValue
        } else {
            resolvedSelection = selected
        }
        select(popup: sourceMetricPopup, id: resolvedSelection)
        sourceMetricPopup.target = self
        sourceMetricPopup.action = #selector(sourceMetricChanged)
        sourceMetricPopup.setAccessibilityLabel("Sidechain source signal")
    }

    private func configureTargetPopup(selected: String) {
        targetPopup.removeAllItems()
        for option in AudioFXSidechainRouting.targetOptions(config: config, catalog: catalog) {
            targetPopup.addItem(withTitle: option.label)
            targetPopup.lastItem?.representedObject = option.id
        }
        select(popup: targetPopup, id: selected)
        targetPopup.target = self
        targetPopup.action = #selector(targetChanged)
        targetPopup.setAccessibilityLabel("Sidechain target effect")
    }

    private func configureParameterPopup(targetID: String, selected: String) {
        parameterPopup.removeAllItems()
        for option in AudioFXSidechainRouting.parameterOptions(targetID: targetID, config: config, catalog: catalog) {
            parameterPopup.addItem(withTitle: option.label)
            parameterPopup.lastItem?.representedObject = option.id
        }
        let resolvedKey = AudioFXSidechainRouting.parameterDescriptor(stageID: targetID, key: selected, config: config, catalog: catalog)?.key ?? selected
        select(popup: parameterPopup, id: resolvedKey)
        parameterPopup.target = self
        parameterPopup.action = #selector(parameterChanged)
        parameterPopup.setAccessibilityLabel("Sidechain target control")
    }

    private func select(popup: NSPopUpButton, id: String) {
        if let index = popup.itemArray.firstIndex(where: { ($0.representedObject as? String) == id }) {
            popup.selectItem(at: index)
        } else {
            popup.selectItem(at: -1)
        }
    }

    private func formRow(label: String, control: NSView) -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 12
        let title = AudioFXControlStyle.label(label, font: .systemFont(ofSize: 12, weight: .semibold))
        title.widthAnchor.constraint(equalToConstant: 130).isActive = true
        row.addArrangedSubview(title)
        row.addArrangedSubview(control)
        control.widthAnchor.constraint(greaterThanOrEqualToConstant: 320).isActive = true
        row.addArrangedSubview(NSView())
        return row
    }

    @objc private func sourceChanged() {
        guard let source = sourcePopup.selectedItem?.representedObject as? String else { return }
        onSourceChanged?(source)
    }

    @objc private func sourceMetricChanged() {
        guard let metric = sourceMetricPopup.selectedItem?.representedObject as? String else { return }
        onSourceMetricChanged?(metric)
    }

    @objc private func targetChanged() {
        guard let target = targetPopup.selectedItem?.representedObject as? String,
            let parameter = AudioFXSidechainRouting.parameterOptions(
                targetID: target,
                config: config,
                catalog: catalog
            ).first
        else { return }
        onTargetChanged?(target, parameter.id)
    }

    @objc private func parameterChanged() {
        guard let parameter = parameterPopup.selectedItem?.representedObject as? String else { return }
        onParameterChanged?(parameter)
    }

    @objc private func removePressed() {
        onRemove?()
    }

    @objc private func invertChanged() {
        guard !isSynchronizing else { return }
        onInvertChanged?(invertButton.state == .on)
    }

    private static let amountDescriptor = EffectParameterDescriptor(
        key: "amount_multiplier",
        label: "Sidechain Amount (×)",
        auAddress: nil,
        valueKind: .number,
        minimumValue: Config.SidechainRoute.minimumAmountPercent,
        maximumValue: Config.SidechainRoute.maximumMultiplier,
        defaultValue: 1,
        unit: .generic,
        displayScale: .cubeRoot,
        choices: [],
        aliases: [],
        help: "1× = 100%. Multiply the signed source value by 0.01–40×; 0 mutes the send. Invert reverses direction. Destination limits still apply.",
        isWritable: true
    )

    private static let attackDescriptor = EffectParameterDescriptor(
        key: "attack_ms",
        label: "Attack",
        auAddress: nil,
        valueKind: .number,
        minimumValue: Config.SidechainRoute.minimumAttackMs,
        maximumValue: Config.SidechainRoute.maximumAttackMs,
        defaultValue: Config.SidechainRoute.defaultAttackMs,
        unit: .milliseconds,
        displayScale: .logarithmic,
        choices: [],
        aliases: [],
        help: "Time for new source activity to reach the destination.",
        isWritable: true
    )

    private static let releaseDescriptor = EffectParameterDescriptor(
        key: "release_ms",
        label: "Release",
        auAddress: nil,
        valueKind: .number,
        minimumValue: Config.SidechainRoute.minimumReleaseMs,
        maximumValue: Config.SidechainRoute.maximumReleaseMs,
        defaultValue: Config.SidechainRoute.defaultReleaseMs,
        unit: .milliseconds,
        displayScale: .logarithmic,
        choices: [],
        aliases: [],
        help: "Time for copied source activity to return toward zero.",
        isWritable: true
    )
}
