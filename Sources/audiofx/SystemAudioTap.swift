import AVFAudio
import CoreAudio
import Foundation

/// The portable capture token used by the public configuration. It is not a
/// Core Audio device name: the app materializes a private input device for the
/// token at runtime and removes it during shutdown.
enum AudioFXCaptureInput {
    static let systemAudio = "System Audio"
    static let legacyLoopbackDefault = "BlackHole 2ch"

    static func isSystemAudio(_ value: String) -> Bool {
        normalized(value) == normalized(systemAudio)
    }

    static func normalizedConfig(_ config: Config) -> (config: Config, migratedLegacyDefault: Bool) {
        guard normalized(config.device.inputDevice) == normalized(legacyLoopbackDefault) else {
            return (config, false)
        }
        var migrated = config
        migrated.device.inputDevice = systemAudio
        return (migrated, true)
    }

    private static func normalized(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }
}

enum AudioFXSystemAudioTapError: Error, LocalizedError, Sendable {
    case processObjectUnavailable(pid_t)
    case coreAudio(operation: String, status: OSStatus)
    case invalidTapUID
    case aggregateUnavailable(AudioDeviceID)

    var errorDescription: String? {
        switch self {
        case .processObjectUnavailable(let processID):
            return "Core Audio did not publish an audio-process object for PID \(processID)"
        case .coreAudio(let operation, let status):
            return "\(operation) failed with OSStatus \(Self.describe(status))"
        case .invalidTapUID:
            return "Core Audio created the system-audio tap without a usable UID"
        case .aggregateUnavailable(let deviceID):
            return "Core Audio created private input device \(deviceID), but it never became available"
        }
    }

    private static func describe(_ status: OSStatus) -> String {
        let raw = UInt32(bitPattern: status)
        let bytes = [
            UInt8((raw >> 24) & 0xff),
            UInt8((raw >> 16) & 0xff),
            UInt8((raw >> 8) & 0xff),
            UInt8(raw & 0xff),
        ]
        let printable = bytes.allSatisfy { $0 >= 0x20 && $0 <= 0x7e }
        let fourCharacterCode = printable ? String(bytes: bytes, encoding: .ascii) : nil
        return fourCharacterCode.map { "\(status) ('\($0)')" } ?? String(status)
    }
}

/// Owns the complete native system-audio capture prerequisite.
///
/// macOS exposes a process tap as an input stream only after the tap is attached
/// to an aggregate device. Both objects are private to this process and
/// intentionally ephemeral: nothing is installed, no system output device is
/// changed, and a crash cannot leave a persistent virtual driver behind.
final class AudioFXSystemAudioTap: @unchecked Sendable {
    static let aggregateDeviceName = "Audio Effects System Audio"

    private let registrationEngine: AVAudioEngine
    private let lifecycleLock = NSLock()
    private var tapID: AudioObjectID
    private var mutableAggregateDeviceID: AudioDeviceID

    var aggregateDeviceID: AudioDeviceID {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        return mutableAggregateDeviceID
    }

    private init(
        registrationEngine: AVAudioEngine,
        tapID: AudioObjectID,
        aggregateDeviceID: AudioDeviceID
    ) {
        self.registrationEngine = registrationEngine
        self.tapID = tapID
        mutableAggregateDeviceID = aggregateDeviceID
    }

    static func create() throws -> AudioFXSystemAudioTap {
        let registrationEngine = AVAudioEngine()
        // Materializing the input Audio Unit registers this process with the
        // Core Audio HAL. The engine never starts and never reads a microphone.
        _ = registrationEngine.inputNode.audioUnit
        let processObjectID = try currentProcessObjectID()

        let description = CATapDescription(
            stereoGlobalTapButExcludeProcesses: [processObjectID]
        )
        description.name = "Audio Effects Native System Audio Tap"
        description.isPrivate = true
        description.muteBehavior = .mutedWhenTapped

        var tapID = AudioObjectID(kAudioObjectUnknown)
        let tapStatus = AudioHardwareCreateProcessTap(description, &tapID)
        guard tapStatus == noErr, tapID != kAudioObjectUnknown else {
            throw AudioFXSystemAudioTapError.coreAudio(
                operation: "creating the native system-audio tap",
                status: tapStatus
            )
        }

        do {
            let tapUID = description.uuid.uuidString
            guard !tapUID.isEmpty else {
                throw AudioFXSystemAudioTapError.invalidTapUID
            }
            let uniqueSuffix = UUID().uuidString.lowercased()
            let aggregateUID = "com.anjunamw.audiofx.system-audio.\(uniqueSuffix)"
            let aggregateDescription: [String: Any] = [
                kAudioAggregateDeviceNameKey: aggregateDeviceName,
                kAudioAggregateDeviceUIDKey: aggregateUID,
                kAudioAggregateDeviceIsPrivateKey: 1,
                kAudioAggregateDeviceIsStackedKey: 0,
                kAudioAggregateDeviceTapListKey: [
                    [
                        kAudioSubTapUIDKey: tapUID,
                        kAudioSubTapDriftCompensationKey: 1,
                    ],
                ],
                // Starting immediately keeps a silent desktop from hanging the
                // pipeline's bounded prefill. The tap still reads zeros until a
                // source emits audio.
                kAudioAggregateDeviceTapAutoStartKey: 0,
            ]
            var aggregateDeviceID = AudioDeviceID(kAudioObjectUnknown)
            let aggregateStatus = AudioHardwareCreateAggregateDevice(
                aggregateDescription as CFDictionary,
                &aggregateDeviceID
            )
            guard aggregateStatus == noErr, aggregateDeviceID != kAudioObjectUnknown else {
                throw AudioFXSystemAudioTapError.coreAudio(
                    operation: "creating the private system-audio input device",
                    status: aggregateStatus
                )
            }

            do {
                try waitUntilAggregateIsVisible(aggregateDeviceID)
            } catch {
                _ = AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
                throw error
            }
            return AudioFXSystemAudioTap(
                registrationEngine: registrationEngine,
                tapID: tapID,
                aggregateDeviceID: aggregateDeviceID
            )
        } catch {
            _ = AudioHardwareDestroyProcessTap(tapID)
            throw error
        }
    }

