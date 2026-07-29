import Foundation
import Testing
@testable import audiofx

@Suite("Loss-preserving configuration documents")
struct ConfigurationDocumentTests {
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
        edited.eqBands.append(Config.EQBand(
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
        #expect(rendered.contains("owner = \"Example Owner # literal\""))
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
        #expect(ConfigurationValidator.validate(config).contains {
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
        let source = Self.minimalSource(bitDepth: 32) + #"""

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
    owner = "Example Owner # literal"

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
