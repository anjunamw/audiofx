import Foundation

enum AudioFXSidechainTarget: Hashable, Sendable {
    case preampGain
    case equalizerBand(Int)
    case equalizerParameter(index: Int, parameter: AudioFXSidechainEQParameter)
    case effectPreGain(String)
    case effectParameter(instanceID: String, parameterKey: String)
}

struct AudioFXSidechainStageOption: Sendable, Equatable {
    let id: String
    let label: String
}

struct AudioFXSidechainParameterOption: Sendable, Equatable {
    let id: String
    let label: String
}

struct AudioFXSidechainMetricOption: Sendable, Equatable {
    let id: String
    let label: String
}

enum AudioFXSidechainRouting {
    static let preampParameter = "gain_db"
    static let effectPreGainParameter = "pre_gain_db"
    private static let dynamicsTypeIDs: Set<String> = [
        "multiband_compressor", "true_multiband_compressor", "dynamics_processor", "peak_limiter",
    ]

    static func routeKey(_ route: Config.SidechainRoute) -> String {
        [
            route.source,
            route.sourceMetric,
            route.target,
            route.parameter,
        ].joined(separator: "|") + (route.inverted ? "|inverted" : "")
    }

    static func defaultSourceMetric(
        sourceID: String,
        effects: [String: Config.EffectConfig]
    ) -> String {
        let typeID = effects[sourceID]?.effectType ?? sourceID
        if typeID == "auto_gain" {
            return AudioFXSidechainSourceMetric.automaticGainDB.rawValue
        }
        if dynamicsTypeIDs.contains(typeID) {
            return AudioFXSidechainSourceMetric.gainReductionDB.rawValue
        }
        return AudioFXSidechainSourceMetric.stageDeltaDB.rawValue
    }

    static func sourceMetricOptions(
        sourceID: String,
        config: Config,
        catalog: EffectCatalog? = nil
    ) -> [AudioFXSidechainMetricOption] {
        let typeID = config.effects[sourceID]?.effectType ?? sourceID
        var metrics: [AudioFXSidechainSourceMetric]
        if typeID == "auto_gain" {
            metrics = [.automaticGainDB, .stageDeltaDB, .outputRMSDB, .outputPeakDB]
        } else if dynamicsTypeIDs.contains(typeID) {
            metrics = [.gainReductionDB, .stageDeltaDB, .outputRMSDB, .outputPeakDB]
        } else {
            metrics = [.stageDeltaDB, .outputRMSDB, .outputPeakDB]
        }
        let bandCount = sourceBandCount(typeID: typeID)
        metrics += (0..<bandCount).map { .bandGainReductionDB($0) }
        return metrics.map { AudioFXSidechainMetricOption(id: $0.rawValue, label: $0.label) }
            + parameterDescriptors(stageID: sourceID, config: config, catalog: catalog).map {
                AudioFXSidechainMetricOption(id: AudioFXSidechainSourceMetric.parameter($0.key).rawValue, label: $0.label + ($0.unit.symbol.map { " (\($0))" } ?? ""))
            }
    }

    private static func sourceBandCount(typeID: String) -> Int {
        switch typeID {
        case "true_multiband_compressor": return TrueMultibandCompressorAudioUnit.maximumBandCount
        case "multiband_compressor": return 4
        default: return 0
        }
    }

    static func sourceMetricIsAvailable(
        _ metric: String,
        sourceID: String,
        effects: [String: Config.EffectConfig],
        config: Config? = nil,
        catalog: EffectCatalog? = nil
    ) -> Bool {
        let typeID = effects[sourceID]?.effectType ?? sourceID
        guard let metric = AudioFXSidechainSourceMetric(rawValue: metric) else { return false }
        switch metric {
        case .automaticGainDB:
            return typeID == "auto_gain"
        case .gainReductionDB:
            return dynamicsTypeIDs.contains(typeID)
        case .stageDeltaDB, .outputRMSDB, .outputPeakDB:
            return true
        case .bandGainReductionDB(let index):
            return (0..<sourceBandCount(typeID: typeID)).contains(index)
        case .parameter(let key):
            if let config, catalog != nil || sourceID == "eq" || sourceID == "preamp" {
                return parameterDescriptor(stageID: sourceID, key: key, config: config, catalog: catalog) != nil
            }
            if sourceID == "preamp" { return key == preampParameter }
            if sourceID == "eq" { return equalizerControl(parameter: key) != nil }
            return effects[sourceID] != nil && !key.isEmpty
        }
    }

