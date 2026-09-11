import AudioToolbox
import Foundation

extension AudioPipeline {
    func startSidechainRouting() {
        reconfigureSidechainRouting(restartTimer: true)
    }

    func stopSidechainRouting() {
        sidechainTimer?.setEventHandler {}
        sidechainTimer?.cancel()
        sidechainTimer = nil
    }

    func reconfigureSidechainRouting(restartTimer: Bool) {
        captureSidechainParameterBaselines()
        sidechainLastOffsets.removeAll()
        let activeRouteKeys = Set(config.sidechainRoutes.map(AudioFXSidechainRouting.routeKey))
        sidechainSmoothedActivityDBByRoute = sidechainSmoothedActivityDBByRoute.filter { activeRouteKeys.contains($0.key) }
        sidechainLastRouteOffsets = sidechainLastRouteOffsets.filter { activeRouteKeys.contains($0.key) }
        sidechainLastUpdate = Date()
        updateSidechainRouting()
        guard !config.sidechainRoutes.isEmpty || !sidechainActiveTargets.isEmpty else {
            stopSidechainRouting()
            return
        }
        guard restartTimer || sidechainTimer == nil else { return }
        stopSidechainRouting()

        let refreshInterval = Config.DeviceConfig.clampedMonitorRate(config.device.monitorRate)
        let intervalMicroseconds = max(4_000, Int((refreshInterval * 1_000_000).rounded()))
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(
            deadline: .now() + .milliseconds(20),
            repeating: .microseconds(intervalMicroseconds),
            leeway: .microseconds(min(1_000, max(250, intervalMicroseconds / 6)))
        )
        timer.setEventHandler { [weak self] in
            self?.updateSidechainRouting()
        }
        timer.resume()
        sidechainTimer = timer
    }

    func updateSidechainRouting() {
        let now = Date()
        let elapsed = min(max(now.timeIntervalSince(sidechainLastUpdate), 0.001), 1)
        sidechainLastUpdate = now
        var activityDBBySource: [String: Double] = [:]
        var activityDBByRoute: [String: Double] = [:]
        for route in config.sidechainRoutes {
            let measured = measuredSidechainActivityDB(source: route.source, metric: route.sourceMetric) ?? 0
            let key = AudioFXSidechainRouting.routeKey(route)
            activityDBBySource[route.source] = activityDBBySource[route.source] ?? measured
            activityDBByRoute[key] = measured
            sidechainSmoothedActivityDBByRoute[key] = AudioFXSidechainRouting.smoothActivityDB(
                previous: sidechainSmoothedActivityDBByRoute[key],
                current: measured,
                elapsed: elapsed,
                attackMs: route.attackMs,
                releaseMs: route.releaseMs
            )
        }
        let routeOffsets = AudioFXSidechainRouting.routeOffsets(
            routes: config.sidechainRoutes,
            activityDBBySource: activityDBBySource,
            activityDBByRoute: activityDBByRoute,
            smoothedActivityDBByRoute: sidechainSmoothedActivityDBByRoute
        )
        sidechainLastRouteOffsets = routeOffsets
        let offsets = AudioFXSidechainRouting.offsets(
            routes: config.sidechainRoutes,
            activityDBBySource: activityDBBySource,
            activityDBByRoute: activityDBByRoute,
            smoothedActivityDBByRoute: sidechainSmoothedActivityDBByRoute
        )
        applySidechainOffsets(offsets)
        if config.sidechainRoutes.isEmpty, sidechainActiveTargets.isEmpty { stopSidechainRouting() }
    }

