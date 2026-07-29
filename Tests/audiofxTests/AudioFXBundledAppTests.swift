import Foundation
import Testing
@testable import audiofx

@Suite("Bundled app route planning")
struct AudioFXRoutePlannerTests {
    private func makeConfig(
        input: String = "BlackHole 2ch",
        output: String = "LOXJIE AUDIO",
        sampleRate: Double = 192_000,
        bitDepth: UInt32 = 32
    ) -> Config {
        Config(
            device: Config.DeviceConfig(
                inputDevice: input,
                outputDevice: output,
                sampleRate: sampleRate,
                bitDepth: bitDepth,
                bufferSize: 512,
                monitorRate: 0.05,
                peakHoldMs: 1_500
            ),
            preamp: Config.PreampConfig(gainDB: 0),
            eqBands: [],
            effects: [:],
            effectOrder: ["preamp", "eq"]
        )
    }

    @Test
    func testConfiguredRouteWinsWhenBothDevicesArePresent() {
        let snapshot = AudioFXRoutePlannerSnapshot(
            devices: [
                AudioFXPlannerDevice(name: "BlackHole 2ch", uid: "bh"),
                AudioFXPlannerDevice(name: "LOXJIE AUDIO", uid: "lox"),
            ],
            outputs: [
                AudioFXPlannerOutputDevice(
                    name: "LOXJIE AUDIO", uid: "lox", currentSampleRate: 192_000, outputBitDepths: [32]
                ),
            ],
            defaultOutputUID: "lox"
        )
        #expect(AudioFXRoutePlanner.plan(config: makeConfig(), snapshot: snapshot) == .configuredRoute)
    }

    @Test
    func testDeviceNameMatchingIsCaseInsensitiveContains() {
        #expect(AudioFXRoutePlanner.matchesDeviceName("LOXJIE AUDIO DAC-X3", query: "loxjie audio"))
        #expect(!AudioFXRoutePlanner.matchesDeviceName("MacBook Pro Speakers", query: "LOXJIE"))
    }

    @Test
    func testMissingInputWaitsAndNeverFallsBack() {
        let snapshot = AudioFXRoutePlannerSnapshot(
            devices: [
                AudioFXPlannerDevice(name: "MacBook Pro Microphone", uid: "mic"),
                AudioFXPlannerDevice(name: "MacBook Pro Speakers", uid: "spk"),
            ],
            outputs: [
                AudioFXPlannerOutputDevice(
                    name: "MacBook Pro Speakers", uid: "spk", currentSampleRate: 48_000, outputBitDepths: [32]
                ),
            ],
            defaultOutputUID: "spk"
        )
        guard case .waiting(let reason) = AudioFXRoutePlanner.plan(config: makeConfig(), snapshot: snapshot) else {
            Issue.record("A missing input device must produce a waiting plan")
            return
        }
        #expect(reason.contains("BlackHole 2ch"))
    }

    @Test
    func testMissingOutputFallsBackToViableDefaultOutput() {
        let snapshot = AudioFXRoutePlannerSnapshot(
            devices: [
                AudioFXPlannerDevice(name: "BlackHole 2ch", uid: "bh"),
                AudioFXPlannerDevice(name: "USB DAC", uid: "usb"),
            ],
            outputs: [
                AudioFXPlannerOutputDevice(
                    name: "USB DAC", uid: "usb", currentSampleRate: 96_000, outputBitDepths: [24, 16]
                ),
            ],
            defaultOutputUID: "usb"
        )
        let plan = AudioFXRoutePlanner.plan(config: makeConfig(), snapshot: snapshot)
        guard case .fallbackRoute(let outputName, let sampleRate, let bitDepth, let note) = plan else {
            Issue.record("A viable default output must produce a fallback plan")
            return
        }
        #expect(outputName == "USB DAC")
        #expect(sampleRate == 96_000)
        #expect(bitDepth == 24)
        #expect(note.contains("USB DAC"))
    }

