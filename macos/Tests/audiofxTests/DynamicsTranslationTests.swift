import AVFAudio
import Foundation
import Testing

@testable import audiofx

@Suite("Measured dynamics translation")
struct DynamicsTranslationTests {
    @Test func gainReductionMatchesMeasuredGridPoints() {
        #expect(
            abs(
                DynamicsTranslation.gainReductionDB(
                    overshootDB: 10, headroomDB: 5, unit: .dynamicsProcessor
                ) - (-5.85)) < 0.001)
        #expect(
            abs(
                DynamicsTranslation.gainReductionDB(
                    overshootDB: 20, headroomDB: 10, unit: .multibandCompressor
                ) - (-14.27)) < 0.001)
        #expect(
            abs(
                DynamicsTranslation.gainReductionDB(
                    overshootDB: 22, headroomDB: 0.1, unit: .multibandCompressor
                ) - (-26.11)) < 0.001)
        #expect(
            abs(
                DynamicsTranslation.gainReductionDB(
                    overshootDB: 40, headroomDB: 40, unit: .dynamicsProcessor
                ) - (-14.31)) < 0.001)
    }

    @Test func gainReductionIsZeroAtAndBelowThreshold() {
        #expect(DynamicsTranslation.gainReductionDB(overshootDB: 0, headroomDB: 5, unit: .dynamicsProcessor) == 0)
        #expect(DynamicsTranslation.gainReductionDB(overshootDB: -12, headroomDB: 0.1, unit: .multibandCompressor) == 0)
    }

    @Test func gainReductionInterpolatesBetweenGridRows() {
        for overshoot in stride(from: 2.0, through: 40.0, by: 2.0) {
            let lower = DynamicsTranslation.gainReductionDB(
                overshootDB: overshoot, headroomDB: 5, unit: .dynamicsProcessor
            )
            let upper = DynamicsTranslation.gainReductionDB(
                overshootDB: overshoot, headroomDB: 10, unit: .dynamicsProcessor
            )
            let middle = DynamicsTranslation.gainReductionDB(
                overshootDB: overshoot, headroomDB: 7.5, unit: .dynamicsProcessor
            )
            #expect(middle <= max(lower, upper) + 1e-9)
            #expect(middle >= min(lower, upper) - 1e-9)
        }
    }

    @Test func ratioMatchesMeasuredRiseAtReferenceOvershoot() {
        let dynamicsRatio = DynamicsTranslation.ratio(forHeadroomDB: 5, unit: .dynamicsProcessor)
        #expect(abs(dynamicsRatio - 10.0 / (10.0 - 5.85)) < 0.001)
        let gentle = DynamicsTranslation.ratio(forHeadroomDB: 40, unit: .dynamicsProcessor)
        #expect(abs(gentle - 10.0 / (10.0 - 0.43)) < 0.001)
        #expect(DynamicsTranslation.ratio(forHeadroomDB: 0.1, unit: .dynamicsProcessor) > 39)
    }

    @Test func multibandBeyondUnityLimitingReportsMaximumRatio() {
        #expect(
            DynamicsTranslation.ratio(forHeadroomDB: 1, unit: .multibandCompressor)
                == DynamicsTranslation.ratioMaximum)
        #expect(
            DynamicsTranslation.ratio(forHeadroomDB: 0.1, unit: .multibandCompressor)
                == DynamicsTranslation.ratioMaximum)
    }

    @Test func ratioIsMonotoneNonincreasingInHeadroom() {
        for unit in [DynamicsTranslationUnit.multibandCompressor, .dynamicsProcessor] {
            var previous = Double.infinity
            for headroom in stride(from: 0.1, through: 40.0, by: 0.5) {
                let ratio = DynamicsTranslation.ratio(forHeadroomDB: headroom, unit: unit)
                #expect(ratio <= previous + 1e-9)
                previous = ratio
            }
        }
    }

    @Test func ratioHeadroomRoundTripsInsideExpressibleRange() {
        for unit in [DynamicsTranslationUnit.multibandCompressor, .dynamicsProcessor] {
            let gentlest = DynamicsTranslation.ratio(
                forHeadroomDB: DynamicsTranslation.headroomMaximumDB, unit: unit
            )
            let hardest = DynamicsTranslation.ratio(
                forHeadroomDB: DynamicsTranslation.headroomMinimumDB, unit: unit
            )
            var ratio = gentlest + 0.02
            while ratio < hardest - 0.5 {
                let headroom = DynamicsTranslation.headroomDB(forRatio: ratio, unit: unit)
                let roundTrip = DynamicsTranslation.ratio(forHeadroomDB: headroom, unit: unit)
                #expect(abs(roundTrip - ratio) < max(0.01, ratio * 0.002))
                ratio *= 1.25
            }
        }
    }

    @Test func extremeRatiosClampToHeadroomBounds() {
        #expect(
            DynamicsTranslation.headroomDB(forRatio: 1.0, unit: .dynamicsProcessor)
                == DynamicsTranslation.headroomMaximumDB)
        #expect(
            DynamicsTranslation.headroomDB(forRatio: 1_000, unit: .dynamicsProcessor)
                == DynamicsTranslation.headroomMinimumDB)
    }

    @Test func outputCurveIsIdentityPlusMakeupBelowThreshold() {
        let output = DynamicsTranslation.outputLevelDB(
            inputDB: -50, thresholdDB: -40, headroomDB: 5, makeupDB: 3, unit: .dynamicsProcessor
        )
        #expect(abs(output - (-47)) < 1e-9)
    }

    @Test func makeupSentinelIsAvoided() {
        #expect(DynamicsTranslation.safeMultibandMakeupDB(-1.0) == DynamicsTranslation.makeupSentinelSubstituteDB)
        #expect(DynamicsTranslation.safeMultibandMakeupDB(-1.004) == DynamicsTranslation.makeupSentinelSubstituteDB)
        #expect(DynamicsTranslation.safeMultibandMakeupDB(-1.2) == -1.2)
        #expect(DynamicsTranslation.safeMultibandMakeupDB(0) == 0)
    }

    @Test func formattedRatioCapsAtInfinity() {
        #expect(DynamicsTranslation.formattedRatio(DynamicsTranslation.ratioMaximum) == "∞:1")
        #expect(DynamicsTranslation.formattedRatio(4) == "4.00:1")
    }
}

