import AVFAudio
import AudioToolbox
import Foundation

enum EffectCategory: String, Sendable, CaseIterable {
    case filter
    case equalizer
    case dynamics
    case time
    case pitch
    case spatial
    case utility
}

enum EffectParameterValueKind: String, Sendable {
    case number
    case integer
    case boolean
    case choice
}

enum EffectParameterUnit: Sendable, Equatable {
    case generic
    case decibels
    case hertz
    case seconds
    case milliseconds
    case percent
    case ratio
    case sampleFrames
    case cents
    case semitones
    case octaves
    case beatsPerMinute
    case beats
    case degrees
    case linearGain
    case indexed
    case custom(String)

    var symbol: String? {
        switch self {
        case .decibels: return "dB"
        case .hertz: return "Hz"
        case .seconds: return "s"
        case .milliseconds: return "ms"
        case .percent: return "%"
        case .ratio: return ":1"
        case .sampleFrames: return "frames"
        case .cents: return "cents"
        case .semitones: return "semitones"
        case .octaves: return "oct"
        case .beatsPerMinute: return "BPM"
        case .beats: return "beats"
        case .degrees: return "°"
        case .linearGain, .generic, .indexed: return nil
        case .custom(let name): return name.isEmpty ? nil : name
        }
    }
}

enum EffectParameterDisplayScale: String, Sendable {
    case linear
    case logarithmic
    case squareRoot
    case squared
    case cubeRoot
    case cubed
    case exponential
}

struct EffectParameterChoice: Sendable, Equatable, Identifiable {
    let value: Double
    let label: String

    var id: Double { value }
}

struct EffectParameterDescriptor: Sendable, Equatable, Identifiable {
    /// Stable, TOML-safe key. Repeated AU display names are suffixed `_1`, `_2`,
    /// etc.; `auAddress` remains the authoritative runtime identity.
    let key: String
    let label: String
    let auAddress: UInt64?
    let valueKind: EffectParameterValueKind
    let minimumValue: Double
    let maximumValue: Double
    let defaultValue: Double
    let unit: EffectParameterUnit
    let displayScale: EffectParameterDisplayScale
    let choices: [EffectParameterChoice]
    let aliases: [String]
    let help: String?
    let isWritable: Bool

    var id: String { key }

    func contains(_ value: Double) -> Bool {
        guard value.isFinite else { return false }
        // AU parameters are Float (`AUValue`) even though TOML/editor values
        // are Double. Validate in the domain the Audio Unit will actually use:
        // decimal 0.1 must compare equal to an AU minimum stored as the Float
        // 0.10000000149011612, and a value one Float ULP outside must not.
        let runtimeValue = AUValue(value)
        guard runtimeValue.isFinite else { return false }
        return runtimeValue >= AUValue(minimumValue)
            && runtimeValue <= AUValue(maximumValue)
    }

    func acceptsDiscreteValue(_ value: Double) -> Bool {
        guard value.isFinite else { return false }
        let runtimeValue = AUValue(value)
        guard runtimeValue.isFinite else { return false }
        switch valueKind {
        case .number:
            return true
        case .boolean:
            return value == 0 || value == 1
        case .integer, .choice:
            return value.rounded() == value
        }
    }
}

struct EffectInstanceControlDescriptor: Sendable, Equatable {
    let instanceLabel: String
    let typeLabel: String
    let enabledLabel: String
    let preGain: EffectParameterDescriptor
}

/// Stable, non-actor identity for constructing one of audiofx's built-in
/// effect components. Runtime parameter inspection is main-actor isolated, but
/// graph construction only needs these immutable four-character codes.
struct EffectComponentIdentity: Sendable, Equatable, Identifiable {
    let typeID: String
    let componentSubType: UInt32
    let componentManufacturer: UInt32

    var id: String { typeID }

    var componentDescription: AudioComponentDescription {
        AudioComponentDescription(
            componentType: kAudioUnitType_Effect,
            componentSubType: componentSubType,
            componentManufacturer: componentManufacturer,
            componentFlags: 0,
            componentFlagsMask: 0
        )
    }
}

struct EffectDescriptor: Sendable, Equatable, Identifiable {
    let typeID: String
    let label: String
    let category: EffectCategory
    let summary: String
    let componentSubType: UInt32
    let componentManufacturer: UInt32
    let parameters: [EffectParameterDescriptor]
    let availabilityError: String?