    static func activityDB(row: LevelsRowSnapshot?, metric: String) -> Double? {
        guard let row, let metric = AudioFXSidechainSourceMetric(rawValue: metric) else { return nil }
        switch metric {
        case .automaticGainDB:
            guard row.changeKind == .automaticGain else { return nil }
            return row.changeDB.map(Double.init)
        case .gainReductionDB:
            return (row.gainReductionDB ?? (row.changeKind == .gainReduction ? row.changeDB : nil)).map(Double.init)
        case .stageDeltaDB:
            return row.changeDB.map(Double.init)
        case .outputRMSDB:
            return row.rmsDB.map(Double.init)
        case .outputPeakDB:
            return row.peakDB.map(Double.init)
        case .bandGainReductionDB(let index):
            guard row.bands.indices.contains(index) else { return nil }
            return row.bands[index].gainReductionDB.map(Double.init)
        case .parameter:
            return nil
        }
    }

    static func equalizerBandParameter(index: Int) -> String {
        "band_\(index + 1)_gain_db"
    }

    static func equalizerBandIndex(parameter: String) -> Int? {
        let prefix = "band_"
        let suffix = "_gain_db"
        guard parameter.hasPrefix(prefix), parameter.hasSuffix(suffix) else { return nil }
        let start = parameter.index(parameter.startIndex, offsetBy: prefix.count)
        let end = parameter.index(parameter.endIndex, offsetBy: -suffix.count)
        guard let oneBased = Int(parameter[start..<end]), oneBased > 0 else { return nil }
        return oneBased - 1
    }

    static func target(for route: Config.SidechainRoute) -> AudioFXSidechainTarget? {
        if route.target == "preamp", route.parameter == preampParameter {
            return .preampGain
        }
        if route.target == "eq", let control = equalizerControl(parameter: route.parameter) {
            return control.parameter == .gain ? .equalizerBand(control.index) : .equalizerParameter(index: control.index, parameter: control.parameter)
        }
        if route.parameter == effectPreGainParameter {
            return .effectPreGain(route.target)
        }
        guard route.target != "preamp", route.target != "eq" else { return nil }
        return .effectParameter(instanceID: route.target, parameterKey: route.parameter)
    }

    static func sourceOptions(config: Config, catalog: EffectCatalog) -> [AudioFXSidechainStageOption] {
        config.completeProcessingOrder(catalog: catalog).compactMap { stageID in
            guard config.effectOrder.contains(stageID) else { return nil }
            if stageID == "eq", config.eqBands.isEmpty { return nil }
            if let effect = config.effects[stageID], !effect.enabled { return nil }
            return AudioFXSidechainStageOption(
                id: stageID,
                label: AudioFXDisplayFormatter.processingStageName(
                    stageID,
                    config: config,
                    catalog: catalog
                )
            )
        }
    }

    static func targetOptions(config: Config, catalog: EffectCatalog) -> [AudioFXSidechainStageOption] {
        sourceOptions(config: config, catalog: catalog)
    }

    static func parameterOptions(
        targetID: String,
        config: Config,
        catalog: EffectCatalog
    ) -> [AudioFXSidechainParameterOption] {
        if targetID == "preamp" {
            return [AudioFXSidechainParameterOption(id: preampParameter, label: "Gain")]
        }
        if targetID == "eq" {
            return parameterDescriptors(stageID: targetID, config: config, catalog: catalog).map {
                AudioFXSidechainParameterOption(id: $0.key, label: $0.label)
            }
        }
        guard let effect = config.effects[targetID] else { return [] }
        let typeID = effect.effectType ?? targetID
        var options = [
            AudioFXSidechainParameterOption(
                id: effectPreGainParameter,
                label: "Synthetic Pre Gain"
            )
        ]
        if let descriptor = catalog.effect(typeID: typeID) {
            options += descriptor.parameters.compactMap { parameter in
                guard parameter.isWritable else { return nil }
                return AudioFXSidechainParameterOption(id: parameter.key, label: parameter.label)
            }
        }
        return options
    }

