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
        let result = try renderStereo(
            parameters: parameters,
            frequency: frequency,
            leftLevelDB: levelDB,
            rightLevelDB: levelDB,
            settleSeconds: settleSeconds,
            measureSeconds: measureSeconds
        )
        return (result.gainLeftDB, result.unit)
    }

    private static func renderStereo(
        parameters: [String: Float],
        frequency: Double,
        leftLevelDB: Float,
        rightLevelDB: Float,
        settleSeconds: Double = 1.0,
        measureSeconds: Double = 0.5
    ) throws -> (
        gainLeftDB: Float,
        gainRightDB: Float,
        maxAbsLR: Float,
        maxSumError: Float,
        unit: TrueMultibandCompressorAudioUnit
    ) {
        TrueMultibandCompressorAudioUnit.register()
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2))
        let engine = AVAudioEngine()
        let effect = AVAudioUnitEffect(
            audioComponentDescription: TrueMultibandCompressorAudioUnit.componentDescription
        )
        let unit = try #require(effect.auAudioUnit as? TrueMultibandCompressorAudioUnit)
        let amplitudeL = Double(pow(10.0, leftLevelDB / 20.0))
        let amplitudeR = Double(pow(10.0, rightLevelDB / 20.0))
        let twoPi = 2.0 * Double.pi
        nonisolated(unsafe) var sampleIndex = 0.0
        let source = AVAudioSourceNode(format: format) { _, _, frameCount, audioBufferList -> OSStatus in
            let buffers = UnsafeMutableAudioBufferListPointer(audioBufferList)
            for frame in 0..<Int(frameCount) {
                let phase = twoPi * frequency * (sampleIndex + Double(frame)) / sampleRate
                let left = Float(amplitudeL * sin(phase))
                let right = Float(amplitudeR * sin(phase))
                if buffers.count >= 2,
                    let leftData = buffers[0].mData?.assumingMemoryBound(to: Float.self),
                    let rightData = buffers[1].mData?.assumingMemoryBound(to: Float.self)
                {
                    leftData[frame] = left
                    rightData[frame] = right
                } else {
                    for buffer in buffers {
                        guard let data = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
                        data[frame] = left
                    }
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
        var sumSqL = 0.0
        var sumSqR = 0.0
        var measured = 0
        var maxAbsLR: Float = 0
        var maxSumError: Float = 0
        while rendered < settleFrames + measureFrames {
            let start = rendered
            let frames = AVAudioFrameCount(min(4096, settleFrames + measureFrames - rendered))
            let status = try engine.renderOffline(frames, to: buffer)
            #expect(status == .success)
            rendered += Int(frames)
            if rendered > settleFrames, let data = buffer.floatChannelData {
                let count = Int(buffer.frameLength)
                let channelCount = Int(buffer.format.channelCount)
                for i in 0..<count {
                    let left = Double(data[0][i])
                    let right = channelCount > 1 ? Double(data[1][i]) : left
                    sumSqL += left * left
                    sumSqR += right * right
                    maxAbsLR = max(maxAbsLR, Float(abs(left - right)))
                    let phase = twoPi * frequency * Double(start + i) / sampleRate
                    let inL = amplitudeL * sin(phase)
                    let inR = amplitudeR * sin(phase)
                    maxSumError = max(maxSumError, Float(abs((left + right) - (inL + inR))))
                }
                measured += count
            }
        }
        engine.stop()
        let measuredCount = Double(max(measured, 1))
        let outLeftDB = rmsDB(sumSqL / measuredCount)
        let outRightDB = rmsDB(sumSqR / measuredCount)
        let inLeftDB = leftLevelDB - Float(10.0 * log10(2.0))
        let inRightDB = rightLevelDB - Float(10.0 * log10(2.0))
        return (outLeftDB - inLeftDB, outRightDB - inRightDB, maxAbsLR, maxSumError, unit)
    }

    private static func rmsDB(_ meanSquare: Double) -> Float {
        meanSquare > 1e-14 ? Float(10.0 * log10(meanSquare)) : -140
    }

    private static func dualMonoParameters() -> [String: Float] {
        var parameters = neutralParameters()
        parameters["start_1"] = 20
        parameters["end_1"] = 60
        parameters["start_2"] = 60
        parameters["end_2"] = 4_000
        parameters["start_3"] = 4_000
        parameters["end_3"] = 12_000
        parameters["start_4"] = 12_000
        parameters["end_4"] = 20_000
        parameters["threshold_2"] = -30
        parameters["ratio_2"] = 4
        parameters["knee"] = 0
        return parameters
    }

    private static func neutralParameters() -> [String: Float] {
        var parameters: [String: Float] = [
            "band_count": 4,
            "start_1": 20, "end_1": 120,
            "start_2": 120, "end_2": 900,
            "start_3": 900, "end_3": 4_000,
            "start_4": 4_000, "end_4": 20_000,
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
        parameters["start_1"] = 20
        parameters["end_1"] = 60
        parameters["start_2"] = 60
        parameters["end_2"] = 4_000
        parameters["start_3"] = 4_000
        parameters["end_3"] = 12_000
        parameters["start_4"] = 12_000
        parameters["end_4"] = 20_000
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
        parameters["start_1"] = 20
        parameters["end_1"] = 60
        parameters["start_2"] = 60
        parameters["end_2"] = 4_000
        parameters["start_3"] = 4_000
        parameters["end_3"] = 12_000
        parameters["start_4"] = 12_000
        parameters["end_4"] = 20_000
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
        #expect(abs(gain - 6) < 0.6)
        parameters["makeup_2"] = 0
        parameters["output_gain"] = -4
        let (outputGain, _) = try Self.renderGain(parameters: parameters, frequency: 400, levelDB: -30)
        #expect(abs(outputGain - (-4)) < 0.3)
    }

    @Test func publishedMeteringMatchesRenderedBehavior() throws {
        var parameters = Self.neutralParameters()
        parameters["start_1"] = 20
        parameters["end_1"] = 60
        parameters["start_2"] = 60
        parameters["end_2"] = 4_000
        parameters["start_3"] = 4_000
        parameters["end_3"] = 12_000
        parameters["start_4"] = 12_000
        parameters["end_4"] = 20_000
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

    @Test @MainActor
    func pipelineResolvesConfigIdentifiersToAUParameters() throws {
        TrueMultibandCompressorAudioUnit.register()
        let effect = AVAudioUnitEffect(
            audioComponentDescription: TrueMultibandCompressorAudioUnit.componentDescription
        )
        let tree = try #require(effect.auAudioUnit.parameterTree)
        for band in 1...TrueMultibandCompressorAudioUnit.maximumBandCount {
            for suffix in ["start", "end", "threshold", "ratio", "attack", "release", "makeup"] {
                let key = "\(suffix)_\(band)"
                let parameter = try #require(
                    AudioPipeline.resolveParameter(
                        configKey: key,
                        in: tree.allParameters,
                        identifiersOnly: true,
                        equivalentKeys: [key]
                    ),
                    "pipeline must resolve config key '\(key)' to the AU parameter"
                )
                #expect(parameter.identifier == key)
                #expect(
                    AudioPipeline.resolveParameter(
                        configKey: "band_\(band)_\(suffix)",
                        in: tree.allParameters,
                        identifiersOnly: true,
                        equivalentKeys: ["band_\(band)_\(suffix)"]
                    ) == nil,
                    "display-name-derived 'band_\(band)_\(suffix)' must not resolve at runtime"
                )
            }
        }
        for key in ["band_count", "knee", "output_gain", "speed", "punch", "band_1_mono"] {
            let parameter = try #require(
                AudioPipeline.resolveParameter(
                    configKey: key,
                    in: tree.allParameters,
                    identifiersOnly: true,
                    equivalentKeys: [key]
                ),
                "pipeline must resolve config key '\(key)' to the AU parameter"
            )
            #expect(parameter.identifier == key)
        }
        for variant in ["start-1", "Start_1", "START-1", "start 1"] {
            #expect(
                AudioPipeline.resolveParameter(
                    configKey: variant,
                    in: tree.allParameters,
                    identifiersOnly: true,
                    equivalentKeys: [variant]
                ) == nil,
                "case/punctuation variant '\(variant)' must not resolve at runtime"
            )
        }
    }

    @Test func renderSnapshotParametersRemainPOD() {
        #expect(
            _isPOD(TrueMultibandCompressorAudioUnit.Parameters.self),
            "the render-prelude snapshot copy must stay free of ARC and heap traffic"
        )
    }

    @Test func frequenciesBelowFirstStartRemainDry() throws {
        var parameters = Self.neutralParameters()
        parameters["start_1"] = 120
        parameters["end_1"] = 500
        parameters["start_2"] = 500
        parameters["end_2"] = 2_000
        parameters["start_3"] = 2_000
        parameters["end_3"] = 8_000
        parameters["start_4"] = 8_000
        parameters["end_4"] = 20_000
        for band in 1...4 {
            parameters["threshold_\(band)"] = -60
            parameters["ratio_\(band)"] = 30
        }
        let (gain, _) = try Self.renderGain(
            parameters: parameters,
            frequency: 50,
            levelDB: -10
        )
        #expect(abs(gain) < 0.25, "50 Hz must bypass a chain beginning at 120 Hz; measured \(gain) dB")
    }

    /// Regression for the 384 kHz Band-1 limit-cycle phantom: a 10-40 Hz band
    /// at a very high sample rate places the crossover-biquad poles at radius
    /// ~0.9999, where `Float` filter state rounds itself into a permanent
    /// self-oscillation. The threshold is set below the oscillation floor so
    /// the band is always compressed and its content is routed to the output;
    /// once the seed tone stops, a correct (decaying) filter leaves silence,
    /// while the `Float` limit cycle sustains an audible sub-bass tone. The
    /// tail must be inaudible.
    @Test func bandOneDoesNotSelfOscillateAtHighSampleRate() throws {
        let sampleRate = 384_000.0
        TrueMultibandCompressorAudioUnit.register()
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2))
        let engine = AVAudioEngine()
        let effect = AVAudioUnitEffect(
            audioComponentDescription: TrueMultibandCompressorAudioUnit.componentDescription
        )
        let seedFrames = Int(0.3 * sampleRate)
        let amplitude = Double(pow(10.0, -6.0 / 20.0))
        let twoPi = 2.0 * Double.pi
        nonisolated(unsafe) var sampleIndex = 0.0
        let source = AVAudioSourceNode(format: format) { _, _, frameCount, audioBufferList -> OSStatus in
            let buffers = UnsafeMutableAudioBufferListPointer(audioBufferList)
            for frame in 0..<Int(frameCount) {
                let absolute = sampleIndex + Double(frame)
                let value =
                    absolute < Double(seedFrames)
                    ? Float(amplitude * sin(twoPi * 20.0 * absolute / sampleRate))
                    : 0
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
        let parameters: [String: Float] = [
            "band_count": 1,
            "start_1": 10, "end_1": 40,
            "threshold_1": -100, "ratio_1": 20,
            "attack_1": 0.0005, "release_1": 0.5, "makeup_1": 0,
            "knee": 0, "output_gain": 0,
        ]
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
        let totalFrames = seedFrames + Int(2.5 * sampleRate)
        let measureStart = totalFrames - Int(0.3 * sampleRate)
        var rendered = 0
        var tailPeak: Float = 0
        while rendered < totalFrames {
            let frames = AVAudioFrameCount(min(4096, totalFrames - rendered))
            let status = try engine.renderOffline(frames, to: buffer)
            #expect(status == .success)
            if rendered >= measureStart, let data = buffer.floatChannelData {
                let count = Int(buffer.frameLength)
                for channel in 0..<Int(buffer.format.channelCount) {
                    for i in 0..<count { tailPeak = max(tailPeak, abs(data[channel][i])) }
                }
            }
            rendered += Int(frames)
        }
        engine.stop()
        let tailDB = tailPeak > 0 ? 20 * log10(Double(tailPeak)) : -400
        #expect(tailDB < -120, "Band-1 filter must decay to silence at 384 kHz; tail measured \(tailDB) dBFS")
    }

    @Test func dualMonoLeftDoesNotCompressRight() throws {
        let result = try Self.renderStereo(
            parameters: Self.dualMonoParameters(),
            frequency: 500,
            leftLevelDB: -20,
            rightLevelDB: -50
        )
        #expect(abs(result.gainLeftDB - (-7.5)) < 0.8, "left 10 dB overshoot at 4:1 measured \(result.gainLeftDB) dB")
        #expect(abs(result.gainRightDB) < 0.35, "right below threshold must stay near unity, measured \(result.gainRightDB) dB")
        #expect(abs(result.gainRightDB) < abs(result.gainLeftDB) * 0.2)
        let reductionsL = result.unit.bandGainReductionLeftDB
        let reductionsR = result.unit.bandGainReductionRightDB
        #expect(reductionsL.count == 4)
        #expect(reductionsR.count == 4)
        #expect(abs(reductionsL[1] - (-7.5)) < 1.0, "published left band-2 GR \(reductionsL[1]) dB")
        #expect(abs(reductionsR[1]) < 0.6, "published right band-2 GR \(reductionsR[1]) dB")
    }

    @Test func dualMonoRightDoesNotCompressLeft() throws {
        let result = try Self.renderStereo(
            parameters: Self.dualMonoParameters(),
            frequency: 500,
            leftLevelDB: -50,
            rightLevelDB: -20
        )
        #expect(abs(result.gainRightDB - (-7.5)) < 0.8, "right 10 dB overshoot at 4:1 measured \(result.gainRightDB) dB")
        #expect(abs(result.gainLeftDB) < 0.35, "left below threshold must stay near unity, measured \(result.gainLeftDB) dB")
        let reductionsL = result.unit.bandGainReductionLeftDB
        let reductionsR = result.unit.bandGainReductionRightDB
        #expect(abs(reductionsR[1] - (-7.5)) < 1.0, "published right band-2 GR \(reductionsR[1]) dB")
        #expect(abs(reductionsL[1]) < 0.6, "published left band-2 GR \(reductionsL[1]) dB")
    }

    @Test func bandOneCanKeepStereoWhenMonoIsDisabled() throws {
        var parameters = Self.neutralParameters()
        parameters["start_1"] = 20
        parameters["end_1"] = 120
        parameters["ratio_1"] = 1
        parameters["makeup_1"] = 0
        parameters["band_1_mono"] = 0
        let result = try Self.renderStereo(
            parameters: parameters,
            frequency: 40,
            leftLevelDB: -12,
            rightLevelDB: -24
        )
        let inputSide = abs(
            Float(pow(10.0, -12.0 / 20.0)) - Float(pow(10.0, -24.0 / 20.0))
        )
        #expect(abs(result.maxAbsLR - inputSide) < inputSide * 0.15, "band-1 stereo must be preserved when mono is off; |L-R| \(result.maxAbsLR)")
    }

    @Test func bandOneMergesUnequalStereoToMono() throws {
        var parameters = Self.neutralParameters()
        parameters["start_1"] = 20
        parameters["end_1"] = 120
        parameters["ratio_1"] = 1
        parameters["makeup_1"] = 0
        let result = try Self.renderStereo(
            parameters: parameters,
            frequency: 40,
            leftLevelDB: -12,
            rightLevelDB: -24
        )
        let inputSide = abs(
            Float(pow(10.0, -12.0 / 20.0)) - Float(pow(10.0, -24.0 / 20.0))
        )
        #expect(result.maxSumError < 2e-3, "band-1 complementary replace must preserve L+R; error \(result.maxSumError)")
        #expect(result.maxAbsLR < inputSide, "band-1 merge must shrink the side; |L-R| \(result.maxAbsLR)")
        #expect(result.gainLeftDB < -1.0, "hotter left must drop toward mid; gain \(result.gainLeftDB) dB")
        #expect(result.gainRightDB > 1.0, "quieter right must rise toward mid; gain \(result.gainRightDB) dB")
        let leftGR = result.unit.bandGainReductionLeftDB
        let rightGR = result.unit.bandGainReductionRightDB
        #expect(leftGR.count == 4)
        #expect(abs(leftGR[0] - rightGR[0]) < 1e-6, "band 1 publishes one mono reduction")
    }

    @Test func speedAndPunchClampToAttackAndReleaseBounds() {
        #expect(TrueMultibandCompressorAudioUnit.clampedAttack(baseSeconds: 0.1, punch: 0.01) == 0.001)
        #expect(TrueMultibandCompressorAudioUnit.clampedAttack(baseSeconds: 0.1, punch: 40) == 0.5)
        #expect(TrueMultibandCompressorAudioUnit.clampedRelease(baseSeconds: 0.2, speed: 0.01) == 0.02)
        #expect(TrueMultibandCompressorAudioUnit.clampedRelease(baseSeconds: 0.2, speed: 40) == 2)
        #expect(abs(TrueMultibandCompressorAudioUnit.clampedAttack(baseSeconds: 0.01, punch: 1) - 0.01) < 1e-6)
    }

    @Test func matchedStereoStaysMatchedAtUnityRatio() throws {
        let result = try Self.renderStereo(
            parameters: Self.neutralParameters(),
            frequency: 400,
            leftLevelDB: -18,
            rightLevelDB: -18
        )
        #expect(abs(result.gainLeftDB) < 0.15)
        #expect(abs(result.gainRightDB) < 0.15)
        #expect(result.maxAbsLR < 1.5e-4, "matched L/R must stay matched; |L-R| \(result.maxAbsLR)")
        #expect(abs(result.gainLeftDB - result.gainRightDB) < 0.02)
    }
}