    @Test
    func testFallbackPrefersTheConfiguredBitDepthWhenAvailable() {
        let snapshot = AudioFXRoutePlannerSnapshot(
            devices: [
                AudioFXPlannerDevice(name: "BlackHole 2ch", uid: "bh"),
                AudioFXPlannerDevice(name: "USB DAC", uid: "usb"),
            ],
            outputs: [
                AudioFXPlannerOutputDevice(
                    name: "USB DAC", uid: "usb", currentSampleRate: 48_000, outputBitDepths: [16, 24, 32]
                ),
            ],
            defaultOutputUID: "usb"
        )
        let plan = AudioFXRoutePlanner.plan(config: makeConfig(bitDepth: 24), snapshot: snapshot)
        guard case .fallbackRoute(_, _, let bitDepth, _) = plan else {
            Issue.record("A viable default output must produce a fallback plan")
            return
        }
        #expect(bitDepth == 24)
    }

    @Test
    func testFallbackRefusesTheCaptureDeviceAsOutput() {
        let snapshot = AudioFXRoutePlannerSnapshot(
            devices: [
                AudioFXPlannerDevice(name: "BlackHole 2ch", uid: "bh"),
            ],
            outputs: [
                AudioFXPlannerOutputDevice(
                    name: "BlackHole 2ch", uid: "bh", currentSampleRate: 48_000, outputBitDepths: [32]
                ),
            ],
            defaultOutputUID: "bh"
        )
        guard case .waiting(let reason) = AudioFXRoutePlanner.plan(config: makeConfig(), snapshot: snapshot) else {
            Issue.record("A default output equal to the capture device must produce a waiting plan")
            return
        }
        #expect(reason.contains("capture device"))
    }

    @Test
    func testFallbackWithoutCompatibleFormatsWaits() {
        let snapshot = AudioFXRoutePlannerSnapshot(
            devices: [
                AudioFXPlannerDevice(name: "BlackHole 2ch", uid: "bh"),
                AudioFXPlannerDevice(name: "MacBook Pro Speakers", uid: "spk"),
            ],
            outputs: [
                AudioFXPlannerOutputDevice(
                    name: "MacBook Pro Speakers", uid: "spk", currentSampleRate: 48_000, outputBitDepths: []
                ),
            ],
            defaultOutputUID: "spk"
        )
        guard case .waiting(let reason) = AudioFXRoutePlanner.plan(config: makeConfig(), snapshot: snapshot) else {
            Issue.record("A default output without compatible PCM must produce a waiting plan")
            return
        }
        #expect(reason.contains("compatible PCM"))
    }

    @Test
    func testMissingDefaultOutputWaits() {
        let snapshot = AudioFXRoutePlannerSnapshot(
            devices: [
                AudioFXPlannerDevice(name: "BlackHole 2ch", uid: "bh"),
            ],
            outputs: [],
            defaultOutputUID: nil
        )
        guard case .waiting = AudioFXRoutePlanner.plan(config: makeConfig(), snapshot: snapshot) else {
            Issue.record("No default output must produce a waiting plan")
            return
        }
    }

    @Test
    func testApplyingFallbackRewritesOnlyTheRouteFields() {
        let config = makeConfig()
        let plan = AudioFXRoutePlan.fallbackRoute(
            outputName: "USB DAC", sampleRate: 96_000, bitDepth: 24, note: "note"
        )
        let effective = AudioFXRoutePlanner.applying(plan, to: config)
        #expect(effective.device.outputDevice == "USB DAC")
        #expect(effective.device.sampleRate == 96_000)
        #expect(effective.device.bitDepth == 24)
        #expect(effective.device.inputDevice == config.device.inputDevice)
        #expect(effective.device.bufferSize == config.device.bufferSize)
        #expect(effective.preamp == config.preamp)
        #expect(effective.effectOrder == config.effectOrder)
    }

    @Test
    func testApplyingNonFallbackPlansReturnsTheConfigUnchanged() {
        let config = makeConfig()
        #expect(AudioFXRoutePlanner.applying(.configuredRoute, to: config) == config)
        #expect(AudioFXRoutePlanner.applying(.waiting(reason: "r"), to: config) == config)
    }
}

