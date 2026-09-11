import AVFAudio
import Foundation

extension AudioPipeline {
    // MARK: - Native monitor window
    func startMonitorDisplay() {
        guard !meterPoints.isEmpty else { return }

        displayStates = Array(repeating: MeterDisplayState(), count: meterPoints.count)
        monitorStart = Date()
        monitorLastUpdate = monitorStart

        let presentationConfiguration = currentLevelsConfiguration()
        let window =
            providedLevelsWindow
            ?? NativeLevelsWindow(
                configuration: presentationConfiguration,
                editorConfiguration: config,
                onMeteringVisibilityChanged: { [weak self] visible in
                    self?.setMeteringEnabled(visible)
                },
                onClose: { [weak self] in
                    DispatchQueue.main.async {
                        self?.stop()
                        exit(0)
                    }
                }
            )
        levelsWindow = window
        window.updatePresentationConfiguration(presentationConfiguration)
        window.show()

        publishMeterSnapshot()
        restartMonitorTimer()
    }

    func restartMonitorTimer() {
        monitorTimer?.setEventHandler {}
        monitorTimer?.cancel()
        monitorTimer = nil

        let refreshInterval = Config.DeviceConfig.clampedMonitorRate(config.device.monitorRate)
        let intervalMicroseconds = max(4_000, Int((refreshInterval * 1_000_000).rounded()))
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(
            deadline: .now() + .milliseconds(100),
            repeating: .microseconds(intervalMicroseconds),
            leeway: .microseconds(min(1_000, max(250, intervalMicroseconds / 6)))
        )
        timer.setEventHandler { [weak self] in
            self?.publishMeterSnapshot()
        }
        timer.resume()
        monitorTimer = timer
    }

    func currentLevelsConfiguration() -> LevelsWindowConfiguration {
        LevelsWindowConfiguration(
            inputDevice: config.device.inputDevice,
            outputDevice: config.device.outputDevice,
            sampleRate: ioConfiguration?.output.sampleRate ?? config.device.sampleRate,
            configuredBufferFrames: config.device.bufferSize,
            hardwareBufferFrames: effectiveOutputBufferFrames,
            channelCount: 2,
            refreshInterval: Config.DeviceConfig.clampedMonitorRate(config.device.monitorRate)
        )
    }

    func stopMonitorDisplay() {
        monitorTimer?.setEventHandler {}
        monitorTimer?.cancel()
        monitorTimer = nil
        if ownsLevelsWindow {
            levelsWindow?.close()
        }
        levelsWindow = nil
    }

