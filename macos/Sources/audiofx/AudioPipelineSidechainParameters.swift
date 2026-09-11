import AudioToolbox
import Foundation

extension AudioPipeline {
    func cacheSidechainParameters(instanceID: String) {
        guard let node = effectNodes[instanceID], let tree = node.auAudioUnit.parameterTree else { return }
        let nodeID = ObjectIdentifier(node)
        guard sidechainParameterBindings[instanceID]?.nodeID != nodeID else { return }
        let identifiersOnly = node.audioComponentDescription.componentManufacturer == EffectCatalog.audioFXManufacturer
        let parameters = tree.allParameters
        let keys = parameters.map { identifiersOnly ? $0.identifier : EffectCatalog.normalizeKey($0.displayName) }
        let counts = Dictionary(grouping: keys, by: { $0 }).mapValues(\.count)
        var occurrences: [String: Int] = [:]
        var addresses: [String: AUParameterAddress] = [:]
        var writable = Set<String>()
        for (parameter, key) in zip(parameters, keys) {
            occurrences[key, default: 0] += 1
            let canonical = (counts[key] ?? 0) > 1 ? "\(key)_\(occurrences[key] ?? 1)" : key
            addresses[canonical] = parameter.address
            if parameter.flags.contains(.flag_IsWritable) { writable.insert(canonical) }
        }
        sidechainParameterBindings[instanceID] = (nodeID, addresses, writable)
    }

    func sidechainAUParameter(instanceID: String, key: String) -> AUParameter? {
        guard let node = effectNodes[instanceID], let tree = node.auAudioUnit.parameterTree else { return nil }
        cacheSidechainParameters(instanceID: instanceID)
        guard let bindings = sidechainParameterBindings[instanceID]?.addresses else { return nil }
        if let address = bindings[key] { return tree.parameter(withAddress: address) }
        guard node.audioComponentDescription.componentManufacturer != EffectCatalog.audioFXManufacturer else { return nil }
        for alias in equivalentParameterKeys(key).sorted() {
            if let address = bindings[alias] { return tree.parameter(withAddress: address) }
        }
        return nil
    }

    func measuredSidechainParameterValue(stageID: String, key: String) -> Double? {
        if stageID == "preamp", key == AudioFXSidechainRouting.preampParameter {
            return currentSidechainValue(for: .preampGain)
        }
        if stageID == "eq", let control = AudioFXSidechainRouting.equalizerControl(parameter: key) {
            let target: AudioFXSidechainTarget =
                control.parameter == .gain
                ? .equalizerBand(control.index) : .equalizerParameter(index: control.index, parameter: control.parameter)
            return currentSidechainValue(for: target)
        }
        if key == AudioFXSidechainRouting.effectPreGainParameter {
            return currentSidechainValue(for: .effectPreGain(stageID))
        }
        return sidechainAUParameter(instanceID: stageID, key: key).flatMap { $0.value.isFinite ? Double($0.value) : nil }
    }

    func canonicalSidechainTarget(_ target: AudioFXSidechainTarget) -> AudioFXSidechainTarget {
        guard case .effectParameter(let instanceID, let key) = target else { return target }
        cacheSidechainParameters(instanceID: instanceID)
        guard let bindings = sidechainParameterBindings[instanceID]?.addresses,
            bindings[key] == nil,
            effectNodes[instanceID]?.audioComponentDescription.componentManufacturer != EffectCatalog.audioFXManufacturer,
            let canonical = equivalentParameterKeys(key).sorted().first(where: { bindings[$0] != nil })
        else { return target }
        return .effectParameter(instanceID: instanceID, parameterKey: canonical)
    }

    func currentSidechainValue(for target: AudioFXSidechainTarget) -> Double? {
        if case .effectParameter(let instanceID, let key) = target {
            return sidechainAUParameter(instanceID: instanceID, key: key).flatMap { $0.value.isFinite ? Double($0.value) : nil }
        }
        return AudioFXSidechainRouting.effectiveValue(for: target, offsetDB: sidechainLastOffsets[target] ?? 0, config: config)
    }

    func validateSidechainParameters(in candidate: Config) throws {
        for route in candidate.sidechainRoutes {
            if case .parameter(let key) = AudioFXSidechainSourceMetric(rawValue: route.sourceMetric) {
                let nativeTarget = canonicalSidechainTarget(.effectParameter(instanceID: route.source, parameterKey: key))
                let knownNative: Bool
                if case .effectParameter(_, let canonicalKey) = nativeTarget {
                    knownNative = sidechainParameterBindings[route.source]?.addresses[canonicalKey] != nil
                } else {
                    knownNative = false
                }
                guard knownNative || measuredSidechainParameterValue(stageID: route.source, key: key) != nil else {
                    throw AudioPipelineLiveUpdateError.parameterUnavailable(instance: route.source, parameter: key)
                }
            }
            guard let target = AudioFXSidechainRouting.target(for: route) else {
                throw AudioPipelineLiveUpdateError.parameterUnavailable(instance: route.target, parameter: route.parameter)
            }
            if case .effectParameter(let instanceID, let key) = target {
                let canonical = canonicalSidechainTarget(target)
                guard case .effectParameter(_, let canonicalKey) = canonical,
                    sidechainParameterBindings[instanceID]?.writable.contains(canonicalKey) == true
                else {
                    throw AudioPipelineLiveUpdateError.parameterUnavailable(instance: instanceID, parameter: key)
                }
            }
        }
    }

