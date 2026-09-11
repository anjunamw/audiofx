import AppKit
import Foundation

@MainActor
final class AudioFXFlippedView: NSView {
    override var isFlipped: Bool { true }
}

// MARK: - Shared editor palette

/// The complete audiofx editor palette. Surfaces are derived from charcoal so
/// the chrome stays dark even when a saved config still carries a mid-gray
/// charcoal. Highlights range from electric cyan to iridescent blue/magenta.
/// `apply(_:)` swaps the accents from the editor Settings page;
/// already-materialized `CGColor`s on `CALayer` do not update, so the editor
/// rebuilds its cached pages after theme changes.
enum AudioFXPalette {
    private static let defaultCoral = NSColor(srgbRed: 1.000, green: 0.365, blue: 0.541, alpha: 1)
    private static let defaultYellow = NSColor(srgbRed: 0.494, green: 0.714, blue: 1.000, alpha: 1)
    private static let defaultTeal = NSColor(srgbRed: 0.180, green: 0.902, blue: 0.784, alpha: 1)
    private static let defaultCharcoal = NSColor(srgbRed: 0.039, green: 0.047, blue: 0.078, alpha: 1)
    private static let defaultOffWhite = NSColor(srgbRed: 0.773, green: 0.824, blue: 0.910, alpha: 1)
    private static let defaultMultibandLow = NSColor(srgbRed: 0.302, green: 0.486, blue: 1.000, alpha: 1)
    private static let defaultMultibandMid = NSColor(srgbRed: 0.180, green: 0.902, blue: 0.784, alpha: 1)
    private static let defaultMultibandHigh = NSColor(srgbRed: 1.000, green: 0.365, blue: 0.541, alpha: 1)

    nonisolated(unsafe) static var coral: NSColor = defaultCoral
    nonisolated(unsafe) static var yellow: NSColor = defaultYellow
    nonisolated(unsafe) static var teal: NSColor = defaultTeal
    nonisolated(unsafe) static var charcoal: NSColor = defaultCharcoal
    nonisolated(unsafe) static var offWhite: NSColor = defaultOffWhite
    nonisolated(unsafe) static var multibandMeterLow: NSColor = defaultMultibandLow
    nonisolated(unsafe) static var multibandMeterMid: NSColor = defaultMultibandMid
    nonisolated(unsafe) static var multibandMeterHigh: NSColor = defaultMultibandHigh

    static var background: NSColor { mix(charcoal, .black, t: 0.35) }
    static var raisedSurface: NSColor { mix(mix(charcoal, .black, t: 0.20), offWhite, t: 0.07) }
    static var recessedSurface: NSColor { mix(charcoal, .black, t: 0.55) }
    static var selectedSurface: NSColor { teal.withAlphaComponent(0.18) }
    static var hoverSurface: NSColor { teal.withAlphaComponent(0.10) }
    static var primaryText: NSColor { offWhite }
    static var secondaryText: NSColor { offWhite.withAlphaComponent(0.70) }
    static var mutedText: NSColor { offWhite.withAlphaComponent(0.46) }
    static var border: NSColor { offWhite.withAlphaComponent(0.14) }
    static var strongBorder: NSColor { offWhite.withAlphaComponent(0.32) }

    static func mix(_ a: NSColor, _ b: NSColor, t: CGFloat) -> NSColor {
        let amount = min(max(t, 0), 1)
        let ac = a.usingColorSpace(.sRGB) ?? a
        let bc = b.usingColorSpace(.sRGB) ?? b
        return NSColor(
            srgbRed: ac.redComponent + (bc.redComponent - ac.redComponent) * amount,
            green: ac.greenComponent + (bc.greenComponent - ac.greenComponent) * amount,
            blue: ac.blueComponent + (bc.blueComponent - ac.blueComponent) * amount,
            alpha: 1
        )
    }

