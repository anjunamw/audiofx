import Foundation

/// Main-actor editor state shared by the lazily constructed AppKit pages.
///
/// DSP parameter changes are emitted immediately. Hardware route/format
/// changes are staged and only reach `onApplyRoute` when the user explicitly
/// presses Apply, which prevents a popup selection from tearing down audio.
@MainActor
final class AudioFXEditorModel {
    var config: Config
    var savedConfig: Config
    var appliedRouteConfig: Config.DeviceConfig
    /// Exact CoreAudio identity selected for this UI session. Device UIDs are
    /// intentionally transient so the TOML format remains portable by name.
    var stagedOutputDeviceUID: String?
    var appliedOutputDeviceUID: String?
    /// Most recent complete editor configuration whose runtime application
    /// returned successfully. Failed debounced edits roll back here, never to
    /// an intermediate keystroke that was canceled before it reached DSP.
    var confirmedRuntimeConfig: Config
    var sourceURL: URL?
    var statusMessage = "Ready"
    var statusIsError = false
    var validationIssues: [ConfigurationValidationIssue] = []
    var revision: UInt64 = 0
    var document: ConfigurationDocument?
    var catalog: EffectCatalog?
    /// Debounces edits that have not yet entered the serialized runtime lane.
    var liveApplyTask: Task<Void, Never>?
    /// Runtime callbacks are chained through this tail so an already-entered
    /// apply can never overlap a newer edit or confirm out of order.
    var serializedApplyTail: Task<Void, Never>?
    var documentOpenTask: Task<Void, Never>?
    var runtimeApplyEpoch: UInt64 = 0
    var serializedApplySequence: UInt64 = 0
    var completedSerializedApplySequence: UInt64 = 0
    /// A failed stale request can leave the visible candidate ahead of the
    /// runtime baseline. The next update must then apply the complete config.
    var runtimeRequiresFullApply = false
    var realtimeDebounceToken: UInt64 = 0
    var hasPendingRealtimeApply = false
    var pendingRealtimeTarget: AudioFXAUParameterTarget?
    var pendingRealtimeRequiresFullApply = false

    let callbacks: AudioFXEditorCallbacks
    var onChange: (() -> Void)?

    init(
        config: Config,
        sourceURL: URL? = nil,
        catalog: EffectCatalog? = nil,
        initialAppliedOutputDeviceUID: String? = nil,
        callbacks: AudioFXEditorCallbacks = AudioFXEditorCallbacks()
    ) {
        self.config = config
        savedConfig = config
        appliedRouteConfig = config.device
        stagedOutputDeviceUID = initialAppliedOutputDeviceUID
        appliedOutputDeviceUID = initialAppliedOutputDeviceUID
        confirmedRuntimeConfig = config
        self.sourceURL = sourceURL
        self.catalog = catalog
        self.callbacks = callbacks

        if let sourceURL {
            do {
                let opened = try ConfigurationDocument.open(url: sourceURL)
                document = opened
                savedConfig = opened.savedConfig
            } catch {
                statusMessage = error.localizedDescription
                statusIsError = true
            }
        }
        validationIssues = ConfigurationValidator.validate(config, catalog: catalog)
    }

    var isDirty: Bool { config != savedConfig }

    var routeNeedsApply: Bool {
        config.device.inputDevice != appliedRouteConfig.inputDevice
            || config.device.outputDevice != appliedRouteConfig.outputDevice
            || config.device.sampleRate != appliedRouteConfig.sampleRate
            || config.device.bitDepth != appliedRouteConfig.bitDepth
            || config.device.bufferSize != appliedRouteConfig.bufferSize
            || stagedOutputDeviceUID.map { $0 != appliedOutputDeviceUID } == true
    }

    var snapshot: AudioFXEditorSnapshot {
        AudioFXEditorSnapshot(
            config: config,
            sourceURL: sourceURL,
            isDirty: isDirty,
            routeNeedsApply: routeNeedsApply,
            stagedOutputDeviceUID: stagedOutputDeviceUID,
            appliedOutputDeviceUID: appliedOutputDeviceUID,
            statusMessage: statusMessage,
            statusIsError: statusIsError,
            validationIssues: validationIssues,
            revision: revision
        )
    }

    func installCatalog(_ catalog: EffectCatalog) {
        self.catalog = catalog
        validationIssues = ConfigurationValidator.validate(config, catalog: catalog)
        publishChange()
    }

    func setStatus(_ message: String, isError: Bool = false) {
        statusMessage = message
        statusIsError = isError
        publishChange()
    }