    static func defaultRoute(config: Config, catalog: EffectCatalog) -> Config.SidechainRoute? {
        let sources = sourceOptions(config: config, catalog: catalog)
        guard !sources.isEmpty else { return nil }
        let source =
            sources.last { option in
                config.effects[option.id].map { ($0.effectType ?? option.id) == "auto_gain" } == true
            } ?? sources[0]
        let targets = targetOptions(config: config, catalog: catalog)
        guard let target = targets.first(where: { $0.id == "eq" }) ?? targets.first else { return nil }
        guard let parameter = parameterOptions(targetID: target.id, config: config, catalog: catalog).first else {
            return nil
        }
        return Config.SidechainRoute(
            source: source.id,
            target: target.id,
            parameter: parameter.id,
            amountPercent: 100,
            sourceMetric: defaultSourceMetric(sourceID: source.id, effects: config.effects)
        )
    }

    static func smoothActivityDB(
        previous: Double?,
        current: Double,
        elapsed: Double,
        attackMs: Double,
        releaseMs: Double
    ) -> Double {
        guard current.isFinite else { return previous ?? 0 }
        let previousValue = previous.flatMap { $0.isFinite ? $0 : nil } ?? 0
        let isIncreasingActivity = abs(current) > abs(previousValue) || current * previousValue < 0
        let timeMs = isIncreasingActivity ? attackMs : releaseMs
        let timeSeconds = max(timeMs / 1_000, 0.0001)
        let alpha = 1 - Foundation.exp(-max(elapsed, 0) / timeSeconds)
        return previousValue + alpha * (current - previousValue)
    }

    static func routeOffsets(
        routes: [Config.SidechainRoute],
        activityDBBySource: [String: Double],
        activityDBByRoute: [String: Double] = [:],
        smoothedActivityDBByRoute: [String: Double] = [:]
    ) -> [String: Double] {
        routes.reduce(into: [:]) { result, route in
            let key = routeKey(route)
            guard
                let activityDB = smoothedActivityDBByRoute[key]
                    ?? activityDBByRoute[key]
                    ?? activityDBBySource[route.source],
                activityDB.isFinite,
                Config.SidechainRoute.isValidMultiplier(route.amountMultiplier)
            else { return }
            let offset = activityDB * route.amountMultiplier * (route.inverted ? -1 : 1)
            if offset.isFinite { result[key] = offset }
        }
    }

    static func offsets(
        routes: [Config.SidechainRoute],
        activityDBBySource: [String: Double],
        activityDBByRoute: [String: Double] = [:],
        smoothedActivityDBByRoute: [String: Double] = [:]
    ) -> [AudioFXSidechainTarget: Double] {
        let routeOffsets = routeOffsets(
            routes: routes,
            activityDBBySource: activityDBBySource,
            activityDBByRoute: activityDBByRoute,
            smoothedActivityDBByRoute: smoothedActivityDBByRoute
        )
        return routes.reduce(into: [:]) { result, route in
            guard let target = target(for: route), let offset = routeOffsets[routeKey(route)] else { return }
            result[target, default: 0] += offset
        }
    }

    static func appliedOffsets(
        routes: [Config.SidechainRoute],
        offsetsByRoute: [String: Float]
    ) -> [AudioFXSidechainTarget: Double] {
        routes.reduce(into: [:]) { result, route in
            guard let target = target(for: route),
                let offset = offsetsByRoute[routeKey(route)],
                offset.isFinite
            else { return }
            result[target, default: 0] += Double(offset)
        }
    }

