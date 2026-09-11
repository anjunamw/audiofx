import AVFAudio
import CoreAudio
import Foundation

/// Captures a short window from a named CoreAudio input device and prints the
/// observed peak in dBFS. Diagnostic for the system -> loopback leg of the
/// DSP route: play any sound to the system default output while probing the
/// loopback device; a peak above the silence floor proves system audio is
/// reaching the capture device. Usage: swift tools/audio_capture_probe.swift
/// "BlackHole 2ch" [seconds]
///
/// TCC caveat: a process without the microphone grant receives silent zeros
/// from CoreAudio while `recordPermission` reads granted for the bundle —
/// exact 0.000000 peaks from a live device mean the CALLER lacks the grant,
/// not that the device is silent. `audiofx --probe-input <device>` runs the
/// same probe inside the app bundle's granted identity via
/// `open -n --env AUDIOFX_PROBE_FILE=<path> "Audio Effects.app" --args
/// --probe-input <device>`.
func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("\(message)\n".utf8))
    exit(1)
}

let arguments = CommandLine.arguments
guard arguments.count >= 2 else {
    fail("Usage: swift audio_capture_probe.swift <device-name> [seconds]")
}
let requestedName = arguments[1].lowercased()
let seconds = arguments.count >= 3 ? (Double(arguments[2]) ?? 1.5) : 1.5

var listAddress = AudioObjectPropertyAddress(
    mSelector: kAudioHardwarePropertyDevices,
    mScope: kAudioObjectPropertyScopeGlobal,
    mElement: kAudioObjectPropertyElementMain
)
var dataSize: UInt32 = 0
guard AudioObjectGetPropertyDataSize(
    AudioObjectID(kAudioObjectSystemObject), &listAddress, 0, nil, &dataSize
) == noErr else { fail("Cannot size the device list") }
var deviceIDs = [AudioDeviceID](repeating: 0, count: Int(dataSize) / MemoryLayout<AudioDeviceID>.size)
guard AudioObjectGetPropertyData(
    AudioObjectID(kAudioObjectSystemObject), &listAddress, 0, nil, &dataSize, &deviceIDs
) == noErr else { fail("Cannot read the device list") }

func deviceName(_ deviceID: AudioDeviceID) -> String? {
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioObjectPropertyName,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var nameRef: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<CFString>.size)
    let status = withUnsafeMutablePointer(to: &nameRef) { pointer in
        AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, UnsafeMutableRawPointer(pointer))
    }
    guard status == noErr, let nameRef else { return nil }
    return nameRef.takeUnretainedValue() as String
}

guard let targetID = deviceIDs.first(where: {
    deviceName($0)?.lowercased().contains(requestedName) == true
}) else { fail("No device matches '\(arguments[1])'") }

let engine = AVAudioEngine()
guard let audioUnit = engine.inputNode.audioUnit else { fail("Input node has no audio unit") }
var boundDevice = targetID
let bindStatus = AudioUnitSetProperty(
    audioUnit,
    kAudioOutputUnitProperty_CurrentDevice,
    kAudioUnitScope_Global,
    0,
    &boundDevice,
    UInt32(MemoryLayout<AudioDeviceID>.size)
)
guard bindStatus == noErr else { fail("Cannot bind capture to device \(targetID): OSStatus \(bindStatus)") }

final class PeakBox: @unchecked Sendable {
    let lock = NSLock()
    var peak: Float = 0
    func note(_ value: Float) {
        lock.lock()
        if value > peak { peak = value }
        lock.unlock()
    }
}
let box = PeakBox()
let format = engine.inputNode.inputFormat(forBus: 0)
guard format.sampleRate > 0, format.channelCount > 0 else {
    fail("Capture format is empty (rate \(format.sampleRate), channels \(format.channelCount))")
}
engine.inputNode.installTap(onBus: 0, bufferSize: 4_096, format: format) { buffer, _ in
    guard let channels = buffer.floatChannelData else { return }
    var localPeak: Float = 0
    for channel in 0..<Int(buffer.format.channelCount) {
        let samples = channels[channel]
        for frame in 0..<Int(buffer.frameLength) {
            let magnitude = abs(samples[frame])
            if magnitude > localPeak { localPeak = magnitude }
        }
    }
    box.note(localPeak)
}
do {
    try engine.start()
} catch {
    fail("Capture engine start failed: \(error.localizedDescription)")
}
Thread.sleep(forTimeInterval: seconds)
engine.stop()
let peak = box.peak
let db = peak > 0 ? 20 * log10(peak) : -Float.infinity
print(String(format: "device=%@ id=%u rate=%.0f peak=%.6f (%.1f dBFS)", deviceName(targetID) ?? arguments[1], targetID, format.sampleRate, peak, db))