    /// Replaces editor state after an owner-driven reload. Supply
    /// `appliedRoute` only after the owner successfully installs the reload;
    /// it may differ from the document's requested route when hardware fields
    /// intentionally remain staged.
    func replace(
        config newConfig: Config,
        sourceURL: URL? = nil,
        markSaved: Bool = false,
        appliedRoute: Config.DeviceConfig? = nil,
        appliedOutputDeviceUID: String? = nil
    ) {
        cancelPendingRealtimeApply()
        runtimeApplyEpoch &+= 1
        runtimeRequiresFullApply = false
        documentOpenTask?.cancel()
        config = newConfig
        if markSaved {
            savedConfig = newConfig
        }
        if let appliedRoute {
            appliedRouteConfig = appliedRoute
            self.appliedOutputDeviceUID = appliedOutputDeviceUID
            stagedOutputDeviceUID =
                newConfig.device.outputDevice == appliedRoute.outputDevice
                ? appliedOutputDeviceUID
                : nil
            confirmedRuntimeConfig = newConfig
            confirmedRuntimeConfig.device = appliedRoute
        }
        var documentOpenError: Error?
        if let sourceURL {
            self.sourceURL = sourceURL
            do {
                document = try ConfigurationDocument.open(url: sourceURL)
            } catch {
                document = nil
                documentOpenError = error
            }
        }
        statusMessage = documentOpenError?.localizedDescription ?? "Configuration updated"
        statusIsError = documentOpenError != nil
        didMutate()
    }

    func mutateDevice(_ body: (inout Config.DeviceConfig) -> Void) {
        var device = config.device
        body(&device)
        guard device != config.device else { return }
        if device.outputDevice != config.device.outputDevice {
            // A generic name edit has no exact-device identity. The dedicated
            // selection API below stages a UID when one is available.
            stagedOutputDeviceUID = nil
        }
        config.device = device
        statusMessage =
            routeNeedsApply
            ? "Hardware changes are staged. Press Apply when ready."
            : "Hardware route matches the running configuration."
        statusIsError = false
        didMutate()
        callbacks.onConfigurationChanged?(config, .stagedRoute)
    }

    /// Stages an exact output selection without persisting the CoreAudio UID.
    /// This distinguishes two attached devices that publish the same name.
    func stageOutputDevice(name: String, uid: String?) {
        guard config.device.outputDevice != name || stagedOutputDeviceUID != uid else { return }
        config.device.outputDevice = name
        stagedOutputDeviceUID = uid
        statusMessage =
            routeNeedsApply
            ? "Hardware changes are staged. Press Apply when ready."
            : "Hardware route matches the running configuration."
        statusIsError = false
        didMutate()
        callbacks.onConfigurationChanged?(config, .stagedRoute)
    }

    func mutateLive(_ body: (inout Config) -> Void) {
        mutateLive(target: nil, body)
    }

    private func mutateLive(
        target: AudioFXAUParameterTarget?,
        _ body: (inout Config) -> Void
    ) {
        let previous = config
        body(&config)
        guard config != previous else { return }
        statusMessage = "DSP parameter updated live"
        statusIsError = false
        didMutate()
        callbacks.onConfigurationChanged?(config, .liveDSP)
        scheduleLiveApply(impact: .realtimeParameter, target: target)
    }

    func mutateStructure(_ body: (inout Config) -> Void) {
        let previous = config
        body(&config)
        guard config != previous else { return }
        statusMessage = "Processing structure updated"
        statusIsError = false
        didMutate()
        callbacks.onConfigurationChanged?(config, .structure)
        scheduleLiveApply(impact: .graphRebuild, target: nil)
    }

    /// Applies an editor-appearance change (column count, accent palette) and
    /// notifies observers so the shell can rebuild cached pages. This does not
    /// touch the runtime graph — UI edits never restart audio.
    func mutateUI(_ body: (inout Config.UIConfig) -> Void) {
        var ui = config.ui
        body(&ui)
        guard ui != config.ui else { return }
        config.ui = ui
        confirmedRuntimeConfig.ui = ui
        statusMessage = "Editor appearance updated"
        statusIsError = false
        didMutate()
        callbacks.onConfigurationChanged?(config, .ui)
    }

    /// Stores controls for an absent/disabled effect without touching the
    /// running graph. Enabling the instance is a structural mutation and
    /// applies the accumulated draft in one graph transaction.
    private func mutateEffectDraft(
        instanceID: String,
        _ body: (inout Config) -> Void
    ) {
        let previous = config
        body(&config)
        guard config != previous else { return }
        // Disabled/absent settings are runtime-inert, so fold just this
        // instance into the rollback baseline. A later failed Enable can then
        // return to disabled without discarding the accumulated draft.
        confirmedRuntimeConfig.effects[instanceID] = config.effects[instanceID]
        statusMessage = "Effect settings saved as a draft; they will apply when the effect is enabled."
        statusIsError = false
        didMutate()
    }

