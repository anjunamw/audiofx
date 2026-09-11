import AppKit
import Foundation

// MARK: - Spectrum analyzer

@MainActor
final class AudioFXSpectrumAnalyzerPageViewController: NSViewController, AudioFXEditorPage,
    AudioFXLiveMeteringPage
{
    private let model: AudioFXEditorModel
    private let spectrumView = AudioFXVFDSpectrumView()
    private let oscilloscopeView = AudioFXXYOscilloscopeView()
    private var controls: [String: AudioFXParameterControl] = [:]
    private var colorWells: [String: NSColorWell] = [:]
    private var isSynchronizing = false
    private var parameterColumnCount = 4
    private let parameterRows = NSStackView()
    private var visibleColumnCount = 0

    var liveMeterFocusStageID: String? { "output" }

    init(model: AudioFXEditorModel) {
        self.model = model
        super.init(nibName: nil, bundle: nil)
        title = "Spectrum Analyzer"
        parameterColumnCount = min(
            max(model.config.ui.columns, 1),
            Config.UIConfig.maximumColumns
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        view = NSView()
        view.wantsLayer = true
        view.layer?.backgroundColor = AudioFXPalette.background.cgColor

        let heading = AudioFXControlStyle.label(
            "Spectrum Analyzer",
            font: .systemFont(ofSize: 23, weight: .bold)
        )
        let subtitle = AudioFXControlStyle.label(
            "VFD post-effect spectrum and a square X-Y scope that fills the leftover pane. Newest samples are the beam color; the trail is the phosphor color. Knobs save to [ui].",
            font: .systemFont(ofSize: 12.5),
            color: AudioFXPalette.secondaryText
        )
        subtitle.lineBreakMode = .byWordWrapping
        subtitle.maximumNumberOfLines = 2

        let scopeHost = NSView()
        let controls = makeAnalyzerControls()
        let controlScroller = NSScrollView()
        controlScroller.drawsBackground = false
        controlScroller.hasVerticalScroller = true
        controlScroller.autohidesScrollers = true
        controlScroller.scrollerStyle = .overlay
        controlScroller.documentView = controls

        for child in [heading, subtitle, spectrumView, scopeHost, oscilloscopeView, controlScroller, controls] {
            child.translatesAutoresizingMaskIntoConstraints = false
        }
        view.addSubview(heading)
        view.addSubview(subtitle)
        view.addSubview(spectrumView)
        view.addSubview(scopeHost)
        scopeHost.addSubview(oscilloscopeView)
        view.addSubview(controlScroller)

        let limp = NSLayoutConstraint.Priority(rawValue: 50)
        spectrumView.setContentCompressionResistancePriority(.defaultHigh, for: .vertical)
        oscilloscopeView.setContentHuggingPriority(limp, for: .horizontal)
        oscilloscopeView.setContentHuggingPriority(limp, for: .vertical)
        oscilloscopeView.setContentCompressionResistancePriority(limp, for: .horizontal)
        oscilloscopeView.setContentCompressionResistancePriority(limp, for: .vertical)
        scopeHost.setContentHuggingPriority(limp, for: .vertical)
        scopeHost.setContentCompressionResistancePriority(limp, for: .vertical)
        view.setContentHuggingPriority(limp, for: .vertical)
        view.setContentCompressionResistancePriority(limp, for: .vertical)

        let fillWidth = oscilloscopeView.widthAnchor.constraint(equalTo: scopeHost.widthAnchor)
        fillWidth.priority = .defaultLow
        let fillHeight = oscilloscopeView.heightAnchor.constraint(equalTo: scopeHost.heightAnchor)
        fillHeight.priority = .defaultLow

        NSLayoutConstraint.activate([
            heading.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            heading.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20),
            heading.topAnchor.constraint(equalTo: view.topAnchor, constant: 16),

            subtitle.leadingAnchor.constraint(equalTo: heading.leadingAnchor),
            subtitle.trailingAnchor.constraint(equalTo: heading.trailingAnchor),
            subtitle.topAnchor.constraint(equalTo: heading.bottomAnchor, constant: 4),

            spectrumView.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            spectrumView.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            spectrumView.topAnchor.constraint(equalTo: subtitle.bottomAnchor, constant: 12),
            spectrumView.heightAnchor.constraint(equalToConstant: 148),

            controlScroller.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            controlScroller.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            controlScroller.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -12),
            controlScroller.heightAnchor.constraint(equalToConstant: 188),

            controls.leadingAnchor.constraint(equalTo: controlScroller.contentView.leadingAnchor),
            controls.trailingAnchor.constraint(equalTo: controlScroller.contentView.trailingAnchor),
            controls.topAnchor.constraint(equalTo: controlScroller.contentView.topAnchor),
            controls.widthAnchor.constraint(equalTo: controlScroller.contentView.widthAnchor),

            scopeHost.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 8),
            scopeHost.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -8),
            scopeHost.topAnchor.constraint(equalTo: spectrumView.bottomAnchor, constant: 8),
            scopeHost.bottomAnchor.constraint(equalTo: controlScroller.topAnchor, constant: -8),

            oscilloscopeView.centerXAnchor.constraint(equalTo: scopeHost.centerXAnchor),
            oscilloscopeView.centerYAnchor.constraint(equalTo: scopeHost.centerYAnchor),
            oscilloscopeView.widthAnchor.constraint(equalTo: oscilloscopeView.heightAnchor),
            oscilloscopeView.leadingAnchor.constraint(greaterThanOrEqualTo: scopeHost.leadingAnchor),
            oscilloscopeView.trailingAnchor.constraint(lessThanOrEqualTo: scopeHost.trailingAnchor),
            oscilloscopeView.topAnchor.constraint(greaterThanOrEqualTo: scopeHost.topAnchor),
            oscilloscopeView.bottomAnchor.constraint(lessThanOrEqualTo: scopeHost.bottomAnchor),
            oscilloscopeView.widthAnchor.constraint(lessThanOrEqualTo: scopeHost.widthAnchor),
            oscilloscopeView.heightAnchor.constraint(lessThanOrEqualTo: scopeHost.heightAnchor),
            fillWidth,
            fillHeight,
        ])
        updateFromModel()
    }

    func updateFromModel() {
        guard isViewLoaded else { return }
        isSynchronizing = true
        defer { isSynchronizing = false }
        let ui = model.config.ui
        spectrumView.apply(ui)
        oscilloscopeView.apply(ui)
        controls["xy_gain"]?.setValue(ui.xyGain)
        controls["xy_auto_gain"]?.setValue(ui.xyAutoGain ? 1 : 0)
        controls["xy_decay"]?.setValue(ui.xyDecay)
        controls["xy_beam_fade"]?.setValue(ui.xyBeamFade)
        controls["xy_beam"]?.setValue(ui.xyBeam)
        controls["xy_intensity"]?.setValue(ui.xyIntensity)
        controls["xy_samples"]?.setValue(Double(ui.xySamples))
        controls["xy_connect"]?.setValue(ui.xyConnect ? 1 : 0)
        controls["spectrum_decay_db"]?.setValue(ui.spectrumDecayDB)
        controls["spectrum_peak_decay_db"]?.setValue(ui.spectrumPeakDecayDB)
        controls["vfd_bars"]?.setValue(Double(ui.vfdBars))
        colorWells["xy_trail_color"]?.color = AudioFXPalette.color(hex: ui.xyTrailColor) ?? .green
        colorWells["xy_beam_color"]?.color = AudioFXPalette.color(hex: ui.xyBeamColor) ?? .blue
        colorWells["vfd_bar_color"]?.color = AudioFXPalette.color(hex: ui.vfdBarColor) ?? .green
        colorWells["vfd_peak_color"]?.color = AudioFXPalette.color(hex: ui.vfdPeakColor) ?? .white
    }

    override func viewWillLayout() {
        super.viewWillLayout()
        let viewportWidth =
            view.enclosingScrollView.map { viewport in
                viewport.contentSize.width - view.convert(.zero, to: viewport.documentView).x
            } ?? view.bounds.width
        let availableWidth = min(view.bounds.width, viewportWidth)
        reflowParameterControls(availableWidth: availableWidth - 32)
    }

    func updateLiveMeters(_ snapshot: LevelsWindowSnapshot) {
        if let spectrum = snapshot.spectrum, spectrum.stageID == "output" {
            spectrumView.update(
                postBinsDB: spectrum.postBinsDB,
                binFrequencies: spectrum.binFrequencies
            )
        } else {
            spectrumView.markIdle()
        }
        if let scope = snapshot.oscilloscope, !scope.left.isEmpty {
            oscilloscopeView.update(
                left: scope.left,
                right: scope.right,
                sampleRate: scope.sampleRate
            )
        } else {
            oscilloscopeView.markIdle()
        }
    }

    private func makeAnalyzerControls() -> NSView {
        let container = NSView()
        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        container.addSubview(stack)
        stack.addArrangedSubview(Self.sectionTitle("Oscilloscope / spectrum"))
        let colorRow = makeColorRow()
        stack.addArrangedSubview(colorRow)
        colorRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        let note = AudioFXControlStyle.label(
            "The scope displays processed audio: EQ, compression, and stereo width change the figure. Auto XY Gain fits both axes together without changing audio or the stereo shape.",
            font: .systemFont(ofSize: 11),
            color: AudioFXPalette.secondaryText
        )
        note.lineBreakMode = .byWordWrapping
        note.maximumNumberOfLines = 0
        stack.addArrangedSubview(note)
        note.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        parameterRows.orientation = .vertical
        parameterRows.alignment = .leading
        parameterRows.spacing = 10
        stack.addArrangedSubview(parameterRows)
        parameterRows.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        for descriptor in Self.controlDescriptors {
            let control = AudioFXParameterControl(descriptor: descriptor, value: descriptor.defaultValue)
            control.onChange = { [weak self] value in
                guard let self, !self.isSynchronizing else { return }
                self.write(descriptor.key, value: value)
            }
            control.onValidationMessage = { [weak self] message in
                if let message { self?.model.setStatus(message, isError: true) }
            }
            controls[descriptor.key] = control
        }
        reflowParameterControls(availableWidth: 0)

        let restore = AudioFXControlStyle.button("Restore Analyzer Defaults")
        restore.target = self
        restore.action = #selector(restoreAnalyzerDefaults)
        restore.contentTintColor = AudioFXPalette.yellow
        stack.addArrangedSubview(restore)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            stack.topAnchor.constraint(equalTo: container.topAnchor),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        return container
    }

    private func reflowParameterControls(availableWidth: CGFloat) {
        let columns = min(parameterColumnCount, max(1, Int((max(availableWidth, 0) + 12) / 252)))
        guard columns != visibleColumnCount else { return }
        visibleColumnCount = columns
        for row in parameterRows.arrangedSubviews {
            if let stack = row as? NSStackView {
                for control in stack.arrangedSubviews {
                    stack.removeArrangedSubview(control)
                    control.removeFromSuperview()
                }
            }
            parameterRows.removeArrangedSubview(row)
            row.removeFromSuperview()
        }
        var currentRow: NSStackView?
        for (index, descriptor) in Self.controlDescriptors.enumerated() {
            if index.isMultiple(of: columns) {
                let row = NSStackView()
                row.orientation = .horizontal
                row.alignment = .top
                row.distribution = .fillEqually
                row.spacing = 12
                parameterRows.addArrangedSubview(row)
                row.widthAnchor.constraint(equalTo: parameterRows.widthAnchor).isActive = true
                currentRow = row
            }
            if let control = controls[descriptor.key] {
                currentRow?.addArrangedSubview(control)
            }
        }
        if let currentRow {
            while currentRow.arrangedSubviews.count < columns {
                currentRow.addArrangedSubview(NSView())
            }
        }
    }

    private func write(_ key: String, value: Double) {
        model.mutateUI { ui in
            switch key {
            case "xy_gain": ui.xyGain = Config.UIConfig.clampedXYGain(value)
            case "xy_auto_gain": ui.xyAutoGain = value >= 0.5
            case "xy_decay": ui.xyDecay = Config.UIConfig.clampedXYDecay(value)
            case "xy_beam_fade": ui.xyBeamFade = Config.UIConfig.clampedXYBeamFade(value)
            case "xy_beam": ui.xyBeam = Config.UIConfig.clampedXYBeam(value)
            case "xy_intensity": ui.xyIntensity = Config.UIConfig.clampedXYIntensity(value)
            case "xy_samples": ui.xySamples = Config.UIConfig.clampedXYSamples(Int(value.rounded()))
            case "xy_connect": ui.xyConnect = value >= 0.5
            case "spectrum_decay_db": ui.spectrumDecayDB = Config.UIConfig.clampedSpectrumDecayDB(value)
            case "spectrum_peak_decay_db": ui.spectrumPeakDecayDB = Config.UIConfig.clampedSpectrumPeakDecayDB(value)
            case "vfd_bars": ui.vfdBars = Config.UIConfig.clampedVFDBars(Int(value.rounded()))
            default: break
            }
        }
    }

    @objc private func restoreAnalyzerDefaults() {
        let defaults = Config.UIConfig.default
        model.mutateUI { ui in
            ui.xyGain = defaults.xyGain
            ui.xyAutoGain = defaults.xyAutoGain
            ui.xyDecay = defaults.xyDecay
            ui.xyBeamFade = defaults.xyBeamFade
            ui.xyBeam = defaults.xyBeam
            ui.xyIntensity = defaults.xyIntensity
            ui.xySamples = defaults.xySamples
            ui.xyConnect = defaults.xyConnect
            ui.spectrumDecayDB = defaults.spectrumDecayDB
            ui.spectrumPeakDecayDB = defaults.spectrumPeakDecayDB
            ui.xyTrailColor = defaults.xyTrailColor
            ui.xyBeamColor = defaults.xyBeamColor
            ui.vfdBarColor = defaults.vfdBarColor
            ui.vfdPeakColor = defaults.vfdPeakColor
            ui.vfdBars = defaults.vfdBars
        }
    }

    private func makeColorRow() -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 16
        for slot in [
            ("xy_trail_color", "Trail", "Older X-Y phosphor"),
            ("xy_beam_color", "Beam", "Newest plotted samples"),
            ("vfd_bar_color", "VFD", "Lit spectrum cells"),
            ("vfd_peak_color", "Peak", "VFD peak-hold caps"),
        ] {
            let well = NSColorWell()
            well.identifier = NSUserInterfaceItemIdentifier(slot.0)
            well.target = self
            well.action = #selector(analyzerColorChanged(_:))
            well.widthAnchor.constraint(equalToConstant: 52).isActive = true
            well.heightAnchor.constraint(equalToConstant: 22).isActive = true
            well.setAccessibilityLabel(slot.1)
            well.toolTip = slot.2
            colorWells[slot.0] = well
            let label = AudioFXControlStyle.label(slot.1, font: .systemFont(ofSize: 11, weight: .semibold))
            let group = NSStackView(views: [label, well])
            group.orientation = .horizontal
            group.alignment = .centerY
            group.spacing = 6
            row.addArrangedSubview(group)
        }
        row.addArrangedSubview(NSView())
        return row
    }

    @objc private func analyzerColorChanged(_ sender: NSColorWell) {
        guard !isSynchronizing, let key = sender.identifier?.rawValue else { return }
        let hex = AudioFXPalette.hex(from: sender.color)
        model.mutateUI { ui in
            switch key {
            case "xy_trail_color": ui.xyTrailColor = hex
            case "xy_beam_color": ui.xyBeamColor = hex
            case "vfd_bar_color": ui.vfdBarColor = hex
            case "vfd_peak_color": ui.vfdPeakColor = hex
            default: break
            }
        }
    }

    private static func sectionTitle(_ text: String) -> NSTextField {
        AudioFXControlStyle.label(
            text.uppercased(),
            font: .systemFont(ofSize: 10, weight: .bold),
            color: AudioFXPalette.yellow
        )
    }

    private static let controlDescriptors: [EffectParameterDescriptor] = [
        EffectParameterDescriptor(
            key: "xy_gain", label: "XY Gain", auAddress: nil, valueKind: .number,
            minimumValue: 0.05, maximumValue: 64, defaultValue: Config.UIConfig.default.xyGain,
            unit: .generic, displayScale: .logarithmic, choices: [], aliases: [],
            help: "Manual zoom when Auto XY Gain is off. 1.0 maps full-scale ±1.0 to the plot edge.", isWritable: true
        ),
        EffectParameterDescriptor(
            key: "xy_auto_gain", label: "Auto XY Gain", auAddress: nil, valueKind: .boolean,
            minimumValue: 0, maximumValue: 1, defaultValue: Config.UIConfig.default.xyAutoGain ? 1 : 0,
            unit: .indexed, displayScale: .linear, choices: [], aliases: [],
            help: "Fit the figure with one shared gain for X and Y. Zooms out immediately, in gradually; holds during silence.", isWritable: true
        ),
        EffectParameterDescriptor(
            key: "xy_decay", label: "XY Decay", auAddress: nil, valueKind: .number,
            minimumValue: 0.05, maximumValue: 0.999, defaultValue: Config.UIConfig.default.xyDecay,
            unit: .generic, displayScale: .linear, choices: [], aliases: [],
            help: "Phosphor persistence per frame. Higher keeps a longer trail.", isWritable: true
        ),
        EffectParameterDescriptor(
            key: "xy_beam_fade", label: "XY Beam Fade", auAddress: nil, valueKind: .number,
            minimumValue: Config.UIConfig.xyBeamFadeMinimum,
            maximumValue: Config.UIConfig.xyBeamFadeMaximum,
            defaultValue: Config.UIConfig.default.xyBeamFade,
            unit: .seconds, displayScale: .logarithmic, choices: [], aliases: [],
            help: "Seconds for newest samples to fade from Beam color into Trail color. Samples older than this stamp as trail and skip fade math.",
            isWritable: true
        ),
        EffectParameterDescriptor(
            key: "xy_beam", label: "XY Beam", auAddress: nil, valueKind: .number,
            minimumValue: 0.15, maximumValue: 32, defaultValue: Config.UIConfig.default.xyBeam,
            unit: .generic, displayScale: .linear, choices: [], aliases: [],
            help: "Spot size in phosphor pixels.", isWritable: true
        ),
        EffectParameterDescriptor(
            key: "xy_intensity", label: "XY Intensity", auAddress: nil, valueKind: .number,
            minimumValue: 0.001, maximumValue: 16, defaultValue: Config.UIConfig.default.xyIntensity,
            unit: .generic, displayScale: .logarithmic, choices: [], aliases: [],
            help: "How hard each sample writes the phosphor.", isWritable: true
        ),
        EffectParameterDescriptor(
            key: "xy_samples", label: "XY Samples", auAddress: nil, valueKind: .integer,
            minimumValue: 16, maximumValue: 8_192, defaultValue: Double(Config.UIConfig.default.xySamples),
            unit: .sampleFrames, displayScale: .logarithmic, choices: [], aliases: [],
            help: "Most-recent output samples stamped each frame.", isWritable: true
        ),
        EffectParameterDescriptor(
            key: "xy_connect", label: "XY Connect", auAddress: nil, valueKind: .boolean,
            minimumValue: 0, maximumValue: 1, defaultValue: Config.UIConfig.default.xyConnect ? 1 : 0,
            unit: .indexed, displayScale: .linear, choices: [], aliases: [],
            help: "Join consecutive samples with a short beam. Off is dots only.", isWritable: true
        ),
        EffectParameterDescriptor(
            key: "spectrum_decay_db", label: "Spectrum Decay", auAddress: nil, valueKind: .number,
            minimumValue: 0.01, maximumValue: 48, defaultValue: Config.UIConfig.default.spectrumDecayDB,
            unit: .decibels, displayScale: .linear, choices: [], aliases: [],
            help: "How fast the VFD bars fall, in dB per refresh.", isWritable: true
        ),
        EffectParameterDescriptor(
            key: "spectrum_peak_decay_db", label: "Peak Decay", auAddress: nil, valueKind: .number,
            minimumValue: 0.005, maximumValue: 24, defaultValue: Config.UIConfig.default.spectrumPeakDecayDB,
            unit: .decibels, displayScale: .linear, choices: [], aliases: [],
            help: "How fast the VFD peak caps fall, in dB per refresh.", isWritable: true
        ),
        EffectParameterDescriptor(
            key: "vfd_bars", label: "VFD Bars", auAddress: nil, valueKind: .integer,
            minimumValue: 8, maximumValue: 120, defaultValue: Double(Config.UIConfig.default.vfdBars),
            unit: .indexed, displayScale: .linear, choices: [], aliases: [],
            help: "Number of discrete VFD columns across the spectrum.", isWritable: true
        ),
    ]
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