    func publishMeterSnapshot() {
        guard meteringEnabled.load(ordering: .relaxed),
            levelsWindow?.wantsMeterUpdates == true
        else { return }
        guard !meterPoints.isEmpty, displayStates.count == meterPoints.count else { return }

        let now = Date()
        let elapsed = min(max(now.timeIntervalSince(monitorLastUpdate), 0.001), 1.0)
        monitorLastUpdate = now
        let holdSeconds = max(0, config.device.peakHoldMs) / 1_000
        let deltaAlpha = Float(1 - Foundation.exp(-elapsed / 0.3))

        for (index, meter) in meterPoints.enumerated() {
            let levels = meter.latestLevels()
            displayStates[index].rmsDB = levels.rms > 1e-10 ? 20 * log10(levels.rms) : -100
            displayStates[index].rmsLeftDB = levels.rmsLeft > 1e-10 ? 20 * log10(levels.rmsLeft) : -100
            displayStates[index].rmsRightDB = levels.rmsRight > 1e-10 ? 20 * log10(levels.rmsRight) : -100
            displayStates[index].peakDB = levels.peak > 1e-10 ? 20 * log10(levels.peak) : -100
            displayStates[index].peakLeftDB = levels.peakLeft > 1e-10 ? 20 * log10(levels.peakLeft) : -100
            displayStates[index].peakRightDB = levels.peakRight > 1e-10 ? 20 * log10(levels.peakRight) : -100
            displayStates[index].peakHold = displayStates[index].peakHold.advanced(
                peakDB: displayStates[index].peakDB,
                now: now,
                holdSeconds: holdSeconds,
                decayDBPerSecond: peakDecayDBPerSecond,
                elapsed: elapsed
            )
            displayStates[index].peakHoldLeft = displayStates[index].peakHoldLeft.advanced(
                peakDB: displayStates[index].peakLeftDB,
                now: now,
                holdSeconds: holdSeconds,
                decayDBPerSecond: peakDecayDBPerSecond,
                elapsed: elapsed
            )
            displayStates[index].peakHoldRight = displayStates[index].peakHoldRight.advanced(
                peakDB: displayStates[index].peakRightDB,
                now: now,
                holdSeconds: holdSeconds,
                decayDBPerSecond: peakDecayDBPerSecond,
                elapsed: elapsed
            )

            guard index > 0 else { continue }
            let previous = displayStates[index - 1].rmsDB
            let current = displayStates[index].rmsDB
            if previous > -99, current > -99 {
                let delta = current - previous
                displayStates[index].deltaDB =
                    displayStates[index].deltaValid
                    ? displayStates[index].deltaDB + deltaAlpha * (delta - displayStates[index].deltaDB)
                    : delta
                displayStates[index].deltaValid = true
            } else {
                displayStates[index].deltaValid = false
            }
        }

        for detail in multibandDetails {
            if let input = detail.inMeter.latest() {
                detail.inDB = input
            }
            if let output = detail.outMeter.latest() {
                detail.outDB = output
            }
            for band in 0..<4 {
                if detail.inDB[band] > -99, detail.outDB[band] > -99 {
                    let reduction =
                        detail.outDB[band]
                        - detail.inDB[band]
                        - detail.eqGains[band]
                        - detail.staticOffset
                        - detail.bandInsertionLossDB[band]
                    detail.grDB[band] =
                        detail.grValid[band]
                        ? detail.grDB[band] + deltaAlpha * (reduction - detail.grDB[band])
                        : reduction
                    detail.grValid[band] = true
                } else {
                    detail.grValid[band] = false
                }
            }
        }

        func displayedDB(_ value: Float) -> Float? {
            value.isFinite && value > -99 ? value : nil
        }

        var rows: [LevelsRowSnapshot] = []
        rows.reserveCapacity(meterPoints.count)
        for (index, meter) in meterPoints.enumerated() {
            let state = displayStates[index]
            let meterType = index < meterTypes.count ? meterTypes[index] : ""
            let isDynamics = dynamicsNodeNames.contains(meterType)

            var changeKind: LevelsChangeKind = .delta
            var changeDB: Float?
            var gainReductionDB: Float?
            var gainReductionLeftDB: Float?
            var gainReductionRightDB: Float?

            if index == 0 {
                changeKind = .none
            } else if meterType == "auto_gain", let autoGain = autoGainUnits[index] {
                changeKind = .automaticGain
                changeDB = min(max(autoGain.currentGainDB, -99.9), 99.9)
            } else if isDynamics {
                changeKind = .gainReduction
                var reduction: Float?
                if meterType == "multiband_compressor" {
                    for detail in multibandDetails where detail.meterIndex == index {
                        let valid = zip(detail.grDB, detail.grValid)
                            .filter(\.1)
                            .map(\.0)
                        if let deepest = valid.min() {
                            reduction = reduction.map { min($0, deepest) } ?? deepest
                        }
                    }
                    gainReductionLeftDB = reduction
                    gainReductionRightDB = reduction
                } else if meterType == "true_multiband_compressor", let unit = trueMultibandUnits[index] {
                    let left = unit.bandGainReductionLeftDB
                    let right = unit.bandGainReductionRightDB
                    gainReductionLeftDB = left.min()
                    gainReductionRightDB = right.min()
                    reduction = zip(left, right).map { min($0, $1) }.min()
                } else if state.deltaValid {
                    reduction = state.deltaDB - (meterStaticGainDB[index] ?? 0)
                    gainReductionLeftDB = reduction
                    gainReductionRightDB = reduction
                }
                changeDB = reduction.map { min(max($0, -99.9), 99.9) }
                gainReductionDB = reduction
            } else if state.deltaValid {
                changeDB = min(max(state.deltaDB, -99.9), 99.9)
            }

            var bands: [LevelsBandSnapshot] = []
            for detail in multibandDetails where detail.meterIndex == index {
                let ranges = bandRangeLabels(crossovers: detail.crossovers)
                for band in 0..<4 {
                    let reduction = detail.grValid[band] ? detail.grDB[band] : nil
                    bands.append(
                        LevelsBandSnapshot(
                            label: "B\(band + 1)  \(ranges[band])",
                            inputDB: displayedDB(detail.inDB[band]),
                            thresholdDB: detail.thresholds[band],
                            thresholdWasClamped: detail.thresholdFlags[band],
                            gainReductionDB: reduction
                        )
                    )
                }
            }
            if let unit = trueMultibandUnits[index] {
                let ranges = bandRangeLabels(ranges: unit.currentBandRanges)
                let inputsL = unit.bandInputLevelsLeftDB
                let inputsR = unit.bandInputLevelsRightDB
                let reductionsL = unit.bandGainReductionLeftDB
                let reductionsR = unit.bandGainReductionRightDB
                let settings = unit.currentBandSettings
                let count =
                    [
                        ranges.count, inputsL.count, inputsR.count,
                        reductionsL.count, reductionsR.count, settings.count,
                    ].min() ?? 0
                for band in 0..<count {
                    let leftGR = reductionsL[band]
                    let rightGR = band == 0 ? leftGR : reductionsR[band]
                    bands.append(
                        LevelsBandSnapshot(
                            label: "B\(band + 1)  \(ranges[band])",
                            inputDB: displayedDB(max(inputsL[band], inputsR[band])),
                            inputLeftDB: displayedDB(inputsL[band]),
                            inputRightDB: displayedDB(band == 0 ? inputsL[band] : inputsR[band]),
                            thresholdDB: Float(settings[band].thresholdDB),
                            thresholdWasClamped: false,
                            gainReductionDB: min(leftGR, rightGR),
                            gainReductionLeftDB: leftGR,
                            gainReductionRightDB: rightGR
                        )
                    )
                }
            }

            rows.append(
                LevelsRowSnapshot(
                    name: meter.name,
                    stageID: index < meterStageIDs.count ? meterStageIDs[index] : nil,
                    rmsDB: displayedDB(state.rmsDB),
                    rmsLeftDB: displayedDB(state.rmsLeftDB),
                    rmsRightDB: displayedDB(state.rmsRightDB),
                    peakDB: displayedDB(state.peakHold.heldDB),
                    peakLeftDB: displayedDB(state.peakHoldLeft.heldDB),
                    peakRightDB: displayedDB(state.peakHoldRight.heldDB),
                    changeKind: changeKind,
                    changeDB: changeDB,
                    gainReductionDB: gainReductionDB,
                    gainReductionLeftDB: gainReductionLeftDB,
                    gainReductionRightDB: gainReductionRightDB,
                    clipCount: index == meterPoints.count - 1 ? meter.clipCount : nil,
                    bands: bands
                )
            )
        }

        var spectrumSnapshot: LevelsSpectrumSnapshot?
        let focusedIndex = focusedMeterIndex.load(ordering: .relaxed)
        if focusedIndex >= 0, let analyzer = spectrumAnalyzer, let focusedStageID {
            if spectrumWarmupTicksRemaining > 0 {
                spectrumWarmupTicksRemaining -= 1
            } else if let postRing = postSpectrumRing,
                let postBins = analyzer.magnitudeBins(from: postRing)
            {
                let preBins =
                    focusedIndex > 0
                    ? preSpectrumRing.flatMap { analyzer.magnitudeBins(from: $0) }
                    : nil
                spectrumSnapshot = LevelsSpectrumSnapshot(
                    stageID: focusedStageID,
                    preBinsDB: preBins,
                    postBinsDB: postBins,
                    binFrequencies: AudioFXSpectrumAnalyzer.displayBinFrequencies
                )
            }
        }

        var oscilloscopeSnapshot: LevelsOscilloscopeSnapshot?
        if let stereoRing = outputStereoRing {
            var left = [Float](repeating: 0, count: StereoTapRing.analysisFrameCount)
            var right = [Float](repeating: 0, count: StereoTapRing.analysisFrameCount)
            if stereoRing.copyLatest(left: &left, right: &right) {
                oscilloscopeSnapshot = LevelsOscilloscopeSnapshot(
                    left: left,
                    right: right,
                    sampleRate: tapSampleRate
                )
            }
        }

        let netChainDB: Float?
        if let first = displayStates.first,
            let last = displayStates.last,
            first.rmsDB > -99,
            last.rmsDB > -99
        {
            netChainDB = min(max(last.rmsDB - first.rmsDB, -99.9), 99.9)
        } else {
            netChainDB = nil
        }

        let sessionPeakLinear = meterPoints.map(\.sessionPeak).max() ?? 0
        let sessionPeakDB =
            sessionPeakLinear > 1e-10
            ? 20 * log10(sessionPeakLinear)
            : nil
        let clipCount = meterPoints.last?.clipCount ?? 0
        let bridge = ringBuffer?.diagnostics()

        levelsWindow?.publish(
            LevelsWindowSnapshot(
                rows: rows,
                netChainDB: netChainDB,
                sessionPeakDB: sessionPeakDB,
                clipCount: clipCount,
                bufferFillFrames: bridge?.availableFrames ?? 0,
                bufferTargetFrames: bridge?.targetFillFrames ?? 0,
                underrunFrames: bridge?.underrunFrames ?? 0,
                overrunFrames: bridge?.overrunFrames ?? 0,
                driftCorrectionFrames: bridge?.driftCorrectionFrames ?? 0,
                uptime: now.timeIntervalSince(monitorStart),
                focusedStageID: focusedStageID,
                spectrum: spectrumSnapshot,
                oscilloscope: oscilloscopeSnapshot,
                sidechainOffsetsByRoute: sidechainLastRouteOffsets.mapValues(Float.init),
                sidechainSourceValuesByRoute: sidechainSourceSnapshot(),
                sidechainTargetValues: sidechainTargetSnapshot()
            )
        )
    }

