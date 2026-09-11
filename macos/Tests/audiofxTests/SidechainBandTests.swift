import AVFAudio
import AppKit
import Foundation
import Testing

@testable import audiofx

@Suite("Per-band sidechains and multiplied sends", .serialized)
@MainActor
struct SidechainBandTests {
    private static func configuration() throws -> Config {
        try TOMLParser.parse(
            source: """
                [device]
                input = "Input"
                output = "Output"
                [preamp]
                gain_db = 0
                [effects.true_multiband_compressor]
                enabled = true
                band_count = 8
                [[eq.band]]
                frequency = 53
                gain_db = 24
                bandwidth = 5.15
                [order]
                1 = "true_multiband_compressor"
                2 = "eq"
                [[sidechain]]
                source = "true_multiband_compressor"
                source_metric = "band_1_gain_reduction_db"
                target = "eq"
                parameter = "band_1_gain_db"
                amount_percent = 200
                """)
    }

    @Test func allEightBandsAreSelectableAndTypeChecked() throws {
        var config = try Self.configuration()
        let options = AudioFXSidechainRouting.sourceMetricOptions(sourceID: "true_multiband_compressor", config: config)
        for index in 0..<8 {
            let metric = AudioFXSidechainSourceMetric.bandGainReductionDB(index)
            #expect(options.contains { $0.id == metric.rawValue && $0.label == "Band \(index + 1) Gain Reduction" })
            #expect(AudioFXSidechainSourceMetric(rawValue: metric.rawValue) == metric)
        }
        #expect(AudioFXSidechainSourceMetric(rawValue: "band_9_gain_reduction_db") == nil)
        #expect(AudioFXSidechainSourceMetric(rawValue: "band_0_gain_reduction_db") == nil)
        config.effects["apple"] = Config.EffectConfig(enabled: true, preGainDB: 0, effectType: "multiband_compressor", parameters: [:])
        #expect(AudioFXSidechainRouting.sourceMetricIsAvailable("band_4_gain_reduction_db", sourceID: "apple", effects: config.effects))
        #expect(!AudioFXSidechainRouting.sourceMetricIsAvailable("band_5_gain_reduction_db", sourceID: "apple", effects: config.effects))
        #expect(!AudioFXSidechainRouting.sourceMetricIsAvailable("band_1_gain_reduction_db", sourceID: "stereo_width", effects: config.effects))
    }

