import Foundation

@MainActor
extension AudioFXEditorModel {
    func scheduleLiveApply(
        impact: AudioFXConfigurationApplyImpact,
        target: AudioFXAUParameterTarget?
    ) {
        guard let handler = callbacks.onApplyConfiguration else { return }
        if let firstError = validationIssues.first(where: { $0.severity == .error }) {
            cancelPendingRealtimeApply()
            // Every edit made while an error stands is dropped from the
            // runtime, so the next accepted update must carry the complete
            // configuration instead of a single targeted parameter.
            runtimeRequiresFullApply = true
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
                    self.realtimeDebounceToken == token
                else { return }

                let effectiveTarget =
                    self.pendingRealtimeRequiresFullApply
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

    func enqueueSerializedApply(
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
        let effectiveTarget =
            hasUnresolvedPredecessor || runtimeRequiresFullApply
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

    func performSerializedApply(
        handler: @escaping @MainActor @Sendable (AudioFXConfigurationApplyRequest) async throws -> Void,
        candidate: Config,
        impact: AudioFXConfigurationApplyImpact,
        target: AudioFXAUParameterTarget?,
        candidateRevision: UInt64,
        epoch: UInt64
    ) async {
        do {
            try await handler(
                AudioFXConfigurationApplyRequest(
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
                statusMessage =
                    impact == .graphRebuild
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

    func cancelPendingRealtimeApply() {
        liveApplyTask?.cancel()
        liveApplyTask = nil
        realtimeDebounceToken &+= 1
        hasPendingRealtimeApply = false
        pendingRealtimeTarget = nil
        pendingRealtimeRequiresFullApply = false
    }

    func didMutate(incrementRevision: Bool = true) {
        if incrementRevision { revision &+= 1 }
        validationIssues = ConfigurationValidator.validate(config, catalog: catalog)
        publishChange()
    }

    func publishChange() {
        onChange?()
        callbacks.onSnapshotChanged?(snapshot)
    }
}
