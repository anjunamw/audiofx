import AVFAudio
import AppKit
import Foundation
import Testing

@testable import audiofx

@Suite("Parameter sideband integration", .serialized)
@MainActor
struct SidechainParameterIntegrationTests {
    @Test nonisolated func signedParameterRoutingChangesRenderedAudioAndRestoresIt() async throws {
        let config = try await Self.configuration()
        try Self.renderSidechainScenario(config: config)
    }

    private nonisolated static func renderSidechainScenario(config initialConfig: Config) throws {
        var config = initialConfig
        let route = Config.SidechainRoute(source: "width", target: "eq", parameter: "band_1_gain_db", amountPercent: 8, sourceMetric: "parameter:width_percent", inverted: true)
        config.sidechainRoutes = [route]
        StereoWidthAudioUnit.register()
        let pipeline = AudioPipeline(config: config, verbose: false)
        let width = try #require(try pipeline.makeEffectNode(name: "width"))
        let (equalizer, unit) = try pipeline.makeParametricEQNode(bands: config.eqBands, gainDB: 0)
        pipeline.mainEQUnit = unit
        let engine = pipeline.engine
        let player = AVAudioPlayerNode()
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let input = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48_000))
        input.frameLength = 48_000
        let samples = try #require(input.floatChannelData)
        for frame in 0..<48_000 {
            let value = Float(0.1 * sin(2 * Double.pi * 53 * Double(frame) / 48_000))
            samples[0][frame] = value
            samples[1][frame] = value
        }
        engine.attach(player)
        engine.connect(player, to: width, format: format)
        engine.connect(width, to: equalizer, format: format)
        engine.connect(equalizer, to: engine.mainMixerNode, format: format)
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 2_048)
        player.scheduleBuffer(input, at: nil, options: .loops, completionHandler: nil)
        try engine.start()
        defer { engine.stop() }
        player.play()
        let before = try Self.renderRMS(engine: engine, format: format)
        pipeline.sidechainSmoothedActivityDBByRoute[AudioFXSidechainRouting.routeKey(route)] = 150
        pipeline.updateSidechainRouting()
        let after = try Self.renderRMS(engine: engine, format: format)
        #expect(abs(20 * log10(after / before) + 12) < 0.2)
        #expect(config.eqBands[0].gainDB == 12)
        pipeline.config.sidechainRoutes = []
        pipeline.updateSidechainRouting()
        let restored = try Self.renderRMS(engine: engine, format: format)
        #expect(abs(20 * log10(restored / before)) < 0.2)
    }

    @Test func nonDecibelDestinationDisplaysTheAppliedValueWithoutChangingItsBase() throws {
        var config = try Self.configuration()
        let route = Config.SidechainRoute(source: "preamp", target: "width", parameter: "width_percent", amountPercent: 100, sourceMetric: "parameter:gain_db")
        config.sidechainRoutes = [route]
        let catalog = EffectCatalog.runtime()
        let model = AudioFXEditorModel(config: config, catalog: catalog)
        let descriptor = try #require(catalog.effect(typeID: "stereo_width"))
        let page = AudioFXEffectPageViewController(model: model, instanceID: "width", descriptor: descriptor)
        page.loadView()
        let snapshot = Self.snapshot(route: route, values: ["width|width_percent": 175.5])
        page.updateLiveMeters(snapshot)
        let control = try #require(page.parameterControls["width_percent"])
        let field = try #require(Self.views(in: control).compactMap { $0 as? NSTextField }.first { $0.isEditable })
        #expect(Double(field.stringValue) == 175.5)
        #expect(page.sidechainLabel.stringValue.contains("LIVE 175.5 %"))
        #expect(model.config.effects["width"]?.parameters["width_percent"] == 150)
        page.updateLiveMeters(Self.snapshot(route: route, values: [:]))
        #expect(page.sidechainLabel.stringValue.contains("unavailable"))
        #expect(!page.sidechainLabel.stringValue.contains("LIVE"))
    }

    @Test func allEQDestinationControlsUpdateTheGraphAndKeepSavedValues() throws {
        var config = try Self.configuration()
        config.sidechainRoutes = AudioFXSidechainEQParameter.allCases.map {
            Config.SidechainRoute(source: "width", target: "eq", parameter: AudioFXSidechainRouting.equalizerParameter(index: 0, parameter: $0), amountPercent: 100)
        }
        let model = AudioFXEditorModel(config: config, catalog: EffectCatalog.runtime())
        let page = AudioFXEQPageViewController(model: model)
        page.loadView()
        let snapshot = Self.snapshot(
            route: config.sidechainRoutes[0],
            values: [
                "eq|band_1_gain_db": -6, "eq|band_1_frequency": 250, "eq|band_1_bandwidth": 1.5, "eq|band_1_filter_type": 4,
            ])
        page.updateLiveMeters(snapshot)
        let graph = try #require(Self.views(in: page.view).compactMap { $0 as? AudioFXEQResponseGraphView }.first)
        #expect(graph.bands[0].gainDB == -6)
        #expect(graph.bands[0].frequency == 250)
        #expect(graph.bands[0].bandwidth == 1.5)
        #expect(graph.bands[0].filterType == "high_pass")
        #expect(model.config.eqBands == config.eqBands)
        let live = graph.bands[0]
        let edited = AudioFXEQGraphBand(filterType: live.filterType, frequency: live.frequency, gainDB: live.gainDB, bandwidth: 2)
        graph.onEditBand?(0, edited, .bandwidth)
        #expect(model.config.eqBands[0].frequency == config.eqBands[0].frequency)
        #expect(model.config.eqBands[0].gainDB == config.eqBands[0].gainDB)
        #expect(model.config.eqBands[0].bandwidth == 2)
    }

    @Test func coupledFrequencyTargetsStayOrderedAndRestoreTogether() throws {
        var config = try Self.configuration()
        config.effects = ["compressor": Config.EffectConfig(enabled: true, preGainDB: 0, effectType: "true_multiband_compressor", parameters: ["start_1": 20, "end_1": 200])]
        config.effectOrder = ["compressor"]
        TrueMultibandCompressorAudioUnit.register()
        let pipeline = AudioPipeline(config: config, verbose: false)
        let node = try #require(try pipeline.makeEffectNode(name: "compressor"))
        let start = try #require(pipeline.sidechainAUParameter(instanceID: "compressor", key: "start_1"))
        let end = try #require(pipeline.sidechainAUParameter(instanceID: "compressor", key: "end_1"))
        let startTarget = AudioFXSidechainTarget.effectParameter(instanceID: "compressor", parameterKey: "start_1")
        let endTarget = AudioFXSidechainTarget.effectParameter(instanceID: "compressor", parameterKey: "end_1")
        pipeline.sidechainParameterBaselines[startTarget] = 20
        pipeline.sidechainParameterBaselines[endTarget] = 200
        pipeline.applySidechainOffsets([startTarget: 980, endTarget: 1_800])
        #expect(start.value == 1_000 && end.value == 2_000)
        pipeline.applySidechainOffsets([startTarget: 3_980, endTarget: -100])
        #expect(start.value < end.value)
        pipeline.applySidechainOffsets([:])
        #expect(start.value == 20 && end.value == 200)
        #expect(node.auAudioUnit.parameterTree != nil)
    }

    @Test func tinyNonDecibelOffsetsReachNativeParameters() throws {
        let config = try Self.configuration()
        StereoWidthAudioUnit.register()
        let pipeline = AudioPipeline(config: config, verbose: false)
        _ = try #require(try pipeline.makeEffectNode(name: "width"))
        let parameter = try #require(pipeline.sidechainAUParameter(instanceID: "width", key: "speed"))
        let baseline = Double(parameter.value)
        let target = AudioFXSidechainTarget.effectParameter(instanceID: "width", parameterKey: "speed")
        pipeline.sidechainParameterBaselines[target] = baseline
        pipeline.applySidechainOffsets([target: 0.00001])
        #expect(abs(Double(parameter.value) - baseline - 0.00001) < 1e-8)
        pipeline.applySidechainOffsets([:])
        pipeline.sidechainParameterBaselines.removeValue(forKey: target)
        for _ in 0..<4 { pipeline.applySidechainOffsets([target: 0.00001]) }
        #expect(abs(Double(parameter.value) - baseline - 0.00001) < 1e-8)
        pipeline.applySidechainOffsets([:])
        #expect(Double(parameter.value) == baseline)
        pipeline.applySidechainOffsets([target: 0.00001])
        let removedNode = pipeline.effectNodes.removeValue(forKey: "width")
        let node = try #require(removedNode)
        pipeline.applySidechainOffsets([:])
        #expect(pipeline.sidechainActiveTargets.contains(target))
        pipeline.effectNodes["width"] = node
        pipeline.applySidechainOffsets([:])
        #expect(Double(parameter.value) == baseline)
        #expect(pipeline.sidechainActiveTargets.isEmpty)
    }

    @Test func aliasesForTheSameNativeTargetSumInsteadOfOverwriting() throws {
        var config = try Self.configuration()
        config.effects = ["delay": Config.EffectConfig(enabled: true, preGainDB: 0, effectType: "delay", parameters: ["dry_wet_mix": 50])]
        let pipeline = AudioPipeline(config: config, verbose: false)
        _ = try #require(try pipeline.makeEffectNode(name: "delay"))
        let canonical = AudioFXSidechainTarget.effectParameter(instanceID: "delay", parameterKey: "dry_wet_mix")
        let alias = AudioFXSidechainTarget.effectParameter(instanceID: "delay", parameterKey: "wet_dry_mix")
        pipeline.sidechainParameterBaselines[canonical] = 50
        pipeline.applySidechainOffsets([canonical: -10, alias: -20])
        #expect(pipeline.currentSidechainValue(for: canonical) == 20)
        #expect(pipeline.currentSidechainValue(for: alias) == 20)
        pipeline.applySidechainOffsets([:])
        #expect(pipeline.currentSidechainValue(for: canonical) == 50)
    }

    @Test func modulatedBandCountUpdatesVisibleTabsWithoutSavingIt() throws {
        var config = try Self.configuration()
        config.effects = ["compressor": Config.EffectConfig(enabled: true, preGainDB: 0, effectType: "true_multiband_compressor", parameters: ["band_count": 4])]
        config.effectOrder = ["preamp", "compressor"]
        let route = Config.SidechainRoute(source: "preamp", target: "compressor", parameter: "band_count", amountPercent: 100)
        config.sidechainRoutes = [route]
        let catalog = EffectCatalog.runtime()
        let descriptor = try #require(catalog.effect(typeID: "true_multiband_compressor"))
        let model = AudioFXEditorModel(config: config, catalog: catalog)
        let page = AudioFXEffectPageViewController(model: model, instanceID: "compressor", descriptor: descriptor)
        page.loadView()
        page.updateLiveMeters(Self.snapshot(route: route, values: ["compressor|band_count": 8]))
        #expect(page.trueMultibandTabButtons.filter { !$0.isHidden }.count == 8)
        page.updateLiveMeters(Self.snapshot(route: route, values: ["compressor|band_count": 2]))
        #expect(page.trueMultibandTabButtons.filter { !$0.isHidden }.count == 2)
        #expect(model.config.effects["compressor"]?.parameters["band_count"] == 4)
    }

    @Test func modeDependentParametersKeepTheirBindingAndResumeWhenAvailable() async throws {
        var config = try Self.configuration()
        let descriptor = try #require(EffectCatalog.runtime().effect(typeID: "nband_eq"))
        let filterKey = try #require(descriptor.parameter(at: 1_000)?.key)
        let gainKey = try #require(descriptor.parameter(at: 4_000)?.key)
        config.effects = ["nband": Config.EffectConfig(enabled: true, preGainDB: 0, effectType: "nband_eq", parameters: [:])]
        config.effectOrder = ["nband", "eq"]
        let route = Config.SidechainRoute(source: "nband", target: "eq", parameter: "band_1_gain_db", amountPercent: 100, sourceMetric: "parameter:\(gainKey)")
        config.sidechainRoutes = [route]
        let pipeline = AudioPipeline(config: config, verbose: false)
        _ = try #require(try pipeline.makeEffectNode(name: "nband"))
        let filter = try #require(pipeline.sidechainAUParameter(instanceID: "nband", key: filterKey))
        filter.value = 4
        try await Task.sleep(for: .milliseconds(5))
        #expect(pipeline.sidechainParameterBindings["nband"]?.addresses[gainKey] == 4_000)
        try pipeline.validateSidechainParameters(in: config)
        let available = pipeline.sidechainAUParameter(instanceID: "nband", key: gainKey) != nil
        #expect((pipeline.sidechainSourceSnapshot()[AudioFXSidechainRouting.routeKey(route)] != nil) == available)
        var invalid = config
        invalid.sidechainRoutes[0].sourceMetric = "parameter:missing_parameter"
        #expect(throws: AudioPipelineLiveUpdateError.self) { try pipeline.validateSidechainParameters(in: invalid) }
        let currentFilter = try #require(pipeline.sidechainAUParameter(instanceID: "nband", key: filterKey))
        currentFilter.value = 0
        try await Task.sleep(for: .milliseconds(5))
        #expect(pipeline.sidechainAUParameter(instanceID: "nband", key: gainKey) != nil)
        #expect(pipeline.sidechainSourceSnapshot()[AudioFXSidechainRouting.routeKey(route)] != nil)
    }

    private static func configuration() throws -> Config {
        var config = try TOMLParser.parse(contentsOf: "config.toml")
        config.device.sampleRate = 48_000
        config.preamp.gainDB = 0
        config.eqBands = [Config.EQBand(frequency: 53, gainDB: 12, bandwidth: 5.15, filterType: "parametric")]
        config.effects = ["width": Config.EffectConfig(enabled: true, preGainDB: 0, effectType: "stereo_width", parameters: ["width_percent": 150, "output_db": 0, "speed": 0.01])]
        config.effectOrder = ["width", "eq", "preamp"]
        config.sidechainRoutes = []
        return config
    }

    private static func snapshot(route: Config.SidechainRoute, values: [String: Double]) -> LevelsWindowSnapshot {
        LevelsWindowSnapshot(
            rows: [], netChainDB: nil, sessionPeakDB: nil, clipCount: 0, bufferFillFrames: 0, bufferTargetFrames: 0,
            underrunFrames: 0, overrunFrames: 0, driftCorrectionFrames: 0, uptime: 1,
            sidechainOffsetsByRoute: [AudioFXSidechainRouting.routeKey(route): 25.5], sidechainTargetValues: values
        )
    }

    private nonisolated static func renderRMS(engine: AVAudioEngine, format: AVAudioFormat) throws -> Double {
        let output = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 2_048))
        var energy = 0.0
        var count = 0
        for block in 0..<24 {
            #expect(try engine.renderOffline(2_048, to: output) == .success)
            if block >= 12 {
                let samples = try #require(output.floatChannelData)
                for frame in 0..<Int(output.frameLength) {
                    energy += Double(samples[0][frame]) * Double(samples[0][frame])
                    count += 1
                }
            }
        }
        return sqrt(energy / Double(count))
    }

    private static func views(in root: NSView) -> [NSView] {
        [root] + root.subviews.flatMap { views(in: $0) }
    }
}