    /// Selects which stage's pre/post spectrum the snapshot timer publishes.
    /// An unknown or nil stage disables spectrum analysis entirely, so the
    /// audio taps pay nothing while no page displays it.
    @MainActor
    func setFocusedStage(_ stageID: String?) {
        focusedStageID = stageID
        let resolved = stageID.flatMap { meterIndexByStageID[$0] } ?? -1
        let previous = focusedMeterIndex.exchange(resolved, ordering: .relaxed)
        if previous != resolved {
            spectrumWarmupTicksRemaining = 2
        }
    }

    /// Re-derives display-side dynamics state (multiband thresholds, band EQ
    /// gains, static offsets, crossover meter filters, and dynamics static
    /// gains) after a live parameter apply so the GR display never uses stale
    /// values.
    @MainActor
    func refreshDynamicsMeterState(with updated: Config) {
        for detail in multibandDetails {
            guard let cfg = updated.effects[detail.instanceLabel],
                let node = effectNodes[detail.instanceLabel]
            else { continue }
            var thresholds: [Float] = []
            var thresholdFlags: [Bool] = []
            for n in 1...4 {
                let configured = cfg.parameters["threshold_\(n)"].map { Float($0) }
                let effective = effectiveParameterValue(node, named: "threshold \(n)") ?? configured ?? 0
                thresholds.append(effective)
                thresholdFlags.append(configured.map { abs($0 - effective) > 0.05 } ?? false)
            }
            detail.thresholds = thresholds
            detail.thresholdFlags = thresholdFlags
            detail.eqGains = (1...4).map { Float(cfg.parameters["eq_\($0)"] ?? 0) }
            detail.staticOffset = Float(
                (cfg.parameters["pre-gain"] ?? cfg.parameters["pre_gain"] ?? 0)
                    + (cfg.parameters["post-gain"] ?? cfg.parameters["post_gain"] ?? 0)
            )
            let crossovers = [
                cfg.parameters["crossover_1"] ?? 120.0,
                cfg.parameters["crossover_2"] ?? 900.0,
                cfg.parameters["crossover_3"] ?? 4000.0,
            ]
            if crossovers != detail.crossovers {
                detail.crossovers = crossovers
                detail.bandInsertionLossDB =
                    MultibandInsertionLoss
                    .bandAverageLossDB(crossovers: crossovers)
                    .map { Float($0) }
                detail.inMeter.reconfigure(crossovers: crossovers)
                detail.outMeter.reconfigure(crossovers: crossovers)
            }
        }
        for (meterIndex, label) in meterStaticGainInstances {
            guard let cfg = updated.effects[label] else { continue }
            let typeName = cfg.effectType ?? label
            if typeName == "peak_limiter" {
                meterStaticGainDB[meterIndex] = Float(cfg.parameters["pre-gain"] ?? cfg.parameters["pre_gain"] ?? 0)
            } else if typeName == "dynamics_processor" {
                meterStaticGainDB[meterIndex] = Float(cfg.parameters["master_gain"] ?? 0)
            }
        }
    }