    @Test func differentBandRoutesDisplayTheirOwnReduction() throws {
        var config = try Self.configuration()
        var second = config.sidechainRoutes[0]
        second.sourceMetric = "band_8_gain_reduction_db"
        config.sidechainRoutes.append(second)
        let catalog = EffectCatalog.runtime()
        let model = AudioFXEditorModel(config: config, catalog: catalog)
        let page = AudioFXSidechainPageViewController(model: model, catalog: catalog)
        page.loadView()
        let row = LevelsRowSnapshot(
            name: "True Multiband", stageID: "true_multiband_compressor", rmsDB: -20, peakDB: -10,
            changeKind: .gainReduction, changeDB: -30,
            bands: (0..<8).map {
                LevelsBandSnapshot(label: "Band \($0 + 1)", inputDB: -10, thresholdDB: -20, thresholdWasClamped: false, gainReductionDB: -Float($0 + 1))
            }
        )
        page.updateLiveMeters(
            LevelsWindowSnapshot(
                rows: [row], netChainDB: nil, sessionPeakDB: nil, clipCount: 0,
                bufferFillFrames: 0, bufferTargetFrames: 0, underrunFrames: 0, overrunFrames: 0, driftCorrectionFrames: 0, uptime: 1
            ))
        let labels = Self.views(in: page.view).compactMap { ($0 as? NSTextField)?.stringValue }
        #expect(labels.contains { $0.contains("SOURCE -1.00 dB") && $0.contains("SEND -2.00 dB") })
        #expect(labels.contains { $0.contains("SOURCE -8.00 dB") && $0.contains("SEND -16.00 dB") })
        #expect(labels.contains("2× = 200%"))
        let popup = try #require(
            Self.views(in: page.view).compactMap { $0 as? NSPopUpButton }.first {
                $0.itemTitles.contains("Band 8 Gain Reduction")
            })
        popup.selectItem(withTitle: "Band 7 Gain Reduction")
        #expect(popup.sendAction(popup.action, to: popup.target))
        #expect(model.config.sidechainRoutes[0].sourceMetric == "band_7_gain_reduction_db")
    }

    @Test(arguments: [0.0, 0.01, 0.5, 1.0, 2.0, 40.0])
    func multiplierScalesTheControlSignal(_ multiplier: Double) throws {
        var config = try Self.configuration()
        config.sidechainRoutes[0].amountMultiplier = multiplier
        let offsets = AudioFXSidechainRouting.offsets(routes: config.sidechainRoutes, activityDBBySource: ["true_multiband_compressor": -2])
        let offset = try #require(offsets[.equalizerBand(0)])
        #expect(abs(offset - -2 * multiplier) < 1e-9)
        #expect(AudioFXSidechainRouting.effectiveValue(for: .equalizerBand(0), offsetDB: offset, config: config) == max(24 + offset, -24))
        #expect(ConfigurationValidator.validate(config, catalog: EffectCatalog.runtime()).isEmpty)
    }

    @Test(arguments: [-1.0, 0.005, 40.001, Double.nan, Double.infinity])
    func invalidMultiplierIsRejected(_ multiplier: Double) throws {
        var config = try Self.configuration()
        config.sidechainRoutes[0].amountMultiplier = multiplier
        #expect(ConfigurationValidator.validate(config).contains { $0.code == "sidechain_amount" })
        #expect(AudioFXSidechainRouting.offsets(routes: config.sidechainRoutes, activityDBBySource: ["true_multiband_compressor": -4]).isEmpty)
    }

    @Test func multiplierEditorRejectsInvalidTextBeforeWriting() throws {
        let config = try Self.configuration()
        let catalog = EffectCatalog.runtime()
        let model = AudioFXEditorModel(config: config, catalog: catalog)
        let page = AudioFXSidechainPageViewController(model: model, catalog: catalog)
        page.loadView()
        let control = try #require(Self.views(in: page.view).compactMap { $0 as? AudioFXParameterControl }.first { $0.descriptor.key == "amount_multiplier" })
        let field = try #require(Self.views(in: control).compactMap { $0 as? NSTextField }.first { $0.isEditable })
        for invalid in ["0.005", "40.01", "nan", "-1"] {
            field.stringValue = invalid
            control.controlTextDidEndEditing(Notification(name: NSControl.textDidEndEditingNotification, object: field))
            #expect(model.config.sidechainRoutes[0].amountMultiplier == 2)
        }
        field.stringValue = "40"
        control.controlTextDidEndEditing(Notification(name: NSControl.textDidEndEditingNotification, object: field))
        #expect(model.config.sidechainRoutes[0].amountMultiplier == 40)
    }

    @Test func nativeBandReductionDrivesTheRouteWithTheWindowHidden() throws {
        let config = try Self.configuration()
        let unit = try Self.renderCompressor()
        let pipeline = AudioPipeline(config: config, verbose: false)
        pipeline.trueMultibandUnits[1] = unit
        pipeline.meterIndexByStageID = ["true_multiband_compressor": 1]
        pipeline.meterPoints = [MeterPoint(name: "input"), MeterPoint(name: "multiband")]
        pipeline.setMeteringEnabled(false)
        let measured = try #require(pipeline.measuredSidechainActivityDB(source: "true_multiband_compressor", metric: "band_1_gain_reduction_db"))
        #expect(measured < -5)
        #expect(abs(measured - Double(unit.bandGainReductionsDB[0])) < 1e-6)
        #expect(pipeline.measuredSidechainActivityDB(source: "true_multiband_compressor", metric: "band_8_gain_reduction_db") == 0)
        let key = AudioFXSidechainRouting.routeKey(config.sidechainRoutes[0])
        pipeline.sidechainSmoothedActivityDBByRoute[key] = measured
        pipeline.updateSidechainRouting()
        #expect(abs((pipeline.sidechainLastOffsets[.equalizerBand(0)] ?? 0) - measured * 2) < 1e-6)

        let tree = try #require(unit.parameterTree)
        let count = try #require(tree.allParameters.first { $0.identifier == "band_count" })
        count.value = 4
        #expect(pipeline.measuredSidechainActivityDB(source: "true_multiband_compressor", metric: "band_8_gain_reduction_db") == nil)
        pipeline.config.sidechainRoutes[0].sourceMetric = "band_8_gain_reduction_db"
        let inactiveKey = AudioFXSidechainRouting.routeKey(pipeline.config.sidechainRoutes[0])
        pipeline.sidechainSmoothedActivityDBByRoute[inactiveKey] = -8
        pipeline.sidechainLastUpdate = Date(timeIntervalSinceNow: -0.1)
        pipeline.updateSidechainRouting()
        let releasingOffset = try #require(pipeline.sidechainLastRouteOffsets[inactiveKey])
        #expect(releasingOffset > -16 && releasingOffset < 0)
    }

    @Test func bandSourcesAndMultipliedAmountsRoundTrip() throws {
        var config = try Self.configuration()
        config.sidechainRoutes[0].sourceMetric = "band_8_gain_reduction_db"
        config.sidechainRoutes[0].amountMultiplier = 40
        config.sidechainRoutes[0].attackMs = 400
        config.sidechainRoutes[0].releaseMs = 1_200
        let directory = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".work")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("multiband-routes-\(UUID().uuidString).toml")
        var document = try ConfigurationDocument.create(config: config, at: url)
        #expect(try ConfigurationDocument.open(url: url).savedConfig == config)
        #expect(document.source.contains("amount_percent = 4000"))
        for value in ["4001", "0.5", "-1", "nan", "inf"] {
            let invalid = document.source.replacingOccurrences(of: "amount_percent = 4000", with: "amount_percent = \(value)")
            #expect(throws: TOMLError.self) { try TOMLParser.parse(source: invalid) }
        }
        config.sidechainRoutes[0].amountMultiplier = 0.5
        try document.save(config)
        let reopened = try ConfigurationDocument.open(url: url)
        #expect(reopened.savedConfig == config)
        #expect(reopened.source.contains("amount_percent = 50"))
    }

    private static func renderCompressor() throws -> TrueMultibandCompressorAudioUnit {
        TrueMultibandCompressorAudioUnit.register()
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        let effect = AVAudioUnitEffect(audioComponentDescription: TrueMultibandCompressorAudioUnit.componentDescription)
        let unit = try #require(effect.auAudioUnit as? TrueMultibandCompressorAudioUnit)
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let input = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48_000))
        input.frameLength = 48_000
        let data = try #require(input.floatChannelData)
        for frame in 0..<48_000 {
            let value = Float(0.1 * sin(2 * Double.pi * 500 * Double(frame) / 48_000))
            data[0][frame] = value
            data[1][frame] = value
        }
        engine.attach(player)
        engine.attach(effect)
        engine.connect(player, to: effect, format: format)
        engine.connect(effect, to: engine.mainMixerNode, format: format)
        let tree = try #require(unit.parameterTree)
        var parameters: [String: Float] = ["band_count": 8, "start_1": 20, "end_1": 4_000, "threshold_1": -30, "ratio_1": 4, "attack_1": 0.005, "knee": 0]
        for band in 2...8 { parameters["ratio_\(band)"] = 1 }
        for (key, value) in parameters {
            let parameter = try #require(tree.allParameters.first { $0.identifier == key })
            parameter.value = value
        }
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 2_048)
        player.scheduleBuffer(input, at: nil, options: .loops)
        try engine.start()
        defer { engine.stop() }
        player.play()
        let output = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 2_048))
        for _ in 0..<36 {
            let status = try engine.renderOffline(2_048, to: output)
            #expect(status == .success)
        }
        return unit
    }

    private static func views(in root: NSView) -> [NSView] {
        [root] + root.subviews.flatMap { views(in: $0) }
    }
}