    func constrainedSidechainValue(_ value: Double, parameter: AUParameter, instanceID: String, key: String) -> AUValue {
        var clamped = min(max(value, Double(parameter.minValue)), Double(parameter.maxValue))
        switch parameter.unit.rawValue {
        case 2: clamped = clamped >= 0.5 ? 1 : 0
        case 1, 5, 11, 12, 27: clamped = clamped.rounded()
        default:
            if parameter.valueStrings?.isEmpty == false { clamped = clamped.rounded() }
        }
        let typeID = config.effects[instanceID]?.effectType ?? instanceID
        if typeID == "multiband_compressor", key.hasPrefix("eq_") {
            clamped = DynamicsTranslation.safeMultibandMakeupDB(clamped)
        }
        if typeID == "true_multiband_compressor" {
            if key.hasPrefix("start_"), let upper = sidechainAUParameter(instanceID: instanceID, key: "end_" + key.dropFirst("start_".count)) {
                clamped = min(clamped, Double(upper.value.nextDown))
            } else if key.hasPrefix("end_"), let lower = sidechainAUParameter(instanceID: instanceID, key: "start_" + key.dropFirst("end_".count)) {
                clamped = max(clamped, Double(lower.value.nextUp))
            }
        } else if typeID == "multiband_compressor", key.hasPrefix("crossover_"), let index = Int(key.dropFirst("crossover_".count)) {
            if index > 1, let lower = sidechainAUParameter(instanceID: instanceID, key: "crossover_\(index - 1)") {
                clamped = max(clamped, Double(lower.value.nextUp))
            }
            if index < 3, let upper = sidechainAUParameter(instanceID: instanceID, key: "crossover_\(index + 1)") {
                clamped = min(clamped, Double(upper.value.nextDown))
            }
        } else if typeID == "stereo_width" {
            if key == "enhancement_low_hz", let upper = sidechainAUParameter(instanceID: instanceID, key: "enhancement_high_hz") {
                clamped = min(clamped, Double(upper.value) / 1.05)
            } else if key == "enhancement_high_hz", let lower = sidechainAUParameter(instanceID: instanceID, key: "enhancement_low_hz") {
                clamped = max(clamped, Double(lower.value) * 1.05)
            }
        }
        return min(max(AUValue(clamped), parameter.minValue), parameter.maxValue)
    }

    func sidechainSourceSnapshot() -> [String: Double] {
        config.sidechainRoutes.reduce(into: [:]) { values, route in
            if let value = measuredSidechainActivityDB(source: route.source, metric: route.sourceMetric), value.isFinite {
                values[AudioFXSidechainRouting.routeKey(route)] = value
            }
        }
    }

    func refreshSidechainDynamicsMetering() {
        for detail in multibandDetails {
            let instanceID = detail.instanceLabel
            func value(_ key: String) -> Float? { sidechainAUParameter(instanceID: instanceID, key: key)?.value }
            for index in 0..<4 {
                if let gain = value("eq_\(index + 1)"), detail.eqGains.indices.contains(index) { detail.eqGains[index] = gain }
                if let threshold = value("threshold_\(index + 1)"), detail.thresholds.indices.contains(index) { detail.thresholds[index] = threshold }
            }
            if let pre = value("pre_gain"), let post = value("post_gain") { detail.staticOffset = pre + post }
            let crossovers = (1...3).compactMap { value("crossover_\($0)").map(Double.init) }
            if crossovers.count == 3, crossovers != detail.crossovers {
                detail.crossovers = crossovers
                detail.bandInsertionLossDB = MultibandInsertionLoss.bandAverageLossDB(crossovers: crossovers).map(Float.init)
                detail.inMeter.reconfigure(crossovers: crossovers)
                detail.outMeter.reconfigure(crossovers: crossovers)
            }
        }
        for (index, instanceID) in meterStaticGainInstances {
            let typeID = config.effects[instanceID]?.effectType ?? instanceID
            let key: String
            switch typeID {
            case "peak_limiter": key = "pre_gain"
            case "dynamics_processor": key = "master_gain"
            default: continue
            }
            if let value = sidechainAUParameter(instanceID: instanceID, key: key)?.value { meterStaticGainDB[index] = value }
        }
    }

    func sidechainTargetSnapshot() -> [String: Double] {
        config.sidechainRoutes.reduce(into: [:]) { values, route in
            if let target = AudioFXSidechainRouting.target(for: route), let value = currentSidechainValue(for: target), value.isFinite {
                values[target.key] = value
            }
        }
    }
}
