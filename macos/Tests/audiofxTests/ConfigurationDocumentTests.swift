import Foundation
import Testing

@testable import audiofx

@Suite("Loss-preserving configuration documents")
struct ConfigurationDocumentTests {
    @Test
    func openPanelDelegateEnablesTomlTxtAndDirectories() {
        let delegate = AudioFXConfigOpenPanelDelegate()
        #expect(delegate.shouldEnable(URL(fileURLWithPath: "/Users/x/config.toml")))
        #expect(delegate.shouldEnable(URL(fileURLWithPath: "/Users/x/CONFIG.TOML")))
        #expect(delegate.shouldEnable(URL(fileURLWithPath: "/Users/x/config.txt")))
        #expect(delegate.shouldEnable(URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)))
        #expect(!delegate.shouldEnable(URL(fileURLWithPath: "/Users/x/artwork.png")))
        #expect(!delegate.shouldEnable(URL(fileURLWithPath: "/Users/x/configwithoutextension")))
    }

    @Test
    func savePreservesCommentsUnknownContentAndRoundTripsOwnedEdits() throws {
        let url = try temporaryConfigURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try Self.annotatedSource.write(to: url, atomically: true, encoding: .utf8)

        var document = try ConfigurationDocument.open(url: url)
        var edited = document.savedConfig
        edited.device.outputDevice = "DAC #2"
        edited.device.bitDepth = 24
        edited.preamp.gainDB = -6.25
        edited.effectOrder = ["preamp", "eq", "limiter"]
        edited.eqBands[0].frequency = 1_234.567890123456
        edited.eqBands.append(
            Config.EQBand(
                frequency: 8_400,
                gainDB: 3,
                bandwidth: 1.5,
                filterType: "high_shelf"
            ))
        var limiter = try #require(edited.effects["limiter"])
        limiter.parameters["attack_time"] = 0.004
        edited.effects["limiter"] = limiter

        try document.save(edited)

        let rendered = try String(contentsOf: url, encoding: .utf8)
        #expect(rendered.contains("# hand-edited routing"))
        #expect(rendered.contains("[device] # device header comment"))
        #expect(rendered.contains("future_device_key = \"preserve me\""))
        #expect(rendered.contains("[metadata]"))
        #expect(rendered.contains("owner = \"Marshall # literal\""))
        #expect(rendered.contains("# preserve output comment"))
        #expect(rendered.contains("# preserve gain comment"))
        #expect(rendered.contains("# commented-out example"))
        let reparsed = try TOMLParser.parse(source: rendered)
        #expect(reparsed == edited)
        #expect(document.savedConfig == edited)
    }

    @Test
    func saveRefusesToOverwriteExternalEdit() throws {
        let url = try temporaryConfigURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try Self.minimalSource(bitDepth: 32).write(to: url, atomically: true, encoding: .utf8)
        var document = try ConfigurationDocument.open(url: url)
        let externallyEdited = try String(contentsOf: url, encoding: .utf8) + "\n# external edit\n"
        try externallyEdited.write(to: url, atomically: true, encoding: .utf8)

        do {
            try document.save(document.savedConfig)
            Issue.record("Expected save to detect the external edit")
        } catch ConfigurationDocumentError.fileChangedOnDisk(let conflictURL) {
            #expect(conflictURL.standardizedFileURL == url.standardizedFileURL)
        } catch {
            Issue.record("Expected fileChangedOnDisk, got \(error)")
        }
    }

    @Test
    func createWritesEveryConfigFieldAndRoundTrips() throws {
        let url = try temporaryConfigURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let config = try TOMLParser.parse(source: Self.annotatedSource)

        let document = try ConfigurationDocument.create(config: config, at: url)
        let reparsed = try TOMLParser.parse(contentsOf: url.path)

        #expect(document.savedConfig == config)
        #expect(reparsed == config)
    }

    @Test
    func parserAcceptsOnlySupportedPairedOutputDepths() throws {
        for depth in [16, 24, 32] {
            let parsed = try TOMLParser.parse(source: Self.minimalSource(bitDepth: depth))
            #expect(parsed.device.bitDepth == UInt32(depth))
            #expect(parsed.effectOrder.isEmpty)
        }

        do {
            _ = try TOMLParser.parse(source: Self.minimalSource(bitDepth: 20))
            Issue.record("Expected unsupported 20-bit config to be rejected")
        } catch {
            #expect(error.localizedDescription.contains("16, 24, or 32"))
        }
    }