    var id: String { typeID }

    func parameter(forConfigKey key: String) -> EffectParameterDescriptor? {
        let normalized = EffectCatalog.normalizeKey(key)
        return parameters.first { parameter in
            EffectCatalog.normalizeKey(parameter.key) == normalized
                || parameter.aliases.contains { EffectCatalog.normalizeKey($0) == normalized }
        }
    }

    func parameter(at address: UInt64) -> EffectParameterDescriptor? {
        parameters.first { $0.auAddress == address }
    }
}

/// Canonical, immutable source of effect identity and editor metadata.
///
/// Every known Audio Unit is instantiated regardless of whether it is present
/// or enabled in config.toml. This keeps the UI complete and automatically
/// follows OS-provided ranges, defaults, choices, display scales, and newly
/// exposed parameters. Static definitions supply stable IDs, human copy, and
/// compatibility aliases; AU addresses disambiguate repeated display names.
struct EffectCatalog: Sendable, Equatable {
    let effects: [EffectDescriptor]
    let instanceControls: EffectInstanceControlDescriptor

    private let indexByType: [String: Int]

    init(effects: [EffectDescriptor], instanceControls: EffectInstanceControlDescriptor = .audioFXDefaults) {
        self.effects = effects
        self.instanceControls = instanceControls
        self.indexByType = Dictionary(uniqueKeysWithValues: effects.enumerated().map { ($0.element.typeID, $0.offset) })
    }

    func effect(typeID: String) -> EffectDescriptor? {
        guard let index = indexByType[typeID] else { return nil }
        return effects[index]
    }

    func parameter(effectType: String, configKey: String) -> EffectParameterDescriptor? {
        effect(typeID: effectType)?.parameter(forConfigKey: configKey)
    }

    /// Stable built-in IDs available before runtime Audio Unit discovery has
    /// completed. The editor uses this to validate processing order without
    /// briefly marking valid built-in placeholders as unknown at launch.
    static var knownTypeIDs: Set<String> {
        Set(definitions.map(\.typeID))
    }

    static var componentIdentities: [EffectComponentIdentity] {
        definitions.map {
            EffectComponentIdentity(
                typeID: $0.typeID,
                componentSubType: $0.subType,
                componentManufacturer: $0.manufacturer
            )
        }
    }

    static func componentIdentity(for typeID: String) -> EffectComponentIdentity? {
        guard let definition = definitions.first(where: { $0.typeID == typeID }) else {
            return nil
        }
        return EffectComponentIdentity(
            typeID: definition.typeID,
            componentSubType: definition.subType,
            componentManufacturer: definition.manufacturer
        )
    }

    static func componentDescription(for typeID: String) -> AudioComponentDescription? {
        componentIdentity(for: typeID)?.componentDescription
    }

    /// Runtime discovery touches Objective-C Audio Unit objects and is therefore
    /// isolated to the main actor. Only immutable Sendable descriptors escape.
    @MainActor
    static func runtime() -> EffectCatalog {
        BassMonoAudioUnit.register()
        AutoGainAudioUnit.register()
        TrueMultibandCompressorAudioUnit.register()

        let descriptors = definitions.map { definition in
            discover(definition)
        }
        return EffectCatalog(effects: descriptors)
    }

    static func normalizeKey(_ value: String) -> String {
        var output = ""
        var previousWasSeparator = false
        for scalar in value.lowercased().unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                output.unicodeScalars.append(scalar)
                previousWasSeparator = false
            } else if !previousWasSeparator, !output.isEmpty {
                output.append("_")
                previousWasSeparator = true
            }
        }
        while output.last == "_" { output.removeLast() }
        return output
    }

    /// Converts Float-backed AU metadata to its shortest round-trippable
    /// decimal representation. This removes binary Float noise from config,
    /// validation messages, and controls without changing the AUValue produced
    /// when the number is sent back to the runtime.
    static func canonicalConfigValue(from value: AUValue) -> Double {
        Double(String(value)) ?? Double(value)
    }

    /// Audio Unit display curves occupy a masked enum field. They are not
    /// independent OptionSet bits: testing `contains` misclassifies composite
    /// values such as cube-root and exponential.
    static func parameterDisplayScale(
        _ flags: AudioUnitParameterOptions
    ) -> EffectParameterDisplayScale {
        let masked = flags.rawValue & AudioUnitParameterOptions.flag_DisplayMask.rawValue
        switch masked {
        case AudioUnitParameterOptions.flag_DisplayLogarithmic.rawValue:
            return .logarithmic
        case AudioUnitParameterOptions.flag_DisplaySquareRoot.rawValue:
            return .squareRoot
        case AudioUnitParameterOptions.flag_DisplaySquared.rawValue:
            return .squared
        case AudioUnitParameterOptions.flag_DisplayCubeRoot.rawValue:
            return .cubeRoot
        case AudioUnitParameterOptions.flag_DisplayCubed.rawValue:
            return .cubed
        case AudioUnitParameterOptions.flag_DisplayExponential.rawValue:
            return .exponential
        default:
            return .linear
        }
    }
}

