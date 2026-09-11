import AVFAudio
import AudioToolbox
import Foundation
// Offline characterization of Apple's AUMultibandCompressor ('mcmp') with the
// user's exact configuration, rendered at the device rate (384 kHz) — no audio
// devices, no sound. Drives one steady sine per compressor band at several
// levels (plus ultrasonic probes) through a fresh AU instance per case and
// prints the measured output-vs-input gain, split into the expected static
// part (band EQ + pre/post gain) and the unexplained dynamic remainder.
let sampleRate = CommandLine.arguments.count > 1 ? (Double(CommandLine.arguments[1]) ?? 384000.0) : 384000.0
let variant = CommandLine.arguments.count > 2 ? CommandLine.arguments[2] : "user"
let settleSeconds = 4.0
let measureSeconds = 1.0
let baseParameters: [(String, Float)] = [
    ("pre-gain", -3.0),
    ("post-gain", 2.0),
    ("attack_time", 0.2),
    ("release_time", 3.0),
    ("crossover_1", 120.0),
    ("crossover_2", 900.0),
    ("crossover_3", 4000.0),
    ("threshold_1", 0.0),
    ("headroom_1", 20.0),
    ("eq_1", -5.0),
    ("threshold_2", 0.0),
    ("headroom_2", 40.0),
    ("eq_2", 0.0),
    ("threshold_3", 0.0),
    ("headroom_3", 40.0),
    ("eq_3", 0.0),
    ("threshold_4", 0.0),
    ("headroom_4", 40.0),
    ("eq_4", -1.0),
]
let userParameters: [(String, Float)]
switch variant {
case "default":
    userParameters = []
case "h20":
    userParameters = baseParameters.map { $0.0 == "headroom_4" ? ($0.0, 20.0) : $0 }
case "eq10":
    userParameters = baseParameters.map { $0.0 == "eq_4" ? ($0.0, 10.0) : $0 }
case "eq0":
    userParameters = baseParameters.map { $0.0 == "eq_4" ? ($0.0, 0.0) : $0 }
case "eqneg05":
    userParameters = baseParameters.map { $0.0 == "eq_4" ? ($0.0, -0.5) : $0 }
case "eq1only":
    userParameters = [("eq_1", -5.0)]
case "eq4only":
    userParameters = [("eq_4", -1.0)]
case "eq4_neg15":
    userParameters = [("eq_4", -1.5)]
case "eq4_neg3":
    userParameters = [("eq_4", -3.0)]
case "eq4_neg09":
    userParameters = [("eq_4", -0.9)]
case "eq1_neg1":
    userParameters = [("eq_1", -1.0)]
case "eq2_neg1":
    userParameters = [("eq_2", -1.0)]
default:
    userParameters = baseParameters
}
print("variant: \(variant)")
let staticGainPerBand: [Float] = [-5.0 - 1.0, 0.0 - 1.0, 0.0 - 1.0, -1.0 - 1.0]
struct Probe {
    let label: String
    let band: Int
    let frequency: Double
    let levelDB: Float
}
var probes: [Probe] = []
let bandFrequencies: [(Int, Double)] = [(0, 50), (1, 400), (2, 2000), (3, 8000)]
for (band, frequency) in bandFrequencies {
    for level in [Float(-40), -30, -20, -10] {
        probes.append(Probe(label: "b\(band + 1) \(Int(frequency))Hz \(Int(level))", band: band, frequency: frequency, levelDB: level))
    }
}
for frequency in [5000.0, 6000.0, 10000.0, 12000.0, 16000.0, 20000.0] {
    probes.append(Probe(label: "b4 \(Int(frequency))Hz -30", band: 3, frequency: frequency, levelDB: -30))
}
if sampleRate > 100000 {
    probes.append(Probe(label: "ultra 30kHz -30", band: 3, frequency: 30000, levelDB: -30))
    probes.append(Probe(label: "ultra 60kHz -30", band: 3, frequency: 60000, levelDB: -30))
}
print("sample rate: \(Int(sampleRate)) Hz")

func normalize(_ name: String) -> String {
    var result = name.lowercased()
    result = result.replacingOccurrences(of: "_", with: " ")
    result = result.replacingOccurrences(of: "-", with: " ")
    while result.contains("  ") {
        result = result.replacingOccurrences(of: "  ", with: " ")
    }
    return result.trimmingCharacters(in: .whitespaces)
}

func pad(_ s: String, _ width: Int) -> String {
    s.count >= width ? s : s + String(repeating: " ", count: width - s.count)
}

func measure(_ probe: Probe) -> Float? {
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
    let amplitude = Double(pow(10.0, probe.levelDB / 20.0))
    let frequency = probe.frequency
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
    for (key, value) in userParameters {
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
            print("render failed for \(probe.label)")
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
    let inDB = probe.levelDB - Float(10.0 * log10(2.0))
    return outDB - inDB
}

print(pad("probe", 18) + pad("in rms dB", 11) + pad("out-in dB", 11) + pad("static", 8) + "dynamic")
for probe in probes {
    guard let gain = measure(probe) else {
        print("\(probe.label): measurement failed")
        continue
    }
    let expected = staticGainPerBand[probe.band]
    let dynamic = gain - expected
    let inRms = probe.levelDB - 3.0
    print(pad(probe.label, 18)
        + pad(String(format: "%8.1f", inRms), 11)
        + pad(String(format: "%8.2f", gain), 11)
        + pad(String(format: "%6.1f", expected), 8)
        + String(format: "%8.2f", dynamic))
}