@Suite("Bundled configuration store")
struct AudioFXBundledConfigStoreTests {
    private func makeScratchDirectory() throws -> URL {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("audiofx-bundled-config-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        return scratch
    }

    @Test
    func testDirectoryOverrideVariableIsHonored() throws {
        let scratch = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let resolved = AudioFXBundledConfigStore.configDirectory(
            environment: [AudioFXBundledConfigStore.directoryOverrideVariable: scratch.path]
        )
        #expect(resolved.standardizedFileURL.path == scratch.standardizedFileURL.path)
    }

    @Test
    func testDefaultDirectoryIsApplicationSupport() {
        let resolved = AudioFXBundledConfigStore.configDirectory(environment: [:])
        #expect(resolved.path.hasSuffix("Application Support/Audio Effects"))
    }

    @Test
    func testExistingConfigurationIsParsed() throws {
        let scratch = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let source = """
        [device]
        input = "System Audio"
        output = "Test DAC"
        sample_rate = 96000
        [preamp]
        gain_db = -3
        """
        try source.write(
            to: scratch.appendingPathComponent(AudioFXBundledConfigStore.configFileName),
            atomically: true,
            encoding: .utf8
        )
        let resolution = AudioFXBundledConfigStore.resolve(
            environment: [AudioFXBundledConfigStore.directoryOverrideVariable: scratch.path]
        )
        #expect(resolution.source == .existing)
        #expect(resolution.notes.isEmpty)
        #expect(resolution.config.device.outputDevice == "Test DAC")
        #expect(resolution.config.device.sampleRate == 96_000)
        #expect(resolution.config.preamp.gainDB == -3)
    }

    @Test
    func testCorruptConfigurationFallsBackToBuiltinWithoutThrowing() throws {
        let scratch = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: scratch) }
        try "not toml ][".write(
            to: scratch.appendingPathComponent(AudioFXBundledConfigStore.configFileName),
            atomically: true,
            encoding: .utf8
        )
        let resolution = AudioFXBundledConfigStore.resolve(
            environment: [AudioFXBundledConfigStore.directoryOverrideVariable: scratch.path]
        )
        #expect(resolution.source == .builtin)
        #expect(resolution.notes.count == 1)
        #expect(resolution.config == AudioFXBundledConfigStore.builtinFallbackConfig())
    }

    @Test
    func testMissingConfigurationWithoutTemplateFallsBackToBuiltin() throws {
        let scratch = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let target = scratch.appendingPathComponent("nested", isDirectory: true)
        let resolution = AudioFXBundledConfigStore.resolve(
            environment: [AudioFXBundledConfigStore.directoryOverrideVariable: target.path]
        )
        #expect(resolution.source == .builtin)
        #expect(resolution.notes.count == 1)
        #expect(FileManager.default.fileExists(atPath: target.path))
        #expect(resolution.config == AudioFXBundledConfigStore.builtinFallbackConfig())
    }

    @Test
    func testBuiltinFallbackConfigMatchesTheShippedDeviceContract() {
        let config = AudioFXBundledConfigStore.builtinFallbackConfig()
        #expect(config.device.inputDevice == AudioFXCaptureInput.systemAudio)
        #expect(config.device.outputDevice == "MacBook Pro Speakers")
        #expect(config.device.sampleRate == 48_000)
        #expect(config.device.bitDepth == 32)
        #expect(config.device.bufferSize == 512)
        #expect(config.device.micDevice == nil)
        #expect(config.eqBands.count == 10)
        #expect(config.eqBands.allSatisfy { $0.gainDB == 0 })
    }

    @Test
    func testLegacyDefaultIsMigratedAndPersistedWithoutChangingOtherSettings() throws {
        let scratch = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let url = scratch.appendingPathComponent(AudioFXBundledConfigStore.configFileName)
        let source = """
        [device]
        input = "BlackHole 2ch"
        output = "Test DAC"
        sample_rate = 96000
        [preamp]
        gain_db = -3
        """
        try source.write(to: url, atomically: true, encoding: .utf8)

        let resolution = AudioFXBundledConfigStore.resolve(
            environment: [AudioFXBundledConfigStore.directoryOverrideVariable: scratch.path]
        )

        #expect(resolution.config.device.inputDevice == AudioFXCaptureInput.systemAudio)
        #expect(resolution.config.device.outputDevice == "Test DAC")
        #expect(resolution.config.device.sampleRate == 96_000)
        #expect(resolution.config.preamp.gainDB == -3)
        #expect(resolution.notes.contains { $0.contains("Migrated") })
        #expect(try TOMLParser.parse(contentsOf: url.path).device.inputDevice == "System Audio")
    }
}