    func effectConfiguration(instanceID: String, descriptor: EffectDescriptor) -> Config.EffectConfig {
        config.effects[instanceID]
            ?? Config.EffectConfig(
                enabled: false,
                preGainDB: 0,
                effectType: descriptor.typeID,
                parameters: Dictionary(uniqueKeysWithValues: descriptor.parameters.map { ($0.key, $0.defaultValue) })
            )
    }

    func setEffectEnabled(instanceID: String, descriptor: EffectDescriptor, enabled: Bool) {
        mutateStructure { config in
            var effect =
                config.effects[instanceID]
                ?? Config.EffectConfig(
                    enabled: false,
                    preGainDB: 0,
                    effectType: descriptor.typeID,
                    parameters: [:]
                )
            effect.enabled = enabled
            effect.effectType = effect.effectType ?? descriptor.typeID
            config.effects[instanceID] = effect
            if !config.effectOrder.contains(instanceID) {
                config.effectOrder.append(instanceID)
            }
        }
    }

    /// Creates one independently configurable instance. The first uses the
    /// stable type ID; later instances use `_2`, `_3`, … while the UI renders
    /// those IDs as human-readable numbered names.
    @discardableResult
    func addEffectInstance(descriptor: EffectDescriptor) -> String {
        var suffix = 1
        var instanceID = descriptor.typeID
        while config.effects[instanceID] != nil {
            suffix += 1
            instanceID = "\(descriptor.typeID)_\(suffix)"
        }
        let createdID = instanceID
        mutateStructure { config in
            config.effects[createdID] = Config.EffectConfig(
                enabled: true,
                preGainDB: 0,
                effectType: descriptor.typeID,
                parameters: Dictionary(
                    uniqueKeysWithValues: descriptor.parameters.map {
                        ($0.key, $0.defaultValue)
                    })
            )
            config.effectOrder.append(createdID)
        }
        return createdID
    }

    func removeEffectInstance(_ instanceID: String) {
        guard config.effects[instanceID] != nil else { return }
        mutateStructure { config in
            config.effects.removeValue(forKey: instanceID)
            config.effectOrder.removeAll { $0 == instanceID }
        }
    }

    func setEffectDisplayName(instanceID: String, name: String) {
        guard var effect = config.effects[instanceID] else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let typeID = effect.effectType ?? instanceID
        let defaultName = AudioFXDisplayFormatter.instanceDisplayName(
            instanceID: instanceID,
            typeID: typeID,
            customName: nil,
            typeLabel: catalog?.effect(typeID: typeID)?.label
        )
        let newName: String? = (trimmed.isEmpty || trimmed == defaultName) ? nil : trimmed
        guard effect.name != newName else { return }
        effect.name = newName
        config.effects[instanceID] = effect
        if confirmedRuntimeConfig.effects[instanceID] != nil {
            confirmedRuntimeConfig.effects[instanceID]?.name = newName
        }
        statusMessage = "Effect renamed"
        statusIsError = false
        didMutate()
    }

    /// Changes the live True Multiband compressor count without rebuilding the
    /// graph. New bands are created by splitting the highest active range, so
    /// clicking “+” never introduces an overlap or silently changes the lower
    /// protected frequencies.
    func setTrueMultibandBandCount(
        instanceID: String,
        descriptor: EffectDescriptor,
        count requestedCount: Int
    ) {
        let count = min(max(requestedCount, 1), TrueMultibandCompressorAudioUnit.maximumBandCount)
        let update: (inout Config) -> Void = { config in
            var effect =
                config.effects[instanceID]
                ?? Config.EffectConfig(
                    enabled: false,
                    preGainDB: 0,
                    effectType: descriptor.typeID,
                    parameters: [:]
                )
            effect.effectType = descriptor.typeID
            for parameter in descriptor.parameters where effect.parameters[parameter.key] == nil {
                effect.parameters[parameter.key] = parameter.defaultValue
            }
            let oldCount = min(
                max(
                    Int(
                        (effect.parameters["band_count"]
                            ?? descriptor.parameter(forConfigKey: "band_count")?.defaultValue
                            ?? 4).rounded()), 1),
                TrueMultibandCompressorAudioUnit.maximumBandCount
            )
            if count > oldCount {
                for newBand in (oldCount + 1)...count {
                    let previousBand = newBand - 1
                    let startKey = "start_\(previousBand)"
                    let endKey = "end_\(previousBand)"
                    let start =
                        effect.parameters[startKey]
                        ?? descriptor.parameter(forConfigKey: startKey)?.defaultValue
                        ?? 20
                    let end =
                        effect.parameters[endKey]
                        ?? descriptor.parameter(forConfigKey: endKey)?.defaultValue
                        ?? 20_000
                    let midpoint =
                        end > start
                        ? Foundation.sqrt(start * end)
                        : start + 1
                    effect.parameters[endKey] = midpoint
                    effect.parameters["start_\(newBand)"] = midpoint
                    effect.parameters["end_\(newBand)"] = end
                }
            }
            effect.parameters["band_count"] = Double(count)
            config.effects[instanceID] = effect
        }
        if config.effects[instanceID]?.enabled == true {
            mutateLive(update)
        } else {
            mutateEffectDraft(instanceID: instanceID, update)
        }
    }

