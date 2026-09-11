import Foundation

enum ConfigurationValidationSeverity: String, Sendable {
    case warning
    case error
}

struct ConfigurationValidationIssue: Sendable, Equatable, Identifiable {
    let severity: ConfigurationValidationSeverity
    let code: String
    let path: String
    let message: String

    var id: String { "\(severity.rawValue):\(code):\(path)" }
}

enum ConfigurationValidator {
    static let eqFilterTypes: [String] = [
        "parametric", "low_shelf", "high_shelf", "low_pass", "high_pass",
        "band_pass", "band_stop", "resonant_low_shelf", "resonant_high_shelf",
        "resonant_low_pass", "resonant_high_pass",
    ]

    static func validate(_ config: Config, catalog: EffectCatalog? = nil) -> [ConfigurationValidationIssue] {
        var issues: [ConfigurationValidationIssue] = []
        func issue(
            _ severity: ConfigurationValidationSeverity,
            _ code: String,
            _ path: String,
            _ message: String
        ) {
            issues.append(ConfigurationValidationIssue(severity: severity, code: code, path: path, message: message))
        }

        if config.device.inputDevice.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            issue(.error, "missing_input", "device.input", "Choose an input device.")
        }
        if config.device.outputDevice.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            issue(.error, "missing_output", "device.output", "Choose an output device.")
        }
        if !config.device.sampleRate.isFinite || config.device.sampleRate <= 0 {
            issue(.error, "sample_rate", "device.sample_rate", "Sample rate must be a finite positive value.")
        }
        if ![UInt32(16), UInt32(24), UInt32(32)].contains(config.device.bitDepth) {
            issue(.error, "bit_depth", "device.bit_depth", "Runtime/HAL output depth must be 16, 24, or 32 bits; compatible 32-bit Float device formats are supported.")
        }
        if config.device.bufferSize == 0 {
            issue(.error, "buffer_size", "device.buffer_size", "Buffer size must be at least one frame.")
        }
        if !config.device.monitorRate.isFinite || config.device.monitorRate <= 0 {
            issue(.error, "monitor_rate", "device.monitor_rate", "Refresh interval must be finite and greater than zero.")
        }
        if !config.device.peakHoldMs.isFinite || config.device.peakHoldMs < 0 {
            issue(.error, "peak_hold", "device.peak_hold_ms", "Peak hold must be finite and non-negative.")
        }
        if !config.preamp.gainDB.isFinite {
            issue(.error, "preamp", "preamp.gain_db", "Preamp gain must be finite.")
        }

        for (index, band) in config.eqBands.enumerated() {
            let path = "eq.band[\(index)]"
            if !band.frequency.isFinite || band.frequency <= 0 {
                issue(.error, "eq_frequency", "\(path).frequency", "Frequency must be finite and greater than zero.")
            }
            if !band.gainDB.isFinite {
                issue(.error, "eq_gain", "\(path).gain_db", "Gain must be finite.")
            }
            if !band.bandwidth.isFinite || band.bandwidth <= 0 {
                issue(.error, "eq_bandwidth", "\(path).bandwidth", "Bandwidth must be finite and greater than zero.")
            }
            if !eqFilterTypes.contains(band.filterType) {
                issue(.error, "eq_type", "\(path).type", "Unknown EQ filter type '\(band.filterType)'.")
            }
        }

        var seenStages = Set<String>()
        for (index, stage) in config.effectOrder.enumerated() {
            if !seenStages.insert(stage).inserted {
                issue(.error, "duplicate_stage", "order[\(index)]", "Stage '\(stage)' appears more than once.")
            }
            let isReserved = stage == "preamp" || stage == "eq"
            let isInstance = config.effects[stage] != nil
            let isCatalogPlaceholder =
                catalog?.effect(typeID: stage) != nil
                || EffectCatalog.knownTypeIDs.contains(stage)
            if !isReserved, !isInstance, !isCatalogPlaceholder {
                issue(.error, "unknown_stage", "order[\(index)]", "Stage '\(stage)' has no effect instance or built-in descriptor.")
            }
        }

        for (label, effect) in config.effects.sorted(by: { $0.key < $1.key }) {
            let path = "effects.\(label)"
            let typeID = effect.effectType ?? label
            let descriptor = catalog?.effect(typeID: typeID)
            let effectContext: String
            if let descriptor {
                effectContext =
                    label == typeID
                    ? descriptor.label
                    : "\(label) (\(descriptor.label))"
            } else {
                effectContext = label == typeID ? label : "\(label) (\(typeID))"
            }
            if !isSafeBareKey(label) {
                issue(.error, "effect_label", path, "Instance names may contain only letters, digits, '_' and '-'.")
            }
            if !effect.preGainDB.isFinite {
                issue(.error, "effect_pre_gain", "\(path).pre_gain_db", "\(effectContext) — synthetic pre-gain must be finite.")
            } else {
                let preGain =
                    catalog?.instanceControls.preGain
                    ?? EffectInstanceControlDescriptor.audioFXDefaults.preGain
                if !preGain.contains(effect.preGainDB) {
                    issue(
                        .error,
                        "effect_pre_gain_range",
                        "\(path).pre_gain_db",
                        "\(effectContext) — synthetic pre-gain must be between \(formatNumber(preGain.minimumValue)) and \(formatNumber(preGain.maximumValue)) dB."
                    )
                }
            }
            if let catalog, descriptor == nil {
                issue(.error, "effect_type", "\(path).type", "Unknown built-in effect type '\(typeID)'. Available: \(catalog.effects.map(\.typeID).joined(separator: ", ")).")
            } else if catalog == nil, !EffectCatalog.knownTypeIDs.contains(typeID) {
                issue(
                    .error,
                    "effect_type",
                    "\(path).type",
                    "Unknown built-in effect type '\(typeID)'. Available: \(EffectCatalog.knownTypeIDs.sorted().joined(separator: ", "))."
                )
            }
            if let unavailable = descriptor?.availabilityError {
                if effect.enabled {
                    issue(.error, "effect_unavailable", path, "\(effectContext) — \(unavailable)")
                } else {
                    issue(
                        .warning,
                        "effect_unavailable_disabled",
                        path,
                        "\(unavailable) The disabled effect is preserved as a draft and does not block saving."
                    )
                }
            }
            for (key, value) in effect.parameters.sorted(by: { $0.key < $1.key }) {
                let parameterPath = "\(path).\(key)"
                guard value.isFinite else {
                    issue(.error, "effect_nonfinite", parameterPath, "\(effectContext) — parameter values must be finite.")
                    continue
                }
                if let descriptor {
                    if let parameter = descriptor.parameter(forConfigKey: key) {
                        if !parameter.contains(value) {
                            issue(
                                .error,
                                "effect_range",
                                parameterPath,
                                "\(effectContext) — \(parameter.label) must be between \(formatNumber(parameter.minimumValue)) and \(formatNumber(parameter.maximumValue))\(parameter.unit.symbol.map { " \($0)" } ?? "")."
                            )
                        } else if !parameter.acceptsDiscreteValue(value) {
                            let requirement: String
                            switch parameter.valueKind {
                            case .boolean:
                                requirement = "0 or 1"
                            case .choice:
                                requirement = "a whole indexed value"
                            case .integer:
                                requirement = "a whole number"
                            case .number:
                                requirement = "a supported value"
                            }
                            issue(
                                .error,
                                "effect_discrete_value",
                                parameterPath,
                                "\(effectContext) — \(parameter.label) must be \(requirement)."
                            )
                        }
                        if typeID == "multiband_compressor", parameter.key.hasPrefix("eq_"), abs(value + 1) < 0.0001 {
                            issue(.warning, "multiband_minus_one", parameterPath, "Apple's multiband compressor silences a band at exactly -1 dB; audiofx substitutes -0.99 dB.")
                        }
                    } else {
                        issue(.warning, "unknown_parameter", parameterPath, "This parameter is not exposed by the current Audio Unit and will be ignored.")
                    }
                }
            }
            if effect.enabled, !config.effectOrder.contains(label) {
                issue(.warning, "unordered_effect", path, "This effect is enabled but absent from processing order, so it will not run.")
            }

            if typeID == "multiband_compressor", let descriptor {
                let crossovers = (1...3).map { number -> Double in
                    let parameter = descriptor.parameter(forConfigKey: "crossover_\(number)")
                    let explicit = effect.parameters.first { parameter?.parameter(forConfigKeyCandidate: $0.key) == true }?.value
                    return explicit ?? parameter?.defaultValue ?? 0
                }
                if !(crossovers[0] < crossovers[1] && crossovers[1] < crossovers[2]) {
                    issue(.error, "crossovers", path, "\(effectContext) — crossover frequencies must be strictly increasing.")
                }
            }
            if typeID == "true_multiband_compressor", let descriptor {
                // An absent key means the AU keeps its registered per-band
                // default (band 5 starts at 10 kHz, not 20 Hz), so the check
                // must reason about the same value the running unit will use.
                func configuredValue(_ key: String) -> Double? {
                    effect.parameters[key] ?? descriptor.parameter(forConfigKey: key)?.defaultValue
                }
                let requestedCount = configuredValue("band_count") ?? 4
                let bandCount = min(max(Int(requestedCount.rounded()), 1), TrueMultibandCompressorAudioUnit.maximumBandCount)
                for band in 1...bandCount {
                    guard let start = configuredValue("start_\(band)"),
                        let end = configuredValue("end_\(band)")
                    else { continue }
                    if start >= end {
                        issue(.error, "true_multiband_range", "\(path).start_\(band)", "\(effectContext) — Band \(band) start must be below its end frequency.")
                    }
                }
            }
        }

        var seenSidechainRoutes = Set<String>()
        let activeStages = Set(
            config.effectOrder.filter { stageID in
                if stageID == "preamp" { return true }
                if stageID == "eq" { return !config.eqBands.isEmpty }
                return config.effects[stageID]?.enabled == true
            })
        for (index, route) in config.sidechainRoutes.enumerated() {
            let path = "sidechain[\(index)]"
            if !Config.SidechainRoute.isValidMultiplier(route.amountMultiplier) {
                issue(.error, "sidechain_amount", "\(path).amount_percent", Config.SidechainRoute.amountValidationMessage)
            }
            if !AudioFXSidechainRouting.sourceMetricIsAvailable(
                route.sourceMetric,
                sourceID: route.source,
                effects: config.effects,
                config: config,
                catalog: catalog
            ) {
                issue(.error, "sidechain_source_metric", "\(path).source_metric", "The selected source metric is not available for '\(route.source)'.")
            }
            if !route.attackMs.isFinite
                || route.attackMs < Config.SidechainRoute.minimumAttackMs
                || route.attackMs > Config.SidechainRoute.maximumAttackMs
            {
                issue(.error, "sidechain_attack", "\(path).attack_ms", "Sidechain attack must be between \(Config.SidechainRoute.minimumAttackMs) and \(Config.SidechainRoute.maximumAttackMs) ms.")
            }
            if !route.releaseMs.isFinite
                || route.releaseMs < Config.SidechainRoute.minimumReleaseMs
                || route.releaseMs > Config.SidechainRoute.maximumReleaseMs
            {
                issue(
                    .error, "sidechain_release", "\(path).release_ms", "Sidechain release must be between \(Config.SidechainRoute.minimumReleaseMs) and \(Config.SidechainRoute.maximumReleaseMs) ms.")
            }
            if !activeStages.contains(route.source) {
                issue(.error, "sidechain_source", "\(path).source", "Sidechain source '\(route.source)' must be an enabled stage in processing order.")
            }
            if !activeStages.contains(route.target) {
                issue(.error, "sidechain_target", "\(path).target", "Sidechain target '\(route.target)' must be an enabled stage in processing order.")
            }
            let identity = AudioFXSidechainRouting.routeKey(route)
            if !seenSidechainRoutes.insert(identity).inserted {
                issue(.error, "sidechain_duplicate", path, "Duplicate sidechain routes must be combined into one send amount.")
            }
            guard let target = AudioFXSidechainRouting.target(for: route) else {
                issue(.error, "sidechain_parameter", "\(path).parameter", "Sidechain target control '\(route.parameter)' is invalid for '\(route.target)'.")
                continue
            }
            switch target {
            case .preampGain:
                break
            case .equalizerBand(let bandIndex), .equalizerParameter(let bandIndex, _):
                if !config.eqBands.indices.contains(bandIndex) {
                    issue(.error, "sidechain_eq_band", "\(path).parameter", "The selected Parametric EQ band does not exist.")
                }
            case .effectPreGain(let instanceID):
                if config.effects[instanceID] == nil {
                    issue(.error, "sidechain_effect", "\(path).target", "The selected effect instance does not exist.")
                }
            case .effectParameter(let instanceID, let parameterKey):
                guard let effect = config.effects[instanceID] else {
                    issue(.error, "sidechain_effect", "\(path).target", "The selected effect instance does not exist.")
                    continue
                }
                if let catalog {
                    let typeID = effect.effectType ?? instanceID
                    guard let parameter = catalog.effect(typeID: typeID)?.parameter(forConfigKey: parameterKey),
                        parameter.isWritable
                    else {
                        issue(.error, "sidechain_parameter", "\(path).parameter", "The selected destination must be a writable Audio Unit parameter.")
                        continue
                    }
                }
            }
        }

        return issues
    }

    private static func isSafeBareKey(_ value: String) -> Bool {
        !value.isEmpty
            && value.unicodeScalars.allSatisfy { scalar in
                CharacterSet.alphanumerics.contains(scalar) || scalar == "_" || scalar == "-"
            }
    }

    private static func formatNumber(_ value: Double) -> String {
        if value.rounded() == value {
            return String(format: "%.0f", value)
        }
        return String(value)
    }
}

extension EffectParameterDescriptor {
    fileprivate func parameter(forConfigKeyCandidate key: String) -> Bool {
        let normalized = EffectCatalog.normalizeKey(key)
        return EffectCatalog.normalizeKey(self.key) == normalized
            || aliases.contains { EffectCatalog.normalizeKey($0) == normalized }
    }
}
