import AppKit
import Foundation

@MainActor
extension AudioFXEffectPageViewController {
    func makeInstanceCard() -> NSView {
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
        header.addArrangedSubview(NSView())
        let enabledText = AudioFXControlStyle.label("Enabled", font: .systemFont(ofSize: 12, weight: .semibold))
        header.addArrangedSubview(enabledText)
        enabledSwitch.target = self
        enabledSwitch.action = #selector(enabledChanged)
        enabledSwitch.setAccessibilityLabel("Enable \(descriptor.label)")
        header.addArrangedSubview(enabledSwitch)
        stack.addArrangedSubview(header)
        header.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        let nameRow = NSStackView()
        nameRow.orientation = .horizontal
        nameRow.alignment = .centerY
        nameRow.spacing = 10
        let nameTitle = AudioFXControlStyle.label("Name", font: .systemFont(ofSize: 12, weight: .semibold))
        nameTitle.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        nameRow.addArrangedSubview(nameTitle)
        nameField.font = .systemFont(ofSize: 12, weight: .medium)
        nameField.textColor = AudioFXPalette.primaryText
        nameField.backgroundColor = AudioFXPalette.recessedSurface
        nameField.drawsBackground = true
        nameField.isBezeled = true
        nameField.bezelStyle = .roundedBezel
        nameField.placeholderString = descriptor.label
        nameField.delegate = self
        nameField.target = self
        nameField.action = #selector(displayNameEdited)
        nameField.cell?.sendsActionOnEndEditing = true
        nameField.setAccessibilityLabel("Effect display name")
        nameRow.addArrangedSubview(nameField)
        instanceLabel.font = .monospacedSystemFont(ofSize: 11, weight: .medium)
        instanceLabel.textColor = AudioFXPalette.mutedText
        instanceLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        nameRow.addArrangedSubview(instanceLabel)
        stack.addArrangedSubview(nameRow)
        nameRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        nameField.widthAnchor.constraint(greaterThanOrEqualToConstant: 220).isActive = true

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
        let preGainSection = AudioFXDisclosureSection(
            title: "Synthetic Pre Gain",
            expanded: false,
            content: preGainControl
        )
        stack.addArrangedSubview(preGainSection)
        preGainSection.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        sidechainLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        sidechainLabel.textColor = AudioFXPalette.teal
        sidechainLabel.lineBreakMode = .byWordWrapping
        sidechainLabel.maximumNumberOfLines = 0
        sidechainLabel.setAccessibilityLabel("Live effect sidechain values")
        sidechainLabel.isHidden = true
        stack.addArrangedSubview(sidechainLabel)
        sidechainLabel.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -16),
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 15),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -16),
        ])
        return card
    }

    func makeParametersSection() -> NSView {
        if descriptor.typeID == "true_multiband_compressor" {
            return makeTrueMultibandParametersSection()
        }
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
            let columns = max(parameterColumnCount, 1)
            var row: NSStackView?
            for (index, parameter) in descriptor.parameters.enumerated() {
                if index.isMultiple(of: columns) {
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
            if let last = stack.arrangedSubviews.last as? NSStackView {
                while last.arrangedSubviews.count < columns {
                    last.addArrangedSubview(NSView())
                }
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

    /// True Multiband has a compact global row plus one standardized band tab
    /// at a time. This keeps eight compressors usable without presenting a
    /// sixty-control wall or inventing a second parameter model.
    func makeTrueMultibandParametersSection() -> NSView {
        let container = NSView()
        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 11
        stack.detachesHiddenViews = true
        container.addSubview(stack)
        stack.addArrangedSubview(makeSectionTitle("Compressor bands"))

        let note = AudioFXControlStyle.label(
            "Each active band has an explicit start and end. Frequencies in gaps bypass every compressor unchanged; overlapping bands stack their gain reduction on the shared range. Adding a band splits the highest active range; you can then edit either boundary precisely.",
            font: .systemFont(ofSize: 11),
            color: AudioFXPalette.secondaryText
        )
        note.lineBreakMode = .byWordWrapping
        note.maximumNumberOfLines = 0
        stack.addArrangedSubview(note)
        note.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        let globalRows: [[String]] = [
            ["band_count", "knee", "output_gain"],
            ["speed", "punch", "band_1_mono"],
        ]
        for keys in globalRows {
            let globalRow = NSStackView()
            globalRow.orientation = .horizontal
            globalRow.alignment = .top
            globalRow.distribution = .fillEqually
            globalRow.spacing = 12
            for key in keys {
                guard let parameter = descriptor.parameter(forConfigKey: key) else { continue }
                let control = makeParameterControl(parameter)
                if key == "band_count" {
                    control.onChange = { [weak self] value in
                        guard let self, !self.isSynchronizing else { return }
                        self.model.setTrueMultibandBandCount(
                            instanceID: self.instanceID,
                            descriptor: self.descriptor,
                            count: Int(value.rounded())
                        )
                    }
                }
                globalRow.addArrangedSubview(control)
            }
            while globalRow.arrangedSubviews.count < keys.count {
                globalRow.addArrangedSubview(NSView())
            }
            stack.addArrangedSubview(globalRow)
            globalRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        startTrueMultibandBlink()

        let tabRow = NSStackView()
        tabRow.orientation = .horizontal
        tabRow.alignment = .centerY
        tabRow.distribution = .fillEqually
        tabRow.spacing = 6
        for band in 1...TrueMultibandCompressorAudioUnit.maximumBandCount {
            let tab = makeBandTabButton(band: band)
            trueMultibandTabButtons.append(tab)
            tabRow.addArrangedSubview(tab)
        }
        stack.addArrangedSubview(tabRow)
        tabRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        updateBandTabSelection()

        let bandKeys = ["start", "end", "threshold", "ratio", "attack", "release", "makeup"]
        let bandColumns = max(parameterColumnCount, 1)
        for band in 1...TrueMultibandCompressorAudioUnit.maximumBandCount {
            let bandContainer = NSView()
            let bandStack = NSStackView()
            bandStack.translatesAutoresizingMaskIntoConstraints = false
            bandStack.orientation = .vertical
            bandStack.alignment = .leading
            bandStack.spacing = 10
            bandContainer.addSubview(bandStack)
            let resolvedParameters = bandKeys.compactMap {
                descriptor.parameter(forConfigKey: "\($0)_\(band)")
            }
            var row: NSStackView?
            for (index, parameter) in resolvedParameters.enumerated() {
                if index.isMultiple(of: bandColumns) {
                    let newRow = NSStackView()
                    newRow.orientation = .horizontal
                    newRow.alignment = .top
                    newRow.distribution = .fillEqually
                    newRow.spacing = 12
                    bandStack.addArrangedSubview(newRow)
                    newRow.widthAnchor.constraint(equalTo: bandStack.widthAnchor).isActive = true
                    row = newRow
                }
                row?.addArrangedSubview(makeParameterControl(parameter))
            }
            if let last = bandStack.arrangedSubviews.last as? NSStackView {
                while last.arrangedSubviews.count < bandColumns {
                    last.addArrangedSubview(NSView())
                }
            }
            NSLayoutConstraint.activate([
                bandStack.leadingAnchor.constraint(equalTo: bandContainer.leadingAnchor),
                bandStack.trailingAnchor.constraint(equalTo: bandContainer.trailingAnchor),
                bandStack.topAnchor.constraint(equalTo: bandContainer.topAnchor),
                bandStack.bottomAnchor.constraint(equalTo: bandContainer.bottomAnchor),
            ])
            bandContainer.isHidden = band != 1
            trueMultibandBandContainers.append(bandContainer)
            stack.addArrangedSubview(bandContainer)
            bandContainer.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            stack.topAnchor.constraint(equalTo: container.topAnchor),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        return container
    }

    func makeParameterControl(_ parameter: EffectParameterDescriptor) -> AudioFXParameterControl {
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
        return control
    }

    @objc func trueMultibandTabChanged(_ sender: NSButton) {
        selectedTrueMultibandBand = max(sender.tag, 0)
        for (index, container) in trueMultibandBandContainers.enumerated() {
            container.isHidden = index != selectedTrueMultibandBand
        }
        updateBandTabSelection()
    }

    func makeBandTabButton(band: Int) -> NSButton {
        let button = NSButton(title: "Band \(band)", target: self, action: #selector(trueMultibandTabChanged(_:)))
        button.tag = band - 1
        button.isBordered = false
        button.bezelStyle = .regularSquare
        button.setButtonType(.momentaryChange)
        button.wantsLayer = true
        button.layer?.cornerRadius = 6
        button.layer?.borderWidth = 1
        button.setAccessibilityLabel("Band \(band)")
        button.heightAnchor.constraint(equalToConstant: 26).isActive = true
        return button
    }

    /// Paints each band tab with its stable band color. The selected tab blinks
    /// between that color and a high-contrast cyan so the active band is obvious.
    func updateBandTabSelection() {
        for (index, button) in trueMultibandTabButtons.enumerated() {
            let base = AudioFXPalette.bandColor(index)
            let selected = index == selectedTrueMultibandBand
            let blinkHighlight = selected && trueMultibandBlinkOn
            let fill: NSColor
            let border: NSColor
            let titleColor: NSColor
            if !button.isEnabled {
                fill = base.withAlphaComponent(0.10)
                border = AudioFXPalette.border
                titleColor = AudioFXPalette.mutedText
            } else if blinkHighlight {
                fill = AudioFXPalette.teal
                border = AudioFXPalette.offWhite
                titleColor = AudioFXPalette.background
            } else if selected {
                fill = base.withAlphaComponent(0.85)
                border = base
                titleColor = AudioFXPalette.primaryText
            } else {
                fill = base.withAlphaComponent(0.26)
                border = AudioFXPalette.border
                titleColor = AudioFXPalette.primaryText
            }
            button.layer?.backgroundColor = fill.cgColor
            button.layer?.borderColor = border.cgColor
            button.layer?.borderWidth = selected ? 2 : 1
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = .center
            button.attributedTitle = NSAttributedString(
                string: "Band \(index + 1)",
                attributes: [
                    .font: NSFont.systemFont(ofSize: 11, weight: selected ? .bold : .semibold),
                    .foregroundColor: titleColor,
                    .paragraphStyle: paragraph,
                ]
            )
        }
    }

    func startTrueMultibandBlink() {
        trueMultibandBlinkTimer?.invalidate()
        trueMultibandBlinkTimer = Timer.scheduledTimer(withTimeInterval: 0.45, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.trueMultibandBlinkOn.toggle()
                self.updateBandTabSelection()
            }
        }
        trueMultibandBlinkTimer?.tolerance = 0.08
    }

    func synchronizeTrueMultibandTabs(with effect: Config.EffectConfig) {
        guard descriptor.typeID == "true_multiband_compressor",
            !trueMultibandTabButtons.isEmpty
        else { return }
        let count = min(
            max(
                Int(
                    (effect.parameters["band_count"]
                        ?? descriptor.parameter(forConfigKey: "band_count")?.defaultValue
                        ?? 4).rounded()), 1),
            TrueMultibandCompressorAudioUnit.maximumBandCount
        )
        if selectedTrueMultibandBand >= count { selectedTrueMultibandBand = count - 1 }
        for (index, button) in trueMultibandTabButtons.enumerated() {
            button.isEnabled = index < count
            button.isHidden = index >= count
        }
        for (index, container) in trueMultibandBandContainers.enumerated() {
            container.isHidden = index != selectedTrueMultibandBand
        }
        updateBandTabSelection()
    }

}
