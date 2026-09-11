import AVFAudio
import Foundation
import Testing

@testable import audiofx

@Suite("Effect page live visualization")
struct AudioFXLiveVisualizationPageTests {
    @Test @MainActor func trueMultibandPageBuildsDynamicBandTabs() throws {
        let catalog = EffectCatalog.runtime()
        let descriptor = try #require(catalog.effect(typeID: "true_multiband_compressor"))
        guard descriptor.availabilityError == nil else { return }
        var config = Self.config()
        config.effects[descriptor.typeID] = Config.EffectConfig(
            enabled: true,
            preGainDB: 0,
            effectType: descriptor.typeID,
            parameters: Dictionary(
                uniqueKeysWithValues: descriptor.parameters.map {
                    ($0.key, $0.defaultValue)
                })
        )
        config.effectOrder.append(descriptor.typeID)
        let model = AudioFXEditorModel(config: config, catalog: catalog)
        model.setTrueMultibandBandCount(
            instanceID: descriptor.typeID,
            descriptor: descriptor,
            count: 6
        )
        let page = AudioFXEffectPageViewController(
            model: model,
            instanceID: descriptor.typeID,
            descriptor: descriptor
        )
        _ = page.view
        #expect(model.config.effects[descriptor.typeID]?.parameters["band_count"] == 6)
        page.updateLiveMeters(
            Self.snapshot(
                stageID: descriptor.typeID,
                bands: (1...6).map { band in
                    LevelsBandSnapshot(
                        label: "B\(band)",
                        inputDB: -30,
                        inputLeftDB: band == 1 ? -30 : -28,
                        inputRightDB: band == 1 ? -30 : -34,
                        thresholdDB: -24,
                        thresholdWasClamped: false,
                        gainReductionDB: -2,
                        gainReductionLeftDB: band == 1 ? -2 : -3.5,
                        gainReductionRightDB: band == 1 ? -2 : -1.0
                    )
                }
            ))
        page.updateFromModel()
    }

    @Test @MainActor func levelsPageFocusesAndConsumesPostEffectOutputSpectrum() {
        let configuration = LevelsWindowConfiguration(
            inputDevice: "Input",
            outputDevice: "Output",
            sampleRate: 48_000,
            configuredBufferFrames: 512
        )
        let levelsView = LevelsMeterView(configuration: configuration)
        let page = AudioFXLevelsPageViewController(levelsView: levelsView)
        _ = page.view
        #expect(page.liveMeterFocusStageID == "output")
        page.updateLiveMeters(Self.snapshot(stageID: "output", bands: []))
    }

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

        page.updateLiveMeters(
            Self.snapshot(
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
            let headroom = descriptor.parameter(forConfigKey: "headroom")
        else { return }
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

    @Test @MainActor func preampPageFocusesThePreampStage() {
        let catalog = EffectCatalog.runtime()
        let model = AudioFXEditorModel(config: Self.config(), catalog: catalog)
        let page = AudioFXPreampPageViewController(model: model)
        _ = page.view
        #expect(page.liveMeterFocusStageID == "preamp")
        page.updateLiveMeters(Self.snapshot(stageID: "preamp", bands: []))
        page.updateFromModel()
    }

    @Test @MainActor func spectrumAnalyzerPageFocusesOutputAndConsumesOscilloscope() {
        let catalog = EffectCatalog.runtime()
        let model = AudioFXEditorModel(config: Self.config(), catalog: catalog)
        let page = AudioFXSpectrumAnalyzerPageViewController(model: model)
        _ = page.view
        #expect(page.liveMeterFocusStageID == "output")
        var snapshot = Self.snapshot(stageID: "output", bands: [])
        snapshot = LevelsWindowSnapshot(
            rows: snapshot.rows,
            netChainDB: snapshot.netChainDB,
            sessionPeakDB: snapshot.sessionPeakDB,
            clipCount: snapshot.clipCount,
            bufferFillFrames: snapshot.bufferFillFrames,
            bufferTargetFrames: snapshot.bufferTargetFrames,
            underrunFrames: snapshot.underrunFrames,
            overrunFrames: snapshot.overrunFrames,
            driftCorrectionFrames: snapshot.driftCorrectionFrames,
            uptime: snapshot.uptime,
            focusedStageID: "output",
            spectrum: snapshot.spectrum,
            oscilloscope: LevelsOscilloscopeSnapshot(
                left: [0, 0.5, 1, 0.5],
                right: [0, 0.25, 0, -0.25],
                sampleRate: 96_000
            )
        )
        page.updateLiveMeters(snapshot)
        page.updateFromModel()

        model.mutateUI { ui in
            ui.xyBeamFade = 0.5
        }
        page.updateFromModel()
        #expect(model.config.ui.xyBeamFade == 0.5)
        model.mutateUI { ui in
            ui.xyBeamFade = Config.UIConfig.clampedXYBeamFade(4)
        }
        #expect(model.config.ui.xyBeamFade == Config.UIConfig.xyBeamFadeMaximum)
        model.mutateUI { ui in
            ui.xyBeamFade = Config.UIConfig.clampedXYBeamFade(0)
        }
        #expect(model.config.ui.xyBeamFade == Config.UIConfig.xyBeamFadeMinimum)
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
                LevelsRowSnapshot(
                    name: "input",
                    stageID: "input",
                    rmsDB: -20,
                    rmsLeftDB: -18,
                    rmsRightDB: -23,
                    peakDB: -6,
                    peakLeftDB: -4,
                    peakRightDB: -9
                ),
                LevelsRowSnapshot(
                    name: stageID,
                    stageID: stageID,
                    rmsDB: -22,
                    rmsLeftDB: -20,
                    rmsRightDB: -25,
                    peakDB: -8,
                    peakLeftDB: -6,
                    peakRightDB: -11,
                    changeKind: .gainReduction,
                    changeDB: -2,
                    gainReductionDB: -2,
                    gainReductionLeftDB: -3,
                    gainReductionRightDB: -1,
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
