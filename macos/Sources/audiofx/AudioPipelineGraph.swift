import AVFAudio
import Foundation

extension AudioPipeline {
    // MARK: - Private: Build effect chain
    func buildChain() throws {
        var nodes: [AVAudioNode] = []
        for entry in config.effectOrder {
            switch entry {
            case preampNodeName:
                let (preamp, unit) = try makeParametricEQNode(bands: [], gainDB: config.preamp.gainDB)
                preampNode = preamp
                preampEQUnit = unit
                nodeTypes[ObjectIdentifier(preamp)] = "preamp"
                nodes.append(preamp)
                if isVerbose || enableMonitor {
                    print("[audiofx] Preamp: \(config.preamp.gainDB) dB")
                }
            case eqNodeName:
                guard !config.eqBands.isEmpty else { continue }
                let (eq, unit) = try makeParametricEQNode(bands: config.eqBands, gainDB: 0)
                mainEQNode = eq
                mainEQUnit = unit
                nodeTypes[ObjectIdentifier(eq)] = "eq"
                nodes.append(eq)
                if isVerbose || enableMonitor {
                    print("[audiofx] EQ: \(config.eqBands.count) bands")
                    for (i, band) in config.eqBands.enumerated() {
                        print("[audiofx]   Band \(i): \(band.frequency) Hz, \(band.gainDB) dB, Q=\(band.bandwidth)")
                    }
                }
            default:
                if let node = try makeEffectNode(name: entry) {
                    if let cfg = config.effects[entry],
                        AudioFXSidechainRouting.requiresSyntheticPreGain(instanceID: entry, config: config)
                    {
                        let (preGain, unit) = try makeParametricEQNode(bands: [], gainDB: cfg.preGainDB)
                        effectPreGainNodes[entry] = preGain
                        effectPreGainUnits[entry] = unit
                        nodeLabels[ObjectIdentifier(preGain)] = "\(entry) pre-gain"
                        nodeTypes[ObjectIdentifier(preGain)] = "pre_gain"
                        nodes.append(preGain)
                        if isVerbose || enableMonitor {
                            print("[audiofx] \(entry) pre-gain: \(cfg.preGainDB) dB")
                        }
                    }
                    nodes.append(node)
                }
            }
        }
        attachedNodes = nodes
        for case let unit as AVAudioUnit in nodes {
            unit.auAudioUnit.maximumFramesToRender = maximumInputSliceFrames
        }
        let inputNode = engine.inputNode
        let inputFormat = inputNode.inputFormat(forBus: 0)
        let stereoFormat = AVAudioFormat(standardFormatWithSampleRate: config.device.sampleRate, channels: 2)
        let connectFormat = inputFormat.channelCount > 0 ? inputFormat : stereoFormat
        let connectedRate = connectFormat?.sampleRate ?? 0
        tapSampleRate = connectedRate > 0 ? connectedRate : config.device.sampleRate
        if isVerbose || enableMonitor {
            print("[audiofx] Connect format: \(String(describing: connectFormat))")
        }
        guard let rb = ringBuffer else {
            throw PipelineError.audioUnitNotAvailable("ring buffer not created")
        }

        let outputMeter =
            enableMonitor
            ? MeterPoint(name: "output → \(config.device.outputDevice)")
            : nil
        let spectrumRings: (pre: SpectrumTapRing, post: SpectrumTapRing)? =
            enableMonitor
            ? (
                SpectrumTapRing(sampleRate: config.device.sampleRate),
                SpectrumTapRing(sampleRate: config.device.sampleRate)
            )
            : nil
        preSpectrumRing = spectrumRings?.pre
        postSpectrumRing = spectrumRings?.post
        let stereoRing = enableMonitor ? StereoTapRing() : nil
        outputStereoRing = stereoRing
        if enableMonitor {
            spectrumAnalyzer = AudioFXSpectrumAnalyzer()
        }
        let outputMeterIndex = nodes.count + 1

        // AVAudioEngine taps are delivered through AVFAudio's shared
        // RealtimeMessenger service queue. Using one as the FIFO producer made
        // physical output deadlines compete with every visual meter callback.
        // AVAudioSinkNode invokes this block on the input audio I/O thread, so
        // the only work between the processed graph and the lock-free bridge is
        // a bulk copy plus (in monitor mode) one vectorized output measurement.
        let sinkNode = AVAudioSinkNode { [weak self] _, frameCount, inputData in
            rb.write(from: inputData, frames: Int(frameCount))
            if let self, self.meteringEnabled.load(ordering: .relaxed) {
                outputMeter?.update(bufferList: inputData, frames: Int(frameCount))
                if let spectrumRings,
                    self.focusedMeterIndex.load(ordering: .relaxed) == outputMeterIndex
                {
                    spectrumRings.post.append(bufferList: inputData, frames: Int(frameCount))
                }
                stereoRing?.append(bufferList: inputData, frames: Int(frameCount))
            }
            return noErr
        }
        engine.attach(sinkNode)
        bridgeSinkNode = sinkNode

        if nodes.isEmpty {
            engine.connect(inputNode, to: sinkNode, format: connectFormat)
        } else {
            engine.connect(inputNode, to: nodes[0], format: connectFormat)
            for i in 0..<nodes.count - 1 {
                engine.connect(nodes[i], to: nodes[i + 1], format: connectFormat)
            }
            engine.connect(nodes[nodes.count - 1], to: sinkNode, format: connectFormat)
        }

        let sidechainMeteringActive = !config.sidechainRoutes.isEmpty
        if enableMonitor || sidechainMeteringActive {
            let outputMeterTypes = outputMeter == nil ? [] : ["output"]
            meterTypes = ["input"] + nodes.map { nodeTypes[ObjectIdentifier($0)] ?? "node" } + outputMeterTypes
            meterStageIDs =
                ["input"]
                + nodes.map { node in
                    let id = ObjectIdentifier(node)
                    if nodeTypes[id] == "pre_gain" {
                        if let entry = effectPreGainNodes.first(where: { $0.value === node })?.key {
                            return "pregain:" + entry
                        }
                        return "pregain"
                    }
                    if let label = nodeLabels[id] { return label }
                    return nodeTypes[id] ?? "node"
                } + (outputMeter == nil ? [] : ["output"])
            meterIndexByStageID = Dictionary(
                meterStageIDs.enumerated().map { ($0.element, $0.offset) },
                uniquingKeysWith: { first, _ in first }
            )
            multibandDetails = []
            autoGainUnits = [:]
            for (i, node) in nodes.enumerated() {
                let id = ObjectIdentifier(node)
                let meterIndex = i + 1
                if nodeTypes[id] == "multiband_compressor", let label = nodeLabels[id], let cfg = config.effects[label] {
                    let crossovers = [
                        cfg.parameters["crossover_1"] ?? 120.0,
                        cfg.parameters["crossover_2"] ?? 900.0,
                        cfg.parameters["crossover_3"] ?? 4000.0,
                    ]
                    var thresholds: [Float] = []
                    var thresholdFlags: [Bool] = []
                    for n in 1...4 {
                        let configured = cfg.parameters["threshold_\(n)"].map { Float($0) }
                        let effective = effectiveParameterValue(node, named: "threshold \(n)") ?? configured ?? 0
                        thresholds.append(effective)
                        thresholdFlags.append(configured.map { abs($0 - effective) > 0.05 } ?? false)
                    }
                    let eqGains = (1...4).map { Float(cfg.parameters["eq_\($0)"] ?? 0) }
                    let staticOffset = Float(
                        (cfg.parameters["pre-gain"] ?? cfg.parameters["pre_gain"] ?? 0)
                            + (cfg.parameters["post-gain"] ?? cfg.parameters["post_gain"] ?? 0)
                    )
                    multibandDetails.append(
                        MultibandDetail(
                            meterIndex: meterIndex,
                            instanceLabel: label,
                            crossovers: crossovers,
                            thresholds: thresholds,
                            thresholdFlags: thresholdFlags,
                            eqGains: eqGains,
                            staticOffset: staticOffset,
                            sampleRate: config.device.sampleRate
                        ))
                }
                if nodeTypes[id] == "auto_gain", let effect = node as? AVAudioUnitEffect,
                    let agUnit = effect.auAudioUnit as? AutoGainAudioUnit
                {
                    autoGainUnits[meterIndex] = agUnit
                    if let label = nodeLabels[id] {
                        sidechainAutoGainUnits[label] = agUnit
                    }
                }
                if nodeTypes[id] == "true_multiband_compressor", let effect = node as? AVAudioUnitEffect,
                    let trueUnit = effect.auAudioUnit as? TrueMultibandCompressorAudioUnit
                {
                    trueMultibandUnits[meterIndex] = trueUnit
                }
                // Static gain baked into a dynamics node's measured stage
                // delta; subtracted so the GR cell reads dynamic reduction.
                if let label = nodeLabels[id], let cfg = config.effects[label] {
                    if nodeTypes[id] == "peak_limiter" {
                        meterStaticGainDB[meterIndex] = Float(cfg.parameters["pre-gain"] ?? cfg.parameters["pre_gain"] ?? 0)
                        meterStaticGainInstances[meterIndex] = label
                    } else if nodeTypes[id] == "dynamics_processor" {
                        meterStaticGainDB[meterIndex] = Float(cfg.parameters["master_gain"] ?? 0)
                        meterStaticGainInstances[meterIndex] = label
                    }
                }
            }
            // A multiband node's input signal is the tap of the element before
            // it (meter index - 1, where 0 is the input tap); its output signal
            // is its own tap. Both feed matched band-split meters.
            var inFeeds: [Int: [BandSplitMeter]] = [:]
            var outFeeds: [Int: [BandSplitMeter]] = [:]
            for detail in multibandDetails {
                inFeeds[detail.meterIndex - 1, default: []].append(detail.inMeter)
                outFeeds[detail.meterIndex, default: []].append(detail.outMeter)
            }
            // Input metering — observe raw audio from the capture device
            let inputMeter = MeterPoint(name: "input")
            meterPoints.append(inputMeter)
            let inputFeeds = inFeeds[0] ?? []
            inputNode.installTap(onBus: 0, bufferSize: effectiveInputBufferFrames, format: connectFormat) { [weak self] buffer, _ in
                guard let self else { return }
                let visualMeteringActive = self.meteringEnabled.load(ordering: .relaxed)
                guard visualMeteringActive || sidechainMeteringActive else { return }
                inputMeter.update(buffer: buffer)
                for feed in inputFeeds {
                    feed.process(buffer: buffer)
                }
                guard visualMeteringActive else { return }
                if let spectrumRings {
                    let focused = self.focusedMeterIndex.load(ordering: .relaxed)
                    if focused == 0 {
                        spectrumRings.post.append(buffer: buffer)
                    } else if focused == 1 {
                        spectrumRings.pre.append(buffer: buffer)
                    }
                }
            }
            tappedNodes.append(inputNode)
            // Per-node metering — observe output of each processing node
            for (i, node) in nodes.enumerated() {
                let meter = MeterPoint(name: self.nodeName(node))
                meterPoints.append(meter)
                let feeds = (inFeeds[i + 1] ?? []) + (outFeeds[i + 1] ?? [])
                let stageIndex = i + 1
                node.installTap(onBus: 0, bufferSize: effectiveInputBufferFrames, format: connectFormat) { [weak self] buffer, _ in
                    guard let self else { return }
                    let visualMeteringActive = self.meteringEnabled.load(ordering: .relaxed)
                    guard visualMeteringActive || sidechainMeteringActive else { return }
                    meter.update(buffer: buffer)
                    for feed in feeds {
                        feed.process(buffer: buffer)
                    }
                    guard visualMeteringActive else { return }
                    if let spectrumRings {
                        let focused = self.focusedMeterIndex.load(ordering: .relaxed)
                        if focused == stageIndex {
                            spectrumRings.post.append(buffer: buffer)
                        } else if focused == stageIndex + 1 {
                            spectrumRings.pre.append(buffer: buffer)
                        }
                    }
                }
                tappedNodes.append(node)
            }
            if let outputMeter {
                meterPoints.append(outputMeter)
            }
        }

        if isVerbose || enableMonitor {
            let stages =
                ["input"]
                + nodes.map { self.nodeName($0) }
                + ["real-time sink", "\(config.device.outputDevice) (HAL output)"]
            print("[audiofx] Chain: " + stages.joined(separator: " → "))
        }
    }
}
