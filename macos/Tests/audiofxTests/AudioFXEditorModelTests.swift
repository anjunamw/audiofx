import Foundation
import Testing

@testable import audiofx

@MainActor
private final class EditorApplyRecorder {
    var requests: [AudioFXConfigurationApplyRequest] = []
    var routeConfigs: [Config] = []
    var routeOutputDeviceUIDs: [String?] = []
    var openedDocuments: [(URL, Config)] = []
    var failConfigurationApply = false
    var failConfigurationAtPreampGainDB: Double?
    var failRouteApply = false
    var failDocumentOpen = false

    var callbacks: AudioFXEditorCallbacks {
        AudioFXEditorCallbacks(
            onApplyConfiguration: { [weak self] request in
                guard let self else { return }
                requests.append(request)
                if failConfigurationApply
                    || request.config.preamp.gainDB == failConfigurationAtPreampGainDB
                {
                    throw EditorApplyTestError.requestedFailure
                }
            },
            onApplyRoute: { [weak self] config, outputDeviceUID in
                guard let self else { return }
                routeConfigs.append(config)
                routeOutputDeviceUIDs.append(outputDeviceUID)
                if failRouteApply { throw EditorApplyTestError.requestedFailure }
            },
            onDocumentOpened: { [weak self] url, config in
                guard let self else { return }
                openedDocuments.append((url, config))
                if failDocumentOpen { throw EditorApplyTestError.requestedFailure }
            }
        )
    }
}

private enum EditorApplyTestError: Error {
    case requestedFailure
    case timedOut
}

@MainActor
private final class GatedApplyRecorder {
    var requests: [AudioFXConfigurationApplyRequest] = []
    var activeHandlerCount = 0
    var maximumConcurrentHandlerCount = 0
    var blockedGainDB: Double?
    var failingGainDB: Double?
    var blockedParameterKey: String?
    var failingParameterKey: String?
    private var releaseContinuation: CheckedContinuation<Void, Never>?

    var callbacks: AudioFXEditorCallbacks {
        AudioFXEditorCallbacks(onApplyConfiguration: { [weak self] request in
            guard let self else { return }
            requests.append(request)
            activeHandlerCount += 1
            maximumConcurrentHandlerCount = max(maximumConcurrentHandlerCount, activeHandlerCount)
            defer { activeHandlerCount -= 1 }

            if blockedGainDB.map({ request.config.preamp.gainDB == $0 }) == true
                || blockedParameterKey.map({ request.target?.parameterKey == $0 }) == true
            {
                await withCheckedContinuation { continuation in
                    releaseContinuation = continuation
                }
            }
            if failingGainDB.map({ request.config.preamp.gainDB == $0 }) == true
                || failingParameterKey.map({ request.target?.parameterKey == $0 }) == true
            {
                throw EditorApplyTestError.requestedFailure
            }
        })
    }

    func releaseBlockedApply() {
        let continuation = releaseContinuation
        releaseContinuation = nil
        continuation?.resume()
    }
}

@Suite("Thread-safe live editor application")
struct AudioFXEditorModelTests {
    @Test @MainActor
    func effectLibraryCreatesNumbersEnablesAndRemovesIndependentInstances() throws {
        let descriptor = Self.effectDescriptor(
            typeID: "delay",
            parameters: [Self.parameter(key: "mix", address: 1)]
        )
        let model = AudioFXEditorModel(config: try Self.baseConfig())

        let first = model.addEffectInstance(descriptor: descriptor)
        let second = model.addEffectInstance(descriptor: descriptor)
        #expect(first == "delay")
        #expect(second == "delay_2")
        #expect(model.config.effects[first]?.enabled == true)
        #expect(model.config.effects[second]?.enabled == true)
        #expect(model.config.effectOrder == ["delay", "delay_2"])

        model.removeEffectInstance(first)
        #expect(model.config.effects[first] == nil)
        #expect(model.config.effects[second] != nil)
        #expect(model.config.effectOrder == ["delay_2"])
    }

