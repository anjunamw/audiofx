import Foundation

/// Read-only UI smoke/visualization mode. It constructs the complete editor
/// against a real config and live capability metadata, but disables document,
/// route, and service actions and never opens an audio device.
@MainActor
enum AudioFXUIPreview {
    nonisolated(unsafe) private static var retainedWindow: NativeLevelsWindow?

    static func run(config: Config, configurationURL: URL) -> Never {
        let window = NativeLevelsWindow(
            configuration: LevelsWindowConfiguration(
                inputDevice: config.device.inputDevice,
                outputDevice: config.device.outputDevice,
                sampleRate: config.device.sampleRate,
                configuredBufferFrames: config.device.bufferSize,
                hardwareBufferFrames: config.device.bufferSize,
                channelCount: 2,
                refreshInterval: config.device.monitorRate
            ),
            editorConfiguration: config,
            configurationURL: configurationURL,
            editorInteractionMode: .preview,
            onClose: {
                DispatchQueue.main.async { exit(0) }
            }
        )
        retainedWindow = window
        window.show()
        window.publish(previewSnapshot(config: config))
        NativeLevelsWindow.runApplicationEventLoop()
        fatalError("NSApplication event loop returned unexpectedly")
    }

    static func previewSnapshot(config: Config) -> LevelsWindowSnapshot {
        var rows = [
            LevelsRowSnapshot(
                name: "Input",
                rmsDB: -12.1,
                rmsLeftDB: -11.4,
                rmsRightDB: -12.9,
                peakDB: -4.9,
                peakLeftDB: -4.2,
                peakRightDB: -5.6,
                changeKind: .none,
                changeDB: nil,
                gainReductionDB: nil,
                clipCount: nil
            )
        ]
        var previousRMS: Float = -12.1
        for stageID in config.effectOrder {
            let enabled: Bool
            if stageID == "preamp" || stageID == "eq" {
                enabled = true
            } else {
                enabled = config.effects[stageID]?.enabled == true
            }
            guard enabled else { continue }
            let rms: Float = stageID == "preamp" ? -24 : previousRMS + 1.6
            let isDynamics = [
                "dynamics_processor", "multiband_compressor", "true_multiband_compressor", "peak_limiter",
            ].contains(config.effects[stageID]?.effectType ?? stageID)
            let bands: [LevelsBandSnapshot]
            if ["multiband_compressor", "true_multiband_compressor"]
                .contains(config.effects[stageID]?.effectType ?? stageID)
            {
                bands = [
                    LevelsBandSnapshot(label: "B1  20–120 Hz", inputDB: -4.4, thresholdDB: 0, thresholdWasClamped: false, gainReductionDB: 0),
                    LevelsBandSnapshot(label: "B2  120–900 Hz", inputDB: -25.8, thresholdDB: 0, thresholdWasClamped: false, gainReductionDB: -1.5),
                    LevelsBandSnapshot(label: "B3  900–4k Hz", inputDB: -32.2, thresholdDB: 0, thresholdWasClamped: false, gainReductionDB: -2.5),
                    LevelsBandSnapshot(label: "B4  4k–20k Hz", inputDB: -47.3, thresholdDB: -5, thresholdWasClamped: false, gainReductionDB: -0.5),
                ]
            } else {
                bands = []
            }
            rows.append(
                LevelsRowSnapshot(
                    name: AudioFXDisplayFormatter.stageName(stageID),
                    rmsDB: rms,
                    peakDB: min(-0.1, rms + 8.9),
                    changeKind: isDynamics ? .gainReduction : .delta,
                    changeDB: isDynamics ? -1.2 : rms - previousRMS,
                    gainReductionDB: isDynamics ? -1.2 : nil,
                    clipCount: nil,
                    bands: bands
                ))
            previousRMS = rms
        }
        rows.append(
            LevelsRowSnapshot(
                name: "Output → \(config.device.outputDevice)",
                rmsDB: previousRMS,
                peakDB: -0.1,
                changeKind: .delta,
                changeDB: 0,
                gainReductionDB: nil,
                clipCount: 0
            ))
        return LevelsWindowSnapshot(
            rows: rows,
            netChainDB: previousRMS + 12.1,
            sessionPeakDB: -0.1,
            clipCount: 0,
            bufferFillFrames: Int(config.device.bufferSize * 3),
            bufferTargetFrames: Int(config.device.bufferSize * 3),
            underrunFrames: 0,
            overrunFrames: 0,
            driftCorrectionFrames: 42,
            uptime: 224
        )
    }
}
