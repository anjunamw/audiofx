import AVFAudio
import AudioToolbox
import Foundation
import Testing

@testable import audiofx

@Suite("Bass Mono remains a standalone effect")
struct BassMonoAudioUnitTests {
    @Test @MainActor func catalogStillExposesBassMono() throws {
        let catalog = EffectCatalog.runtime()
        let bassMono = try #require(catalog.effect(typeID: "bass_mono"))
        #expect(bassMono.availabilityError == nil)
        #expect(bassMono.parameter(forConfigKey: "cutoff_frequency") != nil)
        BassMonoAudioUnit.register()
        let effect = AVAudioUnitEffect(audioComponentDescription: BassMonoAudioUnit.componentDescription)
        #expect(effect.auAudioUnit is BassMonoAudioUnit)
        let cutoff = try #require(effect.auAudioUnit.parameterTree?.parameter(withAddress: 0))
        #expect(cutoff.identifier == "cutoff_frequency")
    }

    @Test func complementaryReplaceCentersLowsAndLeavesHighs() throws {
        BassMonoAudioUnit.register()
        let sampleRate = 48_000.0
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2))
        let low = try render(frequency: 40, leftDB: -12, rightDB: -24, cutoff: 120, format: format, sampleRate: sampleRate)
        #expect(low.maxSumError < 1e-5, "complementary replace must preserve L+R; error \(low.maxSumError)")
        #expect(low.maxAbsLROut < low.maxAbsLRIn * 0.75, "below cutoff side must shrink; in \(low.maxAbsLRIn) out \(low.maxAbsLROut)")
        let high = try render(frequency: 8_000, leftDB: -12, rightDB: -24, cutoff: 120, format: format, sampleRate: sampleRate)
        #expect(high.maxSumError < 1e-5, "complementary replace must preserve L+R; error \(high.maxSumError)")
        #expect(high.maxAbsLROut > 0.05, "above cutoff stereo image must remain")
        #expect(abs(high.maxAbsLROut - high.maxAbsLRIn) < 0.01)
    }

    @Test func lowPassDecaysToSilenceAtHighSampleRate() throws {
        BassMonoAudioUnit.register()
        let sampleRate = 384_000.0
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2))
        let engine = AVAudioEngine()
        let effect = AVAudioUnitEffect(audioComponentDescription: BassMonoAudioUnit.componentDescription)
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
                    rightData[frame] = 0
                }
            }
            sampleIndex += Double(frameCount)
            return noErr
        }
        engine.attach(source)
        engine.attach(effect)
        engine.connect(source, to: effect, format: format)
        engine.connect(effect, to: engine.mainMixerNode, format: format)
        let cutoffParameter = try #require(effect.auAudioUnit.parameterTree?.parameter(withAddress: 0))
        cutoffParameter.value = 20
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
        #expect(tailDB < -120, "bass low-pass must decay to silence at 384 kHz; tail measured \(tailDB) dBFS")
    }

    private func render(
        frequency: Double,
        leftDB: Float,
        rightDB: Float,
        cutoff: Float,
        format: AVAudioFormat,
        sampleRate: Double
    ) throws -> (maxAbsLRIn: Float, maxAbsLROut: Float, maxSumError: Float) {
        let engine = AVAudioEngine()
        let effect = AVAudioUnitEffect(audioComponentDescription: BassMonoAudioUnit.componentDescription)
        let amplitudeL = Double(pow(10.0, leftDB / 20.0))
        let amplitudeR = Double(pow(10.0, rightDB / 20.0))
        let twoPi = 2.0 * Double.pi
        nonisolated(unsafe) var sampleIndex = 0.0
        let source = AVAudioSourceNode(format: format) { _, _, frameCount, audioBufferList -> OSStatus in
            let buffers = UnsafeMutableAudioBufferListPointer(audioBufferList)
            for frame in 0..<Int(frameCount) {
                let phase = twoPi * frequency * (sampleIndex + Double(frame)) / sampleRate
                if buffers.count >= 2,
                    let leftData = buffers[0].mData?.assumingMemoryBound(to: Float.self),
                    let rightData = buffers[1].mData?.assumingMemoryBound(to: Float.self)
                {
                    leftData[frame] = Float(amplitudeL * sin(phase))
                    rightData[frame] = Float(amplitudeR * sin(phase))
                }
            }
            sampleIndex += Double(frameCount)
            return noErr
        }
        engine.attach(source)
        engine.attach(effect)
        engine.connect(source, to: effect, format: format)
        engine.connect(effect, to: engine.mainMixerNode, format: format)
        let cutoffParameter = try #require(effect.auAudioUnit.parameterTree?.parameter(withAddress: 0))
        cutoffParameter.value = AUValue(cutoff)
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
        try engine.start()
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: 4096))
        let settleFrames = Int(0.4 * sampleRate)
        let measureFrames = Int(0.3 * sampleRate)
        var rendered = 0
        var maxAbsLRIn: Float = 0
        var maxAbsLROut: Float = 0
        var maxSumError: Float = 0
        while rendered < settleFrames + measureFrames {
            let start = rendered
            let frames = AVAudioFrameCount(min(4096, settleFrames + measureFrames - rendered))
            let status = try engine.renderOffline(frames, to: buffer)
            #expect(status == .success)
            rendered += Int(frames)
            if rendered > settleFrames, let data = buffer.floatChannelData, Int(buffer.format.channelCount) > 1 {
                let count = Int(buffer.frameLength)
                for i in 0..<count {
                    let phase = twoPi * frequency * Double(start + i) / sampleRate
                    let inL = Float(amplitudeL * sin(phase))
                    let inR = Float(amplitudeR * sin(phase))
                    let outL = data[0][i]
                    let outR = data[1][i]
                    maxAbsLRIn = max(maxAbsLRIn, abs(inL - inR))
                    maxAbsLROut = max(maxAbsLROut, abs(outL - outR))
                    maxSumError = max(maxSumError, abs((outL + outR) - (inL + inR)))
                }
            }
        }
        engine.stop()
        return (maxAbsLRIn, maxAbsLROut, maxSumError)
    }
}
