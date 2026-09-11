import AVFAudio
import AudioToolbox
import Foundation
import Testing

@testable import audiofx

@Suite("Stereo Width renders at 384 kHz")
struct StereoWidthAudioUnitTests {
    private static let sampleRate = 384_000.0
    private static let widthPercent: Float = 200
    private static let bassMonoFrequency: Float = 60
    private static let outputDB: Float = 0

    @Test func sideOutsideTheEnhancementWindowStaysUnityAndMidBandWidens() throws {
        StereoWidthAudioUnit.register()
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: Self.sampleRate, channels: 2))
        let low = try render(frequency: 3, sideDB: -12, format: format)
        #expect(low.maxSumError < 1e-5, "mid must be preserved; error \(low.maxSumError)")
        #expect(abs(low.maxAbsLROut - low.maxAbsLRIn) < low.maxAbsLRIn * 0.15, "side below enhancement_low_hz must stay near unity width; in \(low.maxAbsLRIn) out \(low.maxAbsLROut)")
        let mid = try render(frequency: 8_000, sideDB: -12, format: format)
        #expect(mid.maxSumError < 1e-5, "mid must be preserved; error \(mid.maxSumError)")
        #expect(mid.maxAbsLROut > mid.maxAbsLRIn * 1.8, "side inside the enhancement window must widen; in \(mid.maxAbsLRIn) out \(mid.maxAbsLROut)")
        #expect(mid.maxAbsLROut < mid.maxAbsLRIn * 2.05, "side must not exceed width; in \(mid.maxAbsLRIn) out \(mid.maxAbsLROut)")
        let air = try render(frequency: 24_000, sideDB: -12, format: format, enhancementHigh: 10_000)
        #expect(abs(air.maxAbsLROut - air.maxAbsLRIn) < air.maxAbsLRIn * 0.2, "side above enhancement_high_hz must stay near unity width; in \(air.maxAbsLRIn) out \(air.maxAbsLROut)")
    }

    @Test func lowSideFilterDecaysToSilenceAtHighSampleRate() throws {
        StereoWidthAudioUnit.register()
        let sampleRate = Self.sampleRate
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2))
        let engine = AVAudioEngine()
        let effect = AVAudioUnitEffect(audioComponentDescription: StereoWidthAudioUnit.componentDescription)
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
                    rightData[frame] = -value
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
        let widthParameter = try #require(tree.parameter(withAddress: 0))
        widthParameter.value = AUValue(Self.widthPercent)
        let lowParameter = try #require(tree.parameter(withAddress: 1))
        lowParameter.value = 20
        let outputParameter = try #require(tree.parameter(withAddress: 2))
        outputParameter.value = AUValue(Self.outputDB)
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
        #expect(tailDB < -120, "side low-pass must decay to silence at 384 kHz; tail measured \(tailDB) dBFS")
    }

    @Test func concurrentRegistrationAlwaysYieldsAFindableComponent() async {
        await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<16 {
                group.addTask {
                    StereoWidthAudioUnit.register()
                    var description = StereoWidthAudioUnit.componentDescription
                    return AudioComponentFindNext(nil, &description) != nil
                }
            }
            for await found in group {
                #expect(found, "register() must not return to any caller before the component is findable")
            }
        }
    }

    private func render(
        frequency: Double,
        sideDB: Float,
        format: AVAudioFormat,
        enhancementHigh: Float = 20_000
    ) throws -> (maxAbsLRIn: Float, maxAbsLROut: Float, maxSumError: Float) {
        let sampleRate = Self.sampleRate
        let engine = AVAudioEngine()
        let effect = AVAudioUnitEffect(audioComponentDescription: StereoWidthAudioUnit.componentDescription)
        let amplitude = Double(pow(10.0, sideDB / 20.0))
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
                    leftData[frame] = Float(amplitude * sin(phase))
                    rightData[frame] = Float(-amplitude * sin(phase))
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
        let widthParameter = try #require(tree.parameter(withAddress: 0))
        widthParameter.value = AUValue(Self.widthPercent)
        let lowParameter = try #require(tree.parameter(withAddress: 1))
        lowParameter.value = AUValue(Self.bassMonoFrequency)
        let outputParameter = try #require(tree.parameter(withAddress: 2))
        outputParameter.value = AUValue(Self.outputDB)
        if let highParameter = tree.parameter(withAddress: 3) {
            highParameter.value = AUValue(enhancementHigh)
        }
        if let speedParameter = tree.parameter(withAddress: 4) {
            speedParameter.value = 0.01
        }
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
        try engine.start()
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: 4096))
        let settleFrames = Int(1.0 * sampleRate)
        let measureFrames = Int(1.0 * sampleRate)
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
                    let inL = Float(amplitude * sin(phase))
                    let inR = Float(-amplitude * sin(phase))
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
