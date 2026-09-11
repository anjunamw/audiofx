import AVFAudio
import AudioToolbox
import Foundation
// Offline measurement of AUMultibandCompressor's static insertion loss at
// fully neutral settings (thresholds 0, headroom 40, EQ 0, pre/post 0):
// steady sines swept across frequency at two levels and two crossover
// placements. The AU applies this loss with zero compression engaged, so it
// is the baseline the display-side gain-reduction derivation must subtract.
// Results feed MultibandInsertionLoss in Sources/audiofx/DynamicsTranslation.swift.
let sampleRate = CommandLine.arguments.count > 1 ? (Double(CommandLine.arguments[1]) ?? 48_000.0) : 48_000.0
let settleSeconds = 1.0
let measureSeconds = 0.5
let levels: [Float] = [-30, -15]
let crossoverSets: [[Float]] = [
    [120, 900, 4000],
    [240, 1800, 8000],
]

func neutralParameters(crossovers: [Float]) -> [(String, Float)] {
    var parameters: [(String, Float)] = [
        ("pre-gain", 0), ("post-gain", 0),
        ("attack_time", 0.05), ("release_time", 0.3),
        ("crossover_1", crossovers[0]),
        ("crossover_2", crossovers[1]),
        ("crossover_3", crossovers[2]),
    ]
    for band in 1...4 {
        parameters.append(("threshold_\(band)", 0))
        parameters.append(("headroom_\(band)", 40))
        parameters.append(("eq_\(band)", 0))
    }
    return parameters
}

func normalize(_ name: String) -> String {
    var result = name.lowercased()
    result = result.replacingOccurrences(of: "_", with: " ")
    result = result.replacingOccurrences(of: "-", with: " ")
    while result.contains("  ") {
        result = result.replacingOccurrences(of: "  ", with: " ")
    }
    return result.trimmingCharacters(in: .whitespaces)
}

func measureGain(parameters: [(String, Float)], frequency: Double, levelDB: Float) -> Float? {
    let desc = AudioComponentDescription(
        componentType: kAudioUnitType_Effect,
        componentSubType: 0x6D636D70,
        componentManufacturer: kAudioUnitManufacturer_Apple,
        componentFlags: 0,
        componentFlagsMask: 0
    )
    guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2) else { return nil }
    let engine = AVAudioEngine()
    let effect = AVAudioUnitEffect(audioComponentDescription: desc)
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
    guard let tree = effect.auAudioUnit.parameterTree else { return nil }
    for (key, value) in parameters {
        let wanted = normalize(key)
        for param in tree.allParameters where normalize(param.displayName) == wanted {
            param.value = min(max(AUValue(value), param.minValue), param.maxValue)
        }
    }
    do {
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
        try engine.start()
    } catch {
        print("engine start failed: \(error.localizedDescription)")
        return nil
    }
    guard let buffer = AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: 4096) else { return nil }
    let settleFrames = Int(settleSeconds * sampleRate)
    let measureFrames = Int(measureSeconds * sampleRate)
    var rendered = 0
    var sumSq = 0.0
    var measured = 0
    while rendered < settleFrames + measureFrames {
        let frames = AVAudioFrameCount(min(4096, settleFrames + measureFrames - rendered))
        guard let status = try? engine.renderOffline(frames, to: buffer), status == .success else {
            return nil
        }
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
    guard measured > 0 else { return nil }
    let outMs = sumSq / Double(measured)
    let outDB = outMs > 1e-14 ? Float(10.0 * log10(outMs)) : -140
    let inDB = levelDB - Float(10.0 * log10(2.0))
    return outDB - inDB
}

let logMinimum = log10(20.0)
let logMaximum = log10(20_000.0)
let sweepCount = 48
let frequencies: [Double] = (0..<sweepCount).map { index in
    pow(10, logMinimum + (logMaximum - logMinimum) * Double(index) / Double(sweepCount - 1))
}

print("sample rate: \(Int(sampleRate)) Hz, neutral settings (T=0 H=40 eq=0)")
print("crossovers,level_db,frequency_hz,gain_db")
for crossovers in crossoverSets {
    let parameters = neutralParameters(crossovers: crossovers)
    let label = crossovers.map { String(Int($0)) }.joined(separator: "/")
    for level in levels {
        for frequency in frequencies {
            guard frequency < sampleRate * 0.45 else { continue }
            guard let gain = measureGain(parameters: parameters, frequency: frequency, levelDB: level) else {
                print("\(label),\(level),\(String(format: "%.1f", frequency)),FAILED")
                continue
            }
            print("\(label),\(level),\(String(format: "%.1f", frequency)),\(String(format: "%.3f", gain))")
        }
    }
}
