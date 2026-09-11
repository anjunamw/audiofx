import AppKit
import Foundation
import Testing

@testable import audiofx

@Suite("UI-configured sidechain routing", .serialized)
@MainActor
struct SidechainRoutingTests {
    @Test("Parser and loss-preserving document round-trip multiple routes")
    func configurationRoundTrip() throws {
        let source = """
            [device]
            input = "Input"
            output = "Output"
            sample_rate = 48000
            bit_depth = 32
            buffer_size = 512

            [preamp]
            gain_db = -10

            [order]
            1 = "auto_gain"
            2 = "eq"

            [effects.auto_gain]
            enabled = true
            type = "auto_gain"

            [[eq.band]]
            type = "parametric"
            frequency = 53
            gain_db = 24
            bandwidth = 5.15

            [[sidechain]]
            source = "auto_gain"
            target = "eq"
            parameter = "band_1_gain_db"
            amount_percent = 100

            [[sidechain]]
            source = "auto_gain"
            target = "auto_gain"
            parameter = "pre_gain_db"
            amount_percent = 50
            """
        let parsed = try TOMLParser.parse(source: source)
        #expect(
            parsed.sidechainRoutes == [
                Config.SidechainRoute(
                    source: "auto_gain",
                    target: "eq",
                    parameter: "band_1_gain_db",
                    amountPercent: 100,
                    sourceMetric: AudioFXSidechainSourceMetric.automaticGainDB.rawValue
                ),
                Config.SidechainRoute(
                    source: "auto_gain",
                    target: "auto_gain",
                    parameter: "pre_gain_db",
                    amountPercent: 50,
                    sourceMetric: AudioFXSidechainSourceMetric.automaticGainDB.rawValue
                ),
            ])