@Suite("Native system-audio capture token")
struct AudioFXCaptureInputTests {
    @Test
    func testSystemAudioMatchingIsPortableAndCaseInsensitive() {
        #expect(AudioFXCaptureInput.isSystemAudio("System Audio"))
        #expect(AudioFXCaptureInput.isSystemAudio("  system audio  "))
        #expect(!AudioFXCaptureInput.isSystemAudio("USB Interface"))
    }

    @Test
    func testNormalizationLeavesExplicitPhysicalInputsUntouched() {
        var config = AudioFXBundledConfigStore.builtinFallbackConfig()
        config.device.inputDevice = "USB Interface"
        let result = AudioFXCaptureInput.normalizedConfig(config)
        #expect(result.config == config)
        #expect(!result.migratedLegacyDefault)
    }
}

@Suite("Device mic configuration")
struct AudioFXMicDeviceConfigTests {
    private static let sourceWithMic = """
    [device]
    input = "BlackHole 2ch"
    output = "Test DAC"
    mic = "Shure MVX2U"
    sample_rate = 96000
    [preamp]
    gain_db = 0.0
    """

    private static let sourceWithoutMic = """
    [device]
    input = "BlackHole 2ch"
    output = "Test DAC"
    sample_rate = 96000
    [preamp]
    gain_db = 0.0
    """

    private func makeScratchDirectory() throws -> URL {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("audiofx-mic-config-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        return scratch
    }

    @Test
    func testParserReadsTheOptionalMicKey() throws {
        #expect(try TOMLParser.parse(source: Self.sourceWithMic).device.micDevice == "Shure MVX2U")
    }

    @Test
    func testParserReturnsNilForAbsentOrEmptyMic() throws {
        #expect(try TOMLParser.parse(source: Self.sourceWithoutMic).device.micDevice == nil)
        let emptyMic = Self.sourceWithoutMic.replacingOccurrences(
            of: "output = \"Test DAC\"",
            with: "output = \"Test DAC\"\nmic = \"\""
        )
        #expect(try TOMLParser.parse(source: emptyMic).device.micDevice == nil)
    }

    @Test
    func testDocumentRoundTripsMicEditsAndRemoval() throws {
        let scratch = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let url = scratch.appendingPathComponent("config.toml")
        try Self.sourceWithMic.write(to: url, atomically: true, encoding: .utf8)

        var document = try ConfigurationDocument.open(url: url)
        #expect(document.savedConfig.device.micDevice == "Shure MVX2U")

        var edited = document.savedConfig
        edited.device.micDevice = "USB Interface"
        try document.save(edited)
        #expect(document.source.contains("mic = \"USB Interface\""))
        #expect(try TOMLParser.parse(contentsOf: url.path).device.micDevice == "USB Interface")

        edited.device.micDevice = nil
        try document.save(edited)
        #expect(!document.source.contains("mic = "))
        #expect(try TOMLParser.parse(contentsOf: url.path).device.micDevice == nil)
    }

    @Test
    func testCreateRendersTheMicKey() throws {
        let scratch = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let url = scratch.appendingPathComponent("config.toml")
        var config = AudioFXBundledConfigStore.builtinFallbackConfig()
        config.device.micDevice = "Shure MVX2U"

        let document = try ConfigurationDocument.create(config: config, at: url)
        #expect(document.source.contains("mic = \"Shure MVX2U\""))
        #expect(try TOMLParser.parse(contentsOf: url.path) == config)
    }
}
