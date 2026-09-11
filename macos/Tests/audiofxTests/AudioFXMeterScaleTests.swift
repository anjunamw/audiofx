import Foundation
import Testing

@testable import audiofx

@Suite("Shared G-Y-R fader meter mapping")
struct AudioFXMeterScaleTests {
    @Test func positionIsMonotoneInDecibels() {
        var previous = AudioFXMeterScale.position(db: AudioFXMeterScale.floorDB - 20)
        for db in stride(from: AudioFXMeterScale.floorDB, through: AudioFXMeterScale.ceilingDB, by: 0.5) {
            let current = AudioFXMeterScale.position(db: db)
            #expect(current >= previous - 1e-12)
            previous = current
        }
    }

    @Test func spacingIsFinerNearZeroThanAtTheFloor() {
        let nearZero = abs(
            AudioFXMeterScale.position(db: 0) - AudioFXMeterScale.position(db: -3)
        )
        let atFloor = abs(
            AudioFXMeterScale.position(db: -40) - AudioFXMeterScale.position(db: -48)
        )
        #expect(nearZero > atFloor)
    }

    @Test func gainReductionAndLevelShareTheSameMapping() {
        for db in [-24.0, -12.0, -6.0, -3.0, 0.0] {
            let fromDouble = AudioFXMeterScale.position(db: db)
            let fromFloat = Double(AudioFXMeterScale.positionCGFloat(db: Float(db)))
            #expect(abs(fromDouble - fromFloat) < 1e-12)
        }
    }

    @Test func liveSnapshotsExposeDistinctLeftAndRightReadings() {
        let row = LevelsRowSnapshot(
            name: "true_multiband_compressor",
            stageID: "true_multiband_compressor",
            rmsDB: -18,
            rmsLeftDB: -12,
            rmsRightDB: -28,
            peakDB: -6,
            peakLeftDB: -3,
            peakRightDB: -14,
            changeKind: .gainReduction,
            changeDB: -4,
            gainReductionDB: -4,
            gainReductionLeftDB: -7,
            gainReductionRightDB: -1,
            bands: [
                LevelsBandSnapshot(
                    label: "B1",
                    inputDB: -10,
                    inputLeftDB: -10,
                    inputRightDB: -10,
                    thresholdDB: -24,
                    thresholdWasClamped: false,
                    gainReductionDB: -2,
                    gainReductionLeftDB: -2,
                    gainReductionRightDB: -2
                ),
                LevelsBandSnapshot(
                    label: "B2",
                    inputDB: -16,
                    inputLeftDB: -12,
                    inputRightDB: -22,
                    thresholdDB: -24,
                    thresholdWasClamped: false,
                    gainReductionDB: -5,
                    gainReductionLeftDB: -8,
                    gainReductionRightDB: -1
                ),
            ]
        )
        #expect(row.rmsLeftDB != row.rmsRightDB)
        #expect(row.peakLeftDB != row.peakRightDB)
        #expect(row.gainReductionLeftDB != row.gainReductionRightDB)
        #expect(row.bands[0].gainReductionLeftDB == row.bands[0].gainReductionRightDB)
        #expect(row.bands[1].gainReductionLeftDB != row.bands[1].gainReductionRightDB)
        #expect(row.bands[1].inputLeftDB != row.bands[1].inputRightDB)
    }

    @Test func zeroReductionHasZeroOverlayWidth() {
        let span = AudioFXMeterScale.gainReductionOverlay(reductionDB: 0)
        #expect(abs(span.end - span.start) < 1e-12)
        let positive = AudioFXMeterScale.gainReductionOverlay(reductionDB: 3)
        #expect(abs(positive.end - positive.start) < 1e-12)
    }

    @Test func gainReductionOverlayGrowsLeftFromZero() {
        let sliver = AudioFXMeterScale.gainReductionOverlay(reductionDB: -0.3)
        let modest = AudioFXMeterScale.gainReductionOverlay(reductionDB: -6)
        let deep = AudioFXMeterScale.gainReductionOverlay(reductionDB: -12)
        let zero = AudioFXMeterScale.position(db: 0)
        #expect(abs(sliver.end - zero) < 1e-12)
        #expect(abs(modest.end - zero) < 1e-12)
        #expect(abs(deep.end - zero) < 1e-12)
        #expect(sliver.start > modest.start)
        #expect(modest.start > deep.start)
        #expect((sliver.end - sliver.start) < (modest.end - modest.start))
        #expect((modest.end - modest.start) < (deep.end - deep.start))
    }

    @Test func eightBandColorsAreDiscrete() {
        var seen: Set<String> = []
        for index in 0..<8 {
            let components = AudioFXPalette.bandColorComponents(index)
            let key = String(format: "%.4f,%.4f,%.4f", components.0, components.1, components.2)
            #expect(seen.insert(key).inserted, "band \(index + 1) reuses a color")
        }
        #expect(seen.count == 8)
        #expect(AudioFXPalette.bandColorComponents(0) != AudioFXPalette.bandColorComponents(4))
    }
}
