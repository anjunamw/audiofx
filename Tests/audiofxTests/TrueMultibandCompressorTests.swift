import AVFAudio
import AudioToolbox
import Foundation
import Testing
@testable import audiofx

@Suite("Standard compressor gain law")
struct StandardCompressorMathTests {
    @Test func unityBelowKneeAndSlopeAbove() {
        #expect(StandardCompressorMath.gainReductionDB(overshootDB: -10, ratio: 4, kneeWidthDB: 6) == 0)
        #expect(abs(StandardCompressorMath.gainReductionDB(overshootDB: 10, ratio: 4, kneeWidthDB: 0) - (-7.5)) < 1e-9)
        #expect(abs(StandardCompressorMath.gainReductionDB(overshootDB: 20, ratio: 2, kneeWidthDB: 6) - (-10)) < 1e-9)
    }

    @Test func ratioOneIsAlwaysUnity() {
        for overshoot in stride(from: -20.0, through: 40.0, by: 5.0) {
            #expect(StandardCompressorMath.gainReductionDB(overshootDB: overshoot, ratio: 1, kneeWidthDB: 12) == 0)
        }
    }

    @Test func kneeIsContinuousAndMonotone() {
        let knee = 8.0
        let ratio = 5.0
        let atLowerEdge = StandardCompressorMath.gainReductionDB(overshootDB: -knee / 2, ratio: ratio, kneeWidthDB: knee)
        let justBelow = StandardCompressorMath.gainReductionDB(overshootDB: -knee / 2 - 1e-9, ratio: ratio, kneeWidthDB: knee)
        #expect(abs(atLowerEdge - justBelow) < 1e-6)
        let atUpperEdge = StandardCompressorMath.gainReductionDB(overshootDB: knee / 2, ratio: ratio, kneeWidthDB: knee)
        let hardAtEdge = (1 / ratio - 1) * (knee / 2)
        #expect(abs(atUpperEdge - hardAtEdge) < 1e-9)
        var previous = 1.0
        for overshoot in stride(from: -10.0, through: 30.0, by: 0.25) {
            let reduction = StandardCompressorMath.gainReductionDB(overshootDB: overshoot, ratio: ratio, kneeWidthDB: knee)
            #expect(reduction <= previous + 1e-9)
            previous = reduction
        }
    }
}

@Suite("True multiband compressor rendering", .serialized)
struct TrueMultibandCompressorTests {
    private static let sampleRate = 48_000.0

