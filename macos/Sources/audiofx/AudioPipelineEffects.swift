import AVFAudio
import AudioToolbox
import Foundation

extension AudioPipeline {
    func makeParametricEQNode(
        bands: [Config.EQBand],
        gainDB: Double
    ) throws -> (AVAudioUnitEffect, ParametricEQAudioUnit) {
        ParametricEQAudioUnit.register()
        var description = ParametricEQAudioUnit.componentDescription
        guard AudioComponentFindNext(nil, &description) != nil else {
            throw PipelineError.audioUnitNotAvailable("parametric EQ")
        }
        let node = AVAudioUnitEffect(audioComponentDescription: ParametricEQAudioUnit.componentDescription)
        engine.attach(node)
        guard let unit = node.auAudioUnit as? ParametricEQAudioUnit else {
            throw PipelineError.audioUnitNotAvailable("parametric EQ subclass")
        }
        unit.setGainDB(gainDB)
        unit.setBands(bands)
        return (node, unit)
    }

    // MARK: - Private: Effect node factory
    // Returns nil when the effect is missing from config, disabled, or has no
    // sub-type mapping. Emits the same verbose logging the inline loop used to.
    func makeEffectNode(name: String) throws -> AVAudioUnitEffect? {
        guard let effectConfig = config.effects[name] else { return nil }
        guard effectConfig.enabled else {
            if isVerbose || enableMonitor {
                print("[audiofx] Effect '\(name)': disabled, skipping")
            }
            return nil
        }
        let typeName = effectConfig.effectType ?? name
        guard var desc = EffectCatalog.componentDescription(for: typeName) else { return nil }
        // AVAudioUnitEffect raises an uncatchable Objective-C exception ("required
        // condition is false: comp != nullptr") when the component is not in the
        // registry, which aborts the process instead of surfacing a Swift error.
        guard AudioComponentFindNext(nil, &desc) != nil else {
            throw PipelineError.audioUnitNotAvailable(
                "effect '\(name)' (type: \(typeName), component '\(fourCharCodeString(desc.componentSubType))'/'\(fourCharCodeString(desc.componentManufacturer))')"
            )
        }
        let effect = AVAudioUnitEffect(audioComponentDescription: desc)
        engine.attach(effect)
        effectNodes[name] = effect
        cacheSidechainParameters(instanceID: name)
        nodeLabels[ObjectIdentifier(effect)] = name
        nodeTypes[ObjectIdentifier(effect)] = typeName
        applyParameters(to: effect, name: name, parameters: effectConfig.parameters)
        if isVerbose || enableMonitor {
            let typeNote = typeName == name ? "" : " (type: \(typeName))"
            print("[audiofx] Effect '\(name)'\(typeNote): enabled (\(effectConfig.parameters.count) params)")
        }
        return effect
    }
    // MARK: - Private: Parameter application
    func applyParameters(to effect: AVAudioUnitEffect, name: String, parameters: [String: Double]) {
        guard !parameters.isEmpty else { return }
        guard effect.auAudioUnit.parameterTree != nil else {
            if isVerbose {
                print("[audiofx] Warning: no parameter tree for '\(name)'")
            }
            return
        }
        for (configKey, value) in parameters {
            if !applyParameter(
                to: effect,
                instanceName: name,
                configKey: configKey,
                value: value,
                address: nil
            ), isVerbose {
                print("[audiofx] Warning: no matching parameter for '\(name).\(configKey)'")
            }
        }
    }

    @discardableResult
    func applyParameter(
        to effect: AVAudioUnitEffect,
        instanceName: String,
        configKey: String,
        value: Double,
        address: UInt64?
    ) -> Bool {
        var value = value
        guard value.isFinite,
            let tree = effect.auAudioUnit.parameterTree
        else { return false }
        // Measured AUMultibandCompressor defect: a band EQ of exactly -1.0 dB
        // silences that band (internal sentinel collision) — any neighboring
        // value behaves correctly. Guarding here covers both graph builds and
        // live parameter writes.
        if effect.audioComponentDescription.componentSubType == 0x6D63_6D70,
            EffectCatalog.normalizeKey(configKey).hasPrefix("eq"),
            abs(value + 1.0) < 0.0001
        {
            print("[audiofx] Warning: '\(instanceName).\(configKey)' = -1.0 triggers an AUMultibandCompressor defect that silences the band — using -0.99 instead")
            value = -0.99
        }
        let parameter: AUParameter?
        if let address {
            parameter = tree.parameter(withAddress: AUParameterAddress(address))
        } else if effectNodes[instanceName] === effect {
            parameter = sidechainAUParameter(instanceID: instanceName, key: configKey)
        } else {
            parameter = resolvedParameter(
                configKey: configKey,
                in: tree.allParameters,
                identifiersOnly: effect.audioComponentDescription.componentManufacturer
                    == EffectCatalog.audioFXManufacturer
            )
        }
        guard let parameter, parameter.flags.contains(.flag_IsWritable) else { return false }
        let requested = AUValue(value)
        let clamped = min(max(requested, parameter.minValue), parameter.maxValue)
        if abs(clamped - requested) > 0.0001 {
            print("[audiofx] Warning: '\(instanceName).\(configKey)' = \(value) is outside the AU range [\(parameter.minValue), \(parameter.maxValue)] — clamped to \(clamped)")
        }
        parameter.value = clamped
        if isVerbose {
            print("[audiofx]   \(instanceName).\(parameter.displayName) = \(clamped)")
        }
        return true
    }