    @Test @MainActor
    func renamingAnInstanceStoresADisplayNameWithoutRebuilding() throws {
        let descriptor = Self.effectDescriptor(
            typeID: "auto_gain",
            parameters: [Self.parameter(key: "gate_db", address: 2)]
        )
        let model = AudioFXEditorModel(config: try Self.baseConfig())
        let first = model.addEffectInstance(descriptor: descriptor)
        let second = model.addEffectInstance(descriptor: descriptor)
        model.setEffectDisplayName(instanceID: second, name: "Friday Peak Limiter")
        #expect(model.config.effects[second]?.name == "Friday Peak Limiter")
        #expect(
            AudioFXDisplayFormatter.instanceDisplayName(
                instanceID: second,
                typeID: "auto_gain",
                customName: model.config.effects[second]?.name,
                typeLabel: "auto_gain"
            ) == "Friday Peak Limiter"
        )

        model.setEffectDisplayName(instanceID: second, name: "  ")
        #expect(model.config.effects[second]?.name == nil)
        model.setEffectDisplayName(instanceID: first, name: "Auto Gain")
        #expect(model.config.effects[first]?.name == nil)
    }

    @Test @MainActor
    func liveUpdateTargetNamesTheKeyTheEditActuallyStored() async throws {
        let canonical = EffectParameterDescriptor(
            key: "dry_wet_mix",
            label: "Dry/Wet Mix",
            auAddress: 7,
            valueKind: .number,
            minimumValue: 0,
            maximumValue: 100,
            defaultValue: 50,
            unit: .percent,
            displayScale: .linear,
            choices: [],
            aliases: ["wet_dry_mix"],
            help: nil,
            isWritable: true
        )
        let descriptor = Self.effectDescriptor(typeID: "delay", parameters: [canonical])
        var config = try Self.baseConfig()
        config.effects["delay"] = Config.EffectConfig(
            enabled: true,
            preGainDB: 0,
            effectType: "delay",
            parameters: ["wet_dry_mix": 25]
        )
        config.effectOrder = ["delay"]
        let recorder = EditorApplyRecorder()
        let model = AudioFXEditorModel(config: config, callbacks: recorder.callbacks)

        model.setEffectParameter(
            instanceID: "delay",
            descriptor: descriptor,
            parameter: canonical,
            value: 40
        )
        try await Self.waitUntil { recorder.requests.count == 1 }

        let request = try #require(recorder.requests.first)
        let target = try #require(request.target)
        #expect(target.parameterKey == "wet_dry_mix")
        #expect(request.config.effects["delay"]?.parameters[target.parameterKey] == 40)
        #expect(model.config.effects["delay"]?.parameters.keys.sorted() == ["wet_dry_mix"])
    }

    @Test @MainActor
    func editsDroppedDuringValidationErrorForceAFullApplyOnRecovery() async throws {
        let catalog = EffectCatalog.runtime()
        let descriptor = try #require(catalog.effect(typeID: "true_multiband_compressor"))
        let endParameter = try #require(descriptor.parameter(forConfigKey: "end_1"))
        let thresholdParameter = try #require(descriptor.parameter(forConfigKey: "threshold_1"))
        var config = try Self.baseConfig()
        config.effects["true_multiband_compressor"] = Config.EffectConfig(
            enabled: true,
            preGainDB: 0,
            effectType: "true_multiband_compressor",
            parameters: ["band_count": 1, "start_1": 200, "end_1": 2_250, "threshold_1": 0]
        )
        config.effectOrder = ["true_multiband_compressor"]
        let recorder = EditorApplyRecorder()
        let model = AudioFXEditorModel(config: config, catalog: catalog, callbacks: recorder.callbacks)

        model.setEffectParameter(
            instanceID: "true_multiband_compressor",
            descriptor: descriptor,
            parameter: endParameter,
            value: 150
        )
        try await Self.waitUntil { model.statusIsError }
        model.setEffectParameter(
            instanceID: "true_multiband_compressor",
            descriptor: descriptor,
            parameter: thresholdParameter,
            value: -12
        )
        try await Task.sleep(for: .milliseconds(250))
        #expect(recorder.requests.isEmpty)

        model.setEffectParameter(
            instanceID: "true_multiband_compressor",
            descriptor: descriptor,
            parameter: endParameter,
            value: 2_250
        )
        try await Self.waitUntil { recorder.requests.count == 1 && !model.statusIsError }

        let request = try #require(recorder.requests.first)
        #expect(request.target == nil, "recovery after dropped edits must apply the complete configuration")
        #expect(request.config.effects["true_multiband_compressor"]?.parameters["threshold_1"] == -12)
        #expect(request.config.effects["true_multiband_compressor"]?.parameters["end_1"] == 2_250)
    }

    @Test @MainActor
    func deviceChangesStayStagedUntilExplicitApply() async throws {
        let recorder = EditorApplyRecorder()
        let model = AudioFXEditorModel(config: try Self.baseConfig(), callbacks: recorder.callbacks)

        model.mutateDevice { $0.outputDevice = "Replacement DAC" }
        #expect(model.routeNeedsApply)
        #expect(recorder.routeConfigs.isEmpty)

        await model.applyRouteNow()
        #expect(recorder.routeConfigs.count == 1)
        #expect(recorder.routeConfigs.first?.device.outputDevice == "Replacement DAC")
        #expect(!model.routeNeedsApply)
    }

    @Test @MainActor
    func failedRouteApplyKeepsTheDraftStaged() async throws {
        let recorder = EditorApplyRecorder()
        recorder.failRouteApply = true
        let model = AudioFXEditorModel(config: try Self.baseConfig(), callbacks: recorder.callbacks)

        model.mutateDevice { $0.bitDepth = 24 }
        await model.applyRouteNow()

        #expect(model.routeNeedsApply)
        #expect(model.appliedRouteConfig.bitDepth == 32)
        #expect(model.config.device.bitDepth == 24)
        #expect(model.statusIsError)
    }

    @Test @MainActor
    func sameNameOutputUIDSwitchIsTransientButRequiresAndReachesRouteApply() async throws {
        let recorder = EditorApplyRecorder()
        let initial = try Self.baseConfig()
        let model = AudioFXEditorModel(
            config: initial,
            initialAppliedOutputDeviceUID: "uid-a",
            callbacks: recorder.callbacks
        )

        model.stageOutputDevice(name: initial.device.outputDevice, uid: "uid-b")

        #expect(model.config == initial)
        #expect(!model.isDirty)
        #expect(model.routeNeedsApply)
        #expect(model.stagedOutputDeviceUID == "uid-b")
        await model.applyRouteNow()

        #expect(recorder.routeConfigs.count == 1)
        #expect(recorder.routeOutputDeviceUIDs == ["uid-b"])
        #expect(model.appliedOutputDeviceUID == "uid-b")
        #expect(!model.routeNeedsApply)

        model.stageOutputDevice(name: initial.device.outputDevice, uid: "uid-c")
        #expect(model.routeNeedsApply)
        model.replace(
            config: initial,
            markSaved: true,
            appliedRoute: initial.device,
            appliedOutputDeviceUID: "uid-c"
        )
        #expect(model.stagedOutputDeviceUID == "uid-c")
        #expect(model.appliedOutputDeviceUID == "uid-c")
        #expect(!model.routeNeedsApply)
    }

    @Test @MainActor
    func failedLiveApplyRollsBackTheExactCurrentRevision() async throws {
        let recorder = EditorApplyRecorder()
        recorder.failConfigurationApply = true
        let model = AudioFXEditorModel(config: try Self.baseConfig(), callbacks: recorder.callbacks)

        model.mutateLive { $0.preamp.gainDB = -9 }
        // Runtime catalog discovery and AppKit page construction run on the
        // same actor in other tests, so wait on the observable outcome rather
        // than a fixed window around the model's 80 ms debounce.
        try await Self.waitUntil { recorder.requests.count == 1 && model.statusIsError }

        #expect(recorder.requests.count == 1)
        #expect(recorder.requests.first?.impact == .realtimeParameter)
        #expect(model.config.preamp.gainDB == 0)
        #expect(model.statusIsError)
    }

    @Test @MainActor
    func rapidDebouncedFailureRollsBackToLastConfirmedRuntimeNotPreviousKeystroke() async throws {
        let recorder = EditorApplyRecorder()
        recorder.failConfigurationAtPreampGainDB = -3
        let model = AudioFXEditorModel(config: try Self.baseConfig(), callbacks: recorder.callbacks)

        model.mutateLive { $0.preamp.gainDB = -1 }
        try await Self.waitUntil { recorder.requests.count == 1 }
        #expect(model.confirmedRuntimeConfig.preamp.gainDB == -1)

        // Preserve this unrelated staged route while B is canceled and C fails.
        model.mutateDevice { $0.bitDepth = 24 }
        model.mutateLive { $0.preamp.gainDB = -2 }
        model.mutateLive { $0.preamp.gainDB = -3 }
        try await Self.waitUntil { recorder.requests.count == 2 && model.statusIsError }

        #expect(recorder.requests.map(\.config.preamp.gainDB) == [-1, -3])
        #expect(model.config.preamp.gainDB == -1)
        #expect(model.config.device.bitDepth == 24)
        #expect(model.routeNeedsApply)
    }

    @Test @MainActor
    func enteredApplyIsSerializedBeforeNewerFailureAndBecomesRollbackBaseline() async throws {
        let recorder = GatedApplyRecorder()
        recorder.blockedGainDB = -1
        recorder.failingGainDB = -2
        let model = AudioFXEditorModel(config: try Self.baseConfig(), callbacks: recorder.callbacks)

        model.mutateLive { $0.preamp.gainDB = -1 }
        try await Self.waitUntil { recorder.requests.count == 1 }
        #expect(recorder.activeHandlerCount == 1)

        model.mutateLive { $0.preamp.gainDB = -2 }
        try await Task.sleep(for: .milliseconds(150))
        #expect(recorder.requests.map(\.config.preamp.gainDB) == [-1])
        #expect(recorder.maximumConcurrentHandlerCount == 1)

        recorder.releaseBlockedApply()
        try await Self.waitUntil { recorder.requests.count == 2 && model.statusIsError }

        #expect(recorder.requests.map(\.config.preamp.gainDB) == [-1, -2])
        #expect(recorder.maximumConcurrentHandlerCount == 1)
        #expect(model.confirmedRuntimeConfig.preamp.gainDB == -1)
        #expect(model.config.preamp.gainDB == -1)
    }

    @Test @MainActor
    func coalescingDifferentEffectParametersRequestsFullLiveApplication() async throws {
        let recorder = EditorApplyRecorder()
        let descriptor = Self.effectDescriptor(
            typeID: "test_effect",
            parameters: [
                Self.parameter(key: "first", address: 1),
                Self.parameter(key: "second", address: 2),
            ]
        )
        var config = try Self.baseConfig()
        config.effects["effect"] = Config.EffectConfig(
            enabled: true,
            preGainDB: 0,
            effectType: descriptor.typeID,
            parameters: ["first": 0, "second": 0]
        )
        config.effectOrder = ["effect"]
        let model = AudioFXEditorModel(
            config: config,
            catalog: EffectCatalog(effects: [descriptor]),
            callbacks: recorder.callbacks
        )

        model.setEffectParameter(
            instanceID: "effect",
            descriptor: descriptor,
            parameter: descriptor.parameters[0],
            value: 3
        )
        model.setEffectParameter(
            instanceID: "effect",
            descriptor: descriptor,
            parameter: descriptor.parameters[1],
            value: 4
        )
        try await Self.waitUntil { recorder.requests.count == 1 }

        #expect(recorder.requests[0].target == nil)
        #expect(recorder.requests[0].config.effects["effect"]?.parameters["first"] == 3)
        #expect(recorder.requests[0].config.effects["effect"]?.parameters["second"] == 4)
    }

    @Test @MainActor
    func failedPredecessorForcesDifferentTargetToApplyTheCompleteCandidate() async throws {
        let recorder = GatedApplyRecorder()
        recorder.blockedParameterKey = "first"
        recorder.failingParameterKey = "first"
        let descriptor = Self.effectDescriptor(
            typeID: "test_effect",
            parameters: [
                Self.parameter(key: "first", address: 1),
                Self.parameter(key: "second", address: 2),
            ]
        )
        var config = try Self.baseConfig()
        config.effects["effect"] = Config.EffectConfig(
            enabled: true,
            preGainDB: 0,
            effectType: descriptor.typeID,
            parameters: ["first": 0, "second": 0]
        )
        config.effectOrder = ["effect"]
        let model = AudioFXEditorModel(
            config: config,
            catalog: EffectCatalog(effects: [descriptor]),
            callbacks: recorder.callbacks
        )

        model.setEffectParameter(
            instanceID: "effect",
            descriptor: descriptor,
            parameter: descriptor.parameters[0],
            value: 1
        )
        try await Self.waitUntil { recorder.requests.count == 1 }

        model.setEffectParameter(
            instanceID: "effect",
            descriptor: descriptor,
            parameter: descriptor.parameters[1],
            value: 2
        )
        try await Task.sleep(for: .milliseconds(150))
        #expect(recorder.requests.count == 1)

        recorder.releaseBlockedApply()
        try await Self.waitUntil { recorder.requests.count == 2 }

        #expect(recorder.requests[0].target?.parameterKey == "first")
        #expect(recorder.requests[1].target == nil)
        #expect(recorder.requests[1].config.effects["effect"]?.parameters["first"] == 1)
        #expect(recorder.requests[1].config.effects["effect"]?.parameters["second"] == 2)
        #expect(recorder.maximumConcurrentHandlerCount == 1)
        #expect(model.confirmedRuntimeConfig.effects["effect"]?.parameters["first"] == 1)
        #expect(model.confirmedRuntimeConfig.effects["effect"]?.parameters["second"] == 2)
        #expect(!model.statusIsError)
    }

    @Test @MainActor
    func disabledEffectDraftIsNotAppliedAndSurvivesFailedEnable() async throws {
        let recorder = EditorApplyRecorder()
        let descriptor = Self.effectDescriptor(
            typeID: "peak_limiter",
            parameters: [Self.parameter(key: "attack_time", address: 7)]
        )
        let model = AudioFXEditorModel(config: try Self.baseConfig(), callbacks: recorder.callbacks)

        model.setEffectParameter(
            instanceID: "limiter",
            descriptor: descriptor,
            parameter: descriptor.parameters[0],
            value: 0.004
        )
        model.setEffectPreGain(instanceID: "limiter", descriptor: descriptor, value: -2)

        #expect(recorder.requests.isEmpty)
        #expect(model.config.effects["limiter"]?.enabled == false)
        #expect(model.config.effects["limiter"]?.parameters["attack_time"] == 0.004)
        #expect(model.confirmedRuntimeConfig.effects["limiter"]?.preGainDB == -2)
        #expect(model.statusMessage.contains("when the effect is enabled"))

        recorder.failConfigurationApply = true
        model.setEffectEnabled(instanceID: "limiter", descriptor: descriptor, enabled: true)
        try await Self.waitUntil { recorder.requests.count == 1 && model.statusIsError }

        #expect(recorder.requests[0].impact == .graphRebuild)
        #expect(recorder.requests[0].config.effects["limiter"]?.enabled == true)
        #expect(recorder.requests[0].config.effects["limiter"]?.preGainDB == -2)
        #expect(recorder.requests[0].config.effects["limiter"]?.parameters["attack_time"] == 0.004)
        #expect(model.config.effects["limiter"]?.enabled == false)
        #expect(model.config.effects["limiter"]?.preGainDB == -2)
        #expect(model.config.effects["limiter"]?.parameters["attack_time"] == 0.004)
    }

    @Test @MainActor
    func nilAddressParameterDoesNotCollideWithAnotherInferredKey() throws {
        let descriptor = Self.effectDescriptor(
            typeID: "peak_limiter",
            parameters: [
                Self.parameter(key: "first_inferred", address: nil),
                Self.parameter(key: "second_inferred", address: nil),
            ]
        )
        let model = AudioFXEditorModel(config: try Self.baseConfig())

        model.setEffectParameter(
            instanceID: "limiter",
            descriptor: descriptor,
            parameter: descriptor.parameters[0],
            value: 1
        )
        model.setEffectParameter(
            instanceID: "limiter",
            descriptor: descriptor,
            parameter: descriptor.parameters[1],
            value: 2
        )

        #expect(model.config.effects["limiter"]?.parameters["first_inferred"] == 1)
        #expect(model.config.effects["limiter"]?.parameters["second_inferred"] == 2)
        #expect(model.config.effects["limiter"]?.parameters.count == 2)
    }

    @Test @MainActor
    func structuralEditRequestsGraphRebuild() async throws {
        let recorder = EditorApplyRecorder()
        let model = AudioFXEditorModel(config: try Self.baseConfig(), callbacks: recorder.callbacks)

        model.mutateStructure { $0.effectOrder = ["preamp"] }
        try await Task.sleep(for: .milliseconds(5))

        #expect(recorder.requests.count == 1)
        #expect(recorder.requests.first?.impact == .graphRebuild)
        #expect(recorder.requests.first?.config.effectOrder == ["preamp"])
    }

    @Test @MainActor
    func failedDocumentOpenPreservesPriorDraftDocumentAndSaveBaseline() async throws {
        let directory = try Self.temporaryDirectory(prefix: "audiofx-open-rollback")
        defer { try? FileManager.default.removeItem(at: directory) }
        let oldURL = directory.appendingPathComponent("old.toml")
        let newURL = directory.appendingPathComponent("new.toml")
        try Self.baseSource.write(to: oldURL, atomically: true, encoding: .utf8)
        let newSource = Self.baseSource
            .replacingOccurrences(of: "Test DAC", with: "Opened DAC")
            .replacingOccurrences(of: "gain_db = 0.0", with: "gain_db = -8.0")
        try newSource.write(to: newURL, atomically: true, encoding: .utf8)

        let recorder = EditorApplyRecorder()
        recorder.failDocumentOpen = true
        let model = AudioFXEditorModel(
            config: try Self.baseConfig(),
            sourceURL: oldURL,
            callbacks: recorder.callbacks
        )
        model.mutateLive { $0.preamp.gainDB = -4 }
        let priorRevision = model.revision

        await model.openNow(url: newURL)

        #expect(recorder.openedDocuments.count == 1)
        #expect(model.sourceURL == oldURL)
        #expect(model.config.preamp.gainDB == -4)
        #expect(model.savedConfig.preamp.gainDB == 0)
        #expect(model.isDirty)
        #expect(model.revision == priorRevision)
        #expect(model.appliedRouteConfig.outputDevice == "Test DAC")
        #expect(model.statusIsError)

        // Saving after the failed Open must still target the original document.
        _ = try model.saveForShutdown()
        #expect(try TOMLParser.parse(contentsOf: oldURL.path).preamp.gainDB == -4)
        #expect(try String(contentsOf: newURL, encoding: .utf8) == newSource)
    }

    @Test @MainActor
    func successfulDocumentOpenCommitsDocumentButLeavesDifferentRouteStaged() async throws {
        let directory = try Self.temporaryDirectory(prefix: "audiofx-open-commit")
        defer { try? FileManager.default.removeItem(at: directory) }
        let oldURL = directory.appendingPathComponent("old.toml")
        let newURL = directory.appendingPathComponent("new.toml")
        try Self.baseSource.write(to: oldURL, atomically: true, encoding: .utf8)
        let newSource = Self.baseSource
            .replacingOccurrences(of: "Test DAC", with: "Opened DAC")
            .replacingOccurrences(of: "gain_db = 0.0", with: "gain_db = -8.0")
        try newSource.write(to: newURL, atomically: true, encoding: .utf8)
        let recorder = EditorApplyRecorder()
        let model = AudioFXEditorModel(
            config: try Self.baseConfig(),
            sourceURL: oldURL,
            callbacks: recorder.callbacks
        )

        await model.openNow(url: newURL)

        #expect(recorder.openedDocuments.count == 1)
        #expect(model.sourceURL == newURL)
        #expect(model.config.preamp.gainDB == -8)
        #expect(model.savedConfig == model.config)
        #expect(!model.isDirty)
        #expect(model.appliedRouteConfig.outputDevice == "Test DAC")
        #expect(model.config.device.outputDevice == "Opened DAC")
        #expect(model.routeNeedsApply)
        #expect(model.confirmedRuntimeConfig.preamp.gainDB == -8)
    }

    @Test @MainActor
    func authoritativeExternalReloadMarksExactRouteAppliedAndCancelsPendingEdit() async throws {
        let recorder = EditorApplyRecorder()
        let model = AudioFXEditorModel(config: try Self.baseConfig(), callbacks: recorder.callbacks)
        model.mutateLive { $0.preamp.gainDB = -10 }

        var reloaded = try Self.baseConfig()
        reloaded.preamp.gainDB = -3
        reloaded.device.outputDevice = "Reloaded DAC"
        model.replace(
            config: reloaded,
            markSaved: true,
            appliedRoute: reloaded.device
        )
        try await Task.sleep(for: .milliseconds(150))

        #expect(recorder.requests.isEmpty)
        #expect(model.config == reloaded)
        #expect(model.confirmedRuntimeConfig == reloaded)
        #expect(!model.isDirty)
        #expect(!model.routeNeedsApply)

        var staged = reloaded
        staged.device.outputDevice = "Future DAC"
        model.replace(
            config: staged,
            markSaved: true,
            appliedRoute: reloaded.device
        )
        #expect(model.config.device.outputDevice == "Future DAC")
        #expect(model.appliedRouteConfig.outputDevice == "Reloaded DAC")
        #expect(model.routeNeedsApply)
        #expect(model.confirmedRuntimeConfig.device.outputDevice == "Reloaded DAC")
    }

    @Test @MainActor
    func liveEditsDoNotTouchDiskUntilExplicitSave() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("audiofx-model-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("config.toml")
        let source = Self.baseSource
        try source.write(to: url, atomically: true, encoding: .utf8)
        let model = AudioFXEditorModel(config: try Self.baseConfig(), sourceURL: url)

        model.mutateLive { $0.preamp.gainDB = -12.5 }
        #expect(model.isDirty)
        #expect(try String(contentsOf: url, encoding: .utf8) == source)

        model.save()
        let persisted = try TOMLParser.parse(contentsOf: url.path)
        #expect(persisted.preamp.gainDB == -12.5)
        #expect(!model.isDirty)
    }

    @Test @MainActor
    func shutdownSaveUsesOpenBaselineAndRejectsExternalEdit() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("audiofx-shutdown-save-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("config.toml")
        try Self.baseSource.write(to: url, atomically: true, encoding: .utf8)
        let model = AudioFXEditorModel(config: try Self.baseConfig(), sourceURL: url)
        model.mutateLive { $0.preamp.gainDB = -4 }

        let externalSource = Self.baseSource + "\n# changed in another editor\n"
        try externalSource.write(to: url, atomically: true, encoding: .utf8)

        do {
            _ = try model.saveForShutdown()
            Issue.record("Expected shutdown save to detect the external edit")
        } catch ConfigurationDocumentError.fileChangedOnDisk(let conflictURL) {
            #expect(conflictURL.standardizedFileURL == url.standardizedFileURL)
        } catch {
            Issue.record("Expected fileChangedOnDisk, got \(error)")
        }
        #expect(try String(contentsOf: url, encoding: .utf8) == externalSource)
        #expect(model.isDirty)
        #expect(model.statusIsError)
    }

    @Test @MainActor
    func shutdownSaveCanCreateANewDocumentAtExplicitDestination() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("audiofx-new-shutdown-save-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("new-config.toml")
        let model = AudioFXEditorModel(config: try Self.baseConfig())
        model.mutateLive { $0.preamp.gainDB = -7.5 }

        let savedURL = try model.saveForShutdown(to: url)

        #expect(savedURL.standardizedFileURL == url.standardizedFileURL)
        #expect(try TOMLParser.parse(contentsOf: url.path).preamp.gainDB == -7.5)
        #expect(!model.isDirty)
        #expect(model.sourceURL == url)
    }

    @Test @MainActor
    func disabledUnavailableEffectWarnsButSavesAndEnabledVersionBlocks() throws {
        let directory = try Self.temporaryDirectory(prefix: "audiofx-unavailable-effect")
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("config.toml")
        let unavailable = Self.effectDescriptor(
            typeID: "sound_isolation",
            parameters: [],
            availabilityError: "Sound Isolation is unavailable on this host."
        )
        let catalog = EffectCatalog(effects: [unavailable])
        var config = try Self.baseConfig()
        config.effects["isolation"] = Config.EffectConfig(
            enabled: false,
            preGainDB: 0,
            effectType: "sound_isolation",
            parameters: [:]
        )
        config.effectOrder = ["isolation"]
        let model = AudioFXEditorModel(config: config, catalog: catalog)

        #expect(!model.validationIssues.contains { $0.severity == .error })
        #expect(model.validationIssues.contains { $0.code == "effect_unavailable_disabled" })
        _ = try model.saveForShutdown(to: url)
        #expect(try TOMLParser.parse(contentsOf: url.path) == config)

        model.setEffectEnabled(instanceID: "isolation", descriptor: unavailable, enabled: true)
        #expect(
            model.validationIssues.contains {
                $0.code == "effect_unavailable" && $0.severity == .error
            })
        do {
            _ = try model.saveForShutdown()
            Issue.record("Expected enabled unavailable effect to block saving")
        } catch AudioFXEditorPersistenceError.validationFailed {
            // Expected.
        } catch {
            Issue.record("Expected validationFailed, got \(error)")
        }
    }

    private static func baseConfig() throws -> Config {
        try TOMLParser.parse(source: baseSource)
    }

    private static func temporaryDirectory(prefix: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    @MainActor
    private static func waitUntil(
        timeout: Duration = .seconds(2),
        _ condition: @escaping @MainActor () -> Bool
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while clock.now < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw EditorApplyTestError.timedOut
    }

    private static func parameter(
        key: String,
        address: UInt64?
    ) -> EffectParameterDescriptor {
        EffectParameterDescriptor(
            key: key,
            label: key,
            auAddress: address,
            valueKind: .number,
            minimumValue: -100,
            maximumValue: 100,
            defaultValue: 0,
            unit: .generic,
            displayScale: .linear,
            choices: [],
            aliases: [],
            help: nil,
            isWritable: true
        )
    }

    private static func effectDescriptor(
        typeID: String,
        parameters: [EffectParameterDescriptor],
        availabilityError: String? = nil
    ) -> EffectDescriptor {
        EffectDescriptor(
            typeID: typeID,
            label: typeID,
            category: .utility,
            summary: "Test descriptor",
            componentSubType: 1,
            componentManufacturer: 1,
            parameters: parameters,
            availabilityError: availabilityError
        )
    }

    private static let baseSource = """
        [device]
        input = "Virtual Input"
        output = "Test DAC"
        sample_rate = 48000.0
        bit_depth = 32
        buffer_size = 512
        monitor_rate = 0.1
        peak_hold_ms = 1500.0

        [preamp]
        gain_db = 0.0

        [order]
        """
}