    static var gainReductionBlue: NSColor {
        NSColor(srgbRed: 0.22, green: 0.52, blue: 1.00, alpha: 0.88)
    }

    static let bandSRGB: [(Double, Double, Double)] = [
        (1.00, 0.23, 0.19),
        (1.00, 0.58, 0.00),
        (1.00, 0.84, 0.04),
        (0.20, 0.78, 0.35),
        (0.00, 0.48, 1.00),
        (0.35, 0.34, 0.84),
        (0.69, 0.32, 0.87),
        (1.00, 0.18, 0.33),
    ]

    static func bandColorComponents(_ index: Int) -> (Double, Double, Double) {
        let count = bandSRGB.count
        return bandSRGB[((index % count) + count) % count]
    }

    static func bandColor(_ index: Int) -> NSColor {
        let components = bandColorComponents(index)
        return NSColor(srgbRed: components.0, green: components.1, blue: components.2, alpha: 1)
    }

    static func apply(_ ui: Config.UIConfig) {
        coral = color(hex: ui.accentCoral) ?? defaultCoral
        yellow = color(hex: ui.accentYellow) ?? defaultYellow
        teal = color(hex: ui.accentTeal) ?? defaultTeal
        charcoal = color(hex: ui.accentCharcoal) ?? defaultCharcoal
        offWhite = color(hex: ui.accentOffWhite) ?? defaultOffWhite
        multibandMeterLow = color(hex: ui.multibandMeterLow) ?? defaultMultibandLow
        multibandMeterMid = color(hex: ui.multibandMeterMid) ?? defaultMultibandMid
        multibandMeterHigh = color(hex: ui.multibandMeterHigh) ?? defaultMultibandHigh
    }

    /// Blue -> cyan -> red gradient for the True Multiband per-band level meters,
    /// kept visually distinct from the green -> yellow -> red level meters used
    /// everywhere else. Rebuilt each read so a Settings palette change applies
    /// immediately.
    static var multibandMeterGradient: NSGradient {
        NSGradient(colors: [multibandMeterLow, multibandMeterMid, multibandMeterHigh])
            ?? NSGradient(colors: [teal, yellow, coral])!
    }

    static func color(hex: String) -> NSColor? {
        let scalars = hex.unicodeScalars
        guard scalars.first == "#", scalars.count == 7 else { return nil }
        var value: UInt64 = 0
        let scanner = Scanner(string: String(scalars.dropFirst()))
        guard scanner.scanHexInt64(&value), scanner.isAtEnd else { return nil }
        let red = CGFloat((value >> 16) & 0xff) / 255
        let green = CGFloat((value >> 8) & 0xff) / 255
        let blue = CGFloat(value & 0xff) / 255
        return NSColor(srgbRed: red, green: green, blue: blue, alpha: 1)
    }

    static func hex(from color: NSColor) -> String {
        let converted = color.usingColorSpace(.sRGB) ?? color
        let red = Int((converted.redComponent * 255).rounded())
        let green = Int((converted.greenComponent * 255).rounded())
        let blue = Int((converted.blueComponent * 255).rounded())
        return String(format: "#%02x%02x%02x", red, green, blue)
    }
}

// MARK: - Human-readable labels

/// Shared fallback formatting for stage IDs, parameter keys, and values.
/// Canonical EffectDescriptor display names take precedence whenever present;
/// this formatter covers meter labels and future/third-party metadata safely.
enum AudioFXDisplayFormatter {
    private static let stageNames: [String: String] = [
        "input": "Input",
        "output": "Output",
        "preamp": "Preamp",
        "eq": "Parametric EQ",
        "auto_gain": "Auto Gain",
        "bass_mono": "Mono Bass",
        "tube_warmth": "Tube Warmth",
        "stereo_width": "Stereo Width",
        "band_pass_filter": "Band-Pass Filter",
        "dynamics_processor": "Dynamics Processor",
        "filter": "Filter",
        "graphic_eq": "Graphic EQ",
        "high_pass": "High-Pass Filter",
        "high_shelf_filter": "High-Shelf Filter",
        "low_pass": "Low-Pass Filter",
        "low_shelf_filter": "Low-Shelf Filter",
        "multiband_compressor": "Multiband Compressor",
        "true_multiband_compressor": "True Multiband",
        "nband_eq": "N-Band EQ",
        "parametric_eq": "Parametric EQ",
        "peak_limiter": "Peak Limiter",
        "pitch": "Pitch",
        "reverb": "Reverb",
        "reverb2": "Reverb 2",
        "sample_delay": "Sample Delay",
        "sound_isolation": "Sound Isolation",
        "delay": "Delay",
    ]

