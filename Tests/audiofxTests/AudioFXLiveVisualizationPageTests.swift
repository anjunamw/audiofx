import AVFAudio
import Foundation
import Testing
@testable import audiofx

@Suite("Effect page live visualization")
struct AudioFXLiveVisualizationPageTests {
    @Test @MainActor func multibandPageBuildsStandardControlsAndConsumesSnapshots() throws {
        let catalog = EffectCatalog.runtime()
        let descriptor = try #require(catalog.effect(typeID: "multiband_compressor"))
        guard descriptor.availabilityError == nil else { return }
        let model = AudioFXEditorModel(config: Self.config(), catalog: catalog)
        let page = AudioFXEffectPageViewController(
            model: model,
            instanceID: "multiband_compressor",
            descriptor: descriptor
        )
        _ = page.view
        #expect(page.liveMeterFocusStageID == "multiband_compressor")

        page.updateLiveMeters(Self.snapshot(
            stageID: "multiband_compressor",
            bands: (1...4).map { band in
                LevelsBandSnapshot(
                    label: "B\(band)",
                    inputDB: -30 - Float(band),
                    thresholdDB: -40,
                    thresholdWasClamped: false,
                    gainReductionDB: -Float(band)
                )
            }
        ))
        page.updateLiveMeters(Self.snapshot(stageID: "somewhere_else", bands: []))
        page.updateFromModel()
    }

    @Test @MainActor func dynamicsProcessorAndLimiterPagesConsumeSnapshots() throws {
        let catalog = EffectCatalog.runtime()
        for typeID in ["dynamics_processor", "peak_limiter", "delay"] {
            let descriptor = try #require(catalog.effect(typeID: typeID))
            guard descriptor.availabilityError == nil else { continue }
            let model = AudioFXEditorModel(config: Self.config(), catalog: catalog)
            let page = AudioFXEffectPageViewController(
                model: model,
                instanceID: typeID,
                descriptor: descriptor
            )
            _ = page.view
            page.updateLiveMeters(Self.snapshot(stageID: typeID, bands: []))
            page.updateFromModel()
        }
    }

    @Test @MainActor func standardRatioControlWritesNativeHeadroom() throws {
        let catalog = EffectCatalog.runtime()
        let descriptor = try #require(catalog.effect(typeID: "dynamics_processor"))
        guard descriptor.availabilityError == nil,
              let headroom = descriptor.parameter(forConfigKey: "headroom") else { return }
        var config = Self.config()
        config.effects["dynamics_processor"] = Config.EffectConfig(
            enabled: false,
            preGainDB: 0,
            effectType: "dynamics_processor",
            parameters: ["headroom": 5.0, "compression_threshold": -40.0, "master_gain": 0.0]
        )
        let model = AudioFXEditorModel(config: config, catalog: catalog)
        model.setEffectParameter(
            instanceID: "dynamics_processor",
            descriptor: descriptor,
            parameter: headroom,
            value: DynamicsTranslation.headroomDB(forRatio: 4, unit: .dynamicsProcessor)
        )
        let written = try #require(
            model.config.effects["dynamics_processor"]?.parameters["headroom"]
        )
        let roundTrip = DynamicsTranslation.ratio(forHeadroomDB: written, unit: .dynamicsProcessor)
        #expect(abs(roundTrip - 4) < 0.05)
    }

    @Test @MainActor func eqPageConsumesSpectrumSnapshots() throws {
        let catalog = EffectCatalog.runtime()
        let model = AudioFXEditorModel(config: Self.config(), catalog: catalog)
        let page = AudioFXEQPageViewController(model: model)
        _ = page.view
        #expect(page.liveMeterFocusStageID == "eq")
        page.updateLiveMeters(Self.snapshot(stageID: "eq", bands: []))
        page.updateLiveMeters(Self.snapshot(stageID: "absent", bands: []))
    }

    private static func config() -> Config {
        Config(
            device: Config.DeviceConfig(
                inputDevice: "BlackHole 2ch",
                outputDevice: "Test Output",
                sampleRate: 48_000,
                bitDepth: 24,
                bufferSize: 512,
                monitorRate: 0.05,
                peakHoldMs: 1_500
            ),
            preamp: Config.PreampConfig(gainDB: 0),
            eqBands: [Config.EQBand(frequency: 100, gainDB: 2, bandwidth: 1, filterType: "parametric")],
            effects: [:],
            effectOrder: ["preamp", "eq"]
        )
    }

    private static func snapshot(stageID: String, bands: [LevelsBandSnapshot]) -> LevelsWindowSnapshot {
        let binFrequencies = AudioFXSpectrumAnalyzer.displayBinFrequencies
        let bins = [Float](repeating: -60, count: AudioFXSpectrumAnalyzer.displayBinCount)
        return LevelsWindowSnapshot(
            rows: [
                LevelsRowSnapshot(name: "input", stageID: "input", rmsDB: -20, peakDB: -6),
                LevelsRowSnapshot(
                    name: stageID,
                    stageID: stageID,
                    rmsDB: -22,
                    peakDB: -8,
                    changeKind: .gainReduction,
                    changeDB: -2,
                    gainReductionDB: -2,
                    clipCount: nil,
                    bands: bands
                ),
            ],
            netChainDB: -2,
            sessionPeakDB: -6,
            clipCount: 0,
            bufferFillFrames: 1_536,
            bufferTargetFrames: 1_536,
            underrunFrames: 0,
            overrunFrames: 0,
            driftCorrectionFrames: 0,
            uptime: 12,
            focusedStageID: stageID,
            spectrum: LevelsSpectrumSnapshot(
                stageID: stageID,
                preBinsDB: bins,
                postBinsDB: bins,
                binFrequencies: binFrequencies
            )
        )
    }
}