extension EffectInstanceControlDescriptor {
    static let audioFXDefaults = EffectInstanceControlDescriptor(
        instanceLabel: "Instance Name",
        typeLabel: "Effect Type",
        enabledLabel: "Enabled",
        preGain: EffectParameterDescriptor(
            key: "pre_gain_db",
            label: "Synthetic Pre Gain",
            auAddress: nil,
            valueKind: .number,
            minimumValue: -96,
            maximumValue: 24,
            defaultValue: 0,
            unit: .decibels,
            displayScale: .linear,
            choices: [],
            aliases: [],
            help: "Optional audiofx gain stage inserted immediately before this effect.",
            isWritable: true
        )
    )
}

private extension EffectCatalog {
    struct Definition {
        let typeID: String
        let label: String
        let category: EffectCategory
        let summary: String
        let subType: UInt32
        let manufacturer: UInt32
    }

    static let appleManufacturer: UInt32 = 0x6170706C // 'appl'
    static let audioFXManufacturer: UInt32 = 0x61666678 // 'affx'

    static let definitions: [Definition] = [
        Definition(typeID: "high_pass", label: "High Pass", category: .filter, summary: "Removes content below a cutoff frequency.", subType: 0x68706173, manufacturer: appleManufacturer),
        Definition(typeID: "low_pass", label: "Low Pass", category: .filter, summary: "Removes content above a cutoff frequency.", subType: 0x6C706173, manufacturer: appleManufacturer),
        Definition(typeID: "band_pass_filter", label: "Band Pass", category: .filter, summary: "Passes a frequency band around a center frequency.", subType: 0x62706173, manufacturer: appleManufacturer),
        Definition(typeID: "high_shelf_filter", label: "High Shelf", category: .filter, summary: "Boosts or cuts frequencies above a shelf corner.", subType: 0x68736866, manufacturer: appleManufacturer),
        Definition(typeID: "low_shelf_filter", label: "Low Shelf", category: .filter, summary: "Boosts or cuts frequencies below a shelf corner.", subType: 0x6C736866, manufacturer: appleManufacturer),
        Definition(typeID: "multiband_compressor", label: "Multiband Compressor", category: .dynamics, summary: "Four-band compression with crossovers and per-band trim.", subType: 0x6D636D70, manufacturer: appleManufacturer),
        Definition(typeID: "true_multiband_compressor", label: "True Multiband", category: .dynamics, summary: "audiofx four-band compressor with per-band threshold, ratio, attack, release, and makeup over flat-summing Linkwitz-Riley crossovers.", subType: 0x746D6263, manufacturer: audioFXManufacturer),
        Definition(typeID: "parametric_eq", label: "Parametric EQ", category: .equalizer, summary: "A standalone single-band parametric equalizer.", subType: 0x706D6571, manufacturer: appleManufacturer),
        Definition(typeID: "nband_eq", label: "N-Band EQ", category: .equalizer, summary: "Eight configurable filters plus global gain.", subType: 0x6E626571, manufacturer: appleManufacturer),
        Definition(typeID: "graphic_eq", label: "Graphic EQ", category: .equalizer, summary: "Apple's selectable 10/31-band graphic equalizer.", subType: 0x67726571, manufacturer: appleManufacturer),
        Definition(typeID: "filter", label: "Five-Band Filter", category: .equalizer, summary: "Low/high filters and three parametric center bands.", subType: 0x66696C74, manufacturer: appleManufacturer),
        Definition(typeID: "dynamics_processor", label: "Dynamics Processor", category: .dynamics, summary: "Compressor, expander, and output makeup gain.", subType: 0x64636D70, manufacturer: appleManufacturer),
        Definition(typeID: "delay", label: "Delay", category: .time, summary: "Time delay with feedback, mix, and feedback low-pass filtering.", subType: 0x64656C79, manufacturer: appleManufacturer),
        Definition(typeID: "sample_delay", label: "Sample Delay", category: .time, summary: "Sample-frame-accurate delay for alignment.", subType: 0x73646C79, manufacturer: appleManufacturer),
        Definition(typeID: "pitch", label: "Pitch", category: .pitch, summary: "Time-domain pitch shifting with detailed analysis controls.", subType: 0x746D7074, manufacturer: appleManufacturer),
        Definition(typeID: "reverb", label: "Matrix Reverb", category: .spatial, summary: "Dual-tank matrix reverb with modulation and output filter.", subType: 0x6D726576, manufacturer: appleManufacturer),
        Definition(typeID: "reverb2", label: "Reverb 2", category: .spatial, summary: "Alternative algorithmic reverb with frequency-dependent decay.", subType: 0x72766232, manufacturer: appleManufacturer),
        Definition(typeID: "sound_isolation", label: "Sound Isolation", category: .utility, summary: "Apple voice/background sound isolation.", subType: 0x766F6973, manufacturer: appleManufacturer),
        Definition(typeID: "bass_mono", label: "Bass Mono", category: .utility, summary: "Centers bass below a configurable crossover while preserving stereo highs.", subType: 0x626D6E6F, manufacturer: audioFXManufacturer),
        Definition(typeID: "peak_limiter", label: "Peak Limiter", category: .dynamics, summary: "Brick-wall peak limiting with attack, release, and pre-gain.", subType: 0x6C6D7472, manufacturer: appleManufacturer),
        Definition(typeID: "auto_gain", label: "Auto Gain", category: .dynamics, summary: "Slow loudness normalization with fast peak guarding.", subType: 0x6167636E, manufacturer: audioFXManufacturer),
    ]