    func measuredSidechainActivityDB(source: String, metric rawMetric: String) -> Double? {
        guard let metric = AudioFXSidechainSourceMetric(rawValue: rawMetric) else { return nil }
        if case .parameter(let key) = metric {
            return measuredSidechainParameterValue(stageID: source, key: key)
        }
        guard let outputIndex = meterIndexByStageID[source],
            outputIndex > 0,
            meterPoints.indices.contains(outputIndex),
            meterPoints.indices.contains(outputIndex - 1)
        else { return nil }
        if metric == .automaticGainDB, let autoGain = sidechainAutoGainUnits[source] {
            return Double(autoGain.currentGainDB)
        }
        if case .bandGainReductionDB(let index) = metric {
            return measuredSidechainBandReductionDB(stageIndex: outputIndex, bandIndex: index)
        }
        if metric == .gainReductionDB {
            if let unit = trueMultibandUnits[outputIndex] {
                return unit.bandGainReductionsDB.filter(\.isFinite).min().map { Double(min($0, 0)) }
            }
            if meterTypes.indices.contains(outputIndex), meterTypes[outputIndex] == "multiband_compressor" {
                return (0..<4).compactMap { measuredSidechainBandReductionDB(stageIndex: outputIndex, bandIndex: $0) }.min()
            }
        }
        let outputRMS = meterPoints[outputIndex].currentRMS
        switch metric {
        case .automaticGainDB, .bandGainReductionDB, .parameter:
            return nil
        case .outputRMSDB:
            guard outputRMS.isFinite, outputRMS > 1e-10 else { return nil }
            return 20 * Foundation.log10(Double(outputRMS))
        case .outputPeakDB:
            let peak = meterPoints[outputIndex].currentPeak
            guard peak.isFinite, peak > 1e-10 else { return nil }
            return 20 * Foundation.log10(Double(peak))
        case .gainReductionDB, .stageDeltaDB:
            let inputRMS = meterPoints[outputIndex - 1].currentRMS
            guard inputRMS.isFinite, outputRMS.isFinite, inputRMS > 1e-10, outputRMS > 1e-10 else {
                return nil
            }
            let staticGain = Double(meterStaticGainDB[outputIndex] ?? 0)
            let changeDB = 20 * Foundation.log10(Double(outputRMS) / Double(inputRMS))
            if metric == .gainReductionDB {
                let typeID = outputIndex < meterTypes.count ? meterTypes[outputIndex] : ""
                return dynamicsNodeNames.contains(typeID) ? min(changeDB - staticGain, 0) : nil
            }
            return changeDB
        }
    }

    func measuredSidechainBandReductionDB(stageIndex: Int, bandIndex: Int) -> Double? {
        if let unit = trueMultibandUnits[stageIndex] {
            let reductions = unit.bandGainReductionsDB
            guard reductions.indices.contains(bandIndex), reductions[bandIndex].isFinite else { return nil }
            return Double(min(reductions[bandIndex], 0))
        }
        guard (0..<4).contains(bandIndex),
            let detail = multibandDetails.first(where: { $0.meterIndex == stageIndex }),
            let input = detail.inMeter.latest(),
            let output = detail.outMeter.latest(),
            input[bandIndex].isFinite, output[bandIndex].isFinite,
            input[bandIndex] > -99, output[bandIndex] > -99
        else { return nil }
        let reduction =
            output[bandIndex] - input[bandIndex]
            - detail.eqGains[bandIndex] - detail.staticOffset - detail.bandInsertionLossDB[bandIndex]
        return reduction.isFinite ? Double(min(reduction, 0)) : nil
    }

    func captureSidechainParameterBaselines() {
        for route in config.sidechainRoutes {
            guard let requestedTarget = AudioFXSidechainRouting.target(for: route) else { continue }
            let target = canonicalSidechainTarget(requestedTarget)
            switch target {
            case .effectParameter(let instanceID, let parameterKey):
                let configuredParameters = config.effects[instanceID]?.parameters ?? [:]
                if let configured = configuredParameters[parameterKey]
                    ?? resolvedConfiguredValue(in: configuredParameters, parameterKey: parameterKey)
                {
                    sidechainParameterBaselines[target] = configured
                    continue
                }
                guard sidechainParameterBaselines[target] == nil,
                    let parameter = sidechainAUParameter(instanceID: instanceID, key: parameterKey)
                else { continue }
                sidechainParameterBaselines[target] = Double(min(max(parameter.value, parameter.minValue), parameter.maxValue))
            default:
                if let base = AudioFXSidechainRouting.baseValue(for: target, config: config) {
                    sidechainParameterBaselines[target] = base
                }
            }
        }
    }

