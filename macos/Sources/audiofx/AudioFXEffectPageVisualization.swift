import AppKit
import Foundation

@MainActor
extension AudioFXEffectPageViewController {
    @objc func enabledChanged() {
        guard !isSynchronizing else { return }
        model.setEffectEnabled(
            instanceID: instanceID,
            descriptor: descriptor,
            enabled: enabledSwitch.state == .on
        )
    }

    @objc func displayNameEdited() {
        guard !isSynchronizing else { return }
        model.setEffectDisplayName(instanceID: instanceID, name: nameField.stringValue)
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard !isSynchronizing, obj.object as? NSTextField === nameField else { return }
        displayNameEdited()
    }

    func makeLiveSignalSection() -> NSView {
        let container = NSView()
        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        container.addSubview(stack)
        stack.addArrangedSubview(makeSectionTitle("Live signal"))

        spectrumView.translatesAutoresizingMaskIntoConstraints = false
        spectrumView.heightAnchor.constraint(equalToConstant: 190).isActive = true
        stack.addArrangedSubview(spectrumView)
        spectrumView.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        if showsTransferCurve {
            let transfer = AudioFXTransferCurveView()
            transfer.translatesAutoresizingMaskIntoConstraints = false
            transfer.heightAnchor.constraint(equalToConstant: 260).isActive = true
            transferView = transfer
            stack.addArrangedSubview(transfer)
            transfer.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

            let bars = AudioFXGainReductionBarsView()
            bars.translatesAutoresizingMaskIntoConstraints = false
            gainReductionView = bars
            stack.addArrangedSubview(bars)
            bars.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            refreshGainReductionBars(row: nil)
        }

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            stack.topAnchor.constraint(equalTo: container.topAnchor),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        return container
    }

    func updateSidechainVisualization(_ snapshot: LevelsWindowSnapshot) {
        let effect = model.effectConfiguration(instanceID: instanceID, descriptor: descriptor)
        var liveEffect = effect
        let targets = Set(
            model.config.sidechainRoutes.compactMap(AudioFXSidechainRouting.target(for:))
                .filter {
                    switch $0 {
                    case .effectPreGain(let targetInstanceID):
                        return targetInstanceID == instanceID
                    case .effectParameter(let targetInstanceID, _):
                        return targetInstanceID == instanceID
                    case .preampGain, .equalizerBand, .equalizerParameter:
                        return false
                    }
                }
        )
        guard !targets.isEmpty else {
            liveSidechainEffect = nil
            sidechainLabel.isHidden = true
            return
        }
        let offsets = AudioFXSidechainRouting.appliedOffsets(
            routes: model.config.sidechainRoutes,
            offsetsByRoute: snapshot.sidechainOffsetsByRoute
        )
        var values: [String] = []

        let preGainTarget = AudioFXSidechainTarget.effectPreGain(instanceID)
        if targets.contains(preGainTarget),
            let live = snapshot.sidechainTargetValues?[preGainTarget.key]
                ?? AudioFXSidechainRouting.effectiveValue(
                    for: preGainTarget,
                    offsetDB: offsets[preGainTarget] ?? 0,
                    config: model.config,
                    catalog: model.catalog
                )
        {
            let offset = offsets[preGainTarget] ?? 0
            preGainControl.setValue(live)
            liveEffect.preGainDB = live
            values.append(
                String(
                    format: "SYNTHETIC PRE GAIN   %+.2f dB   •   BASE %+.2f dB   →   LIVE %+.2f dB",
                    offset,
                    effect.preGainDB,
                    live
                ))
        }

        for parameter in descriptor.parameters {
            guard
                let target = targets.first(where: { target in
                    guard case .effectParameter(_, let key) = target else { return false }
                    return descriptor.parameter(forConfigKey: key)?.key == parameter.key
                })
            else { continue }
            if targets.contains(target), let reported = snapshot.sidechainTargetValues, reported[target.key] == nil {
                parameterControls[parameter.key]?.setValue(resolvedValue(effect, parameter: parameter) ?? parameter.defaultValue)
                values.append("\(parameter.label): unavailable in the effect's current mode")
                continue
            }
            guard targets.contains(target),
                let base = AudioFXSidechainRouting.baseValue(for: target, config: model.config, catalog: model.catalog),
                let live = snapshot.sidechainTargetValues?[target.key]
                    ?? AudioFXSidechainRouting.effectiveValue(
                        for: target,
                        offsetDB: offsets[target] ?? 0,
                        config: model.config,
                        catalog: model.catalog
                    )
            else { continue }
            parameterControls[parameter.key]?.setValue(live)
            liveEffect.parameters[parameter.key] = live
            values.append(
                parameter.label.uppercased()
                    + "   \(AudioFXSidechainRouting.formattedValue(live - base, unit: parameter.unit, signed: true))"
                    + "   •   BASE \(AudioFXSidechainRouting.formattedValue(base, unit: parameter.unit))"
                    + "   →   LIVE \(AudioFXSidechainRouting.formattedValue(live, unit: parameter.unit))"
            )
        }

        liveSidechainEffect = liveEffect
        synchronizeStandardControls(with: liveEffect)
        synchronizeTrueMultibandTabs(with: liveEffect)
        refreshResponseOverlay(with: liveEffect)

        sidechainLabel.stringValue = values.joined(separator: "\n")
        sidechainLabel.textColor = offsets.values.contains { abs($0) >= 0.01 } ? AudioFXPalette.teal : AudioFXPalette.secondaryText
        sidechainLabel.isHidden = values.isEmpty
    }