    func bandRangeLabels(crossovers: [Double]) -> [String] {
        func formatFrequency(_ hertz: Double) -> String {
            if hertz >= 1_000 {
                let kilohertz = hertz / 1_000
                return kilohertz.truncatingRemainder(dividingBy: 1) == 0
                    ? String(format: "%.0fk", kilohertz)
                    : String(format: "%.1fk", kilohertz)
            }
            return String(format: "%.0f", hertz)
        }

        let c1 = formatFrequency(crossovers.count > 0 ? crossovers[0] : 120)
        let c2 = formatFrequency(crossovers.count > 1 ? crossovers[1] : 900)
        let c3 = formatFrequency(crossovers.count > 2 ? crossovers[2] : 4_000)
        return ["20–\(c1) Hz", "\(c1)–\(c2) Hz", "\(c2)–\(c3) Hz", "\(c3)–20k Hz"]
    }

    func bandRangeLabels(
        ranges: [(startHz: Double, endHz: Double)]
    ) -> [String] {
        func formatFrequency(_ hertz: Double) -> String {
            if hertz >= 1_000 {
                let kilohertz = hertz / 1_000
                return kilohertz.truncatingRemainder(dividingBy: 1) == 0
                    ? String(format: "%.0fk", kilohertz)
                    : String(format: "%.1fk", kilohertz)
            }
            return String(format: "%.0f", hertz)
        }
        return ranges.map {
            "\(formatFrequency($0.startHz))–\(formatFrequency($0.endHz)) Hz"
        }
    }
}