    func applySidechainOffsets(_ requestedOffsets: [AudioFXSidechainTarget: Double]) {
        let offsets = requestedOffsets.reduce(into: [AudioFXSidechainTarget: Double]()) { result, entry in
            result[canonicalSidechainTarget(entry.key), default: 0] += entry.value
        }
        let targets = sidechainActiveTargets.union(offsets.keys)
        var appliedOffsets = sidechainLastOffsets.filter { offsets[$0.key] != nil }
        let equalizerTargets = targets.filter { $0.equalizerControl != nil }
        let equalizerChanged = equalizerTargets.contains { target in
            guard let previous = sidechainLastOffsets[target] else { return true }
            let next = offsets[target] ?? 0
            return previous != next
        }
        if equalizerChanged {
            var effectiveEQBands = config.eqBands
            for target in equalizerTargets {
                guard let control = target.equalizerControl,
                    effectiveEQBands.indices.contains(control.index),
                    let value = AudioFXSidechainRouting.effectiveValue(
                        for: target,
                        offsetDB: offsets[target] ?? 0,
                        config: config
                    )
                else { continue }
                control.parameter.apply(value, to: &effectiveEQBands[control.index])
            }
            mainEQUnit?.setBands(effectiveEQBands)
            for target in equalizerTargets {
                appliedOffsets[target] = offsets[target] ?? 0
            }
        }
        for target in targets.sorted(by: { $0.key < $1.key }) {
            if target.equalizerControl != nil { continue }
            let offset = offsets[target] ?? 0
            if let previous = sidechainLastOffsets[target],
                previous == offset
            {
                continue
            }
            switch target {
            case .preampGain:
                guard
                    let value = AudioFXSidechainRouting.effectiveValue(
                        for: target,
                        offsetDB: offset,
                        config: config
                    )
                else { continue }
                preampEQUnit?.setGainDB(value)
            case .equalizerBand, .equalizerParameter:
                continue
            case .effectPreGain(let instanceID):
                guard
                    let value = AudioFXSidechainRouting.effectiveValue(
                        for: target,
                        offsetDB: offset,
                        config: config
                    )
                else { continue }
                effectPreGainUnits[instanceID]?.setGainDB(value)
            case .effectParameter:
                continue
            }
            appliedOffsets[target] = offset
        }
        for _ in 0..<3 {
            for target in targets.sorted(by: { $0.key < $1.key }) {
                guard case .effectParameter(let instanceID, let key) = target,
                    let parameter = sidechainAUParameter(instanceID: instanceID, key: key),
                    parameter.flags.contains(.flag_IsWritable)
                else { continue }
                let baseline = sidechainParameterBaselines[target] ?? Double(min(max(parameter.value, parameter.minValue), parameter.maxValue))
                let offset = offsets[target] ?? 0
                guard baseline.isFinite, offset.isFinite else { continue }
                sidechainParameterBaselines[target] = baseline
                let requested = constrainedSidechainValue(baseline + offset, parameter: parameter, instanceID: instanceID, key: key)
                if parameter.value != requested { parameter.value = requested }
                appliedOffsets[target] = offset
            }
        }
        let pendingRestores = targets.filter { offsets[$0] == nil && appliedOffsets[$0] != 0 }
        sidechainActiveTargets = Set(offsets.keys).union(pendingRestores)
        sidechainLastOffsets = appliedOffsets.filter { sidechainActiveTargets.contains($0.key) }
        refreshSidechainDynamicsMetering()
    }
}
