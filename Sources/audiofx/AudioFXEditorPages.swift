import AppKit
import Foundation

// MARK: - Shared scrollable page scaffold

@MainActor
class AudioFXScrollablePageViewController: NSViewController {
    let scrollView = NSScrollView()
    let documentView = AudioFXFlippedView()
    let contentStack = NSStackView()

    init(title: String, subtitle: String? = nil) {
        super.init(nibName: nil, bundle: nil)
        self.title = title
        representedObject = subtitle
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        view = NSView()
        view.wantsLayer = true
        view.layer?.backgroundColor = AudioFXPalette.background.cgColor

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.drawsBackground = true
        scrollView.backgroundColor = AudioFXPalette.background
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        view.addSubview(scrollView)

        documentView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = documentView

        contentStack.translatesAutoresizingMaskIntoConstraints = false
        contentStack.orientation = .vertical
        contentStack.alignment = .leading
        contentStack.spacing = 16
        documentView.addSubview(contentStack)

        let heading = AudioFXControlStyle.label(
            title ?? "",
            font: .systemFont(ofSize: 23, weight: .bold)
        )
        heading.translatesAutoresizingMaskIntoConstraints = false
        contentStack.addArrangedSubview(heading)
        heading.widthAnchor.constraint(equalTo: contentStack.widthAnchor).isActive = true

        if let subtitle = representedObject as? String, !subtitle.isEmpty {
            let detail = AudioFXControlStyle.label(
                subtitle,
                font: .systemFont(ofSize: 12.5),
                color: AudioFXPalette.secondaryText
            )
            detail.translatesAutoresizingMaskIntoConstraints = false
            detail.lineBreakMode = .byWordWrapping
            detail.maximumNumberOfLines = 0
            contentStack.addArrangedSubview(detail)
            detail.widthAnchor.constraint(equalTo: contentStack.widthAnchor).isActive = true
        }

        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: view.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            documentView.leadingAnchor.constraint(equalTo: scrollView.contentView.leadingAnchor),
            documentView.trailingAnchor.constraint(equalTo: scrollView.contentView.trailingAnchor),
            documentView.topAnchor.constraint(equalTo: scrollView.contentView.topAnchor),
            documentView.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor),

            contentStack.leadingAnchor.constraint(equalTo: documentView.leadingAnchor, constant: 24),
            contentStack.trailingAnchor.constraint(equalTo: documentView.trailingAnchor, constant: -24),
            contentStack.topAnchor.constraint(equalTo: documentView.topAnchor, constant: 24),
            contentStack.bottomAnchor.constraint(equalTo: documentView.bottomAnchor, constant: -30),
        ])
    }

    func addFullWidth(_ child: NSView, spacingAfter: CGFloat? = nil) {
        child.translatesAutoresizingMaskIntoConstraints = false
        contentStack.addArrangedSubview(child)
        child.widthAnchor.constraint(equalTo: contentStack.widthAnchor).isActive = true
        if let spacingAfter {
            contentStack.setCustomSpacing(spacingAfter, after: child)
        }
    }

    func makeSectionTitle(_ text: String) -> NSTextField {
        let label = AudioFXControlStyle.label(
            text.uppercased(),
            font: .systemFont(ofSize: 10, weight: .bold),
            color: AudioFXPalette.yellow
        )
        label.setAccessibilityElement(false)
        return label
    }
}

// MARK: - Levels

@MainActor
final class AudioFXLevelsPageViewController: NSViewController, AudioFXEditorPage {
    private let levelsView: LevelsMeterView
    private let scrollView = NSScrollView()

    init(levelsView: LevelsMeterView) {
        self.levelsView = levelsView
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
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.drawsBackground = true
        scrollView.backgroundColor = AudioFXPalette.background
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        view.addSubview(scrollView)
        levelsView.frame = NSRect(x: 0, y: 0, width: 1_000, height: 620)
        levelsView.autoresizingMask = [NSView.AutoresizingMask.width]
        scrollView.documentView = levelsView
        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: view.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
    }

    func updateFromModel() {}

    func resizeForSnapshot(_ snapshot: LevelsWindowSnapshot) {
        let viewport = scrollView.contentSize
        let height = max(viewport.height, levelsView.preferredContentHeight(for: snapshot))
        if abs(levelsView.frame.height - height) > 0.5 || abs(levelsView.frame.width - viewport.width) > 0.5 {
            levelsView.setFrameSize(NSSize(width: viewport.width, height: height))
        }
    }
}

// MARK: - Audio I/O settings

