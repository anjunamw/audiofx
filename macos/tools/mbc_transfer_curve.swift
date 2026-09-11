import AVFAudio
import AudioToolbox
import Foundation
// Offline static transfer-curve characterization for Apple's dynamics units.
// Sweeps steady sine input levels through AUMultibandCompressor ('mcmp', band 2
// at 400 Hz) and AUDynamicsProcessor ('dcmp', full band at 400 Hz) across a
// grid of headroom values at fixed thresholds, printing measured gain, the
// below-threshold makeup offset, and gain reduction versus overshoot. This is
// the measurement basis for the standard Threshold/Ratio/Makeup translation in
// Sources/audiofx/DynamicsTranslation.swift.
let sampleRate = CommandLine.arguments.count > 1 ? (Double(CommandLine.arguments[1]) ?? 48_000.0) : 48_000.0
let settleSeconds = 1.5
let measureSeconds = 0.5
let headroomSweep: [Float] = [0.1, 1.0, 2.5, 5.0, 10.0, 20.0, 30.0, 40.0]
let invarianceHeadrooms: [Float] = [5.0, 20.0]
let inputLevels: [Float] = stride(from: Float(-60), through: 0, by: 2).map { $0 }

struct SweepCase {
    let unitLabel: String
    let subType: UInt32
    let thresholdDB: Float
    let headroomDB: Float
    let fixedParameters: [(String, Float)]
}

func normalize(_ name: String) -> String {
    var result = name.lowercased()
    result = result.replacingOccurrences(of: "_", with: " ")
    result = result.replacingOccurrences(of: "-", with: " ")
    result = result.replacingOccurrences(of: "/", with: " ")
    while result.contains("  ") {
        result = result.replacingOccurrences(of: "  ", with: " ")
    }
    return result.trimmingCharacters(in: .whitespaces)
}

func measureGain(subType: UInt32, parameters: [(String, Float)], frequency: Double, levelDB: Float) -> Float? {
    let desc = AudioComponentDescription(
        componentType: kAudioUnitType_Effect,
        componentSubType: subType,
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

func mcmpCase(thresholdDB: Float, headroomDB: Float) -> SweepCase {
    var fixed: [(String, Float)] = [
        ("pre-gain", 0), ("post-gain", 0),
        ("attack_time", 0.05), ("release_time", 0.3),
        ("crossover_1", 120), ("crossover_2", 900), ("crossover_3", 4000),
    ]
    for band in 1...4 {
        if band == 2 {
            fixed.append(("threshold_2", thresholdDB))
            fixed.append(("headroom_2", headroomDB))
        } else {
            fixed.append(("threshold_\(band)", 0))
            fixed.append(("headroom_\(band)", 40))
        }
        fixed.append(("eq_\(band)", 0))
    }
    return SweepCase(
        unitLabel: "mcmp",
        subType: 0x6D636D70,
        thresholdDB: thresholdDB,
        headroomDB: headroomDB,
        fixedParameters: fixed
    )
}

func dcmpCase(thresholdDB: Float, headroomDB: Float) -> SweepCase {
    let fixed: [(String, Float)] = [
        ("compression_threshold", thresholdDB),
        ("headroom", headroomDB),
        ("expansion_ratio", 1.0),
        ("expansion_threshold", -120),
        ("attack_time", 0.05),
        ("release_time", 0.2),
        ("master_gain", 0),
    ]
    return SweepCase(
        unitLabel: "dcmp",
        subType: 0x64636D70,
        thresholdDB: thresholdDB,
        headroomDB: headroomDB,
        fixedParameters: fixed
    )
}

var cases: [SweepCase] = []
for headroom in headroomSweep {
    cases.append(mcmpCase(thresholdDB: -40, headroomDB: headroom))
    cases.append(dcmpCase(thresholdDB: -40, headroomDB: headroom))
}
for headroom in invarianceHeadrooms {
    cases.append(mcmpCase(thresholdDB: -20, headroomDB: headroom))
    cases.append(dcmpCase(thresholdDB: -20, headroomDB: headroom))
}

print("sample rate: \(Int(sampleRate)) Hz, settle \(settleSeconds) s, measure \(measureSeconds) s")
print("unit,threshold_db,headroom_db,in_peak_db,gain_db")
struct CurvePoint {
    let inPeakDB: Float
    let gainDB: Float
}
struct CurveKey: Hashable {
    let unitLabel: String
    let thresholdDB: Float
    let headroomDB: Float
}
var curves: [CurveKey: [CurvePoint]] = [:]
var curveOrder: [CurveKey] = []
for sweep in cases {
    let key = CurveKey(unitLabel: sweep.unitLabel, thresholdDB: sweep.thresholdDB, headroomDB: sweep.headroomDB)
    for level in inputLevels {
        guard let gain = measureGain(
            subType: sweep.subType,
            parameters: sweep.fixedParameters,
            frequency: 400,
            levelDB: level
        ) else {
            print("\(sweep.unitLabel),\(sweep.thresholdDB),\(sweep.headroomDB),\(level),FAILED")
            continue
        }
        print("\(sweep.unitLabel),\(sweep.thresholdDB),\(sweep.headroomDB),\(level),\(String(format: "%.3f", gain))")
        if curves[key] == nil { curveOrder.append(key) }
        curves[key, default: []].append(CurvePoint(inPeakDB: level, gainDB: gain))
    }
}

print("")
print("=== derived: below-threshold makeup and GR vs overshoot ===")
for key in curveOrder {
    guard let points = curves[key], !points.isEmpty else { continue }
    let below = points.filter { $0.inPeakDB <= key.thresholdDB - 6 }
    guard !below.isEmpty else { continue }
    let makeup = below.map(\.gainDB).reduce(0, +) / Float(below.count)
    let spread = (below.map(\.gainDB).max() ?? 0) - (below.map(\.gainDB).min() ?? 0)
    var line = "\(key.unitLabel) T=\(key.thresholdDB) H=\(key.headroomDB)"
        + "  makeup=\(String(format: "%.2f", makeup)) dB"
        + " (below-threshold spread \(String(format: "%.2f", spread)))  GR@overshoot:"
    for point in points where point.inPeakDB > key.thresholdDB {
        let overshoot = point.inPeakDB - key.thresholdDB
        let reduction = point.gainDB - makeup
        line += String(format: " %g:%.2f", overshoot, reduction)
    }
    print(line)
}
