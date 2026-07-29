import Foundation

enum AudioFXConfigurationChangeScope: Sendable {
    /// A parameter-only edit that the owner may push into the running graph.
    case liveDSP
    /// A route/format edit that remains staged until Apply is pressed.
    case stagedRoute
    /// A structural edit that may require graph reconciliation.
    case structure
}

enum AudioFXConfigurationApplyImpact: String, Sendable, Equatable {
    case realtimeParameter
    case graphRebuild
    case routeRebuild
}

enum AudioFXEditorPersistenceError: Error, LocalizedError, Sendable {
    case missingSaveDestination
    case validationFailed(String)

    var errorDescription: String? {
        switch self {
        case .missingSaveDestination:
            return "Choose a destination for this new configuration before saving."
        case .validationFailed(let message):
            return message
        }
    }
}

struct AudioFXAUParameterTarget: Sendable, Equatable {
    let effectInstanceID: String?
    let effectType: String?
    let parameterKey: String
    let auAddress: UInt64?
}

struct AudioFXConfigurationApplyRequest: Sendable, Equatable {
    let config: Config
    let impact: AudioFXConfigurationApplyImpact
    let target: AudioFXAUParameterTarget?
    let revision: UInt64
}

struct AudioFXEditorSnapshot: Sendable, Equatable {
    let config: Config
    let sourceURL: URL?
    let isDirty: Bool
    let routeNeedsApply: Bool
    let stagedOutputDeviceUID: String?
    let appliedOutputDeviceUID: String?
    let statusMessage: String
    let statusIsError: Bool
    let validationIssues: [ConfigurationValidationIssue]
    let revision: UInt64
}

struct AudioFXEditorCallbacks: Sendable {
    var onConfigurationChanged: (@Sendable (Config, AudioFXConfigurationChangeScope) -> Void)?
    var onApplyConfiguration: (@MainActor @Sendable (AudioFXConfigurationApplyRequest) async throws -> Void)?
    var onApplyRoute: (@MainActor @Sendable (Config, String?) async throws -> Void)?
    var onDocumentOpened: (@MainActor @Sendable (URL, Config) async throws -> Void)?
    var onDocumentSaved: (@Sendable (URL, Config) -> Void)?
    var onSnapshotChanged: (@MainActor @Sendable (AudioFXEditorSnapshot) -> Void)?

    init(
        onConfigurationChanged: (@Sendable (Config, AudioFXConfigurationChangeScope) -> Void)? = nil,
        onApplyConfiguration: (@MainActor @Sendable (AudioFXConfigurationApplyRequest) async throws -> Void)? = nil,
        onApplyRoute: (@MainActor @Sendable (Config, String?) async throws -> Void)? = nil,
        onDocumentOpened: (@MainActor @Sendable (URL, Config) async throws -> Void)? = nil,
        onDocumentSaved: (@Sendable (URL, Config) -> Void)? = nil,
        onSnapshotChanged: (@MainActor @Sendable (AudioFXEditorSnapshot) -> Void)? = nil
    ) {
        self.onConfigurationChanged = onConfigurationChanged
        self.onApplyConfiguration = onApplyConfiguration
        self.onApplyRoute = onApplyRoute
        self.onDocumentOpened = onDocumentOpened
        self.onDocumentSaved = onDocumentSaved
        self.onSnapshotChanged = onSnapshotChanged
    }
}

/// Main-actor editor state shared by the lazily constructed AppKit pages.
///
/// DSP parameter changes are emitted immediately. Hardware route/format
/// changes are staged and only reach `onApplyRoute` when the user explicitly
/// presses Apply, which prevents a popup selection from tearing down audio.
@MainActor
final class AudioFXEditorModel {
    private(set) var config: Config
    private(set) var savedConfig: Config
    private(set) var appliedRouteConfig: Config.DeviceConfig
    /// Exact CoreAudio identity selected for this UI session. Device UIDs are
    /// intentionally transient so the TOML format remains portable by name.
    private(set) var stagedOutputDeviceUID: String?
    private(set) var appliedOutputDeviceUID: String?
    /// Most recent complete editor configuration whose runtime application
    /// returned successfully. Failed debounced edits roll back here, never to
    /// an intermediate keystroke that was canceled before it reached DSP.
    private(set) var confirmedRuntimeConfig: Config
    private(set) var sourceURL: URL?
    private(set) var statusMessage = "Ready"
    private(set) var statusIsError = false
    private(set) var validationIssues: [ConfigurationValidationIssue] = []
    private(set) var revision: UInt64 = 0
    private var document: ConfigurationDocument?
    private var catalog: EffectCatalog?
    /// Debounces edits that have not yet entered the serialized runtime lane.
    private var liveApplyTask: Task<Void, Never>?
    /// Runtime callbacks are chained through this tail so an already-entered
    /// apply can never overlap a newer edit or confirm out of order.
    private var serializedApplyTail: Task<Void, Never>?
    private var documentOpenTask: Task<Void, Never>?
    private var runtimeApplyEpoch: UInt64 = 0
    private var serializedApplySequence: UInt64 = 0
    private var completedSerializedApplySequence: UInt64 = 0
    /// A failed stale request can leave the visible candidate ahead of the
    /// runtime baseline. The next update must then apply the complete config.
    private var runtimeRequiresFullApply = false
    private var realtimeDebounceToken: UInt64 = 0
    private var hasPendingRealtimeApply = false
    private var pendingRealtimeTarget: AudioFXAUParameterTarget?
    private var pendingRealtimeRequiresFullApply = false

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