    private static let parameterNames: [String: String] = [
        "pre_gain_db": "Pre-Gain",
        "post_gain_db": "Post-Gain",
        "gain_db": "Gain",
        "target_db": "Target Level",
        "mean_db": "Mean Level",
        "maximum_db": "Maximum Level",
        "max_gain_db": "Maximum Gain",
        "gate_db": "Gate Threshold",
        "speed": "Speed",
        "punch": "Punch",
        "averaging_time": "Averaging Time",
        "enhancement_low_hz": "Enhance From",
        "enhancement_high_hz": "Enhance To",
        "band_1_mono": "Band 1 Mono",
        "guard_ceiling_db": "Maximum Level",
        "cutoff_frequency": "Cutoff Frequency",
        "filter_frequency": "Filter Frequency",
        "dry_wet_mix": "Dry / Wet Mix",
        "attack_time": "Attack Time",
        "release_time": "Release Time",
        "master_gain": "Master Gain",
    ]

    static func stageName(_ rawName: String) -> String {
        if rawName.hasPrefix("output → ") {
            return "Output → " + String(rawName.dropFirst("output → ".count))
        }
        if rawName.hasPrefix("EQ("), rawName.hasSuffix(")") {
            return rawName.replacingOccurrences(of: "-band", with: " Band")
        }
        if let direct = stageNames[normalize(rawName)] {
            return direct
        }
        return titleCase(rawName)
    }

    static func instanceDisplayName(
        instanceID: String,
        typeID: String? = nil,
        customName: String? = nil,
        typeLabel: String? = nil
    ) -> String {
        if let customName {
            let trimmed = customName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        let resolvedType = typeID ?? instanceID
        if instanceID == resolvedType, let typeLabel, !typeLabel.isEmpty {
            return typeLabel
        }
        return stageName(instanceID)
    }

    static func processingStageName(
        _ stageID: String,
        config: Config,
        catalog: EffectCatalog?
    ) -> String {
        if stageID == "preamp" || stageID == "eq" {
            return stageName(stageID)
        }
        let effect = config.effects[stageID]
        let typeID = effect?.effectType ?? stageID
        return instanceDisplayName(
            instanceID: stageID,
            typeID: typeID,
            customName: effect?.name,
            typeLabel: catalog?.effect(typeID: typeID)?.label
        )
    }

    static func parameterName(_ rawName: String) -> String {
        let normalized = normalize(rawName)
        if let direct = parameterNames[normalized] {
            return direct
        }
        if let numbered = numberedParameterName(normalized) {
            return numbered
        }
        return titleCase(rawName)
    }

    static func compactRate(_ rate: Double) -> String {
        guard rate.isFinite, rate > 0 else { return "—" }
        if rate >= 1_000 {
            let kHz = rate / 1_000
            return kHz.rounded() == kHz
                ? String(format: "%.0f kHz", kHz)
                : String(format: "%.1f kHz", kHz)
        }
        return String(format: "%.0f Hz", rate)
    }

    static func numericValue(_ value: Double, unitSuffix: String?, decimals: Int = 2) -> String {
        guard value.isFinite else { return "—" }
        let suffix = unitSuffix.map { " \($0)" } ?? ""
        return String(format: "%.*f", max(0, decimals), value) + suffix
    }

    private static func normalize(_ value: String) -> String {
        value
            .lowercased()
            .replacingOccurrences(of: "-", with: "_")
            .replacingOccurrences(of: " ", with: "_")
    }

    private static func numberedParameterName(_ normalized: String) -> String? {
        let pieces = normalized.split(separator: "_")
        guard pieces.count >= 2, let number = pieces.last, Int(number) != nil else {
            return nil
        }
        let base = pieces.dropLast().joined(separator: "_")
        let label: String
        switch base {
        case "crossover": label = "Crossover"
        case "threshold": label = "Threshold"
        case "headroom": label = "Headroom"
        case "eq": label = "Band Gain"
        default: return nil
        }
        return "\(label) \(number)"
    }

    private static func titleCase(_ value: String) -> String {
        let words =
            value
            .replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: "_", with: " ")
            .split(separator: " ")
        return words.map { word in
            switch word.lowercased() {
            case "eq": return "EQ"
            case "db": return "dB"
            case "hz": return "Hz"
            case "rms": return "RMS"
            case "io": return "I/O"
            default: return word.prefix(1).uppercased() + word.dropFirst().lowercased()
            }
        }.joined(separator: " ")
    }
}

