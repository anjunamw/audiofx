import CoreAudio
import Foundation

extension DeviceManager {
    // MARK: - Spatial audio configuration
    // Creates an aggregate device that wraps BlackHole and presents itself to
    // Apple Music / CoreAudio with as much "high-quality headphone" metadata as
    // a userspace process can set: binaural channel layout, explicit stereo
    // channel labels, mirrored sample rate from the real output DAC, and a
    // nominal name that downstream apps surface instead of "BlackHole 2ch".
    static func createSpatialBridgeDevice(blackholeUID: String) -> AudioDeviceID? {
        // Destroy any stale bridge left over from a previous run so the create
        // call is idempotent across daemon restarts.
        let staleUID = "com.marshall.audiofx.spatial-bridge" as CFString
        var translateAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var staleID: AudioDeviceID = 0
        var idSize = UInt32(MemoryLayout<AudioDeviceID>.size)
        var uidRef: Unmanaged<CFString>? = Unmanaged.passUnretained(staleUID)
        let translateStatus = withUnsafeMutablePointer(to: &uidRef) { uidPtr -> OSStatus in
            let inSize = UInt32(MemoryLayout<CFString?>.size)
            return AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject),
                &translateAddr,
                inSize,
                uidPtr,
                &idSize,
                &staleID
            )
        }
        if translateStatus == noErr && staleID != 0 {
            AudioHardwareDestroyAggregateDevice(staleID)
        }
        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey: "audiofx Spatial Bridge",
            kAudioAggregateDeviceUIDKey: "com.marshall.audiofx.spatial-bridge",
            kAudioAggregateDeviceIsPrivateKey: 0,
            kAudioAggregateDeviceIsStackedKey: 0,
            kAudioAggregateDeviceSubDeviceListKey: [
                [
                    kAudioSubDeviceUIDKey: blackholeUID,
                    kAudioSubDeviceDriftCompensationKey: 0,
                ]
            ],
            kAudioAggregateDeviceMasterSubDeviceKey: blackholeUID,
        ]
        var aggregateID: AudioDeviceID = 0
        let status = AudioHardwareCreateAggregateDevice(description as CFDictionary, &aggregateID)
        guard status == noErr else {
            printError("Failed to create spatial bridge device: OSStatus \(status)")
            return nil
        }
        CFRunLoopRunInMode(.defaultMode, 0.1, false)
        return aggregateID
    }
    static func destroySpatialBridgeDevice(_ deviceID: AudioDeviceID) {
        guard deviceID != 0 else { return }
        let status = AudioHardwareDestroyAggregateDevice(deviceID)
        if status != noErr {
            printError("Failed to destroy spatial bridge device \(deviceID): OSStatus \(status)")
        }
    }
    // Sets the preferred channel layout on a device. Apple Music and CoreAudio
    // consult this property when deciding whether to engage binaural rendering
    // of Dolby Atmos content — a device advertising kAudioChannelLayoutTag_Binaural
    // is treated as head-worn stereo rather than generic 2-channel.
    // Returns true on success, false if the device refuses the write (drivers
    // are allowed to reject this depending on their implementation).
    static func setDevicePreferredChannelLayout(_ deviceID: AudioDeviceID, tag: AudioChannelLayoutTag) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyPreferredChannelLayout,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var settable: DarwinBoolean = false
        let settableStatus = AudioObjectIsPropertySettable(deviceID, &address, &settable)
        guard settableStatus == noErr, settable.boolValue else {
            return false
        }
        var layout = AudioChannelLayout(
            mChannelLayoutTag: tag,
            mChannelBitmap: AudioChannelBitmap(rawValue: 0),
            mNumberChannelDescriptions: 0,
            mChannelDescriptions: AudioChannelDescription(
                mChannelLabel: AudioChannelLabel(0),
                mChannelFlags: AudioChannelFlags(rawValue: 0),
                mCoordinates: (0, 0, 0)
            )
        )
        let status = AudioObjectSetPropertyData(
            deviceID,
            &address,
            0,
            nil,
            UInt32(MemoryLayout<AudioChannelLayout>.size),
            &layout
        )
        return status == noErr
    }
    // Read the current nominal sample rate of a device and mirror it onto another
    // device. Used to lock BlackHole to the DAC's native rate so system audio never
    // hits an implicit sample-rate converter on its way into the pipeline.
    static func mirrorSampleRate(from sourceID: AudioDeviceID, to targetID: AudioDeviceID) -> Double? {
        guard let sourceRate = getDeviceSampleRate(sourceID) else { return nil }
        guard setDeviceSampleRate(targetID, sampleRate: sourceRate) else { return nil }
        return getDeviceSampleRate(targetID)
    }
    // Describes the spatial audio properties of a device for logging purposes.
    static func describeSpatialCapabilities(_ deviceID: AudioDeviceID) -> String {
        let rate = getDeviceSampleRate(deviceID).map { String(format: "%.0f Hz", $0) } ?? "unknown"
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &transport)
        let transportStr = fourCharTransport(transport)
        return "rate=\(rate) transport=\(transportStr)"
    }
    static func fourCharTransport(_ code: UInt32) -> String {
        switch code {
        case kAudioDeviceTransportTypeBuiltIn: return "builtin"
        case kAudioDeviceTransportTypeAggregate: return "aggregate"
        case kAudioDeviceTransportTypeVirtual: return "virtual"
        case kAudioDeviceTransportTypeUSB: return "usb"
        case kAudioDeviceTransportTypeBluetooth: return "bluetooth"
        case kAudioDeviceTransportTypeBluetoothLE: return "bluetoothLE"
        case kAudioDeviceTransportTypeHDMI: return "hdmi"
        case kAudioDeviceTransportTypeDisplayPort: return "displayport"
        case kAudioDeviceTransportTypeAirPlay: return "airplay"
        case kAudioDeviceTransportTypeAVB: return "avb"
        case kAudioDeviceTransportTypeThunderbolt: return "thunderbolt"
        case 0: return "unknown"
        default:
            let bytes: [UInt8] = [
                UInt8((code >> 24) & 0xFF),
                UInt8((code >> 16) & 0xFF),
                UInt8((code >> 8) & 0xFF),
                UInt8(code & 0xFF),
            ]
            return String(bytes.map { Character(UnicodeScalar($0)) })
        }
    }
    static func getDefaultOutputDevice() -> AudioDeviceID? {
        try? readDefaultOutputDevice()
    }

    /// Best-effort compatibility wrapper retained for the background watcher,
    /// whose event callback cannot surface a throwing operation to a caller.
    @discardableResult
    static func setDefaultOutputDeviceBestEffort(_ deviceID: AudioDeviceID) -> Bool {
        do {
            try setDefaultOutputDevice(deviceID)
            return true
        } catch {
            printError("Failed to set default output device to \(deviceID): \(error.localizedDescription)")
            return false
        }
    }

    /// Switches macOS away from BlackHole to a physical output and verifies the
    /// system-object readback. Generic pipeline teardown intentionally does not
    /// call this; only an explicit app-controller Stop operation should.
    static func setDefaultOutputDevice(_ deviceID: AudioDeviceID) throws {
        guard try readOutputChannelCount(deviceID) > 0 else {
            throw AudioDeviceConfigurationError.deviceHasNoOutputChannels(deviceID)
        }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var target = deviceID
        let status = AudioObjectSetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            UInt32(MemoryLayout<AudioDeviceID>.size),
            &target
        )
        guard status == noErr else {
            throw AudioDeviceConfigurationError.property(
                deviceID: deviceID,
                operation: "setting the macOS default output device",
                status: status
            )
        }
        let deadline = ProcessInfo.processInfo.systemUptime + propertyChangeTimeout
        var actual = try readDefaultOutputDevice()
        while actual != deviceID, ProcessInfo.processInfo.systemUptime < deadline {
            Thread.sleep(forTimeInterval: propertyPollInterval)
            actual = try readDefaultOutputDevice()
        }
        guard actual == deviceID else {
            throw AudioDeviceConfigurationError.changeTimedOut(
                deviceID: deviceID,
                property: "macOS default output device",
                requested: "device \(deviceID)",
                actual: "device \(actual)"
            )
        }
    }

    /// Compatibility spelling for callers built against the initial control
    /// API. The primary API above is already throwing and readback-verified.
    static func setDefaultOutputDeviceVerified(_ deviceID: AudioDeviceID) throws {
        try setDefaultOutputDevice(deviceID)
    }

    static func setDefaultOutputDeviceVerified(uid: String) throws {
        guard let deviceID = findDevice(uid: uid) else {
            throw AudioDeviceConfigurationError.outputDeviceNotFound(uid: uid)
        }
        try setDefaultOutputDevice(deviceID)
    }

    /// Resolves a human-readable config value to one unambiguous live output,
    /// then switches the macOS default with readback verification. This is for
    /// the control app's explicit Stop action only; ordinary pipeline teardown
    /// must not unexpectedly change the user's system route.
    @discardableResult
    static func restoreDirectOutput(named configName: String) throws -> AudioDevice {
        let outputDevices = listDevices().filter { device in
            ((try? readOutputChannelCount(device.id)) ?? 0) > 0
        }
        let exactMatches = outputDevices.filter {
            $0.name.compare(configName, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
        }
        let candidates =
            exactMatches.isEmpty
            ? outputDevices.filter { $0.name.localizedCaseInsensitiveContains(configName) }
            : exactMatches
        guard !candidates.isEmpty else {
            throw AudioDeviceConfigurationError.deviceNotFound(name: configName)
        }
        guard candidates.count == 1, let device = candidates.first else {
            throw AudioDeviceConfigurationError.ambiguousDeviceName(
                name: configName,
                matches: candidates.map { "\($0.name) [\($0.uid)]" }
            )
        }
        try setDefaultOutputDevice(device.id)
        return device
    }

    /// Resolves a config value to one live device that has input channels,
    /// using the same case-insensitive contains matching as `findDevice(name:)`.
    static func findInputDevice(named configName: String) -> AudioDevice? {
        let lowered = configName.lowercased()
        return listDevices().first { device in
            device.name.lowercased().contains(lowered)
                && ((try? readInputChannelCount(device.id)) ?? 0) > 0
        }
    }

    /// Switches the macOS default input device and verifies the system-object
    /// readback, mirroring `setDefaultOutputDevice` for the capture side.
    static func setDefaultInputDevice(_ deviceID: AudioDeviceID) throws {
        guard try readInputChannelCount(deviceID) > 0 else {
            throw AudioDeviceConfigurationError.deviceHasNoInputChannels(deviceID)
        }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var target = deviceID
        let status = AudioObjectSetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            UInt32(MemoryLayout<AudioDeviceID>.size),
            &target
        )
        guard status == noErr else {
            throw AudioDeviceConfigurationError.property(
                deviceID: deviceID,
                operation: "setting the macOS default input device",
                status: status
            )
        }
        let deadline = ProcessInfo.processInfo.systemUptime + propertyChangeTimeout
        var actual = try readDefaultInputDevice()
        while actual != deviceID, ProcessInfo.processInfo.systemUptime < deadline {
            Thread.sleep(forTimeInterval: propertyPollInterval)
            actual = try readDefaultInputDevice()
        }
        guard actual == deviceID else {
            throw AudioDeviceConfigurationError.changeTimedOut(
                deviceID: deviceID,
                property: "macOS default input device",
                requested: "device \(deviceID)",
                actual: "device \(actual)"
            )
        }
    }

    static func readDefaultInputDevice() throws -> AudioDeviceID {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID: AudioDeviceID = 0
        var dataSize = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize,
            &deviceID
        )
        guard status == noErr else {
            throw AudioDeviceConfigurationError.property(
                deviceID: AudioDeviceID(kAudioObjectSystemObject),
                operation: "reading the macOS default input device",
                status: status
            )
        }
        return deviceID
    }

    static func readDefaultOutputDevice() throws -> AudioDeviceID {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID: AudioDeviceID = 0
        var dataSize = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize,
            &deviceID
        )
        guard status == noErr else {
            throw AudioDeviceConfigurationError.property(
                deviceID: AudioDeviceID(kAudioObjectSystemObject),
                operation: "reading the macOS default output device",
                status: status
            )
        }
        return deviceID
    }
    static func destroyAggregateDevice(_ deviceID: AudioDeviceID) {
        guard deviceID != 0 else { return }
        let status = AudioHardwareDestroyAggregateDevice(deviceID)
        if status != noErr {
            printError("Failed to destroy aggregate device \(deviceID): OSStatus \(status)")
        }
    }
    // MARK: - Private helpers
    static func getDeviceName(_ deviceID: AudioDeviceID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        return getCFStringProperty(deviceID, address: &address)
    }
    static func getDeviceUID(_ deviceID: AudioDeviceID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        return getCFStringProperty(deviceID, address: &address)
    }
    static func getCFStringProperty(_ deviceID: AudioDeviceID, address: inout AudioObjectPropertyAddress) -> String? {
        var dataSize = UInt32(MemoryLayout<CFString>.size)
        var cfStr: Unmanaged<CFString>?
        let status = withUnsafeMutablePointer(to: &cfStr) { pointer in
            let raw = UnsafeMutableRawPointer(pointer)
            return AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, raw)
        }
        guard status == noErr, let retained = cfStr else { return nil }
        return retained.takeUnretainedValue() as String
    }
}
