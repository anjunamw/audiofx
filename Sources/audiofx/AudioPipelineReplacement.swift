import CoreAudio
import Foundation

enum AudioPipelineReplacementDisposition: Sendable {
    /// The requested configuration is running.
    case applied
    /// Replacement failed, but a fresh pipeline using the prior configuration
    /// was started successfully.
    case rolledBack
    /// Neither the requested replacement nor a fallback pipeline is running.
    case stopped
}

struct AudioPipelineReplacementResult: Sendable {
    let disposition: AudioPipelineReplacementDisposition
    let pipeline: AudioPipeline?
    let activeConfig: Config?
    let preflight: AudioPipelineRoutePreflight
    let diagnostic: String?
}

enum AudioPipelineReplacementError: Error, LocalizedError, Sendable {
    case requestDoesNotMatchConfig(field: String, request: String, config: String)

    var errorDescription: String? {
        switch self {
        case .requestDoesNotMatchConfig(let field, let request, let config):
            return "Route request and replacement config disagree for \(field) "
                + "(request: \(request), config: \(config))"
        }
    }
}

/// Focused replacement transaction used by the app controller. It deliberately
/// owns no long-lived state and creates no second controller/actor: the caller
/// remains responsible for serializing requests and storing the returned
/// pipeline/config pair.
enum AudioPipelineReplacement {
    /// Performs the complete read-only half of a replacement transaction.
    /// Controllers may call this while audio is live to validate a pending UI
    /// selection without stopping or mutating either endpoint.
    static func preflight(
        updatedConfig: Config,
        routeRequest: AudioPipelineRouteRequest
    ) throws -> AudioPipelineRoutePreflight {
        try validateConfig(updatedConfig, matches: routeRequest)
        return try DeviceManager.preflightRoute(routeRequest)
    }

    /// Performs all validation and hardware snapshots before stopping the live
    /// pipeline. Once teardown begins this method always returns an outcome, so
    /// callers cannot lose a successfully recovered fallback hidden in an error.
    static func transactionallyReplace(
        activePipeline: AudioPipeline?,
        activeConfig: Config,
        updatedConfig: Config,
        routeRequest: AudioPipelineRouteRequest,
        verbose: Bool,
        monitor: Bool,
        levelsWindow: NativeLevelsWindow? = nil
    ) throws -> AudioPipelineReplacementResult {
        let preflight = try preflight(
            updatedConfig: updatedConfig,
            routeRequest: routeRequest
        )

        // Snapshot only endpoints the candidate can mutate. Duplicate IDs are
        // collapsed for aggregate/loopback configurations using one device for
        // both sides. Any read failure occurs while the current route is intact.
        let touchedDeviceIDs = [
            preflight.deviceRoute.inputDeviceID,
            preflight.deviceRoute.outputDeviceID,
        ].reduce(into: [AudioDeviceID]()) { unique, id in
            if !unique.contains(id) { unique.append(id) }
        }
        let originalHardwareStates = try touchedDeviceIDs.map {
            try DeviceManager.captureRuntimeState(for: $0)
        }
        let previousRoute = activePipeline?.activeDeviceRoute

        activePipeline?.stop()

        let replacement = AudioPipeline(
            config: updatedConfig,
            verbose: verbose,
            monitor: monitor,
            deviceRoute: preflight.deviceRoute,
            levelsWindow: levelsWindow
        )
        do {
            try replacement.start()
            return AudioPipelineReplacementResult(
                disposition: .applied,
                pipeline: replacement,
                activeConfig: updatedConfig,
                preflight: preflight,
                diagnostic: nil
            )
        } catch {
            let applyFailure = error.localizedDescription
            let restoreFailures = restore(originalHardwareStates)

            guard activePipeline != nil else {
                return AudioPipelineReplacementResult(
                    disposition: .stopped,
                    pipeline: nil,
                    activeConfig: nil,
                    preflight: preflight,
                    diagnostic: diagnostic(
                        applyFailure: applyFailure,
                        restoreFailures: restoreFailures,
                        fallbackFailure: nil
                    )
                )
            }

            // AVAudioEngine/AudioUnit instances are not restart-safe after a
            // full failed replacement. Build a fresh fallback and pin it to the
            // exact route IDs captured from the old running pipeline.
            let fallback = AudioPipeline(
                config: activeConfig,
                verbose: verbose,
                monitor: monitor,
                deviceRoute: previousRoute,
                levelsWindow: levelsWindow
            )
            do {
                try fallback.start()
                return AudioPipelineReplacementResult(
                    disposition: .rolledBack,
                    pipeline: fallback,
                    activeConfig: activeConfig,
                    preflight: preflight,
                    diagnostic: diagnostic(
                        applyFailure: applyFailure,
                        restoreFailures: restoreFailures,
                        fallbackFailure: nil
                    )
                )
            } catch {
                return AudioPipelineReplacementResult(
                    disposition: .stopped,
                    pipeline: nil,
                    activeConfig: nil,
                    preflight: preflight,
                    diagnostic: diagnostic(
                        applyFailure: applyFailure,
                        restoreFailures: restoreFailures,
                        fallbackFailure: error.localizedDescription
                    )
                )
            }
        }
    }

    private static func validateConfig(
        _ config: Config,
        matches request: AudioPipelineRouteRequest
    ) throws {
        try requireMatch(
            field: "input device",
            request: request.inputDeviceConfigName,
            config: config.device.inputDevice
        )
        try requireMatch(
            field: "output device",
            request: request.outputDeviceConfigName,
            config: config.device.outputDevice
        )
        guard abs(config.device.sampleRate - request.sampleRate) <= 0.5 else {
            throw AudioPipelineReplacementError.requestDoesNotMatchConfig(
                field: "sample rate",
                request: String(format: "%.3f", request.sampleRate),
                config: String(format: "%.3f", config.device.sampleRate)
            )
        }
        guard config.device.bitDepth == request.physicalOutputBitDepth else {
            throw AudioPipelineReplacementError.requestDoesNotMatchConfig(
                field: "physical output bit depth",
                request: "\(request.physicalOutputBitDepth)",
                config: "\(config.device.bitDepth)"
            )
        }
        guard config.device.bufferSize == request.bufferFrameSize else {
            throw AudioPipelineReplacementError.requestDoesNotMatchConfig(
                field: "buffer frame size",
                request: "\(request.bufferFrameSize)",
                config: "\(config.device.bufferSize)"
            )
        }
    }

    private static func requireMatch(
        field: String,
        request: String,
        config: String
    ) throws {
        guard request == config else {
            throw AudioPipelineReplacementError.requestDoesNotMatchConfig(
                field: field,
                request: request,
                config: config
            )
        }
    }

    private static func restore(
        _ states: [AudioDeviceRuntimeState]
    ) -> [String] {
        var failures: [String] = []
        for state in states.reversed() {
            do {
                try DeviceManager.restoreRuntimeState(state)
            } catch {
                failures.append(error.localizedDescription)
            }
        }
        return failures
    }

    private static func diagnostic(
        applyFailure: String,
        restoreFailures: [String],
        fallbackFailure: String?
    ) -> String {
        var components = ["Replacement failed: \(applyFailure)"]
        if !restoreFailures.isEmpty {
            components.append("Hardware rollback warnings: \(restoreFailures.joined(separator: " | "))")
        }
        if let fallbackFailure {
            components.append("Fallback failed: \(fallbackFailure)")
        }
        return components.joined(separator: ". ")
    }
}
