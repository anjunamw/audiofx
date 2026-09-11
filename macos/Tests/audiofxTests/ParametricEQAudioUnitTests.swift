import AVFAudio
import AudioToolbox
import Foundation
import Testing

@testable import audiofx

@Suite("Parametric EQ at device rate", .serialized)
struct ParametricEQAudioUnitTests {
    @Test func fiveHertzAndThirtyKilohertzPassUnityAt384k() throws {
        let low = try renderGainDB(
            frequency: 5,
            sampleRate: 384_000,
            bands: [],
            gainDB: 0,
            settleSeconds: 1.2,
            measureSeconds: 0.4
        )
        let high = try renderGainDB(
            frequency: 30_000,
            sampleRate: 384_000,
            bands: [],
            gainDB: 0
        )
        #expect(abs(low) < 0.2, "5 Hz must pass a flat EQ at 384 kHz; measured \(low) dB")
        #expect(abs(high) < 0.2, "30 kHz must pass a flat EQ at 384 kHz; measured \(high) dB")
    }

    @Test func thirtyHertzPassesUnityAt384k() throws {
        let gain = try renderGainDB(
            frequency: 30,
            sampleRate: 384_000,
            bands: [
                Config.EQBand(frequency: 20, gainDB: 0, bandwidth: 0.25, filterType: "parametric"),
                Config.EQBand(frequency: 40, gainDB: 0, bandwidth: 0.5, filterType: "parametric"),
            ],
            gainDB: 0
        )
        #expect(abs(gain) < 0.15, "unity EQ must pass 30 Hz at 384 kHz; measured \(gain) dB")
    }

    @Test func fortyHertzBoostHitsThirtyHertzAt384k() throws {
        let sampleRate = 384_000.0
        let bands = [
            Config.EQBand(frequency: 40, gainDB: 12, bandwidth: 0.5, filterType: "parametric")
        ]
        let measured = try renderGainDB(
            frequency: 30,
            sampleRate: sampleRate,
            bands: bands,
            gainDB: 0
        )
        let expected = AudioFXBiquadResponse.magnitudeDB(
            filterType: "parametric",
            frequency: 40,
            gainDB: 12,
            bandwidth: 0.5,
            at: 30,
            sampleRate: sampleRate
        )
        #expect(
            abs(measured - expected) < 0.35,
            "30 Hz must receive the RBJ boost at 384 kHz; measured \(measured) dB, cookbook \(expected) dB"
        )
        #expect(measured > 2, "40 Hz peak must boost 30 Hz rather than high-pass it; measured \(measured) dB")
    }

    @Test func preampGainIsNotAFilter() throws {
        let gain = try renderGainDB(
            frequency: 30,
            sampleRate: 384_000,
            bands: [],
            gainDB: 8
        )
        #expect(abs(gain - 8) < 0.15, "gain-only preamp must be +8 dB at 30 Hz; measured \(gain) dB")
    }

    @Test func highPassAt384kStillCutsThirtyHertz() throws {
        let gain = try renderGainDB(
            frequency: 30,
            sampleRate: 384_000,
            bands: [
                Config.EQBand(frequency: 200, gainDB: 0, bandwidth: 0.707, filterType: "high_pass")
            ],
            gainDB: 0
        )
        #expect(gain < -20, "200 Hz high-pass must attenuate 30 Hz at 384 kHz; measured \(gain) dB")
    }

    @Test func lowFrequencySectionDecaysToSilenceAt384k() throws {
        ParametricEQAudioUnit.register()
        let sampleRate = 384_000.0
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2))
        let engine = AVAudioEngine()
        let effect = AVAudioUnitEffect(
            audioComponentDescription: ParametricEQAudioUnit.componentDescription
        )
        guard let unit = effect.auAudioUnit as? ParametricEQAudioUnit else {
            throw TestError.missingUnit
        }
        unit.setBands([
            Config.EQBand(frequency: 40, gainDB: 12, bandwidth: 0.5, filterType: "parametric")
        ])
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
                if buffers.count >= 2,
                    let leftData = buffers[0].mData?.assumingMemoryBound(to: Float.self),
                    let rightData = buffers[1].mData?.assumingMemoryBound(to: Float.self)
                {
                    leftData[frame] = value
                    rightData[frame] = value
                }
            }
            sampleIndex += Double(frameCount)
            return noErr
        }
        engine.attach(source)
        engine.attach(effect)
        engine.connect(source, to: effect, format: format)
        engine.connect(effect, to: engine.mainMixerNode, format: format)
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
        #expect(tailDB < -120, "40 Hz EQ section must decay at 384 kHz; tail measured \(tailDB) dBFS")
    }

    private enum TestError: Error {
        case missingUnit
    }

    private func renderGainDB(
        frequency: Double,
        sampleRate: Double,
        bands: [Config.EQBand],
        gainDB: Double,
        settleSeconds: Double = 0.4,
        measureSeconds: Double = 0.2
    ) throws -> Double {
        ParametricEQAudioUnit.register()
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2))
        let engine = AVAudioEngine()
        let effect = AVAudioUnitEffect(
            audioComponentDescription: ParametricEQAudioUnit.componentDescription
        )
        guard let unit = effect.auAudioUnit as? ParametricEQAudioUnit else {
            throw TestError.missingUnit
        }
        unit.setGainDB(gainDB)
        unit.setBands(bands)
        let amplitude = 0.25
        let twoPi = 2.0 * Double.pi
        nonisolated(unsafe) var sampleIndex = 0.0
        let source = AVAudioSourceNode(format: format) { _, _, frameCount, audioBufferList -> OSStatus in
            let buffers = UnsafeMutableAudioBufferListPointer(audioBufferList)
            for frame in 0..<Int(frameCount) {
                let value = Float(amplitude * sin(twoPi * frequency * (sampleIndex + Double(frame)) / sampleRate))
                if buffers.count >= 2,
                    let leftData = buffers[0].mData?.assumingMemoryBound(to: Float.self),
                    let rightData = buffers[1].mData?.assumingMemoryBound(to: Float.self)
                {
                    leftData[frame] = value
                    rightData[frame] = value
                }
            }
            sampleIndex += Double(frameCount)
            return noErr
        }
        engine.attach(source)
        engine.attach(effect)
        engine.connect(source, to: effect, format: format)
        engine.connect(effect, to: engine.mainMixerNode, format: format)
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
        try engine.start()
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: 4096))
        let settleFrames = Int(settleSeconds * sampleRate)
        let measureFrames = Int(measureSeconds * sampleRate)
        var rendered = 0
        var sumSq = 0.0
        var count = 0
        let total = settleFrames + measureFrames
        while rendered < total {
            let frames = AVAudioFrameCount(min(4096, total - rendered))
            let status = try engine.renderOffline(frames, to: buffer)
            #expect(status == .success)
            if rendered + Int(frames) > settleFrames, let data = buffer.floatChannelData {
                let start = max(0, settleFrames - rendered)
                let length = Int(buffer.frameLength)
                for i in start..<length {
                    let sample = Double(data[0][i])
                    sumSq += sample * sample
                    count += 1
                }
            }
            rendered += Int(frames)
        }
        engine.stop()
        let rms = count > 0 ? sqrt(sumSq / Double(count)) : 0
        let inputRMS = amplitude / sqrt(2)
        return 20 * log10(max(rms, 1e-12) / inputRMS)
    }
}