    private static func renderGain(
        parameters: [String: Float],
        frequency: Double,
        levelDB: Float,
        settleSeconds: Double = 1.0,
        measureSeconds: Double = 0.5
    ) throws -> (gainDB: Float, unit: TrueMultibandCompressorAudioUnit) {
        TrueMultibandCompressorAudioUnit.register()
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2))
        let engine = AVAudioEngine()
        let effect = AVAudioUnitEffect(
            audioComponentDescription: TrueMultibandCompressorAudioUnit.componentDescription
        )
        let unit = try #require(effect.auAudioUnit as? TrueMultibandCompressorAudioUnit)
        let amplitude = Double(pow(10.0, levelDB / 20.0))
        let twoPi = 2.0 * Double.pi
        nonisolated(unsafe) var sampleIndex = 0.0
        let source = AVAudioSourceNode(format: format) { _, _, frameCount, audioBufferList -> OSStatus in
            let buffers = UnsafeMutableAudioBufferListPointer(audioBufferList)
            for frame in 0..<Int(frameCount) {
                let value = Float(amplitude * sin(twoPi * frequency * (sampleIndex + Double(frame)) / sampleRate))
                for buffer in buffers {
                    guard let data = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
                    data[frame] = value
                }
            }
            sampleIndex += Double(frameCount)
            return noErr
        }
        engine.attach(source)
        engine.attach(effect)
        engine.connect(source, to: effect, format: format)
        engine.connect(effect, to: engine.mainMixerNode, format: format)
        let tree = try #require(effect.auAudioUnit.parameterTree)
        for (identifier, value) in parameters {
            let parameter = try #require(
                tree.allParameters.first { $0.identifier == identifier },
                "unknown parameter \(identifier)"
            )
            parameter.value = AUValue(value)
        }
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
        try engine.start()
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: 4096))
        let settleFrames = Int(settleSeconds * sampleRate)
        let measureFrames = Int(measureSeconds * sampleRate)
        var rendered = 0
        var sumSq = 0.0
        var measured = 0
        while rendered < settleFrames + measureFrames {
            let frames = AVAudioFrameCount(min(4096, settleFrames + measureFrames - rendered))
            let status = try engine.renderOffline(frames, to: buffer)
            #expect(status == .success)
            rendered += Int(frames)
            if rendered > settleFrames, let data = buffer.floatChannelData {
                let count = Int(buffer.frameLength)
                for i in 0..<count {
                    let s = Double(data[0][i])
                    sumSq += s * s
                }
                measured += count
            }
        }
        engine.stop()
        let outMs = sumSq / Double(max(measured, 1))
        let outDB = outMs > 1e-14 ? Float(10.0 * log10(outMs)) : -140
        let inDB = levelDB - Float(10.0 * log10(2.0))
        return (outDB - inDB, unit)
    }

    private static func neutralParameters() -> [String: Float] {
        var parameters: [String: Float] = [
            "crossover_1": 120, "crossover_2": 900, "crossover_3": 4_000,
            "knee": 6, "output_gain": 0,
        ]
        for band in 1...4 {
            parameters["threshold_\(band)"] = 0
            parameters["ratio_\(band)"] = 1
            parameters["makeup_\(band)"] = 0
            parameters["attack_\(band)"] = 0.005
            parameters["release_\(band)"] = 0.2
        }
        return parameters
    }

    @Test func unityRatioIsTransparentAcrossTheSpectrum() throws {
        for frequency in [50.0, 400.0, 2_000.0, 8_000.0, 15_000.0] {
            let (gain, _) = try Self.renderGain(
                parameters: Self.neutralParameters(),
                frequency: frequency,
                levelDB: -20
            )
            #expect(abs(gain) < 0.15, "expected transparency at \(frequency) Hz, measured \(gain) dB")
        }
    }

    @Test func transparencyIsLevelInvariant() throws {
        for level in [Float(-40), -10] {
            let (gain, _) = try Self.renderGain(
                parameters: Self.neutralParameters(),
                frequency: 1_000,
                levelDB: level
            )
            #expect(abs(gain) < 0.15)
        }
    }

    @Test func ratioSlopeFollowsTheStandardLaw() throws {
        // Wide crossovers put the probe tone 3+ octaves from every band edge,
        // so neighboring bands' uncompressed tails cannot interfere with the
        // whole-chain measurement.
        var parameters = Self.neutralParameters()
        parameters["crossover_1"] = 60
        parameters["crossover_2"] = 4_000
        parameters["crossover_3"] = 12_000
        parameters["threshold_2"] = -30
        parameters["ratio_2"] = 4
        parameters["knee"] = 0
        let (gainAt10Over, _) = try Self.renderGain(parameters: parameters, frequency: 500, levelDB: -20)
        #expect(abs(gainAt10Over - (-7.5)) < 0.8, "10 dB overshoot at 4:1 measured \(gainAt10Over) dB")
        let (gainAt20Over, _) = try Self.renderGain(parameters: parameters, frequency: 500, levelDB: -10)
        #expect(abs(gainAt20Over - (-15)) < 0.8, "20 dB overshoot at 4:1 measured \(gainAt20Over) dB")
    }

    @Test func belowThresholdIsUntouched() throws {
        var parameters = Self.neutralParameters()
        parameters["crossover_1"] = 60
        parameters["crossover_2"] = 4_000
        parameters["crossover_3"] = 12_000
        parameters["threshold_2"] = -30
        parameters["ratio_2"] = 8
        parameters["knee"] = 0
        let (gain, _) = try Self.renderGain(parameters: parameters, frequency: 500, levelDB: -45)
        #expect(abs(gain) < 0.2)
    }

    @Test func makeupAndOutputGainApply() throws {
        var parameters = Self.neutralParameters()
        parameters["makeup_2"] = 6
        let (gain, _) = try Self.renderGain(parameters: parameters, frequency: 400, levelDB: -30)
        #expect(abs(gain - 6) < 0.3)
        parameters["makeup_2"] = 0
        parameters["output_gain"] = -4
        let (outputGain, _) = try Self.renderGain(parameters: parameters, frequency: 400, levelDB: -30)
        #expect(abs(outputGain - (-4)) < 0.3)
    }

    @Test func publishedMeteringMatchesRenderedBehavior() throws {
        var parameters = Self.neutralParameters()
        parameters["crossover_1"] = 60
        parameters["crossover_2"] = 4_000
        parameters["crossover_3"] = 12_000
        parameters["threshold_2"] = -30
        parameters["ratio_2"] = 4
        parameters["knee"] = 0
        let (_, unit) = try Self.renderGain(parameters: parameters, frequency: 500, levelDB: -20)
        let reductions = unit.bandGainReductionsDB
        #expect(reductions.count == 4)
        #expect(abs(reductions[1] - (-7.5)) < 1.0, "published band-2 GR \(reductions[1]) dB")
        #expect(abs(reductions[0]) < 0.6)
        #expect(abs(reductions[3]) < 0.6)
        let inputs = unit.bandInputLevelsDB
        #expect(abs(inputs[1] - (-20)) < 1.5, "published band-2 input \(inputs[1]) dBFS")
    }
}