    static func baseValue(
        for target: AudioFXSidechainTarget,
        config: Config,
        catalog: EffectCatalog? = nil
    ) -> Double? {
        switch target {
        case .preampGain:
            return config.preamp.gainDB
        case .equalizerBand(let index):
            return config.eqBands.indices.contains(index) ? config.eqBands[index].gainDB : nil
        case .equalizerParameter(let index, let parameter):
            return config.eqBands.indices.contains(index) ? parameter.value(in: config.eqBands[index]) : nil
        case .effectPreGain(let instanceID):
            return config.effects[instanceID]?.preGainDB
        case .effectParameter(let instanceID, let parameterKey):
            guard let effect = config.effects[instanceID] else { return nil }
            if let configured = effect.parameters[parameterKey] { return configured }
            let typeID = effect.effectType ?? instanceID
            guard let descriptor = catalog?.effect(typeID: typeID), let parameter = descriptor.parameter(forConfigKey: parameterKey) else { return nil }
            return effect.parameters.first { descriptor.parameter(forConfigKey: $0.key)?.key == parameter.key }?.value ?? parameter.defaultValue
        }
    }

    static func effectiveValue(
        for target: AudioFXSidechainTarget,
        offsetDB: Double,
        config: Config,
        catalog: EffectCatalog? = nil
    ) -> Double? {
        guard offsetDB.isFinite, let base = baseValue(for: target, config: config, catalog: catalog), base.isFinite else { return nil }
        let proposed = base + offsetDB
        if case .effectParameter(let instanceID, let key) = target,
            let descriptor = parameterDescriptor(stageID: instanceID, key: key, config: config, catalog: catalog)
        {
            let value = constrainedValue(proposed, descriptor: descriptor)
            let typeID = config.effects[instanceID]?.effectType ?? instanceID
            return typeID == "multiband_compressor" && descriptor.key.hasPrefix("eq_") ? DynamicsTranslation.safeMultibandMakeupDB(value) : value
        }
        if case .equalizerParameter(_, .filterType) = target {
            return min(max(proposed.rounded(), 0), Double(ConfigurationValidator.eqFilterTypes.count - 1))
        }
        let limits = range(for: target, config: config, catalog: catalog)
        return limits.map { min(max(proposed, $0.lowerBound), $0.upperBound) } ?? proposed
    }

    static func range(
        for target: AudioFXSidechainTarget,
        config: Config,
        catalog: EffectCatalog? = nil
    ) -> ClosedRange<Double>? {
        switch target {
        case .preampGain:
            return -96...24
        case .equalizerBand:
            return -24...24
        case .equalizerParameter(_, let parameter):
            return parameter.limits
        case .effectPreGain:
            let descriptor =
                catalog?.instanceControls.preGain
                ?? EffectInstanceControlDescriptor.audioFXDefaults.preGain
            return descriptor.minimumValue...descriptor.maximumValue
        case .effectParameter(let instanceID, let parameterKey):
            guard let effect = config.effects[instanceID] else { return nil }
            let typeID = effect.effectType ?? instanceID
            guard let parameter = catalog?.effect(typeID: typeID)?.parameter(forConfigKey: parameterKey) else {
                return nil
            }
            return parameter.minimumValue...parameter.maximumValue
        }
    }

    static func requiresSyntheticPreGain(instanceID: String, config: Config) -> Bool {
        guard let effect = config.effects[instanceID], effect.enabled else { return false }
        return effect.preGainDB != 0
            || config.sidechainRoutes.contains {
                target(for: $0) == .effectPreGain(instanceID)
            }
    }

    static func targetLabel(
        route: Config.SidechainRoute,
        config: Config,
        catalog: EffectCatalog
    ) -> String {
        let stage =
            targetOptions(config: config, catalog: catalog).first { $0.id == route.target }?.label
            ?? AudioFXDisplayFormatter.stageName(route.target)
        let parameter =
            parameterOptions(targetID: route.target, config: config, catalog: catalog)
            .first { $0.id == route.parameter }?.label
            ?? AudioFXDisplayFormatter.parameterName(route.parameter)
        return "\(stage) · \(parameter)"
    }

}