    private struct StandardDynamicsRowKeys {
        let band: Int?
        let thresholdKey: String
        let headroomKey: String
        let makeupKey: String
        let sentinelGuarded: Bool
    }

    func makeStandardDynamicsSection() -> NSView? {
        guard descriptor.availabilityError == nil, let unit = translationUnit else { return nil }
        let rows: [StandardDynamicsRowKeys]
        switch descriptor.typeID {
        case "multiband_compressor":
            rows = (1...4).map { (band: Int) -> StandardDynamicsRowKeys in
                StandardDynamicsRowKeys(
                    band: band,
                    thresholdKey: "threshold_\(band)",
                    headroomKey: "headroom_\(band)",
                    makeupKey: "eq_\(band)",
                    sentinelGuarded: true
                )
            }
        case "dynamics_processor":
            rows = [
                StandardDynamicsRowKeys(
                    band: nil,
                    thresholdKey: "compression_threshold",
                    headroomKey: "headroom",
                    makeupKey: "master_gain",
                    sentinelGuarded: false
                )
            ]
        default:
            return nil
        }

        let container = NSView()
        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        container.addSubview(stack)
        stack.addArrangedSubview(makeSectionTitle("Standard compressor controls"))

        var builtAnyRow = false
        for row in rows {
            guard let thresholdNative = descriptor.parameter(forConfigKey: row.thresholdKey),
                let headroomNative = descriptor.parameter(forConfigKey: row.headroomKey),
                let makeupNative = descriptor.parameter(forConfigKey: row.makeupKey)
            else { continue }
            builtAnyRow = true
            if let band = row.band {
                let header = AudioFXControlStyle.label(
                    "Band \(band)",
                    font: .monospacedDigitSystemFont(ofSize: 11, weight: .bold),
                    color: standardBandColor(band - 1)
                )
                standardBandHeaders[band] = header
                stack.addArrangedSubview(header)
            }
            let controlsRow = NSStackView()
            controlsRow.orientation = .horizontal
            controlsRow.alignment = .top
            controlsRow.distribution = .fillEqually
            controlsRow.spacing = 12
            let threshold = standardThresholdControl(native: thresholdNative)
            let ratio = standardRatioControl(nativeHeadroom: headroomNative, unit: unit)
            let makeup = standardMakeupControl(native: makeupNative, sentinelGuarded: row.sentinelGuarded)
            standardControls["std:threshold:" + row.thresholdKey] = threshold
            standardControls["std:ratio:" + row.headroomKey] = ratio
            standardControls["std:makeup:" + row.makeupKey] = makeup
            controlsRow.addArrangedSubview(threshold)
            controlsRow.addArrangedSubview(ratio)
            controlsRow.addArrangedSubview(makeup)
            stack.addArrangedSubview(controlsRow)
            controlsRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        guard builtAnyRow else { return nil }

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            stack.topAnchor.constraint(equalTo: container.topAnchor),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        return container
    }

    func standardThresholdControl(native: EffectParameterDescriptor) -> AudioFXParameterControl {
        let display = EffectParameterDescriptor(
            key: native.key,
            label: "Threshold",
            auAddress: native.auAddress,
            valueKind: native.valueKind,
            minimumValue: native.minimumValue,
            maximumValue: native.maximumValue,
            defaultValue: native.defaultValue,
            unit: native.unit,
            displayScale: native.displayScale,
            choices: [],
            aliases: [],
            help: "Level where compression begins. Writes \(native.key).",
            isWritable: native.isWritable
        )
        let control = AudioFXParameterControl(descriptor: display, value: display.defaultValue)
        control.onChange = { [weak self] value in
            guard let self, !self.isSynchronizing else { return }
            self.model.setEffectParameter(
                instanceID: self.instanceID,
                descriptor: self.descriptor,
                parameter: native,
                value: value
            )
        }
        control.onValidationMessage = { [weak self] message in
            if let message { self?.model.setStatus(message, isError: true) }
        }
        return control
    }

    func standardRatioControl(
        nativeHeadroom: EffectParameterDescriptor,
        unit: DynamicsTranslationUnit
    ) -> AudioFXParameterControl {
        let defaultRatio = DynamicsTranslation.ratio(forHeadroomDB: nativeHeadroom.defaultValue, unit: unit)
        let display = EffectParameterDescriptor(
            key: "standard_ratio_" + nativeHeadroom.key,
            label: "Ratio",
            auAddress: nil,
            valueKind: .number,
            minimumValue: DynamicsTranslation.ratioMinimum,
            maximumValue: DynamicsTranslation.ratioMaximum,
            defaultValue: defaultRatio,
            unit: .ratio,
            displayScale: .logarithmic,
            choices: [],
            aliases: [],
            help: "Measured slope at \(Int(DynamicsTranslation.referenceOvershootDB)) dB over threshold. Writes \(nativeHeadroom.key).",
            isWritable: nativeHeadroom.isWritable
        )
        let control = AudioFXParameterControl(descriptor: display, value: defaultRatio)
        control.onChange = { [weak self] value in
            guard let self, !self.isSynchronizing else { return }
            let headroom = DynamicsTranslation.headroomDB(forRatio: value, unit: unit)
            self.model.setEffectParameter(
                instanceID: self.instanceID,
                descriptor: self.descriptor,
                parameter: nativeHeadroom,
                value: AudioFXParameterValueCodec.configurationValue(headroom, descriptor: nativeHeadroom)
            )
        }
        control.onValidationMessage = { [weak self] message in
            if let message { self?.model.setStatus(message, isError: true) }
        }
        return control
    }

    func standardMakeupControl(
        native: EffectParameterDescriptor,
        sentinelGuarded: Bool
    ) -> AudioFXParameterControl {
        let help =
            sentinelGuarded
            ? "Post-compression band trim. Writes \(native.key); exactly -1.0 dB is remapped to -0.99 (measured AU defect silences the band)."
            : "Post-compression output gain. Writes \(native.key)."
        let display = EffectParameterDescriptor(
            key: native.key,
            label: "Makeup Gain",
            auAddress: native.auAddress,
            valueKind: native.valueKind,
            minimumValue: native.minimumValue,
            maximumValue: native.maximumValue,
            defaultValue: native.defaultValue,
            unit: native.unit,
            displayScale: native.displayScale,
            choices: [],
            aliases: [],
            help: help,
            isWritable: native.isWritable
        )
        let control = AudioFXParameterControl(descriptor: display, value: display.defaultValue)
        control.onChange = { [weak self] value in
            guard let self, !self.isSynchronizing else { return }
            let safeValue = sentinelGuarded ? DynamicsTranslation.safeMultibandMakeupDB(value) : value
            self.model.setEffectParameter(
                instanceID: self.instanceID,
                descriptor: self.descriptor,
                parameter: native,
                value: safeValue
            )
        }
        control.onValidationMessage = { [weak self] message in
            if let message { self?.model.setStatus(message, isError: true) }
        }
        return control
    }

    func synchronizeStandardControls(with effect: Config.EffectConfig) {
        guard let unit = translationUnit else { return }
        for (key, control) in standardControls {
            if key.hasPrefix("std:ratio:") {
                let nativeKey = String(key.dropFirst("std:ratio:".count))
                guard let native = descriptor.parameter(forConfigKey: nativeKey) else { continue }
                let headroom = resolvedValue(effect, parameter: native) ?? native.defaultValue
                let ratio = DynamicsTranslation.ratio(forHeadroomDB: headroom, unit: unit)
                control.setValue((ratio * 100).rounded() / 100)
            } else if key.hasPrefix("std:makeup:") {
                let nativeKey = String(key.dropFirst("std:makeup:".count))
                guard let native = descriptor.parameter(forConfigKey: nativeKey) else { continue }
                control.setValue(resolvedValue(effect, parameter: native) ?? native.defaultValue)
            } else if key.hasPrefix("std:threshold:") {
                let nativeKey = String(key.dropFirst("std:threshold:".count))
                guard let native = descriptor.parameter(forConfigKey: nativeKey) else { continue }
                control.setValue(resolvedValue(effect, parameter: native) ?? native.defaultValue)
            }
        }
        if descriptor.typeID == "multiband_compressor" {
            for (band, header) in standardBandHeaders {
                header.stringValue = "Band \(band) · \(bandRangeText(effect, band: band))"
            }
        }
    }

    func rebuildTransferCurves() {
        guard let transferView else { return }
        let effect = liveSidechainEffect ?? model.effectConfiguration(instanceID: instanceID, descriptor: descriptor)
        var bands: [AudioFXTransferCurveBandModel] = []
        switch descriptor.typeID {
        case "multiband_compressor":
            let preGain = resolvedParameterValue(effect, keys: ["pre_gain"]) ?? 0
            let postGain = resolvedParameterValue(effect, keys: ["post_gain"]) ?? 0
            for band in 1...4 {
                let threshold = resolvedParameterValue(effect, keys: ["threshold_\(band)"]) ?? 0
                let headroom = resolvedParameterValue(effect, keys: ["headroom_\(band)"]) ?? 40
                let bandEQ = resolvedParameterValue(effect, keys: ["eq_\(band)"]) ?? 0
                let operating = latestOperatingPoints.count == 4 ? latestOperatingPoints[band - 1] : (nil, nil)
                bands.append(
                    AudioFXTransferCurveBandModel(
                        label: "Band \(band)",
                        color: standardBandColor(band - 1),
                        shape: .measured(
                            unit: .multibandCompressor,
                            thresholdDB: threshold - preGain,
                            headroomDB: headroom,
                            makeupDB: preGain + postGain + bandEQ
                        ),
                        operatingInputDB: operating.0,
                        operatingGainReductionDB: operating.1
                    ))
            }
        case "true_multiband_compressor":
            let knee = resolvedParameterValue(effect, keys: ["knee"]) ?? 6
            let outputGain = resolvedParameterValue(effect, keys: ["output_gain"]) ?? 0
            let bandCount = min(
                max(Int((resolvedParameterValue(effect, keys: ["band_count"]) ?? 4).rounded()), 1),
                TrueMultibandCompressorAudioUnit.maximumBandCount
            )
            for band in 1...bandCount {
                let threshold = resolvedParameterValue(effect, keys: ["threshold_\(band)"]) ?? -24
                let ratio = resolvedParameterValue(effect, keys: ["ratio_\(band)"]) ?? 2
                let makeup = resolvedParameterValue(effect, keys: ["makeup_\(band)"]) ?? 0
                let operating =
                    latestOperatingPoints.indices.contains(band - 1)
                    ? latestOperatingPoints[band - 1]
                    : (nil, nil)
                bands.append(
                    AudioFXTransferCurveBandModel(
                        label: "Band \(band)",
                        color: standardBandColor(band - 1),
                        shape: .standardKnee(
                            thresholdDB: threshold,
                            ratio: ratio,
                            kneeDB: knee,
                            makeupDB: makeup + outputGain
                        ),
                        operatingInputDB: operating.0,
                        operatingGainReductionDB: operating.1
                    ))
            }
        case "dynamics_processor":
            let threshold = resolvedParameterValue(effect, keys: ["compression_threshold"]) ?? -35
            let headroom = resolvedParameterValue(effect, keys: ["headroom"]) ?? 30
            let makeup = resolvedParameterValue(effect, keys: ["master_gain"]) ?? 0
            let operating = latestOperatingPoints.first ?? (nil, nil)
            bands.append(
                AudioFXTransferCurveBandModel(
                    label: "Compressor",
                    color: AudioFXPalette.teal,
                    shape: .measured(
                        unit: .dynamicsProcessor,
                        thresholdDB: threshold,
                        headroomDB: headroom,
                        makeupDB: makeup
                    ),
                    operatingInputDB: operating.0,
                    operatingGainReductionDB: operating.1
                ))
        case "peak_limiter":
            let drive = resolvedParameterValue(effect, keys: ["pre_gain"]) ?? 0
            let operating = latestOperatingPoints.first ?? (nil, nil)
            bands.append(
                AudioFXTransferCurveBandModel(
                    label: "Limiter",
                    color: AudioFXPalette.coral,
                    shape: .brickwall(driveDB: drive),
                    operatingInputDB: operating.0,
                    operatingGainReductionDB: operating.1
                ))
        default:
            break
        }
        transferView.bands = bands
    }

    func refreshGainReductionBars(row: LevelsRowSnapshot?) {
        guard let gainReductionView else { return }
        if usesBandMeters {
            if let row, !row.bands.isEmpty {
                gainReductionView.entries = row.bands.enumerated().map { index, band in
                    AudioFXGainReductionEntry(
                        label: band.label,
                        color: standardBandColor(index),
                        gainReductionDB: band.gainReductionDB,
                        gainReductionLeftDB: band.gainReductionLeftDB,
                        gainReductionRightDB: band.gainReductionRightDB,
                        detail: String(format: "THR %+.1f dB", band.thresholdDB)
                            + (band.thresholdWasClamped ? " (clamped)" : "")
                    )
                }
            } else {
                let effect = model.effectConfiguration(instanceID: instanceID, descriptor: descriptor)
                let count =
                    descriptor.typeID == "true_multiband_compressor"
                    ? min(
                        max(
                            Int(
                                (effect.parameters["band_count"]
                                    ?? descriptor.parameter(forConfigKey: "band_count")?.defaultValue
                                    ?? 4).rounded()), 1),
                        TrueMultibandCompressorAudioUnit.maximumBandCount
                    )
                    : 4
                gainReductionView.entries = (1...count).map { band in
                    AudioFXGainReductionEntry(
                        label: "B\(band)",
                        color: standardBandColor(band - 1),
                        gainReductionDB: nil,
                        detail: nil
                    )
                }
            }
        } else {
            gainReductionView.entries = [
                AudioFXGainReductionEntry(
                    label: "Gain Reduction",
                    color: AudioFXPalette.yellow,
                    gainReductionDB: row?.gainReductionDB,
                    gainReductionLeftDB: row?.gainReductionLeftDB,
                    gainReductionRightDB: row?.gainReductionRightDB,
                    detail: nil
                )
            ]
        }
    }

    func refreshResponseOverlay(with effect: Config.EffectConfig) {
        let overlayModel: (filterType: String, frequency: Double, gainDB: Double, bandwidth: Double)?
        switch descriptor.typeID {
        case "high_pass":
            overlayModel = (
                "resonant_high_pass",
                resolvedParameterValue(effect, keys: ["cutoff_frequency"]) ?? 6_900,
                0,
                AudioFXBiquadResponse.bandwidthOctaves(
                    forResonanceDB: resolvedParameterValue(effect, keys: ["resonance"]) ?? 0
                )
            )
        case "low_pass":
            overlayModel = (
                "resonant_low_pass",
                resolvedParameterValue(effect, keys: ["cutoff_frequency"]) ?? 6_900,
                0,
                AudioFXBiquadResponse.bandwidthOctaves(
                    forResonanceDB: resolvedParameterValue(effect, keys: ["resonance"]) ?? 0
                )
            )
        case "band_pass_filter":
            overlayModel = (
                "band_pass",
                resolvedParameterValue(effect, keys: ["center_frequency"]) ?? 5_000,
                0,
                min(max((resolvedParameterValue(effect, keys: ["bandwidth"]) ?? 600) / 1_200, 0.05), 10)
            )
        case "high_shelf_filter":
            overlayModel = (
                "high_shelf",
                resolvedParameterValue(effect, keys: ["cut_off_frequency", "cutoff_frequency"]) ?? 10_000,
                resolvedParameterValue(effect, keys: ["gain"]) ?? 0,
                1
            )
        case "low_shelf_filter":
            overlayModel = (
                "low_shelf",
                resolvedParameterValue(effect, keys: ["cutoff_frequency", "cut_off_frequency"]) ?? 80,
                resolvedParameterValue(effect, keys: ["gain"]) ?? 0,
                1
            )
        case "parametric_eq":
            overlayModel = (
                "parametric",
                resolvedParameterValue(effect, keys: ["center_freq", "center_frequency"]) ?? 2_000,
                resolvedParameterValue(effect, keys: ["gain"]) ?? 0,
                AudioFXBiquadResponse.bandwidthOctaves(
                    forQ: resolvedParameterValue(effect, keys: ["q", "q_factor"]) ?? 1
                )
            )
        default:
            overlayModel = nil
        }
        guard let overlayModel else {
            spectrumView.responseOverlay = nil
            return
        }
        let sampleRate = model.config.device.sampleRate
        let sampleCount = 160
        let logMinimum = log10(20.0)
        let logMaximum = log10(20_000.0)
        spectrumView.responseOverlay = (0...sampleCount).map { index in
            let t = Double(index) / Double(sampleCount)
            let frequency = pow(10, logMinimum + (logMaximum - logMinimum) * t)
            let db = AudioFXBiquadResponse.magnitudeDB(
                filterType: overlayModel.filterType,
                frequency: overlayModel.frequency,
                gainDB: overlayModel.gainDB,
                bandwidth: overlayModel.bandwidth,
                at: frequency,
                sampleRate: sampleRate
            )
            return (frequency, db)
        }
    }

    /// Resolves a configured value for a catalog parameter, honoring TOML
    /// alias spellings (for example `pre-gain` for `pre_gain`) by matching
    /// through the descriptor's Audio Unit address.
    func resolvedValue(_ effect: Config.EffectConfig, parameter: EffectParameterDescriptor) -> Double? {
        if let direct = effect.parameters[parameter.key] { return direct }
        for (key, value) in effect.parameters {
            guard let matched = descriptor.parameter(forConfigKey: key) else { continue }
            if let address = parameter.auAddress, matched.auAddress == address { return value }
        }
        return nil
    }

    func resolvedParameterValue(_ effect: Config.EffectConfig, keys: [String]) -> Double? {
        for key in keys {
            guard let native = descriptor.parameter(forConfigKey: key) else { continue }
            return resolvedValue(effect, parameter: native) ?? native.defaultValue
        }
        return nil
    }

    func bandRangeText(_ effect: Config.EffectConfig, band: Int) -> String {
        func formatted(_ hertz: Double) -> String {
            hertz >= 1_000
                ? String(format: "%.1fk", hertz / 1_000)
                : String(format: "%.0f", hertz)
        }
        let c1 = resolvedParameterValue(effect, keys: ["crossover_1"]) ?? 120
        let c2 = resolvedParameterValue(effect, keys: ["crossover_2"]) ?? 900
        let c3 = resolvedParameterValue(effect, keys: ["crossover_3"]) ?? 4_000
        switch band {
        case 1: return "20–\(formatted(c1)) Hz"
        case 2: return "\(formatted(c1))–\(formatted(c2)) Hz"
        case 3: return "\(formatted(c2))–\(formatted(c3)) Hz"
        default: return "\(formatted(c3))–20k Hz"
        }
    }

    func standardBandColor(_ index: Int) -> NSColor {
        AudioFXPalette.bandColor(index)
    }

}
