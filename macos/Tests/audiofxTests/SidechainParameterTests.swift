import AVFAudio
import AppKit
import Foundation
import Testing

@testable import audiofx

@Suite("Complete parameter sidebands", .serialized)
@MainActor
struct SidechainParameterTests {
    @Test func everyCatalogParameterIsExposedAndResolvesAgainstItsAudioUnit() async throws {
        let catalog = EffectCatalog.runtime()
        var checkedParameters = 0
        for effect in catalog.effects where effect.availabilityError == nil {
            var config = try Self.configuration()
            config.effects = ["effect": Config.EffectConfig(enabled: true, preGainDB: 0, effectType: effect.typeID, parameters: [:])]
            config.effectOrder = ["effect", "preamp", "eq"]
            let sources = AudioFXSidechainRouting.sourceMetricOptions(sourceID: "effect", config: config, catalog: catalog)
            let destinations = AudioFXSidechainRouting.parameterOptions(targetID: "effect", config: config, catalog: catalog)
            let identity = try #require(EffectCatalog.componentIdentity(for: effect.typeID))
            let node = AVAudioUnitEffect(audioComponentDescription: identity.componentDescription)
            let pipeline = AudioPipeline(config: config, verbose: false)
            pipeline.effectNodes["effect"] = node
            for parameter in effect.parameters {
                let metric = AudioFXSidechainSourceMetric.parameter(parameter.key).rawValue
                #expect(sources.contains { $0.id == metric }, "Missing source \(effect.typeID).\(parameter.key)")
                #expect(destinations.contains { $0.id == parameter.key } == parameter.isWritable, "Wrong destination availability for \(effect.typeID).\(parameter.key)")
                #expect(AudioFXSidechainRouting.sourceMetricIsAvailable(metric, sourceID: "effect", effects: config.effects, config: config, catalog: catalog))
                let resolved = pipeline.sidechainAUParameter(instanceID: "effect", key: parameter.key)
                let native = try #require(
                    resolved,
                    "Unresolved \(effect.typeID).\(parameter.key): expected=\(String(describing: parameter.auAddress)), cached=\(String(describing: pipeline.sidechainParameterBindings["effect"]?.addresses[parameter.key])), addresses=\(node.auAudioUnit.parameterTree?.allParameters.map(\.address) ?? [])"
                )
                #expect(native.address == parameter.auAddress)
                let measured = try #require(pipeline.measuredSidechainActivityDB(source: "effect", metric: metric))
                #expect(measured == Double(native.value))
                if parameter.isWritable {
                    let target = AudioFXSidechainTarget.effectParameter(instanceID: "effect", parameterKey: parameter.key)
                    let baseline = Double(native.value)
                    pipeline.sidechainParameterBaselines[target] = baseline
                    let requested = parameter.minimumValue + (parameter.maximumValue - parameter.minimumValue) * 0.37
                    pipeline.applySidechainOffsets([target: requested - baseline])
                    try await Task.sleep(for: .milliseconds(5))
                    let applied = try #require(pipeline.measuredSidechainActivityDB(source: "effect", metric: metric))
                    let current = try #require(pipeline.sidechainAUParameter(instanceID: "effect", key: parameter.key))
                    let expected = Double(pipeline.constrainedSidechainValue(requested, parameter: current, instanceID: "effect", key: parameter.key))
                    #expect(abs(applied - expected) <= max(1, abs(expected)) * 1e-6, "Write did not reach \(effect.typeID).\(parameter.key)")
                    #expect(parameter.contains(applied), "Out-of-range write \(effect.typeID).\(parameter.key)")
                    #expect(parameter.acceptsDiscreteValue(applied), "Fractional discrete write \(effect.typeID).\(parameter.key)")
                    #expect(pipeline.currentSidechainValue(for: target) == applied)
                    pipeline.applySidechainOffsets([:])
                    try await Task.sleep(for: .milliseconds(5))
                }
                checkedParameters += 1
            }
            await Task.yield()
        }
        #expect(checkedParameters > 150)
        print("Sidechain catalog coverage: \(catalog.effects.filter { $0.availabilityError == nil }.count) effects, \(checkedParameters) parameters")
    }

    @Test(arguments: [-12.0, 0.0, 12.0])
    func invertReversesBothSigns(_ source: Double) throws {
        var route = try Self.configuration().sidechainRoutes[0]
        route.amountMultiplier = 2
        let normal = AudioFXSidechainRouting.routeOffsets(routes: [route], activityDBBySource: [route.source: source])
        #expect(normal[AudioFXSidechainRouting.routeKey(route)] == source * 2)
        route.inverted = true
        let inverted = AudioFXSidechainRouting.routeOffsets(routes: [route], activityDBBySource: [route.source: source])
        #expect(inverted[AudioFXSidechainRouting.routeKey(route)] == -source * 2)
    }

    @Test func stereoWidthParametersAndInvertWorkFromTheActualUI() async throws {
        let config = try Self.configuration()
        let catalog = EffectCatalog.runtime()
        let model = AudioFXEditorModel(config: config, catalog: catalog)
        let page = AudioFXSidechainPageViewController(model: model, catalog: catalog)
        page.loadView()
        let source = try #require(Self.views(in: page.view).compactMap { $0 as? NSPopUpButton }.first { $0.accessibilityLabel() == "Sidechain source signal" })
        for key in ["width_percent", "enhancement_low_hz", "enhancement_high_hz", "speed", "output_db", "pre_gain_db"] {
            #expect(source.itemArray.contains { ($0.representedObject as? String) == "parameter:\(key)" }, "Missing Stereo Width source \(key)")
        }
        let item = try #require(source.itemArray.first { ($0.representedObject as? String) == "parameter:width_percent" })
        source.select(item)
        #expect(source.sendAction(source.action, to: source.target))
        #expect(model.config.sidechainRoutes[0].sourceMetric == "parameter:width_percent")
        let invert = try #require(Self.views(in: page.view).compactMap { $0 as? NSButton }.first { $0.title == "Invert" })
        invert.performClick(nil)
        #expect(model.config.sidechainRoutes[0].inverted)
        page.updateFromModel()
        let route = model.config.sidechainRoutes[0]
        let routeKey = AudioFXSidechainRouting.routeKey(route)
        page.updateLiveMeters(Self.snapshot(route: route, source: 150, offset: -1.5, live: 10.5))
        let labels = Self.views(in: page.view).compactMap { ($0 as? NSTextField)?.stringValue }
        #expect(labels.contains { $0.contains("SOURCE +150 %") && $0.contains("SEND -1.50 dB") && $0.contains("LIVE +10.50 dB") })
        #expect(routeKey.hasSuffix("|inverted"))
        if let capturePath = ProcessInfo.processInfo.environment["AUDIOFX_SIDEBAND_CAPTURE"] {
            let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 960, height: 950), styleMask: [.titled, .resizable, .closable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentViewController = AudioFXWindowViewportController(contentController: page)
            window.contentMinSize = .zero
            window.setContentSize(NSSize(width: 960, height: 950))
            window.makeKeyAndOrderFront(nil)
            defer { window.close() }
            try await Task.sleep(for: .milliseconds(200))
            window.displayIfNeeded()
            let capture = Process()
            capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            capture.arguments = ["-x", "-o", "-l", String(window.windowNumber), capturePath]
            try capture.run()
            capture.waitUntilExit()
            #expect(capture.terminationStatus == 0)
        }
    }

    @Test func parameterSourceChangesReachTheDestinationAndRemovalRestoresBaseline() throws {
        var config = try Self.configuration()
        config.sidechainRoutes[0].inverted = true
        StereoWidthAudioUnit.register()
        let node = AVAudioUnitEffect(audioComponentDescription: StereoWidthAudioUnit.componentDescription)
        let pipeline = AudioPipeline(config: config, verbose: false)
        pipeline.effectNodes["stereo_width"] = node
        let width = try #require(pipeline.sidechainAUParameter(instanceID: "stereo_width", key: "width_percent"))
        let routeKey = AudioFXSidechainRouting.routeKey(config.sidechainRoutes[0])
        pipeline.setMeteringEnabled(false)
        for value: Float in [150, 50, 200] {
            width.value = value
            pipeline.sidechainSmoothedActivityDBByRoute[routeKey] = Double(value)
            pipeline.updateSidechainRouting()
            #expect(abs((pipeline.currentSidechainValue(for: .equalizerBand(0)) ?? 0) - (12 - Double(value) * 0.01)) < 1e-6)
            #expect(pipeline.sidechainSourceSnapshot()[routeKey] == Double(value))
        }
        pipeline.config.sidechainRoutes = []
        pipeline.updateSidechainRouting()
        #expect(pipeline.currentSidechainValue(for: .equalizerBand(0)) == 12)
    }

    @Test func allEQControlsAreSourcesAndDestinations() throws {
        let config = try Self.configuration()
        let catalog = EffectCatalog.runtime()
        let sources = AudioFXSidechainRouting.sourceMetricOptions(sourceID: "eq", config: config, catalog: catalog)
        let targets = AudioFXSidechainRouting.parameterOptions(targetID: "eq", config: config, catalog: catalog)
        for parameter in AudioFXSidechainEQParameter.allCases {
            let key = AudioFXSidechainRouting.equalizerParameter(index: 0, parameter: parameter)
            #expect(sources.contains { $0.id == "parameter:\(key)" })
            #expect(targets.contains { $0.id == key })
        }
    }

    @Test func invertedParameterRoutesRoundTripAndRejectInvalidSelections() throws {
        var config = try Self.configuration()
        config.sidechainRoutes[0].inverted = true
        let directory = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".work")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("all-parameter-sidechains-\(UUID().uuidString).toml")
        var document = try ConfigurationDocument.create(config: config, at: url)
        #expect(try ConfigurationDocument.open(url: url).savedConfig == config)
        #expect(document.source.contains("invert = true"))
        #expect(throws: TOMLError.self) { try TOMLParser.parse(source: document.source.replacingOccurrences(of: "invert = true", with: "invert = 1")) }
        config.sidechainRoutes[0].inverted = false
        try document.save(config)
        #expect(try ConfigurationDocument.open(url: url).savedConfig == config)
        config.sidechainRoutes[0].sourceMetric = "parameter:not_a_parameter"
        #expect(ConfigurationValidator.validate(config, catalog: EffectCatalog.runtime()).contains { $0.code == "sidechain_source_metric" })
        config.sidechainRoutes[0].sourceMetric = "parameter:width_percent"
        config.sidechainRoutes[0].parameter = "band_2_frequency"
        #expect(ConfigurationValidator.validate(config, catalog: EffectCatalog.runtime()).contains { $0.code == "sidechain_eq_band" })
    }

    @Test func positiveAndNegativeEnvelopesHaveMatchingAttackAndRelease() {
        for previous in [0.0, 6, 12] {
            for current in [0.0, 6, 12] {
                let positive = AudioFXSidechainRouting.smoothActivityDB(previous: previous, current: current, elapsed: 0.02, attackMs: 20, releaseMs: 250)
                let negative = AudioFXSidechainRouting.smoothActivityDB(previous: -previous, current: -current, elapsed: 0.02, attackMs: 20, releaseMs: 250)
                #expect(abs(positive + negative) < 1e-12)
            }
        }
    }

    private static func configuration() throws -> Config {
        try TOMLParser.parse(
            source: """
                [device]
                input = "Input"
                output = "Output"
                [preamp]
                gain_db = 0
                [effects.stereo_width]
                enabled = true
                width_percent = 150
                [[eq.band]]
                frequency = 53
                gain_db = 12
                bandwidth = 5.15
                [order]
                1 = "stereo_width"
                2 = "eq"
                3 = "preamp"
                [[sidechain]]
                source = "stereo_width"
                source_metric = "parameter:width_percent"
                target = "eq"
                parameter = "band_1_gain_db"
                amount_percent = 1
                """)
    }

    private static func snapshot(route: Config.SidechainRoute, source: Double, offset: Float, live: Double) -> LevelsWindowSnapshot {
        LevelsWindowSnapshot(
            rows: [], netChainDB: nil, sessionPeakDB: nil, clipCount: 0, bufferFillFrames: 0, bufferTargetFrames: 0,
            underrunFrames: 0, overrunFrames: 0, driftCorrectionFrames: 0, uptime: 1,
            sidechainOffsetsByRoute: [AudioFXSidechainRouting.routeKey(route): offset],
            sidechainSourceValuesByRoute: [AudioFXSidechainRouting.routeKey(route): source],
            sidechainTargetValues: ["eq|band_1_gain_db": live]
        )
    }

    private static func views(in root: NSView) -> [NSView] {
        [root] + root.subviews.flatMap { views(in: $0) }
    }
}