@MainActor
final class AudioFXSettingsPageViewController: AudioFXScrollablePageViewController, AudioFXEditorPage,
    NSTextFieldDelegate {
    private final class OutputChoice: NSObject {
        let deviceName: String
        let deviceUID: String?

        init(deviceName: String, deviceUID: String?) {
            self.deviceName = deviceName
            self.deviceUID = deviceUID
        }
    }

    private final class FormatChoice: NSObject {
        let channelCount: UInt32
        let bitDepth: UInt32
        let sampleRate: Double
        let encoding: AudioRuntimeSampleEncoding

        init(
            channelCount: UInt32,
            bitDepth: UInt32,
            sampleRate: Double,
            encoding: AudioRuntimeSampleEncoding
        ) {
            self.channelCount = channelCount
            self.bitDepth = bitDepth
            self.sampleRate = sampleRate
            self.encoding = encoding
        }

        var title: String {
            "\(channelCount) ch · \(bitDepth)-bit \(encoding.displayName) · "
                + String(format: "%.1f kHz", sampleRate / 1_000)
        }
    }

    private let model: AudioFXEditorModel
    private let inputField = NSTextField(labelWithString: "")
    private let outputPopup = NSPopUpButton()
    private let formatPopup = NSPopUpButton()
    private let bufferField = NSTextField(string: "")
    private let meterRefreshField = NSTextField(string: "")
    private let peakHoldField = NSTextField(string: "")
    private let hardwareStatusLabel = NSTextField(labelWithString: "")
    private let refreshDevicesButton = AudioFXControlStyle.button("Refresh Devices")
    private var capabilities: [AudioOutputDeviceCapabilities] = []
    private var inputSampleRateRanges: [ClosedRange<Double>] = []
    private var isSynchronizing = false
    private var capabilityRequestGeneration: UInt64 = 0
    private var requestedCapabilityInputName: String?

    init(model: AudioFXEditorModel) {
        self.model = model
        super.init(
            title: "Audio I/O",
            subtitle: "Hardware changes are staged. Meter timing updates live; output route, rate, physical depth, and buffer size only change when you press Apply."
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        super.loadView()
        addFullWidth(makeRouteCard())
        addFullWidth(makeTimingCard())
        addFullWidth(makeDSPCard())
        updateFromModel()
    }

    func updateFromModel() {
        guard isViewLoaded else { return }
        isSynchronizing = true
        defer { isSynchronizing = false }
        let device = model.config.device
        if requestedCapabilityInputName.map({ !deviceNamesEqual($0, device.inputDevice) }) ?? true {
            requestCapabilities(force: true)
        }
        inputField.stringValue = device.inputDevice
        selectOutput(named: device.outputDevice)
        populateFormats(
            forOutputName: device.outputDevice,
            selectedRate: device.sampleRate,
            selectedDepth: device.bitDepth
        )
        bufferField.stringValue = String(device.bufferSize)
        meterRefreshField.stringValue = String(format: "%.3f", device.monitorRate)
        peakHoldField.stringValue = String(format: "%.0f", device.peakHoldMs)
        let formatIsCompatible = capabilities.isEmpty || compatibleFormats(forOutputName: device.outputDevice).contains {
            abs($0.sampleRate - device.sampleRate) < 0.5 && $0.bitDepth == device.bitDepth
        }
        if !formatIsCompatible {
            hardwareStatusLabel.stringValue = "Unavailable format • Choose a runtime + physical format supported by both devices."
            hardwareStatusLabel.textColor = AudioFXPalette.coral
        } else {
            hardwareStatusLabel.stringValue = model.routeNeedsApply
                ? "Staged • The running CoreAudio route has not changed yet."
                : "Applied • Settings match the running route."
            hardwareStatusLabel.textColor = model.routeNeedsApply ? AudioFXPalette.yellow : AudioFXPalette.teal
        }
    }

    private func makeRouteCard() -> NSView {
        let card = AudioFXControlStyle.card()
        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        card.addSubview(stack)

        let heading = NSStackView()
        heading.orientation = .horizontal
        heading.alignment = .centerY
        heading.spacing = 10
        heading.addArrangedSubview(makeSectionTitle("Hardware route"))
        heading.addArrangedSubview(NSView())
        refreshDevicesButton.target = self
        refreshDevicesButton.action = #selector(refreshDevices)
        refreshDevicesButton.toolTip = "Re-scan CoreAudio output devices and paired hardware formats"
        refreshDevicesButton.setAccessibilityLabel("Refresh CoreAudio devices")
        heading.addArrangedSubview(refreshDevicesButton)
        stack.addArrangedSubview(heading)
        heading.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        inputField.translatesAutoresizingMaskIntoConstraints = false
        inputField.font = .systemFont(ofSize: 12, weight: .medium)
        inputField.textColor = AudioFXPalette.secondaryText
        inputField.setAccessibilityLabel("Input device, read only")
        stack.addArrangedSubview(formRow(label: "Input device", control: inputField, note: "Capture source is fixed while audiofx is running."))

        outputPopup.translatesAutoresizingMaskIntoConstraints = false
        outputPopup.target = self
        outputPopup.action = #selector(outputChanged)
        outputPopup.setAccessibilityLabel("Output device")
        stack.addArrangedSubview(formRow(label: "Output device", control: outputPopup))

        formatPopup.translatesAutoresizingMaskIntoConstraints = false
        formatPopup.target = self
        formatPopup.action = #selector(formatChanged)
        formatPopup.setAccessibilityLabel("CoreAudio output format")
        stack.addArrangedSubview(formRow(
            label: "Format",
            control: formatPopup,
            note: "One compatible Integer or Float format is applied to both the HAL client stream and the physical output stream."
        ))

        configureNumericField(bufferField, label: "Buffer frame size")
        stack.addArrangedSubview(formRow(
            label: "Buffer frames",
            control: bufferField,
            unit: "frames",
            note: "The CoreAudio driver may clamp this to its supported range."
        ))

        hardwareStatusLabel.translatesAutoresizingMaskIntoConstraints = false
        hardwareStatusLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        hardwareStatusLabel.lineBreakMode = .byWordWrapping
        hardwareStatusLabel.maximumNumberOfLines = 0
        stack.addArrangedSubview(hardwareStatusLabel)
        hardwareStatusLabel.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 18),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -18),
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 16),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -17),
        ])
        return card
    }

    private func makeTimingCard() -> NSView {
        let card = AudioFXControlStyle.card()
        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        card.addSubview(stack)
        stack.addArrangedSubview(makeSectionTitle("Meter timing"))

        configureNumericField(meterRefreshField, label: "Meter refresh interval")
        stack.addArrangedSubview(formRow(
            label: "Meter refresh",
            control: meterRefreshField,
            unit: "seconds",
            note: "Rendering is capped at 30 fps and paused whenever Levels is hidden."
        ))

        configureNumericField(peakHoldField, label: "Peak hold duration")
        stack.addArrangedSubview(formRow(label: "Peak hold", control: peakHoldField, unit: "ms"))

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 18),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -18),
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 16),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -17),
        ])
        return card
    }

    private func makeDSPCard() -> NSView {
        let card = AudioFXControlStyle.card()
        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 9
        card.addSubview(stack)
        stack.addArrangedSubview(makeSectionTitle("Processing format"))
        let value = AudioFXControlStyle.label(
            "32-bit floating point • stereo • deinterleaved",
            font: .monospacedSystemFont(ofSize: 13, weight: .semibold),
            color: AudioFXPalette.teal
        )
        value.setAccessibilityLabel("DSP format: 32-bit floating point, stereo, deinterleaved")
        stack.addArrangedSubview(value)
        let note = AudioFXControlStyle.label(
            "The effect graph always uses planar Float32. The paired format above is the exact Integer or Float layout sent through the HAL client stream to the physical output.",
            font: .systemFont(ofSize: 11),
            color: AudioFXPalette.secondaryText
        )
        note.lineBreakMode = .byWordWrapping
        note.maximumNumberOfLines = 0
        stack.addArrangedSubview(note)
        note.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 18),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -18),
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 16),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -17),
        ])
        return card
    }

    private func formRow(label: String, control: NSView, unit: String? = nil, note: String? = nil) -> NSView {
        let row = NSView()
        row.translatesAutoresizingMaskIntoConstraints = false
        let title = AudioFXControlStyle.label(label, font: .systemFont(ofSize: 12, weight: .semibold))
        title.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(title)
        row.addSubview(control)
        control.translatesAutoresizingMaskIntoConstraints = false

        var constraints = [
            title.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            title.topAnchor.constraint(equalTo: row.topAnchor, constant: 4),
            title.widthAnchor.constraint(equalToConstant: 165),
            control.leadingAnchor.constraint(equalTo: title.trailingAnchor, constant: 14),
            control.topAnchor.constraint(equalTo: row.topAnchor),
            control.widthAnchor.constraint(greaterThanOrEqualToConstant: 250),
        ]
        var trailingView: NSView = control
        if let unit {
            let unitLabel = AudioFXControlStyle.label(unit, font: .systemFont(ofSize: 11), color: AudioFXPalette.secondaryText)
            unitLabel.translatesAutoresizingMaskIntoConstraints = false
            row.addSubview(unitLabel)
            constraints += [
                unitLabel.leadingAnchor.constraint(equalTo: control.trailingAnchor, constant: 7),
                unitLabel.centerYAnchor.constraint(equalTo: control.centerYAnchor),
            ]
            trailingView = unitLabel
        }
        constraints.append(trailingView.trailingAnchor.constraint(lessThanOrEqualTo: row.trailingAnchor))

        if let note {
            let detail = AudioFXControlStyle.label(note, font: .systemFont(ofSize: 10.5), color: AudioFXPalette.mutedText)
            detail.translatesAutoresizingMaskIntoConstraints = false
            detail.lineBreakMode = .byWordWrapping
            detail.maximumNumberOfLines = 0
            row.addSubview(detail)
            constraints += [
                detail.leadingAnchor.constraint(equalTo: control.leadingAnchor),
                detail.trailingAnchor.constraint(equalTo: row.trailingAnchor),
                detail.topAnchor.constraint(equalTo: control.bottomAnchor, constant: 4),
                detail.bottomAnchor.constraint(equalTo: row.bottomAnchor),
            ]
        } else {
            constraints.append(control.bottomAnchor.constraint(equalTo: row.bottomAnchor))
        }
        NSLayoutConstraint.activate(constraints)
        return row
    }

    private func configureNumericField(_ field: NSTextField, label: String) {
        field.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        field.textColor = AudioFXPalette.primaryText
        field.backgroundColor = AudioFXPalette.recessedSurface
        field.drawsBackground = true
        field.isBezeled = true
        field.bezelStyle = .roundedBezel
        field.alignment = .right
        field.delegate = self
        field.setAccessibilityLabel(label)
    }

    @objc private func refreshDevices() {
        requestCapabilities(force: true)
    }

    private func requestCapabilities(force: Bool = false) {
        let inputName = model.config.device.inputDevice
        if !force,
           let requestedCapabilityInputName,
           deviceNamesEqual(requestedCapabilityInputName, inputName) {
            return
        }

        capabilityRequestGeneration &+= 1
        let generation = capabilityRequestGeneration
        requestedCapabilityInputName = normalizedDeviceName(inputName)
        capabilities = []
        inputSampleRateRanges = []
        outputPopup.removeAllItems()
        outputPopup.addItem(withTitle: "Loading output devices…")
        outputPopup.isEnabled = false
        formatPopup.removeAllItems()
        formatPopup.isEnabled = false
        refreshDevicesButton.isEnabled = false

        DispatchQueue.global(qos: .userInitiated).async {
            let values = DeviceManager.listOutputDeviceCapabilities()
            let inputRanges = DeviceManager.findDevice(name: inputName)
                .map(DeviceManager.getDeviceAvailableSampleRates) ?? []
            DispatchQueue.main.async { @MainActor [weak self] in
                guard let self else { return }
                guard generation == self.capabilityRequestGeneration else { return }
                guard self.deviceNamesEqual(self.model.config.device.inputDevice, inputName) else {
                    // The document/input changed while CoreAudio was answering.
                    // Discard stale metadata and immediately query the new input.
                    self.requestCapabilities(force: true)
                    return
                }
                self.capabilities = values
                self.inputSampleRateRanges = inputRanges
                self.outputPopup.isEnabled = true
                self.refreshDevicesButton.isEnabled = true
                self.updateFromModel()
            }
        }
    }

    private func selectOutput(named name: String) {
        outputPopup.removeAllItems()
        if capabilities.isEmpty {
            outputPopup.addItem(withTitle: name)
            outputPopup.lastItem?.representedObject = OutputChoice(deviceName: name, deviceUID: nil)
        } else {
            for capability in capabilities {
                let deviceName = normalizedDeviceName(capability.device.name)
                outputPopup.addItem(withTitle: outputMenuTitle(for: capability))
                outputPopup.lastItem?.representedObject = OutputChoice(
                    deviceName: deviceName,
                    deviceUID: capability.device.uid
                )
            }

            let matchingUIDIndex = preferredOutputDeviceUID.flatMap { selectedUID in
                outputPopup.itemArray.firstIndex {
                    guard let choice = $0.representedObject as? OutputChoice else { return false }
                    return choice.deviceUID == selectedUID
                }
            }
            let matchingNameIndex = outputPopup.itemArray.firstIndex {
                guard let choice = $0.representedObject as? OutputChoice else { return false }
                return deviceNamesEqual(choice.deviceName, name)
            }
            if let index = matchingUIDIndex ?? matchingNameIndex {
                outputPopup.selectItem(at: index)
            } else {
                outputPopup.insertItem(withTitle: name, at: 0)
                outputPopup.item(at: 0)?.representedObject = OutputChoice(deviceName: name, deviceUID: nil)
                outputPopup.selectItem(at: 0)
            }
        }
    }

    private func compatibleFormats(
        forOutputName outputName: String,
        preferredUID: String? = nil
    ) -> [FormatChoice] {
        let capability = (preferredUID ?? preferredOutputDeviceUID).flatMap { selectedUID in
            capabilities.first { $0.device.uid == selectedUID }
        } ?? capabilities.first {
            deviceNamesEqual($0.device.name, outputName)
        }
        guard let capability else { return [] }
        let inputAdvertisedRates = inputSampleRateRanges.flatMap {
            [$0.lowerBound, $0.upperBound]
        }
        let rates = capability.formatSampleRateCandidates(
            additionalRates: inputAdvertisedRates
        ).filter { rate in
            let outputSupports = capability.nominalSampleRateRanges.isEmpty
                || capability.nominalSampleRateRanges.contains {
                    rate >= $0.lowerBound - 0.5 && rate <= $0.upperBound + 0.5
                }
            let inputSupports = inputSampleRateRanges.isEmpty
                || inputSampleRateRanges.contains {
                    rate >= $0.lowerBound - 0.5 && rate <= $0.upperBound + 0.5
                }
            return outputSupports && inputSupports
        }.sorted()

        return rates.flatMap { rate in
            [UInt32(16), 24, 32].compactMap { depth in
                guard let selection = capability.outputFormatSelection(
                    at: rate,
                    bitDepth: depth
                ) else { return nil }
                return FormatChoice(
                    channelCount: max(1, selection.runtimeOutputFormat.channelCount),
                    bitDepth: selection.bitDepth,
                    sampleRate: rate,
                    encoding: selection.runtimeOutputFormat.encoding
                )
            }
        }
    }

    private func populateFormats(forOutputName outputName: String, selectedRate: Double, selectedDepth: UInt32) {
        let choices = compatibleFormats(forOutputName: outputName)
        let selectedIndex = choices.firstIndex {
            abs($0.sampleRate - selectedRate) < 0.5 && $0.bitDepth == selectedDepth
        }

        formatPopup.removeAllItems()
        for choice in choices {
            formatPopup.addItem(withTitle: choice.title)
            formatPopup.lastItem?.representedObject = choice
        }
        if let index = selectedIndex {
            formatPopup.selectItem(at: index)
            formatPopup.toolTip = "Compatible runtime and physical output format"
        } else {
            formatPopup.selectItem(at: -1)
            formatPopup.toolTip = "The active format is not currently advertised as a compatible choice. Select a supported format before applying."
        }
        formatPopup.isEnabled = !choices.isEmpty
    }

    @objc private func outputChanged() {
        guard !isSynchronizing,
              let choice = outputPopup.selectedItem?.representedObject as? OutputChoice else { return }
        let choices = compatibleFormats(
            forOutputName: choice.deviceName,
            preferredUID: choice.deviceUID
        )
        let current = model.config.device
        let selected = choices.first {
            abs($0.sampleRate - current.sampleRate) < 0.5 && $0.bitDepth == current.bitDepth
        } ?? choices.first
        model.stageOutputDevice(name: choice.deviceName, uid: choice.deviceUID)
        model.mutateDevice {
            if let selected {
                $0.sampleRate = selected.sampleRate
                $0.bitDepth = selected.bitDepth
            }
        }
    }

    private func normalizedDeviceName(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func deviceNamesEqual(_ lhs: String, _ rhs: String) -> Bool {
        normalizedDeviceName(lhs).compare(
            normalizedDeviceName(rhs),
            options: [.caseInsensitive, .diacriticInsensitive]
        ) == .orderedSame
    }

    private var preferredOutputDeviceUID: String? {
        if let staged = model.stagedOutputDeviceUID { return staged }
        if deviceNamesEqual(
            model.config.device.outputDevice,
            model.appliedRouteConfig.outputDevice
        ) {
            return model.appliedOutputDeviceUID
        }
        return nil
    }

    private func outputMenuTitle(for capability: AudioOutputDeviceCapabilities) -> String {
        let name = normalizedDeviceName(capability.device.name)
        let hasDuplicateName = capabilities.lazy.filter {
            self.deviceNamesEqual($0.device.name, name)
        }.prefix(2).count > 1
        return hasDuplicateName ? "\(name) — \(capability.device.uid)" : name
    }

    @objc private func formatChanged() {
        guard !isSynchronizing,
              let choice = formatPopup.selectedItem?.representedObject as? FormatChoice else { return }
        model.mutateDevice {
            $0.sampleRate = choice.sampleRate
            $0.bitDepth = choice.bitDepth
        }
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard !isSynchronizing, let field = obj.object as? NSTextField else { return }
        if field === bufferField {
            guard let value = UInt32(field.stringValue), value > 0 else {
                model.setStatus("Buffer frame size must be a positive whole number.", isError: true)
                updateFromModel()
                return
            }
            model.mutateDevice { $0.bufferSize = value }
        } else if field === meterRefreshField {
            guard let value = Double(field.stringValue), value.isFinite, value > 0 else {
                model.setStatus("Meter refresh must be a positive number of seconds.", isError: true)
                updateFromModel()
                return
            }
            model.mutateLive { $0.device.monitorRate = min(max(value, 1.0 / 30.0), 1) }
        } else if field === peakHoldField {
            guard let value = Double(field.stringValue), value.isFinite, value >= 0 else {
                model.setStatus("Peak hold must be a non-negative number of milliseconds.", isError: true)
                updateFromModel()
                return
            }
            model.mutateLive { $0.device.peakHoldMs = value }
        }
    }
}