        if let sourceURL, let opened = try? ConfigurationDocument.open(url: sourceURL) {
            document = opened
            savedConfig = opened.savedConfig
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
            stagedOutputDeviceUID = newConfig.device.outputDevice == appliedRoute.outputDevice
                ? appliedOutputDeviceUID
                : nil
            confirmedRuntimeConfig = newConfig
            confirmedRuntimeConfig.device = appliedRoute
        }
        if let sourceURL {
            self.sourceURL = sourceURL
            document = try? ConfigurationDocument.open(url: sourceURL)
        }
        statusMessage = "Configuration updated"
        statusIsError = false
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
        statusMessage = routeNeedsApply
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
        statusMessage = routeNeedsApply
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
        config.effects[instanceID] ?? Config.EffectConfig(
            enabled: false,
            preGainDB: 0,
            effectType: descriptor.typeID,
            parameters: Dictionary(uniqueKeysWithValues: descriptor.parameters.map { ($0.key, $0.defaultValue) })
        )
    }

    func setEffectEnabled(instanceID: String, descriptor: EffectDescriptor, enabled: Bool) {
        mutateStructure { config in
            var effect = config.effects[instanceID] ?? Config.EffectConfig(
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

    func setEffectPreGain(instanceID: String, descriptor: EffectDescriptor, value: Double) {
        let update: (inout Config) -> Void = { config in
            var effect = config.effects[instanceID] ?? Config.EffectConfig(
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
        let update: (inout Config) -> Void = { config in
            var effect = config.effects[instanceID] ?? Config.EffectConfig(
                enabled: false,
                preGainDB: 0,
                effectType: descriptor.typeID,
                parameters: [:]
            )
            effect.effectType = effect.effectType ?? descriptor.typeID
            // Preserve an existing compatible alias in the text document; new
            // values use the catalog's canonical TOML-safe key.
            let existingKey: String?
            if let address = parameter.auAddress {
                existingKey = effect.parameters.keys.first {
                    descriptor.parameter(forConfigKey: $0)?.auAddress == address
                }
            } else {
                // A nil address has no runtime identity. Comparing nil values
                // would make every inferred parameter look like an alias of
                // every other one, so only preserve the exact canonical key.
                existingKey = effect.parameters.keys.first { $0 == parameter.key }
            }
            effect.parameters[existingKey ?? parameter.key] = value
            config.effects[instanceID] = effect
        }
        if config.effects[instanceID]?.enabled == true {
            mutateLive(
                target: AudioFXAUParameterTarget(
                    effectInstanceID: instanceID,
                    effectType: descriptor.typeID,
                    parameterKey: parameter.key,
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
                try await handler(AudioFXConfigurationApplyRequest(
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
            statusMessage = routeNeedsApply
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
        } catch {}
    }

    func saveAs(url: URL) {
        do {
            _ = try saveForShutdown(to: url)
        } catch {}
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

    private func scheduleLiveApply(
        impact: AudioFXConfigurationApplyImpact,
        target: AudioFXAUParameterTarget?
    ) {
        guard let handler = callbacks.onApplyConfiguration else { return }
        if let firstError = validationIssues.first(where: { $0.severity == .error }) {
            cancelPendingRealtimeApply()
            statusMessage = firstError.message
            statusIsError = true
            publishChange()
            return
        }

        guard impact == .realtimeParameter else {
            cancelPendingRealtimeApply()
            enqueueSerializedApply(
                handler: handler,
                candidate: config,
                impact: impact,
                target: target,
                candidateRevision: revision
            )
            return
        }

        // Multiple edits inside one debounce window share a complete config
        // snapshot. A targeted AU write is only safe when every coalesced edit
        // addresses the same parameter; otherwise request a full live update.
        if hasPendingRealtimeApply {
            if pendingRealtimeRequiresFullApply || pendingRealtimeTarget != target {
                pendingRealtimeRequiresFullApply = true
                pendingRealtimeTarget = nil
            }
        } else {
            hasPendingRealtimeApply = true
            pendingRealtimeTarget = target
            pendingRealtimeRequiresFullApply = target == nil
        }

        liveApplyTask?.cancel()
        realtimeDebounceToken &+= 1
        let token = realtimeDebounceToken
        liveApplyTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(80))
                try Task.checkCancellation()
                guard let self,
                      self.hasPendingRealtimeApply,
                      self.realtimeDebounceToken == token else { return }

                let effectiveTarget = self.pendingRealtimeRequiresFullApply
                    ? nil
                    : self.pendingRealtimeTarget
                let candidate = self.config
                let candidateRevision = self.revision
                self.hasPendingRealtimeApply = false
                self.pendingRealtimeTarget = nil
                self.pendingRealtimeRequiresFullApply = false
                self.liveApplyTask = nil
                self.enqueueSerializedApply(
                    handler: handler,
                    candidate: candidate,
                    impact: impact,
                    target: effectiveTarget,
                    candidateRevision: candidateRevision
                )
            } catch is CancellationError {
                return
            } catch {
                // Task.sleep/checkCancellation are the only throwing calls.
                return
            }
        }
    }

    private func enqueueSerializedApply(
        handler: @escaping @MainActor @Sendable (AudioFXConfigurationApplyRequest) async throws -> Void,
        candidate: Config,
        impact: AudioFXConfigurationApplyImpact,
        target: AudioFXAUParameterTarget?,
        candidateRevision: UInt64
    ) {
        let precedingApply = serializedApplyTail
        let epoch = runtimeApplyEpoch
        let hasUnresolvedPredecessor = completedSerializedApplySequence < serializedApplySequence
        serializedApplySequence &+= 1
        let sequence = serializedApplySequence
        let effectiveTarget = hasUnresolvedPredecessor || runtimeRequiresFullApply
            ? nil
            : target
        let task = Task { @MainActor [weak self] in
            if let precedingApply {
                await precedingApply.value
            }
            guard let self else { return }
            if self.runtimeApplyEpoch == epoch {
                await self.performSerializedApply(
                    handler: handler,
                    candidate: candidate,
                    impact: impact,
                    target: effectiveTarget,
                    candidateRevision: candidateRevision,
                    epoch: epoch
                )
            }
            self.completedSerializedApplySequence = sequence
        }
        serializedApplyTail = task
    }

    private func performSerializedApply(
        handler: @escaping @MainActor @Sendable (AudioFXConfigurationApplyRequest) async throws -> Void,
        candidate: Config,
        impact: AudioFXConfigurationApplyImpact,
        target: AudioFXAUParameterTarget?,
        candidateRevision: UInt64,
        epoch: UInt64
    ) async {
        do {
            try await handler(AudioFXConfigurationApplyRequest(
                config: candidate,
                impact: impact,
                target: target,
                revision: candidateRevision
            ))
            guard runtimeApplyEpoch == epoch else { return }

            var confirmed = candidate
            // DSP/graph application never installs separately staged hardware.
            confirmed.device = appliedRouteConfig
            // A disabled-effect control can be edited while this callback is
            // awaiting the runtime. Those values are draft-only and must not
            // be erased when the older runtime transaction confirms.
            for (instanceID, currentEffect) in config.effects
                where !currentEffect.enabled && candidate.effects[instanceID]?.enabled != true {
                confirmed.effects[instanceID] = currentEffect
            }
            confirmedRuntimeConfig = confirmed
            if target == nil {
                runtimeRequiresFullApply = false
            }
            if revision == candidateRevision, config == candidate {
                statusMessage = impact == .graphRebuild
                    ? "Processing structure updated"
                    : "DSP parameter updated live"
                statusIsError = false
                publishChange()
            }
        } catch is CancellationError {
            // A callback can cooperatively cancel during owner shutdown/reload.
            if runtimeApplyEpoch == epoch {
                runtimeRequiresFullApply = true
            }
            return
        } catch {
            guard runtimeApplyEpoch == epoch else { return }
            let canRollbackExactly = revision == candidateRevision && config == candidate
            if canRollbackExactly {
                var rollback = confirmedRuntimeConfig
                // Preserve draft route fields; they were never part of this
                // DSP transaction and still need an explicit route Apply.
                rollback.device = config.device
                config = rollback
                revision &+= 1
                validationIssues = ConfigurationValidator.validate(rollback, catalog: catalog)
            }
            runtimeRequiresFullApply = !canRollbackExactly
            statusMessage = "Live update failed: \(error.localizedDescription)"
            statusIsError = true
            publishChange()
        }
    }

    private func cancelPendingRealtimeApply() {
        liveApplyTask?.cancel()
        liveApplyTask = nil
        realtimeDebounceToken &+= 1
        hasPendingRealtimeApply = false
        pendingRealtimeTarget = nil
        pendingRealtimeRequiresFullApply = false
    }

    private func didMutate(incrementRevision: Bool = true) {
        if incrementRevision { revision &+= 1 }
        validationIssues = ConfigurationValidator.validate(config, catalog: catalog)
        publishChange()
    }

    private func publishChange() {
        onChange?()
        callbacks.onSnapshotChanged?(snapshot)
    }
}
