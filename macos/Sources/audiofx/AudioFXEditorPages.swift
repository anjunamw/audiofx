import AppKit
import Foundation

// MARK: - Shared scrollable page scaffold

@MainActor
class AudioFXScrollablePageViewController: NSViewController {
    let scrollView = NSScrollView()
    let documentView = AudioFXFlippedView()
    let contentStack = NSStackView()
    private(set) var headingLabel: NSTextField?

    init(title: String, subtitle: String? = nil) {
        super.init(nibName: nil, bundle: nil)
        self.title = title
        representedObject = subtitle
    }

    /// Number of columns to use in generic parameter grids. Effect pages set
    /// this from the current `Config.UIConfig` before `loadView` runs; the
    /// scaffold defaults to two columns for pages that never opt in.
    var parameterColumnCount = 2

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
        headingLabel = heading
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

        let scrollTrailing: NSLayoutConstraint
        if let meter = makeRightDockedMeter() {
            meter.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(meter)
            NSLayoutConstraint.activate([
                meter.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                meter.topAnchor.constraint(equalTo: view.topAnchor),
                meter.bottomAnchor.constraint(equalTo: view.bottomAnchor),
                meter.widthAnchor.constraint(equalToConstant: 116),
            ])
            scrollTrailing = scrollView.trailingAnchor.constraint(equalTo: meter.leadingAnchor)
        } else {
            scrollTrailing = scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        }

        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrollTrailing,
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

    /// Optional full-height meter docked on the right edge of the page. Pages
    /// with a Live Signal section (the effect pages and the Parametric EQ)
    /// return their stage meter here; every other page returns nil.
    func makeRightDockedMeter() -> AudioFXStageMeterStripView? { nil }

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
final class AudioFXLevelsPageViewController: NSViewController, AudioFXEditorPage,
    AudioFXLiveMeteringPage
{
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

    var liveMeterFocusStageID: String? { "output" }

    func updateLiveMeters(_ snapshot: LevelsWindowSnapshot) {
        levelsView.update(snapshot)
        resizeForSnapshot(snapshot)
    }

    func resizeForSnapshot(_ snapshot: LevelsWindowSnapshot) {
        // Auto-scale mode: the meter view always matches the viewport exactly
        // and shrinks its own content to fit, so Levels never scrolls.
        let viewport = scrollView.contentSize
        if abs(levelsView.frame.height - viewport.height) > 0.5 || abs(levelsView.frame.width - viewport.width) > 0.5 {
            levelsView.setFrameSize(NSSize(width: viewport.width, height: viewport.height))
        }
    }
}

// MARK: - Audio I/O settings

@MainActor
final class AudioFXSettingsPageViewController: AudioFXScrollablePageViewController, AudioFXEditorPage,
    NSTextFieldDelegate
{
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
        meterRefreshField.stringValue = String(format: "%.0f", Config.DeviceConfig.fps(fromMonitorRate: device.monitorRate))
        peakHoldField.stringValue = String(format: "%.0f", device.peakHoldMs)
        let formatIsCompatible =
            capabilities.isEmpty
            || compatibleFormats(forOutputName: device.outputDevice).contains {
                abs($0.sampleRate - device.sampleRate) < 0.5 && $0.bitDepth == device.bitDepth
            }
        if !formatIsCompatible {
            hardwareStatusLabel.stringValue = "Unavailable format • Choose a runtime + physical format supported by both devices."
            hardwareStatusLabel.textColor = AudioFXPalette.coral
        } else {
            hardwareStatusLabel.stringValue =
                model.routeNeedsApply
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
        stack.addArrangedSubview(
            formRow(
                label: "Format",
                control: formatPopup,
                note: "One compatible Integer or Float format is applied to both the HAL client stream and the physical output stream."
            ))

        configureNumericField(bufferField, label: "Buffer frame size")
        stack.addArrangedSubview(
            formRow(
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

        configureNumericField(meterRefreshField, label: "Display refresh rate")
        stack.addArrangedSubview(
            formRow(
                label: "Display refresh",
                control: meterRefreshField,
                unit: "fps",
                note:
                    "Meters, spectrum, and the X-Y oscilloscope. Default 120. Range \(Int(Config.DeviceConfig.monitorFPSMinimum))–\(Int(Config.DeviceConfig.monitorFPSMaximum)). Hidden pages pause the timer."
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
            deviceNamesEqual(requestedCapabilityInputName, inputName)
        {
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
            let inputRanges =
                DeviceManager.findDevice(name: inputName)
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
        let capability =
            (preferredUID ?? preferredOutputDeviceUID).flatMap { selectedUID in
                capabilities.first { $0.device.uid == selectedUID }
            }
            ?? capabilities.first {
                deviceNamesEqual($0.device.name, outputName)
            }
        guard let capability else { return [] }
        let inputAdvertisedRates = inputSampleRateRanges.flatMap {
            [$0.lowerBound, $0.upperBound]
        }
        let rates = capability.formatSampleRateCandidates(
            additionalRates: inputAdvertisedRates
        ).filter { rate in
            let outputSupports =
                capability.nominalSampleRateRanges.isEmpty
                || capability.nominalSampleRateRanges.contains {
                    rate >= $0.lowerBound - 0.5 && rate <= $0.upperBound + 0.5
                }
            let inputSupports =
                inputSampleRateRanges.isEmpty
                || inputSampleRateRanges.contains {
                    rate >= $0.lowerBound - 0.5 && rate <= $0.upperBound + 0.5
                }
            return outputSupports && inputSupports
        }.sorted()

        return rates.flatMap { rate in
            [UInt32(16), 24, 32].compactMap { depth in
                guard
                    let selection = capability.outputFormatSelection(
                        at: rate,
                        bitDepth: depth
                    )
                else { return nil }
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
            let choice = outputPopup.selectedItem?.representedObject as? OutputChoice
        else { return }
        let choices = compatibleFormats(
            forOutputName: choice.deviceName,
            preferredUID: choice.deviceUID
        )
        let current = model.config.device
        let selected =
            choices.first {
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
        let hasDuplicateName =
            capabilities.lazy.filter {
                self.deviceNamesEqual($0.device.name, name)
            }.prefix(2).count > 1
        return hasDuplicateName ? "\(name) — \(capability.device.uid)" : name
    }

    @objc private func formatChanged() {
        guard !isSynchronizing,
            let choice = formatPopup.selectedItem?.representedObject as? FormatChoice
        else { return }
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
                model.setStatus("Display refresh must be a positive number of frames per second.", isError: true)
                updateFromModel()
                return
            }
            model.mutateLive { $0.device.monitorRate = Config.DeviceConfig.monitorRate(fromFPS: value) }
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