// MARK: - Parametric EQ editor

@MainActor
final class AudioFXEQPageViewController: AudioFXScrollablePageViewController, AudioFXEditorPage,
    AudioFXLiveMeteringPage, NSTableViewDataSource, NSTableViewDelegate {
    private let model: AudioFXEditorModel
    private let graph = AudioFXEQResponseGraphView()
    private let meterStrip = AudioFXStageMeterStripView()
    private let table = NSTableView()
    private let selectedLabel = NSTextField(labelWithString: "")
    private let filterPopup = NSPopUpButton()
    private let preampControl: AudioFXParameterControl
    private let frequencyControl: AudioFXParameterControl
    private let gainControl: AudioFXParameterControl
    private let bandwidthControl: AudioFXParameterControl
    private var selectedBand = 0
    private var isSynchronizing = false

    var liveMeterFocusStageID: String? { "eq" }

    func updateLiveMeters(_ snapshot: LevelsWindowSnapshot) {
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
        meterStrip.update(AudioFXStageMeterReading(
            inputRMSDB: previous?.rmsDB,
            inputPeakDB: previous?.peakDB,
            outputRMSDB: row.rmsDB,
            outputPeakDB: row.peakDB,
            changeKind: row.changeKind,
            changeDB: row.changeDB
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
        preampControl = AudioFXParameterControl(descriptor: Self.preampDescriptor, value: 0)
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
        graph.onEditBand = { [weak self] index, band in self?.applyGraphEdit(index: index, band: band) }
        meterStrip.translatesAutoresizingMaskIntoConstraints = false
        meterStrip.heightAnchor.constraint(equalToConstant: 68).isActive = true
        meterStrip.update(nil, unavailableMessage: "Waiting for live audio…")
        addFullWidth(makePreampCard())
        addFullWidth(graph)
        addFullWidth(meterStrip)
        addFullWidth(makeBandListCard())
        addFullWidth(makeSelectedBandCard())
        updateFromModel()
    }

    func updateFromModel() {
        guard isViewLoaded else { return }
        isSynchronizing = true
        defer { isSynchronizing = false }
        let bands = model.config.eqBands
        if bands.isEmpty { selectedBand = 0 }
        else { selectedBand = min(max(selectedBand, 0), bands.count - 1) }
        graph.sampleRate = model.config.device.sampleRate
        graph.preampGainDB = model.config.preamp.gainDB
        preampControl.setValue(model.config.preamp.gainDB)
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
    }

    private func makePreampCard() -> NSView {
        let card = AudioFXControlStyle.card()
        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        card.addSubview(stack)
        stack.addArrangedSubview(makeSectionTitle("Global preamp"))
        preampControl.onValidationMessage = { [weak self] message in
            if let message { self?.model.setStatus(message, isError: true) }
        }
        preampControl.onChange = { [weak self] value in
            guard let self, !self.isSynchronizing else { return }
            self.model.mutateLive { $0.preamp.gainDB = value }
        }
        stack.addArrangedSubview(preampControl)
        preampControl.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -16),
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 14),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -15),
        ])
        return card
    }

    private func makeBandListCard() -> NSView {
        let card = AudioFXControlStyle.card()
        let title = makeSectionTitle("Bands")
        title.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(title)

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
        [
            ("band", "Band", 60.0),
            ("type", "Filter", 180.0),
            ("frequency", "Frequency", 120.0),
            ("gain", "Gain", 100.0),
            ("bandwidth", "Bandwidth", 110.0),
        ].forEach { id, heading, width in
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
            title.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 16),
            title.topAnchor.constraint(equalTo: card.topAnchor, constant: 14),
            scroller.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
            scroller.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14),
            scroller.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 10),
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

        filterPopup.removeAllItems()
        filterPopup.addItems(withTitles: ["Parametric", "Low Shelf", "High Shelf", "Low Pass", "High Pass", "Band Pass", "Notch"])
        filterPopup.target = self
        filterPopup.action = #selector(filterTypeChanged)
        filterPopup.setAccessibilityLabel("Selected EQ band filter type")
        stack.addArrangedSubview(filterPopup)

        [frequencyControl, gainControl, bandwidthControl].forEach { control in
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
        case "frequency": text = band.frequency >= 1_000
            ? String(format: "%.2f kHz", band.frequency / 1_000)
            : String(format: "%.0f Hz", band.frequency)
        case "gain": text = String(format: "%+.2f dB", band.gainDB)
        case "bandwidth": text = String(format: "%.2f oct", band.bandwidth)
        default: text = ""
        }
        let field = NSTextField(labelWithString: text)
        field.font = tableColumn.identifier.rawValue == "band"
            ? .monospacedDigitSystemFont(ofSize: 11, weight: .bold)
            : .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        field.textColor = tableColumn.identifier.rawValue == "band"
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

    private func applyGraphEdit(index: Int, band: AudioFXEQGraphBand) {
        guard !isSynchronizing, model.config.eqBands.indices.contains(index) else { return }
        selectedBand = index
        model.mutateLive { config in
            config.eqBands[index].frequency = band.frequency
            config.eqBands[index].gainDB = band.gainDB
            config.eqBands[index].bandwidth = band.bandwidth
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
        let frequency = min(max(previous * 2, 20), 20_000)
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
        minimumValue: 20, maximumValue: 20_000, defaultValue: 1_000,
        unit: .hertz, displayScale: .logarithmic, choices: [], aliases: [],
        help: "Center or corner frequency on a logarithmic scale.", isWritable: true
    )
    private static let preampDescriptor = EffectParameterDescriptor(
        key: "gain_db", label: "Global Preamp", auAddress: nil, valueKind: .number,
        minimumValue: -96, maximumValue: 24, defaultValue: 0,
        unit: .decibels, displayScale: .linear, choices: [], aliases: [],
        help: "Gain applied before the parametric EQ and effect chain.", isWritable: true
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

// MARK: - Metadata-driven effect page

@MainActor
final class AudioFXEffectPageViewController: AudioFXScrollablePageViewController, AudioFXEditorPage,
    AudioFXLiveMeteringPage {
    private let model: AudioFXEditorModel
    private let instanceID: String
    private let descriptor: EffectDescriptor
    private let enabledSwitch = NSSwitch()
    private let instanceLabel = NSTextField(labelWithString: "")
    private let availabilityLabel = NSTextField(labelWithString: "")
    private let preGainControl: AudioFXParameterControl
    private var parameterControls: [String: AudioFXParameterControl] = [:]
    private let meterStrip = AudioFXStageMeterStripView()
    private let spectrumView = AudioFXSpectrumView()
    private var transferView: AudioFXTransferCurveView?
    private var gainReductionView: AudioFXGainReductionBarsView?
    private var standardControls: [String: AudioFXParameterControl] = [:]
    private var standardBandHeaders: [Int: NSTextField] = [:]
    private var latestOperatingPoints: [(inputDB: Float?, gainReductionDB: Float?)] = []
    private var isSynchronizing = false

    private var translationUnit: DynamicsTranslationUnit? {
        switch descriptor.typeID {
        case "multiband_compressor": return .multibandCompressor
        case "dynamics_processor": return .dynamicsProcessor
        default: return nil
        }
    }

    private var showsTransferCurve: Bool {
        ["multiband_compressor", "true_multiband_compressor", "dynamics_processor", "peak_limiter"]
            .contains(descriptor.typeID)
    }

    private var usesBandMeters: Bool {
        ["multiband_compressor", "true_multiband_compressor"].contains(descriptor.typeID)
    }

    var liveMeterFocusStageID: String? { instanceID }

    func updateLiveMeters(_ snapshot: LevelsWindowSnapshot) {
        guard let index = snapshot.rows.firstIndex(where: { $0.stageID == instanceID }) else {
            meterStrip.update(nil)
            spectrumView.markIdle()
            latestOperatingPoints = []
            refreshGainReductionBars(row: nil)
            rebuildTransferCurves()
            return
        }
        let row = snapshot.rows[index]
        let previous = index > 0 ? snapshot.rows[index - 1] : nil
        meterStrip.update(AudioFXStageMeterReading(
            inputRMSDB: previous?.rmsDB,
            inputPeakDB: previous?.peakDB,
            outputRMSDB: row.rmsDB,
            outputPeakDB: row.peakDB,
            changeKind: row.changeKind,
            changeDB: row.changeDB
        ))
        if let spectrum = snapshot.spectrum, spectrum.stageID == instanceID {
            spectrumView.update(
                preBinsDB: spectrum.preBinsDB,
                postBinsDB: spectrum.postBinsDB,
                binFrequencies: spectrum.binFrequencies
            )
        } else {
            spectrumView.markIdle()
        }
        if usesBandMeters {
            latestOperatingPoints = row.bands.map { ($0.inputDB, $0.gainReductionDB) }
        } else {
            latestOperatingPoints = [(previous?.rmsDB, row.gainReductionDB)]
        }
        refreshGainReductionBars(row: row)
        rebuildTransferCurves()
    }

    init(model: AudioFXEditorModel, instanceID: String, descriptor: EffectDescriptor) {
        self.model = model
        self.instanceID = instanceID
        self.descriptor = descriptor
        preGainControl = AudioFXParameterControl(
            descriptor: EffectInstanceControlDescriptor.audioFXDefaults.preGain,
            value: 0
        )
        let pageTitle = instanceID == descriptor.typeID
            ? descriptor.label
            : AudioFXDisplayFormatter.stageName(instanceID)
        let instanceNote = instanceID == descriptor.typeID
            ? descriptor.summary
            : "\(descriptor.summary) Stable instance ID: \(instanceID)."
        super.init(title: pageTitle, subtitle: instanceNote)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        super.loadView()
        addFullWidth(makeInstanceCard())
        addFullWidth(makeLiveSignalSection())
        if let standardSection = makeStandardDynamicsSection() {
            addFullWidth(standardSection)
        }
        if descriptor.typeID == "peak_limiter", descriptor.availabilityError == nil {
            addFullWidth(makeLimiterTranslationCard())
        }
        addFullWidth(makeParametersSection())
        updateFromModel()
    }

    func updateFromModel() {
        guard isViewLoaded else { return }
        let effect = model.effectConfiguration(instanceID: instanceID, descriptor: descriptor)
        isSynchronizing = true
        enabledSwitch.state = effect.enabled ? .on : .off
        instanceLabel.stringValue = instanceID
        instanceLabel.toolTip = instanceID
        preGainControl.setValue(effect.preGainDB)
        for parameter in descriptor.parameters {
            parameterControls[parameter.key]?.setValue(
                resolvedValue(effect, parameter: parameter) ?? parameter.defaultValue
            )
        }
        synchronizeStandardControls(with: effect)
        isSynchronizing = false
        refreshResponseOverlay(with: effect)
        rebuildTransferCurves()
        if !effect.enabled {
            meterStrip.update(nil)
            spectrumView.markIdle()
        }
    }

    private func makeInstanceCard() -> NSView {
        let card = AudioFXControlStyle.card()
        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        card.addSubview(stack)

        let header = NSStackView()
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 10
        let type = makeSectionTitle("Effect instance")
        header.addArrangedSubview(type)
        instanceLabel.font = .monospacedSystemFont(ofSize: 11, weight: .medium)
        instanceLabel.textColor = AudioFXPalette.secondaryText
        header.addArrangedSubview(instanceLabel)
        header.addArrangedSubview(NSView())
        let enabledText = AudioFXControlStyle.label("Enabled", font: .systemFont(ofSize: 12, weight: .semibold))
        header.addArrangedSubview(enabledText)
        enabledSwitch.target = self
        enabledSwitch.action = #selector(enabledChanged)
        enabledSwitch.setAccessibilityLabel("Enable \(descriptor.label)")
        header.addArrangedSubview(enabledSwitch)
        stack.addArrangedSubview(header)
        header.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        if let error = descriptor.availabilityError {
            availabilityLabel.stringValue = error
            availabilityLabel.font = .systemFont(ofSize: 11, weight: .medium)
            availabilityLabel.textColor = AudioFXPalette.coral
            availabilityLabel.lineBreakMode = .byWordWrapping
            availabilityLabel.maximumNumberOfLines = 0
            stack.addArrangedSubview(availabilityLabel)
            availabilityLabel.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        } else {
            let available = AudioFXControlStyle.label(
                "Audio Unit available • \(descriptor.parameters.count) writable or inspectable parameters",
                font: .systemFont(ofSize: 10.5),
                color: AudioFXPalette.teal
            )
            stack.addArrangedSubview(available)
        }

        preGainControl.onChange = { [weak self] value in
            guard let self, !self.isSynchronizing else { return }
            self.model.setEffectPreGain(
                instanceID: self.instanceID,
                descriptor: self.descriptor,
                value: value
            )
        }
        preGainControl.onValidationMessage = { [weak self] message in
            if let message { self?.model.setStatus(message, isError: true) }
        }
        stack.addArrangedSubview(preGainControl)
        preGainControl.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -16),
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 15),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -16),
        ])
        return card
    }

    private func makeParametersSection() -> NSView {
        let container = NSView()
        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        container.addSubview(stack)
        let heading = makeSectionTitle("Parameters")
        stack.addArrangedSubview(heading)

        if descriptor.parameters.isEmpty {
            let empty = AudioFXControlStyle.label(
                descriptor.availabilityError == nil
                    ? "This Audio Unit does not expose an editable parameter tree."
                    : "Parameters cannot be discovered while the Audio Unit is unavailable.",
                font: .systemFont(ofSize: 12),
                color: AudioFXPalette.secondaryText
            )
            empty.lineBreakMode = .byWordWrapping
            empty.maximumNumberOfLines = 0
            stack.addArrangedSubview(empty)
        } else {
            var row: NSStackView?
            for (index, parameter) in descriptor.parameters.enumerated() {
                if index.isMultiple(of: 2) {
                    let newRow = NSStackView()
                    newRow.orientation = .horizontal
                    newRow.alignment = .top
                    newRow.distribution = .fillEqually
                    newRow.spacing = 12
                    stack.addArrangedSubview(newRow)
                    newRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
                    row = newRow
                }
                let control = AudioFXParameterControl(descriptor: parameter, value: parameter.defaultValue)
                control.onChange = { [weak self] value in
                    guard let self, !self.isSynchronizing else { return }
                    self.model.setEffectParameter(
                        instanceID: self.instanceID,
                        descriptor: self.descriptor,
                        parameter: parameter,
                        value: value
                    )
                }
                control.onValidationMessage = { [weak self] message in
                    if let message { self?.model.setStatus(message, isError: true) }
                }
                parameterControls[parameter.key] = control
                row?.addArrangedSubview(control)
            }
            if let last = stack.arrangedSubviews.last as? NSStackView, last.arrangedSubviews.count == 1 {
                let spacer = NSView()
                last.addArrangedSubview(spacer)
            }
        }

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            stack.topAnchor.constraint(equalTo: container.topAnchor),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        return container
    }

    @objc private func enabledChanged() {
        guard !isSynchronizing else { return }
        model.setEffectEnabled(
            instanceID: instanceID,
            descriptor: descriptor,
            enabled: enabledSwitch.state == .on
        )
    }

    private func makeLiveSignalSection() -> NSView {
        let container = NSView()
        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        container.addSubview(stack)
        stack.addArrangedSubview(makeSectionTitle("Live signal"))

        meterStrip.translatesAutoresizingMaskIntoConstraints = false
        meterStrip.heightAnchor.constraint(equalToConstant: 68).isActive = true
        stack.addArrangedSubview(meterStrip)
        meterStrip.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        spectrumView.translatesAutoresizingMaskIntoConstraints = false
        spectrumView.heightAnchor.constraint(equalToConstant: 190).isActive = true
        stack.addArrangedSubview(spectrumView)
        spectrumView.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        if showsTransferCurve {
            let transfer = AudioFXTransferCurveView()
            transfer.translatesAutoresizingMaskIntoConstraints = false
            transfer.heightAnchor.constraint(equalToConstant: 260).isActive = true
            transferView = transfer
            stack.addArrangedSubview(transfer)
            transfer.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

            let bars = AudioFXGainReductionBarsView()
            bars.translatesAutoresizingMaskIntoConstraints = false
            gainReductionView = bars
            stack.addArrangedSubview(bars)
            bars.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            refreshGainReductionBars(row: nil)
        }

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            stack.topAnchor.constraint(equalTo: container.topAnchor),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        return container
    }

    private struct StandardDynamicsRowKeys {
        let band: Int?
        let thresholdKey: String
        let headroomKey: String
        let makeupKey: String
        let sentinelGuarded: Bool
    }

    private func makeStandardDynamicsSection() -> NSView? {
        guard descriptor.availabilityError == nil, let unit = translationUnit else { return nil }
        let rows: [StandardDynamicsRowKeys]
        switch descriptor.typeID {
        case "multiband_compressor":
            rows = (1...4).map { (band: Int) -> StandardDynamicsRowKeys in
                StandardDynamicsRowKeys(
                    band: band,
                    thresholdKey: "threshold_\(band)",
                    headroomKey: "headroom_\(band)",
                    makeupKey: "eq_\(band)",
                    sentinelGuarded: true
                )
            }
        case "dynamics_processor":
            rows = [StandardDynamicsRowKeys(
                band: nil,
                thresholdKey: "compression_threshold",
                headroomKey: "headroom",
                makeupKey: "master_gain",
                sentinelGuarded: false
            )]
        default:
            return nil
        }

        let container = NSView()
        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        container.addSubview(stack)
        stack.addArrangedSubview(makeSectionTitle("Standard compressor controls"))
        let note = AudioFXControlStyle.label(
            "Threshold is where compression begins, Ratio is the measured slope at \(Int(DynamicsTranslation.referenceOvershootDB)) dB overshoot, and Makeup is post-compression trim. Each control writes the native Apple parameter named in its help text; the native values stay visible under Parameters.",
            font: .systemFont(ofSize: 11),
            color: AudioFXPalette.secondaryText
        )
        note.lineBreakMode = .byWordWrapping
        note.maximumNumberOfLines = 0
        stack.addArrangedSubview(note)
        note.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        var builtAnyRow = false
        for row in rows {
            guard let thresholdNative = descriptor.parameter(forConfigKey: row.thresholdKey),
                  let headroomNative = descriptor.parameter(forConfigKey: row.headroomKey),
                  let makeupNative = descriptor.parameter(forConfigKey: row.makeupKey) else { continue }
            builtAnyRow = true
            if let band = row.band {
                let header = AudioFXControlStyle.label(
                    "Band \(band)",
                    font: .monospacedDigitSystemFont(ofSize: 11, weight: .bold),
                    color: standardBandColor(band - 1)
                )
                standardBandHeaders[band] = header
                stack.addArrangedSubview(header)
            }
            let controlsRow = NSStackView()
            controlsRow.orientation = .horizontal
            controlsRow.alignment = .top
            controlsRow.distribution = .fillEqually
            controlsRow.spacing = 12
            let threshold = standardThresholdControl(native: thresholdNative)
            let ratio = standardRatioControl(nativeHeadroom: headroomNative, unit: unit)
            let makeup = standardMakeupControl(native: makeupNative, sentinelGuarded: row.sentinelGuarded)
            standardControls["std:threshold:" + row.thresholdKey] = threshold
            standardControls["std:ratio:" + row.headroomKey] = ratio
            standardControls["std:makeup:" + row.makeupKey] = makeup
            controlsRow.addArrangedSubview(threshold)
            controlsRow.addArrangedSubview(ratio)
            controlsRow.addArrangedSubview(makeup)
            stack.addArrangedSubview(controlsRow)
            controlsRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        guard builtAnyRow else { return nil }

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            stack.topAnchor.constraint(equalTo: container.topAnchor),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        return container
    }

    private func standardThresholdControl(native: EffectParameterDescriptor) -> AudioFXParameterControl {
        let display = EffectParameterDescriptor(
            key: native.key,
            label: "Threshold",
            auAddress: native.auAddress,
            valueKind: native.valueKind,
            minimumValue: native.minimumValue,
            maximumValue: native.maximumValue,
            defaultValue: native.defaultValue,
            unit: native.unit,
            displayScale: native.displayScale,
            choices: [],
            aliases: [],
            help: "Level where compression begins. Writes \(native.key).",
            isWritable: native.isWritable
        )
        let control = AudioFXParameterControl(descriptor: display, value: display.defaultValue)
        control.onChange = { [weak self] value in
            guard let self, !self.isSynchronizing else { return }
            self.model.setEffectParameter(
                instanceID: self.instanceID,
                descriptor: self.descriptor,
                parameter: native,
                value: value
            )
        }
        control.onValidationMessage = { [weak self] message in
            if let message { self?.model.setStatus(message, isError: true) }
        }
        return control
    }

    private func standardRatioControl(
        nativeHeadroom: EffectParameterDescriptor,
        unit: DynamicsTranslationUnit
    ) -> AudioFXParameterControl {
        let defaultRatio = DynamicsTranslation.ratio(forHeadroomDB: nativeHeadroom.defaultValue, unit: unit)
        let display = EffectParameterDescriptor(
            key: "standard_ratio_" + nativeHeadroom.key,
            label: "Ratio",
            auAddress: nil,
            valueKind: .number,
            minimumValue: DynamicsTranslation.ratioMinimum,
            maximumValue: DynamicsTranslation.ratioMaximum,
            defaultValue: defaultRatio,
            unit: .ratio,
            displayScale: .logarithmic,
            choices: [],
            aliases: [],
            help: "Measured slope at \(Int(DynamicsTranslation.referenceOvershootDB)) dB over threshold. Writes \(nativeHeadroom.key).",
            isWritable: nativeHeadroom.isWritable
        )
        let control = AudioFXParameterControl(descriptor: display, value: defaultRatio)
        control.onChange = { [weak self] value in
            guard let self, !self.isSynchronizing else { return }
            let headroom = DynamicsTranslation.headroomDB(forRatio: value, unit: unit)
            self.model.setEffectParameter(
                instanceID: self.instanceID,
                descriptor: self.descriptor,
                parameter: nativeHeadroom,
                value: AudioFXParameterValueCodec.configurationValue(headroom, descriptor: nativeHeadroom)
            )
        }
        control.onValidationMessage = { [weak self] message in
            if let message { self?.model.setStatus(message, isError: true) }
        }
        return control
    }

    private func standardMakeupControl(
        native: EffectParameterDescriptor,
        sentinelGuarded: Bool
    ) -> AudioFXParameterControl {
        let help = sentinelGuarded
            ? "Post-compression band trim. Writes \(native.key); exactly -1.0 dB is remapped to -0.99 (measured AU defect silences the band)."
            : "Post-compression output gain. Writes \(native.key)."
        let display = EffectParameterDescriptor(
            key: native.key,
            label: "Makeup Gain",
            auAddress: native.auAddress,
            valueKind: native.valueKind,
            minimumValue: native.minimumValue,
            maximumValue: native.maximumValue,
            defaultValue: native.defaultValue,
            unit: native.unit,
            displayScale: native.displayScale,
            choices: [],
            aliases: [],
            help: help,
            isWritable: native.isWritable
        )
        let control = AudioFXParameterControl(descriptor: display, value: display.defaultValue)
        control.onChange = { [weak self] value in
            guard let self, !self.isSynchronizing else { return }
            let safeValue = sentinelGuarded ? DynamicsTranslation.safeMultibandMakeupDB(value) : value
            self.model.setEffectParameter(
                instanceID: self.instanceID,
                descriptor: self.descriptor,
                parameter: native,
                value: safeValue
            )
        }
        control.onValidationMessage = { [weak self] message in
            if let message { self?.model.setStatus(message, isError: true) }
        }
        return control
    }

    private func makeLimiterTranslationCard() -> NSView {
        let card = AudioFXControlStyle.card()
        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        card.addSubview(stack)
        stack.addArrangedSubview(makeSectionTitle("Standard translation"))
        let note = AudioFXControlStyle.label(
            "AUPeakLimiter's ceiling is fixed at 0 dBFS. Pre-Gain below is the drive into the limiter: the effective threshold in standard terms is −Pre-Gain, the ratio is brick-wall (∞:1), and Attack Time / Release Time already match the standard vocabulary.",
            font: .systemFont(ofSize: 11),
            color: AudioFXPalette.secondaryText
        )
        note.lineBreakMode = .byWordWrapping
        note.maximumNumberOfLines = 0
        stack.addArrangedSubview(note)
        note.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -16),
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 14),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -15),
        ])
        return card
    }

    private func synchronizeStandardControls(with effect: Config.EffectConfig) {
        guard let unit = translationUnit else { return }
        for (key, control) in standardControls {
            if key.hasPrefix("std:ratio:") {
                let nativeKey = String(key.dropFirst("std:ratio:".count))
                guard let native = descriptor.parameter(forConfigKey: nativeKey) else { continue }
                let headroom = resolvedValue(effect, parameter: native) ?? native.defaultValue
                let ratio = DynamicsTranslation.ratio(forHeadroomDB: headroom, unit: unit)
                control.setValue((ratio * 100).rounded() / 100)
            } else if key.hasPrefix("std:makeup:") {
                let nativeKey = String(key.dropFirst("std:makeup:".count))
                guard let native = descriptor.parameter(forConfigKey: nativeKey) else { continue }
                control.setValue(resolvedValue(effect, parameter: native) ?? native.defaultValue)
            } else if key.hasPrefix("std:threshold:") {
                let nativeKey = String(key.dropFirst("std:threshold:".count))
                guard let native = descriptor.parameter(forConfigKey: nativeKey) else { continue }
                control.setValue(resolvedValue(effect, parameter: native) ?? native.defaultValue)
            }
        }
        if descriptor.typeID == "multiband_compressor" {
            for (band, header) in standardBandHeaders {
                header.stringValue = "Band \(band) · \(bandRangeText(effect, band: band))"
            }
        }
    }

    private func rebuildTransferCurves() {
        guard let transferView else { return }
        let effect = model.effectConfiguration(instanceID: instanceID, descriptor: descriptor)
        var bands: [AudioFXTransferCurveBandModel] = []
        switch descriptor.typeID {
        case "multiband_compressor":
            let preGain = resolvedParameterValue(effect, keys: ["pre_gain"]) ?? 0
            let postGain = resolvedParameterValue(effect, keys: ["post_gain"]) ?? 0
            for band in 1...4 {
                let threshold = resolvedParameterValue(effect, keys: ["threshold_\(band)"]) ?? 0
                let headroom = resolvedParameterValue(effect, keys: ["headroom_\(band)"]) ?? 40
                let bandEQ = resolvedParameterValue(effect, keys: ["eq_\(band)"]) ?? 0
                let operating = latestOperatingPoints.count == 4 ? latestOperatingPoints[band - 1] : (nil, nil)
                bands.append(AudioFXTransferCurveBandModel(
                    label: "Band \(band)",
                    color: standardBandColor(band - 1),
                    shape: .measured(
                        unit: .multibandCompressor,
                        thresholdDB: threshold - preGain,
                        headroomDB: headroom,
                        makeupDB: preGain + postGain + bandEQ
                    ),
                    operatingInputDB: operating.0,
                    operatingGainReductionDB: operating.1
                ))
            }
        case "true_multiband_compressor":
            let knee = resolvedParameterValue(effect, keys: ["knee"]) ?? 6
            let outputGain = resolvedParameterValue(effect, keys: ["output_gain"]) ?? 0
            for band in 1...4 {
                let threshold = resolvedParameterValue(effect, keys: ["threshold_\(band)"]) ?? -24
                let ratio = resolvedParameterValue(effect, keys: ["ratio_\(band)"]) ?? 2
                let makeup = resolvedParameterValue(effect, keys: ["makeup_\(band)"]) ?? 0
                let operating = latestOperatingPoints.count == 4 ? latestOperatingPoints[band - 1] : (nil, nil)
                bands.append(AudioFXTransferCurveBandModel(
                    label: "Band \(band)",
                    color: standardBandColor(band - 1),
                    shape: .standardKnee(
                        thresholdDB: threshold,
                        ratio: ratio,
                        kneeDB: knee,
                        makeupDB: makeup + outputGain
                    ),
                    operatingInputDB: operating.0,
                    operatingGainReductionDB: operating.1
                ))
            }
        case "dynamics_processor":
            let threshold = resolvedParameterValue(effect, keys: ["compression_threshold"]) ?? -35
            let headroom = resolvedParameterValue(effect, keys: ["headroom"]) ?? 30
            let makeup = resolvedParameterValue(effect, keys: ["master_gain"]) ?? 0
            let operating = latestOperatingPoints.first ?? (nil, nil)
            bands.append(AudioFXTransferCurveBandModel(
                label: "Compressor",
                color: AudioFXPalette.teal,
                shape: .measured(
                    unit: .dynamicsProcessor,
                    thresholdDB: threshold,
                    headroomDB: headroom,
                    makeupDB: makeup
                ),
                operatingInputDB: operating.0,
                operatingGainReductionDB: operating.1
            ))
        case "peak_limiter":
            let drive = resolvedParameterValue(effect, keys: ["pre_gain"]) ?? 0
            let operating = latestOperatingPoints.first ?? (nil, nil)
            bands.append(AudioFXTransferCurveBandModel(
                label: "Limiter",
                color: AudioFXPalette.coral,
                shape: .brickwall(driveDB: drive),
                operatingInputDB: operating.0,
                operatingGainReductionDB: operating.1
            ))
        default:
            break
        }
        transferView.bands = bands
    }

    private func refreshGainReductionBars(row: LevelsRowSnapshot?) {
        guard let gainReductionView else { return }
        if usesBandMeters {
            if let row, row.bands.count == 4 {
                gainReductionView.entries = row.bands.enumerated().map { index, band in
                    AudioFXGainReductionEntry(
                        label: band.label,
                        color: standardBandColor(index),
                        gainReductionDB: band.gainReductionDB,
                        detail: String(format: "THR %+.1f dB", band.thresholdDB)
                            + (band.thresholdWasClamped ? " (clamped)" : "")
                    )
                }
            } else {
                gainReductionView.entries = (1...4).map { band in
                    AudioFXGainReductionEntry(
                        label: "B\(band)",
                        color: standardBandColor(band - 1),
                        gainReductionDB: nil,
                        detail: nil
                    )
                }
            }
        } else {
            gainReductionView.entries = [AudioFXGainReductionEntry(
                label: "Gain Reduction",
                color: AudioFXPalette.yellow,
                gainReductionDB: row?.gainReductionDB,
                detail: nil
            )]
        }
    }

    private func refreshResponseOverlay(with effect: Config.EffectConfig) {
        let overlayModel: (filterType: String, frequency: Double, gainDB: Double, bandwidth: Double)?
        switch descriptor.typeID {
        case "high_pass":
            overlayModel = (
                "resonant_high_pass",
                resolvedParameterValue(effect, keys: ["cutoff_frequency"]) ?? 6_900,
                0,
                AudioFXBiquadResponse.bandwidthOctaves(
                    forResonanceDB: resolvedParameterValue(effect, keys: ["resonance"]) ?? 0
                )
            )
        case "low_pass":
            overlayModel = (
                "resonant_low_pass",
                resolvedParameterValue(effect, keys: ["cutoff_frequency"]) ?? 6_900,
                0,
                AudioFXBiquadResponse.bandwidthOctaves(
                    forResonanceDB: resolvedParameterValue(effect, keys: ["resonance"]) ?? 0
                )
            )
        case "band_pass_filter":
            overlayModel = (
                "band_pass",
                resolvedParameterValue(effect, keys: ["center_frequency"]) ?? 5_000,
                0,
                min(max((resolvedParameterValue(effect, keys: ["bandwidth"]) ?? 600) / 1_200, 0.05), 10)
            )
        case "high_shelf_filter":
            overlayModel = (
                "high_shelf",
                resolvedParameterValue(effect, keys: ["cut_off_frequency", "cutoff_frequency"]) ?? 10_000,
                resolvedParameterValue(effect, keys: ["gain"]) ?? 0,
                1
            )
        case "low_shelf_filter":
            overlayModel = (
                "low_shelf",
                resolvedParameterValue(effect, keys: ["cutoff_frequency", "cut_off_frequency"]) ?? 80,
                resolvedParameterValue(effect, keys: ["gain"]) ?? 0,
                1
            )
        case "parametric_eq":
            overlayModel = (
                "parametric",
                resolvedParameterValue(effect, keys: ["center_freq", "center_frequency"]) ?? 2_000,
                resolvedParameterValue(effect, keys: ["gain"]) ?? 0,
                AudioFXBiquadResponse.bandwidthOctaves(
                    forQ: resolvedParameterValue(effect, keys: ["q", "q_factor"]) ?? 1
                )
            )
        default:
            overlayModel = nil
        }
        guard let overlayModel else {
            spectrumView.responseOverlay = nil
            return
        }
        let sampleRate = model.config.device.sampleRate
        let sampleCount = 160
        let logMinimum = log10(20.0)
        let logMaximum = log10(20_000.0)
        spectrumView.responseOverlay = (0...sampleCount).map { index in
            let t = Double(index) / Double(sampleCount)
            let frequency = pow(10, logMinimum + (logMaximum - logMinimum) * t)
            let db = AudioFXBiquadResponse.magnitudeDB(
                filterType: overlayModel.filterType,
                frequency: overlayModel.frequency,
                gainDB: overlayModel.gainDB,
                bandwidth: overlayModel.bandwidth,
                at: frequency,
                sampleRate: sampleRate
            )
            return (frequency, db)
        }
    }

    /// Resolves a configured value for a catalog parameter, honoring TOML
    /// alias spellings (for example `pre-gain` for `pre_gain`) by matching
    /// through the descriptor's Audio Unit address.
    private func resolvedValue(_ effect: Config.EffectConfig, parameter: EffectParameterDescriptor) -> Double? {
        if let direct = effect.parameters[parameter.key] { return direct }
        for (key, value) in effect.parameters {
            guard let matched = descriptor.parameter(forConfigKey: key) else { continue }
            if let address = parameter.auAddress, matched.auAddress == address { return value }
        }
        return nil
    }

    private func resolvedParameterValue(_ effect: Config.EffectConfig, keys: [String]) -> Double? {
        for key in keys {
            guard let native = descriptor.parameter(forConfigKey: key) else { continue }
            return resolvedValue(effect, parameter: native) ?? native.defaultValue
        }
        return nil
    }

    private func bandRangeText(_ effect: Config.EffectConfig, band: Int) -> String {
        func formatted(_ hertz: Double) -> String {
            hertz >= 1_000
                ? String(format: "%.1fk", hertz / 1_000)
                : String(format: "%.0f", hertz)
        }
        let c1 = resolvedParameterValue(effect, keys: ["crossover_1"]) ?? 120
        let c2 = resolvedParameterValue(effect, keys: ["crossover_2"]) ?? 900
        let c3 = resolvedParameterValue(effect, keys: ["crossover_3"]) ?? 4_000
        switch band {
        case 1: return "20–\(formatted(c1)) Hz"
        case 2: return "\(formatted(c1))–\(formatted(c2)) Hz"
        case 3: return "\(formatted(c2))–\(formatted(c3)) Hz"
        default: return "\(formatted(c3))–20k Hz"
        }
    }

    private func standardBandColor(_ index: Int) -> NSColor {
        switch index % 4 {
        case 0: return AudioFXPalette.coral
        case 1: return AudioFXPalette.yellow
        case 2: return AudioFXPalette.teal
        default: return AudioFXPalette.offWhite.withAlphaComponent(0.85)
        }
    }

}

