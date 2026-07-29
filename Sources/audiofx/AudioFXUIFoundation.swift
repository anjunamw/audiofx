import AppKit
import Foundation

@MainActor
final class AudioFXFlippedView: NSView {
    override var isFlipped: Bool { true }
}

// MARK: - Shared editor palette

/// The complete audiofx editor palette. Derived surfaces only vary alpha or
/// brightness from these four brand colors; off-white is reserved for text,
/// borders, tick marks, and outlines.
enum AudioFXPalette {
    static let coral = NSColor(srgbRed: 1.000, green: 0.541, blue: 0.396, alpha: 1) // #ff8a65
    static let yellow = NSColor(srgbRed: 1.000, green: 0.835, blue: 0.310, alpha: 1) // #ffd54f
    static let teal = NSColor(srgbRed: 0.302, green: 0.714, blue: 0.675, alpha: 1) // #4db6ac
    static let charcoal = NSColor(srgbRed: 0.149, green: 0.196, blue: 0.220, alpha: 1) // #263238
    static let offWhite = NSColor(srgbRed: 0.980, green: 0.980, blue: 0.980, alpha: 1) // #fafafa

    static let background = charcoal
    static let raisedSurface = NSColor(srgbRed: 0.185, green: 0.239, blue: 0.263, alpha: 1)
    static let recessedSurface = NSColor(srgbRed: 0.118, green: 0.157, blue: 0.176, alpha: 1)
    static let selectedSurface = teal.withAlphaComponent(0.20)
    static let hoverSurface = yellow.withAlphaComponent(0.10)
    static let primaryText = offWhite
    static let secondaryText = offWhite.withAlphaComponent(0.72)
    static let mutedText = offWhite.withAlphaComponent(0.48)
    static let border = offWhite.withAlphaComponent(0.20)
    static let strongBorder = offWhite.withAlphaComponent(0.42)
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
        "auto_gain": "Automatic Gain",
        "bass_mono": "Mono Bass",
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
        "max_gain_db": "Maximum Gain",
        "gate_db": "Gate Threshold",
        "up_db_per_s": "Rise Rate",
        "down_db_per_s": "Fall Rate",
        "guard_ceiling_db": "Guard Ceiling",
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
        let words = value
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
