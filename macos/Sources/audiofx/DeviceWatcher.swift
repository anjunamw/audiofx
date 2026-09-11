import CoreAudio
import Foundation

// MARK: - Device Watcher (event-driven, zero polling)

final class DeviceWatcher: @unchecked Sendable {
    private let config: Config
    private let isVerbose: Bool
    private var pipeline: AudioPipeline?
    private var savedOutputDeviceID: AudioDeviceID = 0
    private var spatialBridgeDeviceID: AudioDeviceID = 0
    private var isActive: Bool = false

    init(config: Config, verbose: Bool) {
        self.config = config
        self.isVerbose = verbose
    }

    func start() {
        var propertyAddress = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let status = AudioObjectAddPropertyListener(AudioObjectID(kAudioObjectSystemObject), &propertyAddress, deviceListChanged, selfPtr)
        if status != noErr {
            printError("[watcher] Failed to register device listener: OSStatus \(status)")
        }
        if isVerbose {
            print("[watcher] Listening for device changes")
        }
        evaluateDevices()
    }

    func stop() {
        var propertyAddress = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        AudioObjectRemovePropertyListener(AudioObjectID(kAudioObjectSystemObject), &propertyAddress, deviceListChanged, selfPtr)
        deactivate()
    }

    func evaluateDevices() {
        let loxjiePresent = DeviceManager.findDevice(name: config.device.outputDevice) != nil
        let blackholePresent = DeviceManager.findDevice(name: config.device.inputDevice) != nil
        if loxjiePresent && blackholePresent && !isActive {
            activate()
        } else if (!loxjiePresent || !blackholePresent) && isActive {
            deactivate()
        }
    }

    private func activate() {
        var defAddr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var defSize = UInt32(MemoryLayout<AudioDeviceID>.size)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &defAddr, 0, nil, &defSize, &savedOutputDeviceID)
        if isVerbose {
            let savedName = DeviceManager.listDevices().first { $0.id == savedOutputDeviceID }?.name ?? "unknown"
            print("[watcher] Saved current output device: \(savedName) (ID: \(savedOutputDeviceID))")
        }
        guard let bhID = DeviceManager.findDevice(name: config.device.inputDevice) else { return }
        guard let loxID = DeviceManager.findDevice(name: config.device.outputDevice) else { return }
        // Mirror the DAC's native sample rate onto BlackHole so Apple Music's output
        // never has to traverse an implicit sample-rate converter on the way in.
        if let mirrored = DeviceManager.mirrorSampleRate(from: loxID, to: bhID) {
            print("[watcher] Mirrored sample rate from \(config.device.outputDevice) → \(config.device.inputDevice): \(Int(mirrored)) Hz")
        }
        // Best-effort: advertise binaural channel layout on BlackHole directly.
        // If the driver refuses, fall back to the aggregate bridge below.
        let directBinaural = DeviceManager.setDevicePreferredChannelLayout(bhID, tag: kAudioChannelLayoutTag_Binaural)
        // Build the spatial bridge aggregate device that Apple Music sees as the
        // system default output. Setting binaural on the aggregate is best-effort
        // too, but the aggregate at minimum gives us a nicer name and a stable
        // UID we control, and it lets us advertise high-quality metadata.
        let systemDefaultID: AudioDeviceID
        if let bhUID = DeviceManager.findDeviceUID(name: config.device.inputDevice),
            let bridgeID = DeviceManager.createSpatialBridgeDevice(blackholeUID: bhUID)
        {
            spatialBridgeDeviceID = bridgeID
            if let mirrored = DeviceManager.mirrorSampleRate(from: loxID, to: bridgeID) {
                if isVerbose {
                    print("[watcher] Mirrored sample rate onto spatial bridge: \(Int(mirrored)) Hz")
                }
            }
            let bridgeBinaural = DeviceManager.setDevicePreferredChannelLayout(bridgeID, tag: kAudioChannelLayoutTag_Binaural)
            let statusTag: String
            if directBinaural && bridgeBinaural {
                statusTag = "binaural on BlackHole + bridge"
            } else if directBinaural {
                statusTag = "binaural on BlackHole"
            } else if bridgeBinaural {
                statusTag = "binaural on spatial bridge"
            } else {
                statusTag = "binaural not accepted by either device (Apple Music users: set Dolby Atmos → Always On)"
            }
            print("[watcher] Spatial bridge ready (\(statusTag))")
            print("[watcher] Bridge: \(DeviceManager.describeSpatialCapabilities(bridgeID))")
            systemDefaultID = bridgeID
        } else {
            if directBinaural {
                print("[watcher] Spatial: binaural layout accepted on \(config.device.inputDevice)")
            } else {
                print("[watcher] Spatial: binaural not accepted — set Apple Music → Playback → Dolby Atmos → Always On")
            }
            systemDefaultID = bhID
        }
        DeviceManager.setDefaultOutputDeviceBestEffort(systemDefaultID)
        if isVerbose {
            let routedName = spatialBridgeDeviceID != 0 ? "audiofx Spatial Bridge" : config.device.inputDevice
            print("[watcher] Set system output to \(routedName)")
        }
        let newPipeline = AudioPipeline(config: config, verbose: isVerbose)
        do {
            try newPipeline.start()
            pipeline = newPipeline
            isActive = true
            print("[watcher] Pipeline started — routing \(config.device.inputDevice) -> \(config.device.outputDevice)")
        } catch {
            printError("[watcher] Failed to start pipeline: \(error.localizedDescription)")
            DeviceManager.setDefaultOutputDeviceBestEffort(savedOutputDeviceID)
            if spatialBridgeDeviceID != 0 {
                DeviceManager.destroySpatialBridgeDevice(spatialBridgeDeviceID)
                spatialBridgeDeviceID = 0
            }
        }
    }

    private func deactivate() {
        guard isActive else { return }
        pipeline?.stop()
        pipeline = nil
        isActive = false
        if savedOutputDeviceID != 0 {
            let deviceStillExists = DeviceManager.listDevices().contains { $0.id == savedOutputDeviceID }
            if deviceStillExists {
                DeviceManager.setDefaultOutputDeviceBestEffort(savedOutputDeviceID)
                if isVerbose {
                    let name = DeviceManager.listDevices().first { $0.id == savedOutputDeviceID }?.name ?? "unknown"
                    print("[watcher] Restored output device: \(name)")
                }
            }
            savedOutputDeviceID = 0
        }
        if spatialBridgeDeviceID != 0 {
            DeviceManager.destroySpatialBridgeDevice(spatialBridgeDeviceID)
            if isVerbose {
                print("[watcher] Destroyed spatial bridge device")
            }
            spatialBridgeDeviceID = 0
        }
        print("[watcher] Pipeline stopped — system audio restored")
    }
}

private func deviceListChanged(objectID: AudioObjectID, numberAddresses: UInt32, addresses: UnsafePointer<AudioObjectPropertyAddress>, clientData: UnsafeMutableRawPointer?) -> OSStatus {
    guard let clientData = clientData else { return noErr }
    let watcher = Unmanaged<DeviceWatcher>.fromOpaque(clientData).takeUnretainedValue()
    DispatchQueue.main.async {
        watcher.evaluateDevices()
    }
    return noErr
}

func printError(_ message: String) {
    var stderr = StandardErrorStream()
    print(message, to: &stderr)
}

struct StandardErrorStream: TextOutputStream {
    mutating func write(_ string: String) {
        guard let data = string.data(using: .utf8) else { return }
        FileHandle.standardError.write(data)
    }
}