@Suite("Measured multiband insertion loss")
struct MultibandInsertionLossTests {
    @Test func reproducesReferenceSweepPointsAtReferenceCrossovers() {
        let reference = MultibandInsertionLoss.referenceCrossovers
        #expect(abs(MultibandInsertionLoss.lossDB(atFrequency: 135.2, crossovers: reference) - (-1.424)) < 0.001)
        #expect(abs(MultibandInsertionLoss.lossDB(atFrequency: 913.3, crossovers: reference) - (-4.553)) < 0.001)
        #expect(abs(MultibandInsertionLoss.lossDB(atFrequency: 3428.3, crossovers: reference) - (-2.658)) < 0.001)
        #expect(abs(MultibandInsertionLoss.lossDB(atFrequency: 20_000, crossovers: reference) - 0.0) < 0.001)
    }

    @Test func bandAveragesMatchReferenceSweep() {
        let averages = MultibandInsertionLoss.bandAverageLossDB(
            crossovers: MultibandInsertionLoss.referenceCrossovers
        )
        #expect(averages.count == 4)
        #expect(abs(averages[0] - (-0.261)) < 0.05)
        #expect(abs(averages[1] - (-1.482)) < 0.05)
        #expect(abs(averages[2] - (-2.634)) < 0.05)
        #expect(abs(averages[3] - (-0.456)) < 0.05)
    }