    func resolvedParameter(
        configKey: String,
        in parameters: [AUParameter],
        identifiersOnly: Bool
    ) -> AUParameter? {
        Self.resolveParameter(
            configKey: configKey,
            in: parameters,
            identifiersOnly: identifiersOnly,
            equivalentKeys: equivalentParameterKeys(configKey)
        )
    }

    /// audiofx-manufactured units resolve exclusively and exactly by their
    /// registered identifiers (`identifiersOnly`) — no case or punctuation
    /// folding — so the single config key form the catalog and validator
    /// enforce is also the only form the runtime applies. Apple units keep
    /// the normalized display-name-derived pass because their bridged
    /// identifier strings are not authored config keys.
    static func resolveParameter(
        configKey: String,
        in parameters: [AUParameter],
        identifiersOnly: Bool = false,
        equivalentKeys requestedKeys: Set<String>
    ) -> AUParameter? {
        if identifiersOnly {
            return parameters.first { $0.identifier == configKey }
        }
        for parameter in parameters {
            let identifier = EffectCatalog.normalizeKey(parameter.identifier)
            if !identifier.isEmpty, requestedKeys.contains(identifier) {
                return parameter
            }
        }
        let baseKeys = parameters.map { EffectCatalog.normalizeKey($0.displayName) }
        let counts = Dictionary(grouping: baseKeys, by: { $0 }).mapValues(\.count)
        var occurrences: [String: Int] = [:]
        for (parameter, baseKey) in zip(parameters, baseKeys) {
            occurrences[baseKey, default: 0] += 1
            let canonical =
                (counts[baseKey] ?? 0) > 1
                ? "\(baseKey)_\(occurrences[baseKey] ?? 1)"
                : baseKey
            if requestedKeys.contains(canonical)
                || ((counts[baseKey] ?? 0) == 1 && requestedKeys.contains(baseKey))
            {
                return parameter
            }
        }
        return nil
    }

    func resolvedConfiguredValue(
        in parameters: [String: Double],
        parameterKey: String
    ) -> Double? {
        let equivalent = equivalentParameterKeys(parameterKey)
        return parameters.first { equivalent.contains(EffectCatalog.normalizeKey($0.key)) }?.value
    }

    func equivalentParameterKeys(_ key: String) -> Set<String> {
        let normalized = EffectCatalog.normalizeKey(key)
        var keys: Set<String> = [normalized]
        let aliases: [[String]] = [
            ["dry_wet_mix", "wet_dry_mix"],
            ["lowpass_cutoff_frequency", "lowpass_cutoff", "lopass_cutoff"],
            ["in_to_out_delay", "delay_frames"],
            ["small_large_mix"],
        ]
        for group in aliases where group.contains(normalized) {
            keys.formUnion(group)
        }
        return keys
    }
    // MARK: - Helpers
    func printAvailableDevices() {
        print("Available audio devices:")
        for device in DeviceManager.listDevices() {
            let rate = DeviceManager.getDeviceSampleRate(device.id).map { String(format: "%.0f Hz", $0) } ?? "unknown"
            print("  [\(device.id)] \(device.name) (\(device.uid)) @ \(rate)")
        }
    }
    func effectiveParameterValue(_ node: AVAudioNode, named normalizedName: String) -> Float? {
        guard let effect = node as? AVAudioUnitEffect, let tree = effect.auAudioUnit.parameterTree else { return nil }
        for param in tree.allParameters where normalizeParameterName(param.displayName) == normalizedName {
            return Float(param.value)
        }
        return nil
    }
    func nodeName(_ node: AVAudioNode) -> String {
        if let label = nodeLabels[ObjectIdentifier(node)] {
            if let effect = config.effects[label] {
                return AudioFXDisplayFormatter.instanceDisplayName(
                    instanceID: label,
                    typeID: effect.effectType ?? label,
                    customName: effect.name
                )
            }
            return AudioFXDisplayFormatter.stageName(label)
        }
        if let eq = (node as? AVAudioUnitEffect)?.auAudioUnit as? ParametricEQAudioUnit {
            return eq.activeBandCount == 0 ? "Preamp" : "EQ(\(eq.activeBandCount)-band)"
        }
        if let effect = node as? AVAudioUnitEffect {
            let description = effect.audioComponentDescription
            if let identity = EffectCatalog.componentIdentities.first(where: {
                $0.componentSubType == description.componentSubType
                    && $0.componentManufacturer == description.componentManufacturer
            }) {
                return AudioFXDisplayFormatter.stageName(identity.typeID)
            }
            return "Effect (\(fourCharCodeString(description.componentSubType)))"
        }
        return String(describing: type(of: node))
    }
}
// MARK: - Parameter Name Normalization
private func normalizeParameterName(_ name: String) -> String {
    var result = name.lowercased()
    result = result.replacingOccurrences(of: "_", with: " ")
    result = result.replacingOccurrences(of: "/", with: " ")
    result = result.replacingOccurrences(of: "-", with: " ")
    while result.contains("  ") {
        result = result.replacingOccurrences(of: "  ", with: " ")
    }
    return result.trimmingCharacters(in: .whitespaces)
}