        let workDirectory = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".work", isDirectory: true)
        try FileManager.default.createDirectory(at: workDirectory, withIntermediateDirectories: true)
        let url = workDirectory.appendingPathComponent("sidechain-document-\(ProcessInfo.processInfo.processIdentifier).toml")
        _ = try ConfigurationDocument.create(config: parsed, at: url)
        let reopened = try ConfigurationDocument.open(url: url)
        #expect(reopened.savedConfig == parsed)
        #expect(reopened.source.components(separatedBy: "[[sidechain]]").count == 3)
    }

    @Test("One source fans out and multiple sources add at one target")
    func routingMath() {
        let eqTarget = AudioFXSidechainRouting.equalizerBandParameter(index: 0)
        let routes = [
            Config.SidechainRoute(source: "auto_gain_2", target: "eq", parameter: eqTarget, amountPercent: 100),
            Config.SidechainRoute(source: "compressor", target: "eq", parameter: eqTarget, amountPercent: 50),
            Config.SidechainRoute(source: "auto_gain_2", target: "auto_gain", parameter: "pre_gain_db", amountPercent: 100),
        ]
        let offsets = AudioFXSidechainRouting.offsets(
            routes: routes,
            activityDBBySource: ["auto_gain_2": -12, "compressor": -6]
        )
        #expect(offsets[.equalizerBand(0)] == -15)
        #expect(offsets[.effectPreGain("auto_gain")] == -12)
    }

    @Test("Routes sharing endpoints retain independent signal and timing state")
    func routeKeysAreIndependent() {
        let first = Config.SidechainRoute(
            source: "stereo_width",
            target: "eq",
            parameter: "band_1_gain_db",
            amountPercent: 100,
            sourceMetric: AudioFXSidechainSourceMetric.stageDeltaDB.rawValue,
            attackMs: 20,
            releaseMs: 250
        )
        let second = Config.SidechainRoute(
            source: "stereo_width",
            target: "eq",
            parameter: "band_1_gain_db",
            amountPercent: 50,
            sourceMetric: AudioFXSidechainSourceMetric.outputPeakDB.rawValue,
            attackMs: 100,
            releaseMs: 500
        )
        #expect(AudioFXSidechainRouting.routeKey(first) != AudioFXSidechainRouting.routeKey(second))
        var retimed = first
        retimed.amountPercent = 25
        retimed.attackMs = 500
        retimed.releaseMs = 2_000
        #expect(AudioFXSidechainRouting.routeKey(first) == AudioFXSidechainRouting.routeKey(retimed))
        let offsets = AudioFXSidechainRouting.routeOffsets(
            routes: [first, second],
            activityDBBySource: [:],
            activityDBByRoute: [
                AudioFXSidechainRouting.routeKey(first): -4,
                AudioFXSidechainRouting.routeKey(second): -10,
            ]
        )
        #expect(offsets[AudioFXSidechainRouting.routeKey(first)] == -4)
        #expect(offsets[AudioFXSidechainRouting.routeKey(second)] == -5)

        var config = Self.configuration()
        config.effects["stereo_width"] = Config.EffectConfig(
            enabled: true,
            preGainDB: 0,
            effectType: "stereo_width",
            parameters: [:]
        )
        config.effectOrder.insert("stereo_width", at: 0)
        config.sidechainRoutes = [first, second]
        #expect(!ConfigurationValidator.validate(config, catalog: EffectCatalog.runtime()).contains { $0.code == "sidechain_duplicate" })
    }

    @Test("Source metrics expose the right controls for each stage type")
    func sourceMetricOptions() {
        let config = Self.configuration()
        let autoMetrics = AudioFXSidechainRouting.sourceMetricOptions(
            sourceID: "auto_gain_2",
            config: config
        )
        #expect(autoMetrics.first?.id == AudioFXSidechainSourceMetric.automaticGainDB.rawValue)

        var generalConfig = config
        generalConfig.effects["stereo_width"] = Config.EffectConfig(
            enabled: true,
            preGainDB: 0,
            effectType: "stereo_width",
            parameters: [:]
        )
        let generalMetrics = AudioFXSidechainRouting.sourceMetricOptions(
            sourceID: "stereo_width",
            config: generalConfig
        )
        #expect(generalMetrics.map(\.id).contains(AudioFXSidechainSourceMetric.stageDeltaDB.rawValue))
        #expect(generalMetrics.map(\.id).contains(AudioFXSidechainSourceMetric.outputRMSDB.rawValue))
        #expect(generalMetrics.map(\.id).contains(AudioFXSidechainSourceMetric.outputPeakDB.rawValue))
        #expect(!generalMetrics.map(\.id).contains(AudioFXSidechainSourceMetric.automaticGainDB.rawValue))
        #expect(!generalMetrics.map(\.id).contains(AudioFXSidechainSourceMetric.gainReductionDB.rawValue))

        let defaultRoute = AudioFXSidechainRouting.defaultRoute(config: config, catalog: EffectCatalog.runtime())
        #expect(defaultRoute?.source == "auto_gain_2")
        #expect(defaultRoute?.sourceMetric == AudioFXSidechainSourceMetric.automaticGainDB.rawValue)
    }

    @Test("Attack engages faster than release")
    func smoothingTiming() {
        let attack = AudioFXSidechainRouting.smoothActivityDB(
            previous: 0,
            current: -12,
            elapsed: 0.02,
            attackMs: 20,
            releaseMs: 250
        )
        let release = AudioFXSidechainRouting.smoothActivityDB(
            previous: -12,
            current: 0,
            elapsed: 0.02,
            attackMs: 20,
            releaseMs: 250
        )
        #expect(abs(attack) > abs(release + 12))
        #expect(attack < 0)
        #expect(release > -12)

        let initial = AudioFXSidechainRouting.smoothActivityDB(
            previous: nil,
            current: -12,
            elapsed: 0.02,
            attackMs: 200,
            releaseMs: 250
        )
        #expect(initial < 0)
        #expect(initial > -12)

        let unavailableRelease = AudioFXSidechainRouting.smoothActivityDB(
            previous: -12,
            current: 0,
            elapsed: 0.25,
            attackMs: 20,
            releaseMs: 250
        )
        #expect(unavailableRelease > -12)
        #expect(unavailableRelease < 0)
    }

    @Test("Zero-dB synthetic pre-gain remains present when targeted")
    func zeroDBSyntheticPreGain() {
        var config = Self.configuration()
        #expect(config.effects["auto_gain"]?.preGainDB == 0)
        #expect(!AudioFXSidechainRouting.requiresSyntheticPreGain(instanceID: "auto_gain", config: config))
        config.sidechainRoutes.append(
            Config.SidechainRoute(
                source: "auto_gain_2",
                target: "auto_gain",
                parameter: "pre_gain_db",
                amountPercent: 100
            ))
        #expect(AudioFXSidechainRouting.requiresSyntheticPreGain(instanceID: "auto_gain", config: config))
    }

    @Test("Target values clamp from the saved baseline")
    func targetClamping() {
        let config = Self.configuration()
        let effective = AudioFXSidechainRouting.effectiveValue(
            for: .equalizerBand(0),
            offsetDB: -60,
            config: config
        )
        #expect(effective == -24)
        #expect(config.eqBands[0].gainDB == 24)
    }

    @Test("Sidechain editor exposes source, main path, target, function, amount, and live value")
    func sidechainEditorSurface() {
        var config = Self.configuration()
        config.sidechainRoutes = [
            Config.SidechainRoute(
                source: "auto_gain_2",
                target: "eq",
                parameter: AudioFXSidechainRouting.equalizerBandParameter(index: 0),
                amountPercent: 100,
                sourceMetric: AudioFXSidechainSourceMetric.automaticGainDB.rawValue
            )
        ]
        let catalog = EffectCatalog.runtime()
        let model = AudioFXEditorModel(config: config, catalog: catalog)
        let page = AudioFXSidechainPageViewController(model: model, catalog: catalog)
        page.loadView()

        let snapshot = LevelsWindowSnapshot(
            rows: [
                LevelsRowSnapshot(
                    name: "Auto Gain 2",
                    stageID: "auto_gain_2",
                    rmsDB: -10,
                    peakDB: -2,
                    changeKind: .automaticGain,
                    changeDB: -12
                )
            ],
            netChainDB: nil,
            sessionPeakDB: nil,
            clipCount: 0,
            bufferFillFrames: 0,
            bufferTargetFrames: 0,
            underrunFrames: 0,
            overrunFrames: 0,
            driftCorrectionFrames: 0,
            uptime: 1
        )
        page.updateLiveMeters(snapshot)

        let labels = Self.textValues(in: page.view)
        #expect(labels.contains("100% · unchanged"))
        #expect(labels.contains { $0.contains("LIVE +12.00 dB") })
        let popups = Self.views(in: page.view).compactMap { $0 as? NSPopUpButton }
        #expect(popups.count == 4)
        #expect(labels.contains("Source signal"))
        #expect(labels.contains("Attack"))
        #expect(labels.contains("Release"))

        model.mutateLive { $0.eqBands[0].gainDB = 10 }
        page.updateFromModel()
        page.updateLiveMeters(snapshot)
        let refreshedLabels = Self.textValues(in: page.view)
        #expect(refreshedLabels.contains { $0.contains("LIVE -2.00 dB") })
    }

    @Test("Destination pages animate from applied sidechain offsets")
    func destinationPagesAnimate() throws {
        var config = Self.configuration()
        let eqRoute = Config.SidechainRoute(
            source: "auto_gain_2",
            target: "eq",
            parameter: AudioFXSidechainRouting.equalizerBandParameter(index: 0),
            amountPercent: 100,
            sourceMetric: AudioFXSidechainSourceMetric.automaticGainDB.rawValue
        )
        let preGainRoute = Config.SidechainRoute(
            source: "auto_gain_2",
            target: "auto_gain",
            parameter: AudioFXSidechainRouting.effectPreGainParameter,
            amountPercent: 100,
            sourceMetric: AudioFXSidechainSourceMetric.automaticGainDB.rawValue
        )
        config.sidechainRoutes = [eqRoute, preGainRoute]
        let catalog = EffectCatalog.runtime()
        let model = AudioFXEditorModel(config: config, catalog: catalog)
        let snapshot = LevelsWindowSnapshot(
            rows: [],
            netChainDB: nil,
            sessionPeakDB: nil,
            clipCount: 0,
            bufferFillFrames: 0,
            bufferTargetFrames: 0,
            underrunFrames: 0,
            overrunFrames: 0,
            driftCorrectionFrames: 0,
            uptime: 1,
            sidechainOffsetsByRoute: [
                AudioFXSidechainRouting.routeKey(eqRoute): -12,
                AudioFXSidechainRouting.routeKey(preGainRoute): -8,
            ]
        )

        let eqPage = AudioFXEQPageViewController(model: model)
        eqPage.loadView()
        eqPage.updateLiveMeters(snapshot)
        #expect(Self.textValues(in: eqPage.view).contains { $0.contains("BASE +24.00 dB") && $0.contains("LIVE +12.00 dB") })

        let descriptor = try #require(catalog.effect(typeID: "auto_gain"))
        let effectPage = AudioFXEffectPageViewController(
            model: model,
            instanceID: "auto_gain",
            descriptor: descriptor
        )
        effectPage.loadView()
        effectPage.updateLiveMeters(snapshot)
        #expect(Self.textValues(in: effectPage.view).contains { $0.contains("SYNTHETIC PRE GAIN") && $0.contains("LIVE -8.00 dB") })
    }

    @Test("Validator rejects invalid percentages and missing targets")
    func validation() {
        var config = Self.configuration()
        config.sidechainRoutes = [
            Config.SidechainRoute(
                source: "auto_gain_2",
                target: "missing",
                parameter: "gain_db",
                amountPercent: 4_001
            )
        ]
        let codes = Set(ConfigurationValidator.validate(config).map(\.code))
        #expect(codes.contains("sidechain_amount"))
        #expect(codes.contains("sidechain_target"))
    }

    private static func configuration() -> Config {
        Config(
            device: Config.DeviceConfig(
                inputDevice: "Input",
                outputDevice: "Output",
                sampleRate: 48_000,
                bitDepth: 32,
                bufferSize: 512,
                monitorRate: Config.DeviceConfig.monitorRateDefault,
                peakHoldMs: 1_500
            ),
            preamp: Config.PreampConfig(gainDB: -10),
            eqBands: [
                Config.EQBand(
                    frequency: 53,
                    gainDB: 24,
                    bandwidth: 5.15,
                    filterType: "parametric"
                )
            ],
            effects: [
                "auto_gain": Config.EffectConfig(
                    enabled: true,
                    preGainDB: 0,
                    effectType: "auto_gain",
                    parameters: [:]
                ),
                "auto_gain_2": Config.EffectConfig(
                    enabled: true,
                    preGainDB: 0,
                    effectType: "auto_gain",
                    parameters: [:]
                ),
            ],
            effectOrder: ["auto_gain", "preamp", "eq", "auto_gain_2"]
        )
    }

    private static func views(in root: NSView) -> [NSView] {
        [root] + root.subviews.flatMap { views(in: $0) }
    }

    private static func textValues(in root: NSView) -> [String] {
        views(in: root).compactMap { ($0 as? NSTextField)?.stringValue }
    }
}