    func setEffectPreGain(instanceID: String, descriptor: EffectDescriptor, value: Double) {
        let update: (inout Config) -> Void = { config in
            var effect =
                config.effects[instanceID]
                ?? Config.EffectConfig(
                    enabled: false,
                    preGainDB: 0,
                    effectType: descriptor.typeID,
                    parameters: [:]
                )
            effect.preGainDB = value
            effect.effectType = effect.effectType ?? descriptor.typeID
            config.effects[instanceID] = effect
        }
        if config.effects[instanceID]?.enabled == true {
            mutateLive(
                target: AudioFXAUParameterTarget(
                    effectInstanceID: instanceID,
                    effectType: descriptor.typeID,
                    parameterKey: "pre_gain_db",
                    auAddress: nil
                ),
                update
            )
        } else {
            mutateEffectDraft(instanceID: instanceID, update)
        }
    }

    func setEffectParameter(
        instanceID: String,
        descriptor: EffectDescriptor,
        parameter: EffectParameterDescriptor,
        value: Double
    ) {
        // Preserve an existing compatible alias in the text document; new
        // values use the catalog's canonical TOML-safe key. The live-update
        // target names this same storage key, so the runtime value lookup can
        // never diverge from the key the edit actually wrote.
        let existingParameters = config.effects[instanceID]?.parameters ?? [:]
        let storageKey: String
        if let address = parameter.auAddress {
            storageKey =
                existingParameters.keys.first {
                    descriptor.parameter(forConfigKey: $0)?.auAddress == address
                } ?? parameter.key
        } else {
            // A nil address has no runtime identity. Comparing nil values
            // would make every inferred parameter look like an alias of
            // every other one, so only preserve the exact canonical key.
            storageKey = existingParameters.keys.first { $0 == parameter.key } ?? parameter.key
        }
        let update: (inout Config) -> Void = { config in
            var effect =
                config.effects[instanceID]
                ?? Config.EffectConfig(
                    enabled: false,
                    preGainDB: 0,
                    effectType: descriptor.typeID,
                    parameters: [:]
                )
            effect.effectType = effect.effectType ?? descriptor.typeID
            effect.parameters[storageKey] = value
            config.effects[instanceID] = effect
        }
        if config.effects[instanceID]?.enabled == true {
            mutateLive(
                target: AudioFXAUParameterTarget(
                    effectInstanceID: instanceID,
                    effectType: descriptor.typeID,
                    parameterKey: storageKey,
                    auAddress: parameter.auAddress
                ),
                update
            )
        } else {
            mutateEffectDraft(instanceID: instanceID, update)
        }
    }

    func applyRoute() {
        Task { @MainActor [weak self] in
            await self?.applyRouteNow()
        }
    }

    func applyRouteNow() async {
        guard routeNeedsApply else {
            setStatus("Hardware route is already up to date.")
            return
        }
        validationIssues = ConfigurationValidator.validate(config, catalog: catalog)
        let errors = validationIssues.filter { $0.severity == .error }
        guard errors.isEmpty else {
            setStatus(errors.first?.message ?? "Fix validation errors before applying.", isError: true)
            return
        }
        let candidate = config
        let candidateOutputDeviceUID = stagedOutputDeviceUID
        statusMessage = "Applying hardware route…"
        statusIsError = false
        publishChange()
        do {
            if let handler = callbacks.onApplyRoute {
                try await handler(candidate, candidateOutputDeviceUID)
            } else if let handler = callbacks.onApplyConfiguration {
                try await handler(
                    AudioFXConfigurationApplyRequest(
                        config: candidate,
                        impact: .routeRebuild,
                        target: nil,
                        revision: revision
                    ))
            }
            // A newer staged selection may arrive while the replacement awaits
            // CoreAudio. Only the exact candidate that succeeded is marked live.
            appliedRouteConfig = candidate.device
            appliedOutputDeviceUID = candidateOutputDeviceUID
            confirmedRuntimeConfig = candidate
            runtimeRequiresFullApply = false
            statusMessage =
                routeNeedsApply
                ? "Previous route applied; newer hardware changes remain staged."
                : "Hardware route applied"
            statusIsError = false
            publishChange()
        } catch {
            statusMessage = "Hardware route was not applied: \(error.localizedDescription)"
            statusIsError = true
            publishChange()
        }
    }