    @MainActor
    static func discover(_ definition: Definition) -> EffectDescriptor {
        var componentDescription = AudioComponentDescription(
            componentType: kAudioUnitType_Effect,
            componentSubType: definition.subType,
            componentManufacturer: definition.manufacturer,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard AudioComponentFindNext(nil, &componentDescription) != nil else {
            return EffectDescriptor(
                typeID: definition.typeID,
                label: definition.label,
                category: definition.category,
                summary: definition.summary,
                componentSubType: definition.subType,
                componentManufacturer: definition.manufacturer,
                parameters: [],
                availabilityError: "Audio Unit component is unavailable on this macOS installation."
            )
        }

        let effect = AVAudioUnitEffect(audioComponentDescription: componentDescription)
        let auParameters = effect.auAudioUnit.parameterTree?.allParameters ?? []
        let baseKeys = auParameters.map { normalizeKey($0.displayName) }
        let keyCounts = Dictionary(grouping: baseKeys, by: { $0 }).mapValues(\.count)
        var occurrences: [String: Int] = [:]

        let parameters = zip(auParameters, baseKeys).map { parameter, baseKey in
            occurrences[baseKey, default: 0] += 1
            let occurrence = occurrences[baseKey] ?? 1
            let canonicalKey = (keyCounts[baseKey] ?? 0) > 1
                ? "\(baseKey)_\(occurrence)"
                : baseKey
            let reportedMinimum = canonicalConfigValue(from: parameter.minValue)
            let reportedMaximum = canonicalConfigValue(from: parameter.maxValue)
            let minimum = min(reportedMinimum, reportedMaximum)
            let maximum = max(reportedMinimum, reportedMaximum)
            let reportedDefault = canonicalConfigValue(from: parameter.value)
            // A few Apple units expose a fresh-instance value outside their
            // own advertised range (GraphicEQ's Selection Freq is one example).
            // Keep ranges authoritative but provide a value the UI can
            // actually apply and that validation will accept.
            let defaultValue = reportedDefault.isFinite
                ? min(max(reportedDefault, minimum), maximum)
                : minimum
            let defaultHelp = defaultValue == reportedDefault
                ? nil
                : "The Audio Unit reported an unusable startup value (\(reportedDefault)); the editor uses the nearest supported value."
            let strings = parameter.valueStrings ?? []
            let choices = strings.enumerated().map { index, label in
                EffectParameterChoice(value: minimum + Double(index), label: label)
            }.filter {
                $0.value >= minimum && $0.value <= maximum
            }
            let unit = metadataUnit(
                parameter.unit,
                customName: parameter.unitName,
                effectType: definition.typeID,
                parameterKey: canonicalKey
            )
            let kind: EffectParameterValueKind
            if parameter.unit.rawValue == 2 { // kAudioUnitParameterUnit_Boolean
                kind = .boolean
            } else if !choices.isEmpty || parameter.unit.rawValue == 1 { // Indexed
                kind = .choice
            } else if [5, 11, 12, 27].contains(parameter.unit.rawValue) {
                // Sample frames, MIDI note/controller, and MIDI 2 controller
                // values are all integral in the AUValue domain.
                kind = .integer
            } else {
                kind = .number
            }
            return EffectParameterDescriptor(
                key: canonicalKey,
                label: repeatedLabel(parameter.displayName, occurrence: occurrence, count: keyCounts[baseKey] ?? 1),
                auAddress: UInt64(parameter.address),
                valueKind: kind,
                minimumValue: minimum,
                maximumValue: maximum,
                defaultValue: defaultValue,
                unit: unit,
                displayScale: parameterDisplayScale(parameter.flags),
                choices: choices,
                aliases: aliases(effectType: definition.typeID, baseKey: baseKey, canonicalKey: canonicalKey),
                help: defaultHelp,
                isWritable: parameter.flags.contains(.flag_IsWritable)
            )
        }

        return EffectDescriptor(
            typeID: definition.typeID,
            label: definition.label,
            category: definition.category,
            summary: definition.summary,
            componentSubType: definition.subType,
            componentManufacturer: definition.manufacturer,
            parameters: parameters,
            availabilityError: nil
        )
    }

    static func repeatedLabel(_ label: String, occurrence: Int, count: Int) -> String {
        count > 1 ? "\(label) \(occurrence)" : label
    }

    static func aliases(effectType: String, baseKey: String, canonicalKey: String) -> [String] {
        var values: [String] = []
        if canonicalKey == baseKey {
            values.append(baseKey.replacingOccurrences(of: "_", with: "-"))
        }
        switch (effectType, canonicalKey) {
        case ("delay", "dry_wet_mix"):
            values += ["wet_dry_mix", "dry/wet_mix"]
        case ("delay", "lowpass_cutoff_frequency"):
            values += ["lopass_cutoff", "lowpass_cutoff"]
        case ("sample_delay", "in_to_out_delay"):
            values.append("delay_frames")
        case ("reverb", "dry_wet_mix"):
            values.append("dry/wet_mix")
        case ("reverb", "small_large_mix"):
            values.append("small/large_mix")
        case ("reverb2", "dry_wet_mix"):
            values.append("dry/wet_mix")
        case ("sound_isolation", "wet_dry_mix"):
            values.append("wet/dry_mix")
        default:
            break
        }
        return Array(Set(values.filter { normalizeKey($0) != normalizeKey(canonicalKey) })).sorted()
    }

    static func metadataUnit(
        _ unit: AudioUnitParameterUnit,
        customName: String?,
        effectType: String,
        parameterKey: String
    ) -> EffectParameterUnit {
        if effectType == "dynamics_processor", parameterKey == "expansion_ratio" {
            return .ratio
        }
        switch unit.rawValue {
        case 1: return .indexed
        case 3: return .percent
        case 4: return .seconds
        case 24: return .milliseconds
        case 5: return .sampleFrames
        case 8: return .hertz
        case 9, 20: return .cents
        case 10: return .semitones
        case 13: return .decibels
        case 14: return .linearGain
        case 6, 15: return .degrees
        case 7: return .custom(customName ?? "")
        // Equal-power crossfade parameters use a 0...100 AUValue domain.
        case 16: return .percent
        case 11, 12, 27: return .indexed
        case 19: return .custom(customName ?? "m")
        case 21: return .octaves
        case 22: return .beatsPerMinute
        case 23: return .beats
        case 25: return .ratio
        case 26: return .custom(customName ?? "")
        default: return .generic
        }
    }

}