// MARK: - Small AppKit styling helpers

@MainActor
enum AudioFXControlStyle {
    static func label(
        _ text: String,
        font: NSFont = .systemFont(ofSize: 12),
        color: NSColor = AudioFXPalette.primaryText
    ) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = font
        field.textColor = color
        field.lineBreakMode = .byTruncatingTail
        return field
    }

    static func button(_ title: String, accessibilityLabel: String? = nil) -> NSButton {
        let button = NSButton(title: title, target: nil, action: nil)
        button.bezelStyle = .rounded
        button.font = .systemFont(ofSize: 12, weight: .semibold)
        button.setAccessibilityLabel(accessibilityLabel ?? title)
        return button
    }

    static func card() -> NSView {
        let view = NSView()
        view.wantsLayer = true
        view.layer?.backgroundColor = AudioFXPalette.raisedSurface.cgColor
        view.layer?.cornerRadius = 10
        view.layer?.borderWidth = 1
        view.layer?.borderColor = AudioFXPalette.border.cgColor
        return view
    }
}

// MARK: - Collapsible disclosure section

/// A titled section with a clickable chevron header that shows or hides its
/// content. The content is an arranged subview of an internal vertical stack,
/// so toggling it collapses this view's height and the surrounding page stack
/// reflows automatically. Used to keep the editor compact: Global Preamp,
/// Synthetic Pre Gain, and the Parametric EQ band list start collapsed.
@MainActor
final class AudioFXDisclosureSection: NSView {
    private let headerButton = NSButton()
    private let contentView: NSView
    private let titleText: String
    private(set) var isExpanded: Bool

    init(title: String, expanded: Bool, content: NSView) {
        self.titleText = title
        self.contentView = content
        self.isExpanded = expanded
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.detachesHiddenViews = true
        addSubview(stack)

        headerButton.isBordered = false
        headerButton.bezelStyle = .regularSquare
        headerButton.setButtonType(.momentaryChange)
        headerButton.target = self
        headerButton.action = #selector(toggle)
        headerButton.setAccessibilityLabel("\(title) section")
        stack.addArrangedSubview(headerButton)

        content.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(content)
        content.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        applyState()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func toggle() {
        isExpanded.toggle()
        applyState()
    }

    private func applyState() {
        contentView.isHidden = !isExpanded
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .left
        headerButton.attributedTitle = NSAttributedString(
            string: (isExpanded ? "▼  " : "▶  ") + titleText.uppercased(),
            attributes: [
                .font: NSFont.systemFont(ofSize: 10, weight: .bold),
                .foregroundColor: AudioFXPalette.yellow,
                .paragraphStyle: paragraph,
            ]
        )
    }
}