    @Test
    func validatorRecognizesBuiltInsBeforeRuntimeCatalogDiscovery() throws {
        var config = try TOMLParser.parse(source: Self.minimalSource(bitDepth: 32))
        config.effectOrder = ["preamp", "eq", "low_pass", "peak_limiter"]
        #expect(!ConfigurationValidator.validate(config).contains { $0.code == "unknown_stage" })

        config.effectOrder.append("not_a_real_stage")
        #expect(
            ConfigurationValidator.validate(config).contains {
                $0.code == "unknown_stage" && $0.path == "order[4]"
            })

        config.effects["mystery"] = Config.EffectConfig(
            enabled: false,
            preGainDB: 200,
            effectType: "not_a_real_effect",
            parameters: [:]
        )
        let issues = ConfigurationValidator.validate(config)
        #expect(issues.contains { $0.code == "effect_type" })
        #expect(issues.contains { $0.code == "effect_pre_gain_range" })
    }

    @Test
    func escapedQuoteAndHashInsideStringAreNotTreatedAsComment() throws {
        let config = try TOMLParser.parse(source: Self.annotatedSource)
        #expect(config.device.inputDevice == "Virtual \"#1\"")
    }

    @Test
    func sparseEQBlocksAreUpdatedWithoutShiftingLaterBands() throws {
        let url = try temporaryConfigURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let source =
            Self.minimalSource(bitDepth: 32) + #"""

                [[eq.band]]
                frequency = 120.0
                # first sparse band

                [[eq.band]]
                frequency = 8400.0
                # second sparse band
                """#
        try source.write(to: url, atomically: true, encoding: .utf8)
        var document = try ConfigurationDocument.open(url: url)

        try document.save(document.savedConfig)

        let reparsed = try TOMLParser.parse(contentsOf: url.path)
        #expect(reparsed == document.savedConfig)
        #expect(reparsed.eqBands.map(\.frequency) == [120, 8_400])
    }

    @Test
    func legacyTrueMultibandCrossoversMigrateToExplicitRanges() throws {
        let url = try temporaryConfigURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let source =
            Self.minimalSource(bitDepth: 32) + """

                [effects.true_multiband_compressor]
                enabled = true
                type = "true_multiband_compressor"
                crossover_1 = 120
                crossover_2 = 900
                crossover_3 = 4000
                """
        try source.write(to: url, atomically: true, encoding: .utf8)
        var document = try ConfigurationDocument.open(url: url)
        let migrated = try #require(document.savedConfig.effects["true_multiband_compressor"])
        #expect(migrated.parameters["band_count"] == 4)
        #expect(migrated.parameters["start_1"] == 20)
        #expect(migrated.parameters["end_4"] == 20_000)
        #expect(migrated.parameters["crossover_1"] == nil)

        try document.save(document.savedConfig)
        let rendered = try String(contentsOf: url, encoding: .utf8)
        #expect(!rendered.contains("crossover_1"))
        #expect(rendered.contains("start_1 = 20"))
        #expect(try TOMLParser.parse(source: rendered) == document.savedConfig)
    }

    @Test
    func uiConfigParsesAndSurvivesRoundTrip() throws {
        let url = try temporaryConfigURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let source =
            Self.minimalSource(bitDepth: 32) + """

                [ui]
                columns = 3
                accent_coral = "#ff8a65"
                accent_yellow = "#ffd54f"
                accent_teal = "#4db6ac"
                accent_charcoal = "#263238"
                accent_off_white = "#fafafa"
                """
        try source.write(to: url, atomically: true, encoding: .utf8)
        var document = try ConfigurationDocument.open(url: url)
        #expect(document.savedConfig.ui.columns == 3)
        #expect(document.savedConfig.ui.accentCoral == "#ff8a65")

        var edited = document.savedConfig
        edited.ui.columns = 1
        edited.ui.accentCoral = "#123456"
        try document.save(edited)

        let rendered = try String(contentsOf: url, encoding: .utf8)
        #expect(rendered.contains("[ui]"))
        #expect(rendered.contains("columns = 1"))
        #expect(rendered.contains("accent_coral = \"#123456\""))
        #expect(try TOMLParser.parse(source: rendered) == edited)
    }

    @Test
    func uiConfigDefaultsWhenSectionAbsent() throws {
        let url = try temporaryConfigURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try Self.minimalSource(bitDepth: 32).write(to: url, atomically: true, encoding: .utf8)
        let document = try ConfigurationDocument.open(url: url)
        #expect(document.savedConfig.ui == .default)
    }

    @Test
    func uiConfigRejectsInvalidColumnCount() throws {
        let source =
            Self.minimalSource(bitDepth: 32) + """

                [ui]
                columns = 99
                """
        #expect(throws: TOMLError.self) {
            _ = try TOMLParser.parse(source: source)
        }
    }

    @Test
    func analyzerUIConfigParsesAndRoundTrips() throws {
        let url = try temporaryConfigURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let source =
            Self.minimalSource(bitDepth: 32) + """

                [ui]
                xy_gain = 2.5
                xy_decay = 0.8
                xy_beam_fade = 0.25
                xy_beam = 3
                xy_intensity = 0.2
                xy_samples = 1024
                xy_connect = true
                xy_trail_color = "#3dff6a"
                xy_beam_color = "#4d9fff"
                spectrum_decay_db = 1.5
                spectrum_peak_decay_db = 0.2
                vfd_bar_color = "#7cffc8"
                vfd_peak_color = "#f2fff8"
                vfd_bars = 48
                """
        try source.write(to: url, atomically: true, encoding: .utf8)
        var document = try ConfigurationDocument.open(url: url)
        #expect(document.savedConfig.ui.xyGain == 2.5)
        #expect(document.savedConfig.ui.xyDecay == 0.8)
        #expect(document.savedConfig.ui.xyBeamFade == 0.25)
        #expect(document.savedConfig.ui.xyBeam == 3)
        #expect(document.savedConfig.ui.xyIntensity == 0.2)
        #expect(document.savedConfig.ui.xySamples == 1_024)
        #expect(document.savedConfig.ui.xyConnect)
        #expect(document.savedConfig.ui.xyTrailColor == "#3dff6a")
        #expect(document.savedConfig.ui.xyBeamColor == "#4d9fff")
        #expect(document.savedConfig.ui.spectrumDecayDB == 1.5)
        #expect(document.savedConfig.ui.spectrumPeakDecayDB == 0.2)
        #expect(document.savedConfig.ui.vfdBars == 48)

        var edited = document.savedConfig
        edited.ui.xyGain = 0.5
        edited.ui.xyConnect = false
        try document.save(edited)
        let rendered = try String(contentsOf: url, encoding: .utf8)
        #expect(rendered.contains("xy_gain = 0.5"))
        #expect(rendered.contains("xy_connect = false"))
        #expect(try TOMLParser.parse(source: rendered) == edited)
    }

    @Test
    func displayRefreshDefaultsTo120FPSAndClamps() {
        #expect(abs(Config.DeviceConfig.monitorRateDefault - 1.0 / 120.0) < 1e-12)
        #expect(abs(Config.DeviceConfig.fps(fromMonitorRate: 1.0 / 120.0) - 120) < 0.01)
        #expect(abs(Config.DeviceConfig.monitorRate(fromFPS: 120) - 1.0 / 120.0) < 1e-12)
        #expect(abs(Config.DeviceConfig.fps(fromMonitorRate: Config.DeviceConfig.monitorRate(fromFPS: 240)) - 240) < 0.01)
        #expect(abs(Config.DeviceConfig.fps(fromMonitorRate: Config.DeviceConfig.monitorRate(fromFPS: 1)) - 1) < 0.01)
        #expect(Config.DeviceConfig.clampedMonitorRate(0) == Config.DeviceConfig.monitorRateDefault)
    }

    @Test
    func autoGainMigratesGuardCeilingAndMeanAndPreservesDisplayName() throws {
        let url = try temporaryConfigURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let source =
            Self.minimalSource(bitDepth: 32) + """

                [effects.auto_gain]
                enabled = true
                type = "auto_gain"
                name = "Friday Peak Limiter"
                gate_db = -5
                guard_ceiling_db = -1
                target_db = -1
                max_gain_db = 0
                min_gain_db = -20
                pid_kd = 15
                """
        try source.write(to: url, atomically: true, encoding: .utf8)
        var document = try ConfigurationDocument.open(url: url)
        let effect = try #require(document.savedConfig.effects["auto_gain"])
        #expect(effect.name == "Friday Peak Limiter")
        #expect(effect.parameters["maximum_db"] == -1)
        #expect(effect.parameters["mean_db"] == -1)
        #expect(effect.parameters["guard_ceiling_db"] == nil)
        #expect(effect.parameters["gate_db"] == -5)
        #expect(effect.parameters["averaging_time"] == 3)
        #expect(effect.parameters["pid_kp"] == nil)
        #expect(effect.parameters["pid_kd"] == nil)

        try document.save(document.savedConfig)
        let rendered = try String(contentsOf: url, encoding: .utf8)
        #expect(rendered.contains("name = \"Friday Peak Limiter\""))
        #expect(rendered.contains("maximum_db = -1"))
        #expect(rendered.contains("mean_db = -1"))
        #expect(!rendered.contains("guard_ceiling_db"))
        #expect(try TOMLParser.parse(source: rendered) == document.savedConfig)
    }

    @Test
    func completeProcessingOrderFollowsExplicitOrderThenRemainingStages() throws {
        var config = try TOMLParser.parse(source: Self.minimalSource(bitDepth: 32))
        config.effects["bass_mono"] = Config.EffectConfig(
            enabled: true,
            preGainDB: 0,
            effectType: "bass_mono",
            parameters: [:]
        )
        config.effects["auto_gain_2"] = Config.EffectConfig(
            enabled: true,
            preGainDB: 0,
            effectType: "auto_gain",
            parameters: [:],
            name: "Friday Peak Limiter"
        )
        config.effectOrder = ["bass_mono", "preamp", "eq", "auto_gain_2"]
        #expect(config.completeProcessingOrder() == ["bass_mono", "preamp", "eq", "auto_gain_2"])
        #expect(
            AudioFXDisplayFormatter.processingStageName(
                "auto_gain_2",
                config: config,
                catalog: nil
            ) == "Friday Peak Limiter"
        )
    }

    @Test
    func uiConfigRejectsMalformedHexColor() throws {
        let source =
            Self.minimalSource(bitDepth: 32) + """

                [ui]
                accent_coral = "not-a-color"
                """
        #expect(throws: TOMLError.self) {
            _ = try TOMLParser.parse(source: source)
        }
    }

    private func temporaryConfigURL() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("audiofx-config-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("config.toml")
    }

    private static func minimalSource(bitDepth: Int) -> String {
        """
        [device]
        input = "Virtual Input"
        output = "Test DAC"
        sample_rate = 48000.0
        bit_depth = \(bitDepth)
        buffer_size = 512
        monitor_rate = 0.1
        peak_hold_ms = 1500.0

        [preamp]
        gain_db = 0.0

        [order]
        """
    }

    private static let annotatedSource = #"""
        # hand-edited routing
        [device] # device header comment
        input = "Virtual \"#1\"" # preserve input comment
        output = "Original DAC" # preserve output comment
        sample_rate = 48000.0
        bit_depth = 32
        buffer_size = 512
        monitor_rate = 0.1
        peak_hold_ms = 1500.0
        future_device_key = "preserve me"

        [preamp]
        gain_db = -3.0 # preserve gain comment

        [order]
        1 = "preamp"
        2 = "eq"
        3 = "limiter"

        [metadata]
        owner = "Marshall # literal"

        [[eq.band]]
        type = "parametric"
        frequency = 1000.0
        gain_db = 2.5
        bandwidth = 1.0
        future_numeric_key = 123
        # commented-out example
        # frequency = 2000.0

        [effects.limiter]
        enabled = true
        type = "peak_limiter"
        pre_gain_db = 0.0
        attack_time = 0.01
        """#
}