    @Test func warpedModelMatchesIndependentlyMeasuredCrossoverSet() {
        let shifted: [Double] = [240, 1800, 8000]
        #expect(abs(MultibandInsertionLoss.lossDB(atFrequency: 281.8, crossovers: shifted) - (-1.421)) < 0.1)
        #expect(abs(MultibandInsertionLoss.lossDB(atFrequency: 1904.4, crossovers: shifted) - (-4.257)) < 0.25)
        #expect(abs(MultibandInsertionLoss.lossDB(atFrequency: 8280.4, crossovers: shifted) - (-2.057)) < 0.2)
        let averages = MultibandInsertionLoss.bandAverageLossDB(crossovers: shifted)
        let measured: [Double] = [-0.152, -1.411, -2.406, -0.609]
        for band in 0..<4 {
            #expect(abs(averages[band] - measured[band]) < 0.35)
        }
    }

    @Test func degenerateCrossoversAreSanitizedWithoutTrapping() {
        let averages = MultibandInsertionLoss.bandAverageLossDB(crossovers: [900, 120, 4_000_000])
        #expect(averages.count == 4)
        for value in averages {
            #expect(value.isFinite)
        }
        let loss = MultibandInsertionLoss.lossDB(atFrequency: 1_000, crossovers: [])
        #expect(loss.isFinite)
    }
}

@Suite("Spectrum analyzer calibration")
struct AudioFXSpectrumAnalyzerTests {
    @Test func fullScaleSineAtBinCenterReadsZeroDBFS() throws {
        let sampleRate = 48_000.0
        let ring = SpectrumTapRing(sampleRate: sampleRate)
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2))
        let chunkFrames: AVAudioFrameCount = 4096
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunkFrames))
        let binHz = sampleRate / Double(SpectrumTapRing.analysisSampleCount)
        let frequency = binHz * 430
        var sampleIndex = 0.0
        for _ in 0..<3 {
            buffer.frameLength = chunkFrames
            let channels = try #require(buffer.floatChannelData)
            for frame in 0..<Int(chunkFrames) {
                let value = Float(sin(2.0 * Double.pi * frequency * sampleIndex / sampleRate))
                channels[0][frame] = value
                channels[1][frame] = value
                sampleIndex += 1
            }
            ring.append(buffer: buffer)
        }

        let analyzer = AudioFXSpectrumAnalyzer()
        let bins = try #require(analyzer.magnitudeBins(from: ring))
        #expect(bins.count == AudioFXSpectrumAnalyzer.displayBinCount)
        let peak = try #require(bins.max())
        #expect(abs(peak) < 1.0)

        let lowBinIndex = try #require(
            AudioFXSpectrumAnalyzer.displayBinFrequencies.firstIndex { $0 > 100 }
        )
        #expect(bins[lowBinIndex] < -50)
    }

    @Test func ringRefusesReadsUntilFilled() {
        let ring = SpectrumTapRing(sampleRate: 48_000)
        var output = [Float](repeating: 0, count: SpectrumTapRing.analysisSampleCount)
        #expect(ring.copyLatest(into: &output) == false)
    }

    @Test func subFortyKilohertzRatesProduceBinsWithoutTrapping() throws {
        let sampleRate = 32_000.0
        let ring = SpectrumTapRing(sampleRate: sampleRate)
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2))
        let chunkFrames: AVAudioFrameCount = 4096
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunkFrames))
        var sampleIndex = 0.0
        for _ in 0..<3 {
            buffer.frameLength = chunkFrames
            let channels = try #require(buffer.floatChannelData)
            for frame in 0..<Int(chunkFrames) {
                let value = Float(sin(2.0 * Double.pi * 1_000 * sampleIndex / sampleRate))
                channels[0][frame] = value
                channels[1][frame] = value
                sampleIndex += 1
            }
            ring.append(buffer: buffer)
        }
        let analyzer = AudioFXSpectrumAnalyzer()
        let bins = try #require(analyzer.magnitudeBins(from: ring))
        #expect(bins.count == AudioFXSpectrumAnalyzer.displayBinCount)
        let lastBin = try #require(bins.last)
        #expect(lastBin <= 0)
    }
}