    func markApplied(
        _ device: Config.DeviceConfig,
        outputDeviceUID: String? = nil,
        message: String = "Hardware route applied"
    ) {
        appliedRouteConfig = device
        appliedOutputDeviceUID = outputDeviceUID
        if config.device == device {
            stagedOutputDeviceUID = outputDeviceUID
        }
        confirmedRuntimeConfig.device = device
        runtimeRequiresFullApply = false
        statusMessage = message
        statusIsError = false
        publishChange()
    }

    /// Starts a transactional document open. The candidate document remains
    /// detached from editor state until its runtime callback succeeds.
    @discardableResult
    func open(url: URL) -> Task<Void, Never> {
        documentOpenTask?.cancel()
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.openNow(url: url)
        }
        documentOpenTask = task
        return task
    }

    /// Deterministic async form used by tests and non-AppKit callers.
    func openNow(url: URL) async {
        do {
            let opened = try ConfigurationDocument.open(url: url)
            try Task.checkCancellation()
            cancelPendingRealtimeApply()
            // A document replacement is itself a runtime transaction. Drain
            // any callback that already entered the serialized lane first.
            if let serializedApplyTail {
                await serializedApplyTail.value
            }
            try Task.checkCancellation()
            if let handler = callbacks.onDocumentOpened {
                try await handler(url, opened.savedConfig)
            }
            try Task.checkCancellation()

            // Commit all document/editor baselines together only after the
            // owner confirms that the candidate graph was accepted.
            document = opened
            sourceURL = url
            config = opened.savedConfig
            savedConfig = opened.savedConfig
            stagedOutputDeviceUID = nil
            confirmedRuntimeConfig = opened.savedConfig
            confirmedRuntimeConfig.device = appliedRouteConfig
            runtimeRequiresFullApply = false
            statusMessage = "Opened \(url.lastPathComponent). Review hardware changes, then press Apply."
            statusIsError = false
            didMutate(incrementRevision: true)
        } catch is CancellationError {
            return
        } catch {
            setStatus(error.localizedDescription, isError: true)
        }
    }

    func save() {
        do {
            _ = try saveForShutdown()
        } catch {
            setStatus(error.localizedDescription, isError: true)
        }
    }

    func saveAs(url: URL) {
        do {
            _ = try saveForShutdown(to: url)
        } catch {
            setStatus(error.localizedDescription, isError: true)
        }
    }

    /// Synchronous persistence boundary used by explicit Save and by the
    /// application's Save-before-shutdown flow. It deliberately reuses this
    /// model's open document baseline, so a text editor change made after Open
    /// is detected instead of silently overwritten.
    ///
    /// Passing a destination performs Save As (or creates a new document).
    /// Omitting it requires an already-open document. Live edits and graph
    /// applies never invoke this method.
    @discardableResult
    func saveForShutdown(to destination: URL? = nil) throws -> URL {
        validationIssues = ConfigurationValidator.validate(config, catalog: catalog)
        if let firstError = validationIssues.first(where: { $0.severity == .error }) {
            statusMessage = firstError.message
            statusIsError = true
            publishChange()
            throw AudioFXEditorPersistenceError.validationFailed(firstError.message)
        }

        do {
            let savedDocument: ConfigurationDocument
            if let destination {
                if var current = document {
                    try current.saveAs(to: destination, config: config)
                    savedDocument = current
                } else {
                    savedDocument = try ConfigurationDocument.create(config: config, at: destination)
                }
            } else {
                guard var current = document else {
                    throw AudioFXEditorPersistenceError.missingSaveDestination
                }
                try current.save(config)
                savedDocument = current
            }

            document = savedDocument
            sourceURL = savedDocument.url
            savedConfig = config
            statusMessage = "Saved \(savedDocument.url.lastPathComponent)"
            statusIsError = false
            publishChange()
            callbacks.onDocumentSaved?(savedDocument.url, config)
            return savedDocument.url
        } catch {
            statusMessage = error.localizedDescription
            statusIsError = true
            publishChange()
            throw error
        }
    }

}