    /// Idempotent teardown. The pipeline must stop first so no render callback
    /// can access the aggregate while it is being removed.
    func stop() {
        lifecycleLock.lock()
        let aggregateDeviceID = mutableAggregateDeviceID
        let processTapID = tapID
        mutableAggregateDeviceID = AudioDeviceID(kAudioObjectUnknown)
        tapID = AudioObjectID(kAudioObjectUnknown)
        lifecycleLock.unlock()

        if aggregateDeviceID != kAudioObjectUnknown {
            let status = AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
            if status != noErr && status != kAudioHardwareBadObjectError {
                print(
                    "[audiofx] Warning: native system-audio device cleanup returned OSStatus \(status)"
                )
            }
        }
        if processTapID != kAudioObjectUnknown {
            let status = AudioHardwareDestroyProcessTap(processTapID)
            if status != noErr && status != kAudioHardwareBadObjectError {
                print(
                    "[audiofx] Warning: native system-audio tap cleanup returned OSStatus \(status)"
                )
            }
        }
        withExtendedLifetime(registrationEngine) {}
    }

    deinit {
        stop()
    }

    private static func currentProcessObjectID() throws -> AudioObjectID {
        let processID = getpid()
        let deadline = ProcessInfo.processInfo.systemUptime + 1
        repeat {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var result = AudioObjectID(kAudioObjectUnknown)
            var resultSize = UInt32(MemoryLayout<AudioObjectID>.size)
            var qualifier = processID
            let status = withUnsafePointer(to: &qualifier) { qualifierPointer in
                AudioObjectGetPropertyData(
                    AudioObjectID(kAudioObjectSystemObject),
                    &address,
                    UInt32(MemoryLayout<pid_t>.size),
                    qualifierPointer,
                    &resultSize,
                    &result
                )
            }
            guard status == noErr else {
                throw AudioFXSystemAudioTapError.coreAudio(
                    operation: "resolving the current Core Audio process",
                    status: status
                )
            }
            if result != kAudioObjectUnknown {
                return result
            }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.02))
        } while ProcessInfo.processInfo.systemUptime < deadline
        throw AudioFXSystemAudioTapError.processObjectUnavailable(processID)
    }

    private static func waitUntilAggregateIsVisible(_ deviceID: AudioDeviceID) throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 1
        repeat {
            if DeviceManager.listDevices().contains(where: {
                $0.id == deviceID
                    && $0.name.localizedCaseInsensitiveContains(aggregateDeviceName)
            }) {
                return
            }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.02))
        } while ProcessInfo.processInfo.systemUptime < deadline
        throw AudioFXSystemAudioTapError.aggregateUnavailable(deviceID)
    }
}

/// Process-wide idempotence boundary for native capture. Every launch surface
/// (double-clicked app, CLI monitor, daemon, reload, and doctor) goes through
/// this registry, so concurrent or repeated preparation cannot create duplicate
/// taps. A prospective route is prepared before the old pipeline stops; the tap
/// is released only after a non-system replacement is running.
enum AudioFXSystemAudioTapRegistry {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var activeTap: AudioFXSystemAudioTap?

    static func prepare(_ config: Config) throws -> Config {
        let normalized = AudioFXCaptureInput.normalizedConfig(config).config
        guard AudioFXCaptureInput.isSystemAudio(normalized.device.inputDevice) else {
            return normalized
        }

        lock.lock()
        let existing = activeTap
        lock.unlock()
        if existing != nil {
            return normalized
        }

        let candidate = try AudioFXSystemAudioTap.create()
        lock.lock()
        if activeTap == nil {
            activeTap = candidate
            lock.unlock()
        } else {
            lock.unlock()
            candidate.stop()
        }
        return normalized
    }

    static func stopIfUnused(by config: Config) {
        guard !AudioFXCaptureInput.isSystemAudio(config.device.inputDevice) else { return }
        stop()
    }

    static func stop() {
        lock.lock()
        let tap = activeTap
        activeTap = nil
        lock.unlock()
        tap?.stop()
    }

    static var activeAggregateDeviceID: AudioDeviceID? {
        lock.lock()
        defer { lock.unlock() }
        guard let activeTap else { return nil }
        let deviceID = activeTap.aggregateDeviceID
        return deviceID == kAudioObjectUnknown ? nil : deviceID
    }
}
