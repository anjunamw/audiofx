import Foundation

enum AudioFXSidechainEQParameter: String, Sendable, CaseIterable {
    case gain = "gain_db"
    case frequency
    case bandwidth
    case filterType = "filter_type"

    var label: String {
        switch self {
        case .gain: return "Gain"
        case .frequency: return "Frequency"
        case .bandwidth: return "Bandwidth / Q"
        case .filterType: return "Filter Type"
        }
    }

    var unit: EffectParameterUnit {
        switch self {
        case .gain: return .decibels
        case .frequency: return .hertz
        case .bandwidth: return .octaves
        case .filterType: return .indexed
        }
    }

    var limits: ClosedRange<Double> {
        switch self {
        case .gain: return -24...24
        case .frequency: return AudioFXBiquadResponse.passbandMinimumHz...AudioFXBiquadResponse.passbandMaximumHz
        case .bandwidth: return 0.05...10
        case .filterType: return 0...Double(ConfigurationValidator.eqFilterTypes.count - 1)
        }
    }

    func value(in band: Config.EQBand) -> Double {
        switch self {
        case .gain: return band.gainDB
        case .frequency: return band.frequency
        case .bandwidth: return band.bandwidth
        case .filterType: return Double(ConfigurationValidator.eqFilterTypes.firstIndex(of: band.filterType) ?? 0)
        }
    }

    func apply(_ value: Double, to band: inout Config.EQBand) {
        guard value.isFinite else { return }
        let clamped = min(max(value, limits.lowerBound), limits.upperBound)
        switch self {
        case .gain: band.gainDB = clamped
        case .frequency: band.frequency = clamped
        case .bandwidth: band.bandwidth = clamped
        case .filterType: band.filterType = ConfigurationValidator.eqFilterTypes[Int(clamped.rounded())]
        }
    }
}

extension AudioFXSidechainTarget {
    var equalizerControl: (index: Int, parameter: AudioFXSidechainEQParameter)? {
        switch self {
        case .equalizerBand(let index): return (index, .gain)
        case .equalizerParameter(let index, let parameter): return (index, parameter)
        default: return nil
        }
    }

    var key: String {
        switch self {
        case .preampGain: return "preamp|gain_db"
        case .equalizerBand(let index): return "eq|band_\(index + 1)_gain_db"
        case .equalizerParameter(let index, let parameter): return "eq|band_\(index + 1)_\(parameter.rawValue)"
        case .effectPreGain(let instanceID): return "\(instanceID)|pre_gain_db"
        case .effectParameter(let instanceID, let parameterKey): return "\(instanceID)|\(parameterKey)"
        }
    }
}

extension AudioFXSidechainRouting {
    static func parameterDescriptors(stageID: String, config: Config, catalog: EffectCatalog?) -> [EffectParameterDescriptor] {
        if stageID == "preamp" {
            return [
                EffectParameterDescriptor(
                    key: preampParameter, label: "Gain", auAddress: nil, valueKind: .number,
                    minimumValue: -96, maximumValue: 24, defaultValue: 0,
                    unit: .decibels, displayScale: .linear, choices: [], aliases: [], help: nil, isWritable: true
                )
            ]
        }
        if stageID == "eq" {
            return config.eqBands.enumerated().flatMap { index, band in
                AudioFXSidechainEQParameter.allCases.map { parameter in
                    EffectParameterDescriptor(
                        key: equalizerParameter(index: index, parameter: parameter),
                        label: "Band \(index + 1) \(parameter.label)", auAddress: nil,
                        valueKind: parameter == .filterType ? .choice : .number,
                        minimumValue: parameter.limits.lowerBound, maximumValue: parameter.limits.upperBound,
                        defaultValue: parameter.value(in: band), unit: parameter.unit, displayScale: .linear,
                        choices: parameter == .filterType
                            ? ConfigurationValidator.eqFilterTypes.enumerated().map { EffectParameterChoice(value: Double($0.offset), label: AudioFXDisplayFormatter.parameterName($0.element)) }
                            : [],
                        aliases: [], help: nil, isWritable: true
                    )
                }
            }
        }
        guard let effect = config.effects[stageID] else { return [] }
        return [catalog?.instanceControls.preGain ?? EffectInstanceControlDescriptor.audioFXDefaults.preGain]
            + (catalog?.effect(typeID: effect.effectType ?? stageID)?.parameters ?? [])
    }

    static func equalizerParameter(index: Int, parameter: AudioFXSidechainEQParameter) -> String {
        "band_\(index + 1)_\(parameter.rawValue)"
    }

    static func equalizerControl(parameter: String) -> (index: Int, parameter: AudioFXSidechainEQParameter)? {
        guard parameter.hasPrefix("band_") else { return nil }
        let components = parameter.dropFirst("band_".count).split(separator: "_", maxSplits: 1)
        guard components.count == 2, let number = Int(components[0]), number > 0,
            let control = AudioFXSidechainEQParameter(rawValue: String(components[1]))
        else { return nil }
        return (number - 1, control)
    }

    static func parameterDescriptor(stageID: String, key: String, config: Config, catalog: EffectCatalog?) -> EffectParameterDescriptor? {
        if stageID == "preamp" || stageID == "eq" || key == effectPreGainParameter {
            return parameterDescriptors(stageID: stageID, config: config, catalog: catalog).first { $0.key == key }
        }
        guard let effect = config.effects[stageID] else { return nil }
        return catalog?.effect(typeID: effect.effectType ?? stageID)?.parameter(forConfigKey: key)
    }

    static func sourceUnit(route: Config.SidechainRoute, config: Config, catalog: EffectCatalog) -> EffectParameterUnit {
        if case .parameter(let key) = AudioFXSidechainSourceMetric(rawValue: route.sourceMetric) {
            return parameterDescriptor(stageID: route.source, key: key, config: config, catalog: catalog)?.unit ?? .generic
        }
        return .decibels
    }

    static func targetUnit(route: Config.SidechainRoute, config: Config, catalog: EffectCatalog) -> EffectParameterUnit {
        parameterDescriptor(stageID: route.target, key: route.parameter, config: config, catalog: catalog)?.unit ?? .generic
    }

    static func formattedValue(_ value: Double, unit: EffectParameterUnit, signed: Bool = false) -> String {
        if unit == .decibels { return String(format: "%+.2f dB", value) }
        return String(format: signed ? "%+.4g" : "%.4g", value) + (unit.symbol.map { " \($0)" } ?? "")
    }

    static func constrainedValue(_ value: Double, descriptor: EffectParameterDescriptor) -> Double {
        let clamped = min(max(value, descriptor.minimumValue), descriptor.maximumValue)
        switch descriptor.valueKind {
        case .number: return clamped
        case .boolean: return clamped >= 0.5 ? 1 : 0
        case .choice where !descriptor.choices.isEmpty:
            return descriptor.choices.min { abs($0.value - clamped) < abs($1.value - clamped) }?.value ?? clamped.rounded()
        case .integer, .choice:
            return min(max(clamped.rounded(), descriptor.minimumValue.rounded(.up)), descriptor.maximumValue.rounded(.down))
        }
    }
}