// MARK: - Processing order

@MainActor
final class AudioFXProcessingOrderPageViewController: AudioFXScrollablePageViewController, AudioFXEditorPage,
    NSTableViewDataSource, NSTableViewDelegate {
    private let model: AudioFXEditorModel
    private let catalog: EffectCatalog
    private let table = NSTableView()
    private let upButton = AudioFXControlStyle.button("Move Up")
    private let downButton = AudioFXControlStyle.button("Move Down")
    private var rows: [String] = []
    private var selectedRow = 0
    private var isSynchronizing = false

    init(model: AudioFXEditorModel, catalog: EffectCatalog) {
        self.model = model
        self.catalog = catalog
        super.init(
            title: "Processing Order",
            subtitle: "Order runs from input at the top to hardware output at the bottom. Disabled effects stay visible so you can prepare the chain before enabling them."
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        super.loadView()
        addFullWidth(makeOrderCard())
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
        let canonical = AudioFXControlStyle.button("Restore Canonical Order")
        canonical.translatesAutoresizingMaskIntoConstraints = false
        canonical.target = self
        canonical.action = #selector(restoreCanonicalOrder)
        canonical.contentTintColor = AudioFXPalette.yellow
        card.addSubview(upButton)
        card.addSubview(downButton)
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
            canonical.trailingAnchor.constraint(equalTo: scroller.trailingAnchor),
            canonical.centerYAnchor.constraint(equalTo: upButton.centerYAnchor),
            upButton.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -14),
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
            text = AudioFXDisplayFormatter.stageName(id)
            color = AudioFXPalette.primaryText
        }
        let field = NSTextField(labelWithString: text)
        field.font = tableColumn.identifier.rawValue == "position"
            ? .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
            : .systemFont(ofSize: 11.5, weight: .medium)
        field.textColor = color
        field.lineBreakMode = .byTruncatingTail
        return field
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !isSynchronizing, table.selectedRow >= 0 else { return }
        selectedRow = table.selectedRow
        updateMoveButtons()
    }

    @objc private func moveStageUp() { moveSelected(by: -1) }
    @objc private func moveStageDown() { moveSelected(by: 1) }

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
        let available = availableStageIDs()
        let availableSet = Set(available)
        var result: [String] = []
        func append(_ value: String) {
            guard availableSet.contains(value), !result.contains(value) else { return }
            result.append(value)
        }
        model.config.effectOrder.forEach(append)
        available.forEach(append)
        return result
    }

    private func availableStageIDs() -> [String] {
        var result = ["preamp", "eq"]
        var consumedInstances: Set<String> = []
        for descriptor in catalog.effects {
            let instances = model.config.effects.compactMap { instanceID, effect -> String? in
                (effect.effectType ?? instanceID) == descriptor.typeID ? instanceID : nil
            }.sorted()
            if instances.isEmpty {
                result.append(descriptor.typeID)
            } else {
                result.append(contentsOf: instances)
                consumedInstances.formUnion(instances)
            }
        }
        result.append(contentsOf: model.config.effects.keys.filter {
            !consumedInstances.contains($0)
        }.sorted())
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
    }
}

// MARK: - Fallback page

@MainActor
final class AudioFXMessagePageViewController: AudioFXScrollablePageViewController {
    private let message: String

    init(title: String, message: String) {
        self.message = message
        super.init(title: title)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        super.loadView()
        let label = AudioFXControlStyle.label(message, font: .systemFont(ofSize: 13), color: AudioFXPalette.secondaryText)
        label.lineBreakMode = .byWordWrapping
        label.maximumNumberOfLines = 0
        addFullWidth(label)
    }
}
