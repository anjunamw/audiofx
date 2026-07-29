import CoreAudio
import Foundation
struct AudioDevice: Sendable {
    let id: AudioDeviceID
    let name: String
    let uid: String
}

enum AudioSampleEncoding: Sendable, Hashable {
    case floatPCM
    case signedIntegerPCM
    case unsignedIntegerPCM
    case other(formatID: UInt32)
}

/// audiofx's client/DSP format. This is intentionally separate from a device's
/// physical stream format: AVAudioEngine and every effect process deinterleaved
/// Float32 even when CoreAudio feeds a USB DAC 24- or 32-bit integer PCM.
struct AudioProcessingFormat: Sendable, Hashable {
    let encoding: AudioSampleEncoding
    let bitDepth: UInt32
    let channelCount: UInt32
    let isInterleaved: Bool

    static let audioFXFloat32Stereo = AudioProcessingFormat(
        encoding: .floatPCM,
        bitDepth: 32,
        channelCount: 2,
        isInterleaved: false
    )
}

struct AudioHardwareStreamFormat: Sendable, Hashable {
    let streamID: AudioStreamID
    let formatID: UInt32
    let encoding: AudioSampleEncoding
    let sampleRateRange: ClosedRange<Double>
    let bitDepth: UInt32
    let containerBitDepth: UInt32
    let channelCount: UInt32
    let isInterleaved: Bool
    let isMixable: Bool
    let formatFlags: UInt32
    let bytesPerPacket: UInt32
    let framesPerPacket: UInt32
    let bytesPerFrame: UInt32

    func runtimeOutputFormat(at sampleRate: Double) -> AudioRuntimeOutputFormat? {
        guard formatID == kAudioFormatLinearPCM else { return nil }
        let runtimeEncoding: AudioRuntimeSampleEncoding
        switch encoding {
        case .floatPCM:
            runtimeEncoding = .floatPCM
        case .signedIntegerPCM:
            runtimeEncoding = .signedIntegerPCM
        case .unsignedIntegerPCM, .other:
            return nil
        }
        let runtime = AudioRuntimeOutputFormat(
            sampleRate: sampleRate,
            encoding: runtimeEncoding,
            bitDepth: bitDepth,
            containerBitDepth: containerBitDepth,
            channelCount: channelCount,
            formatFlags: formatFlags,
            bytesPerPacket: bytesPerPacket,
            framesPerPacket: framesPerPacket,
            bytesPerFrame: bytesPerFrame
        )
        return runtime.isConverterSupported ? runtime : nil
    }
}

struct AudioOutputStreamFormatSelection: Sendable, Hashable {
    let physicalFormat: AudioHardwareStreamFormat
    let runtimeOutputFormat: AudioRuntimeOutputFormat
}

struct AudioOutputFormatSelection: Sendable, Hashable {
    let bitDepth: UInt32
    let streamSelections: [AudioOutputStreamFormatSelection]
    let runtimeOutputFormat: AudioRuntimeOutputFormat
}

struct AudioOutputStreamCapabilities: Sendable {
    let streamID: AudioStreamID
    let physicalFormatIsSettable: Bool
    let currentPhysicalFormat: AudioHardwareStreamFormat?
    let availablePhysicalFormats: [AudioHardwareStreamFormat]
    let queryWarnings: [String]

    func selectableOutputFormats(
        at sampleRate: Double
    ) -> [AudioOutputStreamFormatSelection] {
        guard sampleRate.isFinite, sampleRate > 0 else { return [] }
        let formats: [AudioHardwareStreamFormat]
        if physicalFormatIsSettable {
            formats = availablePhysicalFormats.filter {
                sampleRate >= $0.sampleRateRange.lowerBound - 0.5
                    && sampleRate <= $0.sampleRateRange.upperBound + 0.5
            }
        } else if let currentPhysicalFormat {
            // Driver-managed physical ASBDs often report only their current
            // exact rate; the nominal-rate capability is validated separately.
            formats = [currentPhysicalFormat]
        } else {
            formats = []
        }
        return formats.compactMap { physicalFormat in
            guard let runtimeOutputFormat = physicalFormat.runtimeOutputFormat(
                at: sampleRate
            ) else { return nil }
            return AudioOutputStreamFormatSelection(
                physicalFormat: physicalFormat,
                runtimeOutputFormat: runtimeOutputFormat
            )
        }
    }

    func selectablePhysicalBitDepths(at sampleRate: Double) -> Set<UInt32> {
        Set(selectableOutputFormats(at: sampleRate).map { $0.physicalFormat.bitDepth })
    }
}

struct AudioOutputDeviceCapabilities: Sendable {
    let device: AudioDevice
    let outputChannelCount: UInt32
    let currentNominalSampleRate: Double?
    let nominalSampleRateRanges: [ClosedRange<Double>]
    let currentBufferFrameSize: UInt32?
    let bufferFrameSizeRange: ClosedRange<UInt32>?
    let outputStreams: [AudioOutputStreamCapabilities]
    let processingFormat: AudioProcessingFormat
    let queryWarnings: [String]

    /// Candidate rates come from both conventional audio rates and every
    /// endpoint CoreAudio actually advertises. The final format-selection call
    /// still validates the physical stream, so continuous driver ranges do not
    /// manufacture unsupported choices.
    func formatSampleRateCandidates(
        additionalRates: [Double] = []
    ) -> [Double] {
        var rates = [
            44_100.0, 48_000, 88_200, 96_000, 176_400, 192_000,
            352_800, 384_000, 705_600, 768_000,
        ]
        rates.append(contentsOf: additionalRates)
        if let currentNominalSampleRate {
            rates.append(currentNominalSampleRate)
        }
        for range in nominalSampleRateRanges {
            rates.append(range.lowerBound)
            rates.append(range.upperBound)
        }
        for stream in outputStreams {
            if let current = stream.currentPhysicalFormat {
                rates.append(current.sampleRateRange.lowerBound)
                rates.append(current.sampleRateRange.upperBound)
            }
            for format in stream.availablePhysicalFormats {
                rates.append(format.sampleRateRange.lowerBound)
                rates.append(format.sampleRateRange.upperBound)
            }
        }

        let sorted = rates.filter { $0.isFinite && $0 > 0 }.sorted()
        return sorted.reduce(into: [Double]()) { unique, rate in
            guard unique.last.map({ abs($0 - rate) >= 0.5 }) ?? true else { return }
            unique.append(rate)
        }
    }

    /// Physical depths that every output stream can genuinely select at this
    /// rate. An empty result means the driver does not expose a coordinated
    /// physical-format choice; it does not mean the Float32 DSP format changed.
    func selectablePhysicalBitDepths(at sampleRate: Double) -> [UInt32] {
        [UInt32(16), 24, 32].filter {
            outputFormatSelection(at: sampleRate, bitDepth: $0) != nil
        }
    }

    func outputFormatSelection(
        at sampleRate: Double,
        bitDepth: UInt32
    ) -> AudioOutputFormatSelection? {
        guard !outputStreams.isEmpty else { return nil }
        var selected: [AudioOutputStreamFormatSelection] = []
        selected.reserveCapacity(outputStreams.count)
        for stream in outputStreams {
            let candidates = stream.selectableOutputFormats(at: sampleRate).filter {
                $0.physicalFormat.bitDepth == bitDepth
            }
            guard let preferred = candidates.max(by: {
                formatAffinity($0.physicalFormat, current: stream.currentPhysicalFormat)
                    < formatAffinity($1.physicalFormat, current: stream.currentPhysicalFormat)
            }) else { return nil }
            selected.append(preferred)
        }
        guard let runtimeOutputFormat = selected.first?.runtimeOutputFormat,
              selected.dropFirst().allSatisfy({
                  runtimeOutputFormat.hasSameSampleLayout(as: $0.runtimeOutputFormat)
              }) else { return nil }
        return AudioOutputFormatSelection(
            bitDepth: bitDepth,
            streamSelections: selected,
            runtimeOutputFormat: runtimeOutputFormat
        )
    }

    private func formatAffinity(
        _ candidate: AudioHardwareStreamFormat,
        current: AudioHardwareStreamFormat?
    ) -> Int {
        guard let current else { return 0 }
        var score = 0
        if candidate.formatID == current.formatID { score += 32 }
        if candidate.channelCount == current.channelCount { score += 16 }
        if candidate.isInterleaved == current.isInterleaved { score += 8 }
        if candidate.containerBitDepth == current.containerBitDepth { score += 4 }
        if candidate.isMixable == current.isMixable { score += 2 }
        if candidate.encoding == current.encoding { score += 1 }
        return score
    }
}

struct AudioPipelineRouteRequest: Sendable, Equatable {
    /// Existing config value for the virtual capture device.
    let inputDeviceConfigName: String
    /// Stable CoreAudio UID used to disambiguate devices with duplicate names.
    let outputDeviceUID: String
    /// Human-readable value persisted back to config.toml.
    let outputDeviceConfigName: String
    let sampleRate: Double
    /// Physical output-stream depth. DSP/client processing remains Float32.
    let physicalOutputBitDepth: UInt32
    let bufferFrameSize: UInt32
}

struct AudioPipelineDeviceRoute: Sendable, Equatable {
    let inputDeviceID: AudioDeviceID
    let outputDeviceID: AudioDeviceID
    let inputDeviceName: String
    let outputDeviceName: String
    let outputDeviceUID: String
}

struct AudioPipelineRoutePreflight: Sendable {
    let request: AudioPipelineRouteRequest
    let deviceRoute: AudioPipelineDeviceRoute
    let outputCapabilities: AudioOutputDeviceCapabilities
    let processingFormat: AudioProcessingFormat
    let runtimeOutputFormat: AudioRuntimeOutputFormat
}

/// The hardware values CoreAudio actually accepted for one side of the route.
/// These can differ from the requested values when a device's buffer-size range
/// is narrower than the value in config.toml.
struct AudioDeviceConfiguration: Sendable {
    let deviceID: AudioDeviceID
    let requestedSampleRate: Double
    let sampleRate: Double
    let requestedBufferFrameSize: UInt32
    let bufferFrameSize: UInt32
    let bufferFrameSizeRange: ClosedRange<UInt32>
    let physicalStreamFormats: [AudioHardwareStreamFormat]
    let runtimeOutputFormat: AudioRuntimeOutputFormat?

    var bufferFrameSizeWasClamped: Bool {
        bufferFrameSize != requestedBufferFrameSize
    }
}

struct AudioIOConfiguration: Sendable {
    let input: AudioDeviceConfiguration
    let output: AudioDeviceConfiguration
    let processingFormat: AudioProcessingFormat
    let runtimeOutputFormat: AudioRuntimeOutputFormat
}

/// Exact mutable CoreAudio state captured before a pipeline replacement. This
/// is deliberately lower-level than `AudioHardwareStreamFormat`: rollback must
/// restore every ASBD field, not merely the user-visible depth and rate.
struct AudioPhysicalStreamRuntimeState: Sendable {
    let streamID: AudioStreamID
    let isSettable: Bool
    let sampleRate: Double
    let formatID: UInt32
    let formatFlags: UInt32
    let bytesPerPacket: UInt32
    let framesPerPacket: UInt32
    let bytesPerFrame: UInt32
    let channelsPerFrame: UInt32
    let bitsPerChannel: UInt32
    let reserved: UInt32

    fileprivate init(
        streamID: AudioStreamID,
        isSettable: Bool,
        format: AudioStreamBasicDescription
    ) {
        self.streamID = streamID
        self.isSettable = isSettable
        self.sampleRate = format.mSampleRate
        self.formatID = format.mFormatID
        self.formatFlags = format.mFormatFlags
        self.bytesPerPacket = format.mBytesPerPacket
        self.framesPerPacket = format.mFramesPerPacket
        self.bytesPerFrame = format.mBytesPerFrame
        self.channelsPerFrame = format.mChannelsPerFrame
        self.bitsPerChannel = format.mBitsPerChannel
        self.reserved = format.mReserved
    }

    fileprivate var streamDescription: AudioStreamBasicDescription {
        AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: formatID,
            mFormatFlags: formatFlags,
            mBytesPerPacket: bytesPerPacket,
            mFramesPerPacket: framesPerPacket,
            mBytesPerFrame: bytesPerFrame,
            mChannelsPerFrame: channelsPerFrame,
            mBitsPerChannel: bitsPerChannel,
            mReserved: reserved
        )
    }
}

struct AudioDeviceRuntimeState: Sendable {
    let deviceID: AudioDeviceID
    let nominalSampleRate: Double
    let sampleRateIsSettable: Bool
    let bufferFrameSize: UInt32
    let bufferFrameSizeIsSettable: Bool
    let physicalOutputStreams: [AudioPhysicalStreamRuntimeState]
}

struct AudioDeviceRuntimeRestoreError: Error, LocalizedError, Sendable {
    let deviceID: AudioDeviceID
    let failures: [String]

    var errorDescription: String? {
        "Could not completely restore CoreAudio device \(deviceID): "
            + failures.joined(separator: "; ")
    }
}

enum AudioDeviceConfigurationError: Error, LocalizedError, Sendable {
    case invalidSampleRate(Double)
    case invalidBufferFrameSize(UInt32)
    case outputDeviceNotFound(uid: String)
    case deviceNotFound(name: String)
    case ambiguousDeviceName(name: String, matches: [String])
    case deviceHasNoOutputChannels(AudioDeviceID)
    case deviceHasNoInputChannels(AudioDeviceID)
    case unsupportedPhysicalOutputBitDepth(
        deviceID: AudioDeviceID,
        requested: UInt32,
        sampleRate: Double,
        available: [UInt32]
    )
    case physicalFormatNotSettable(streamID: AudioStreamID, requestedBitDepth: UInt32)
    case physicalFormatUnavailable(streamID: AudioStreamID, requestedBitDepth: UInt32, sampleRate: Double)
    case runtimeOutputFormatUnavailable(deviceID: AudioDeviceID, details: String)
    case property(deviceID: AudioDeviceID, operation: String, status: OSStatus)
    case unsupportedSampleRate(deviceID: AudioDeviceID, requested: Double, available: [ClosedRange<Double>])
    case propertyNotSettable(deviceID: AudioDeviceID, property: String, current: String, requested: String)
    case invalidBufferFrameSizeRange(deviceID: AudioDeviceID, minimum: Double, maximum: Double)
    case changeTimedOut(deviceID: AudioDeviceID, property: String, requested: String, actual: String)

    var errorDescription: String? {
        switch self {
        case .invalidSampleRate(let rate):
            return "Invalid sample rate \(rate); expected a finite value greater than zero"
        case .invalidBufferFrameSize(let frames):
            return "Invalid buffer size \(frames); expected at least one frame"
        case .outputDeviceNotFound(let uid):
            return "Audio output device with UID '\(uid)' was not found"
        case .deviceNotFound(let name):
            return "Audio device named '\(name)' was not found"
        case .ambiguousDeviceName(let name, let matches):
            return "Audio device name '\(name)' is ambiguous (matches: \(matches.joined(separator: ", ")))"
        case .deviceHasNoOutputChannels(let deviceID):
            return "CoreAudio device \(deviceID) has no output channels"
        case .deviceHasNoInputChannels(let deviceID):
            return "CoreAudio device \(deviceID) has no input channels"
        case .unsupportedPhysicalOutputBitDepth(let deviceID, let requested, let sampleRate, let available):
            let choices = available.map(String.init).joined(separator: ", ")
            let suffix = choices.isEmpty ? "the driver exposes no settable physical-depth choices" : "available: \(choices)"
            return "CoreAudio device \(deviceID) cannot select \(requested)-bit physical output at \(String(format: "%.0f", sampleRate)) Hz (\(suffix)); audiofx DSP remains Float32"
        case .physicalFormatNotSettable(let streamID, let requestedBitDepth):
            return "CoreAudio stream \(streamID) does not allow selecting its physical format (requested \(requestedBitDepth)-bit); audiofx DSP remains Float32"
        case .physicalFormatUnavailable(let streamID, let requestedBitDepth, let sampleRate):
            return "CoreAudio stream \(streamID) has no \(requestedBitDepth)-bit physical PCM format at \(String(format: "%.0f", sampleRate)) Hz"
        case .runtimeOutputFormatUnavailable(let deviceID, let details):
            return "CoreAudio device \(deviceID) has no physical format compatible with audiofx's allocation-free AUHAL converter (\(details))"
        case .property(let deviceID, let operation, let status):
            return "CoreAudio object \(deviceID): \(operation) failed with OSStatus \(status)"
        case .unsupportedSampleRate(let deviceID, let requested, let available):
            let values = available.map { range -> String in
                if abs(range.lowerBound - range.upperBound) <= 0.5 {
                    return String(format: "%.0f", range.lowerBound)
                }
                return String(format: "%.0f...%.0f", range.lowerBound, range.upperBound)
            }.joined(separator: ", ")
            return "CoreAudio device \(deviceID) does not support \(String(format: "%.0f", requested)) Hz (available: \(values))"
        case .propertyNotSettable(let deviceID, let property, let current, let requested):
            return "CoreAudio device \(deviceID) has a fixed \(property) of \(current), not the requested \(requested)"
        case .invalidBufferFrameSizeRange(let deviceID, let minimum, let maximum):
            return "CoreAudio device \(deviceID) reported an invalid buffer-size range \(minimum)...\(maximum)"
        case .changeTimedOut(let deviceID, let property, let requested, let actual):
            return "CoreAudio device \(deviceID) did not apply \(property) \(requested) within one second (actual: \(actual))"
        }
    }
}

enum DeviceManager {
    static let processingFormat = AudioProcessingFormat.audioFXFloat32Stereo

    static func listDevices() -> [AudioDevice] {
        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        var status = AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &propertyAddress,
            0,
            nil,
            &dataSize
        )
        guard status == noErr else { return [] }
        let deviceCount = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs: [AudioDeviceID] = Array(repeating: 0, count: deviceCount)
        status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &propertyAddress,
            0,
            nil,
            &dataSize,
            &deviceIDs
        )
        guard status == noErr else { return [] }
        return deviceIDs.compactMap { deviceID -> AudioDevice? in
            guard let name = getDeviceName(deviceID), let uid = getDeviceUID(deviceID) else { return nil }
            return AudioDevice(id: deviceID, name: name, uid: uid)
        }
    }
    static func findDevice(name: String) -> AudioDeviceID? {
        let lowered = name.lowercased()
        let devices = listDevices()
        return devices.first { $0.name.lowercased().contains(lowered) }?.id
    }

    static func findDevice(uid: String) -> AudioDeviceID? {
        listDevices().first { $0.uid == uid }?.id
    }

    /// Enumerates genuine output devices and their control-plane capabilities.
    /// Individual optional-property failures are retained as warnings so one
    /// unusual driver does not make every other device disappear from the UI.
    static func listOutputDeviceCapabilities() -> [AudioOutputDeviceCapabilities] {
        listDevices().compactMap { device in
            guard let channels = try? readOutputChannelCount(device.id), channels > 0 else {
                return nil
            }
            return try? outputDeviceCapabilities(for: device.id)
        }.sorted {
            $0.device.name.localizedCaseInsensitiveCompare($1.device.name) == .orderedAscending
        }
    }

    static func outputDeviceCapabilities(
        for deviceID: AudioDeviceID
    ) throws -> AudioOutputDeviceCapabilities {
        guard let device = listDevices().first(where: { $0.id == deviceID }) else {
            throw AudioDeviceConfigurationError.property(
                deviceID: deviceID,
                operation: "resolving audio device",
                status: kAudioHardwareBadDeviceError
            )
        }
        let outputChannelCount = try readOutputChannelCount(deviceID)
        guard outputChannelCount > 0 else {
            throw AudioDeviceConfigurationError.deviceHasNoOutputChannels(deviceID)
        }

        var warnings: [String] = []
        let currentRate = optionalCapability(
            "nominal sample rate",
            warnings: &warnings
        ) { try readSampleRate(deviceID) }
        let rateRanges = optionalCapability(
            "available nominal sample rates",
            default: [],
            warnings: &warnings
        ) { try readAvailableSampleRates(deviceID) }
        let currentBuffer = optionalCapability(
            "buffer frame size",
            warnings: &warnings
        ) { try readBufferFrameSize(deviceID) }
        let bufferRange = optionalCapability(
            "buffer frame size range",
            warnings: &warnings
        ) { try readBufferFrameSizeRange(deviceID) }
        let streamIDs = optionalCapability(
            "output streams",
            default: [],
            warnings: &warnings
        ) { try readOutputStreamIDs(deviceID) }
        let streams = streamIDs.map { readOutputStreamCapabilities($0) }
        warnings.append(contentsOf: streams.flatMap(\.queryWarnings))

        return AudioOutputDeviceCapabilities(
            device: device,
            outputChannelCount: outputChannelCount,
            currentNominalSampleRate: currentRate,
            nominalSampleRateRanges: rateRanges,
            currentBufferFrameSize: currentBuffer,
            bufferFrameSizeRange: bufferRange,
            outputStreams: streams,
            processingFormat: processingFormat,
            queryWarnings: warnings
        )
    }

    static func outputDeviceCapabilities(
        uid: String
    ) throws -> AudioOutputDeviceCapabilities {
        guard let deviceID = findDevice(uid: uid) else {
            throw AudioDeviceConfigurationError.outputDeviceNotFound(uid: uid)
        }
        return try outputDeviceCapabilities(for: deviceID)
    }

    /// Read-only validation for a prospective UI route change. No device or
    /// pipeline state is changed until AudioPipeline starts the replacement.
    static func preflightRoute(
        _ request: AudioPipelineRouteRequest
    ) throws -> AudioPipelineRoutePreflight {
        guard request.sampleRate.isFinite, request.sampleRate > 0 else {
            throw AudioDeviceConfigurationError.invalidSampleRate(request.sampleRate)
        }
        guard request.bufferFrameSize > 0 else {
            throw AudioDeviceConfigurationError.invalidBufferFrameSize(request.bufferFrameSize)
        }
        guard let inputDeviceID = findDevice(name: request.inputDeviceConfigName) else {
            throw AudioDeviceConfigurationError.deviceNotFound(name: request.inputDeviceConfigName)
        }
        guard let outputDeviceID = findDevice(uid: request.outputDeviceUID) else {
            throw AudioDeviceConfigurationError.outputDeviceNotFound(uid: request.outputDeviceUID)
        }
        let capabilities = try outputDeviceCapabilities(for: outputDeviceID)
        try validateSampleRate(request.sampleRate, for: inputDeviceID)
        try validateSampleRate(request.sampleRate, for: outputDeviceID)

        let physicalDepths = capabilities.selectablePhysicalBitDepths(at: request.sampleRate)
        guard let outputFormatSelection = capabilities.outputFormatSelection(
            at: request.sampleRate,
            bitDepth: request.physicalOutputBitDepth
        ) else {
            throw AudioDeviceConfigurationError.unsupportedPhysicalOutputBitDepth(
                deviceID: outputDeviceID,
                requested: request.physicalOutputBitDepth,
                sampleRate: request.sampleRate,
                available: physicalDepths
            )
        }

        let inputName = listDevices().first { $0.id == inputDeviceID }?.name
            ?? request.inputDeviceConfigName
        let route = AudioPipelineDeviceRoute(
            inputDeviceID: inputDeviceID,
            outputDeviceID: outputDeviceID,
            inputDeviceName: inputName,
            outputDeviceName: capabilities.device.name,
            outputDeviceUID: capabilities.device.uid
        )
        return AudioPipelineRoutePreflight(
            request: request,
            deviceRoute: route,
            outputCapabilities: capabilities,
            processingFormat: processingFormat,
            runtimeOutputFormat: outputFormatSelection.runtimeOutputFormat
        )
    }
    /// Best-effort compatibility wrapper used by the spatial bridge code.
    /// New pipeline setup should use `configureIO`, which propagates failures.
    @discardableResult
    static func setDeviceSampleRate(_ deviceID: AudioDeviceID, sampleRate: Double) -> Bool {
        do {
            try validateSampleRate(sampleRate, for: deviceID)
            try applySampleRate(sampleRate, to: deviceID)
            return true
        } catch {
            printError("Failed to set sample rate to \(sampleRate) on device \(deviceID): \(error.localizedDescription)")
            return false
        }
    }

    /// Configures both endpoints before either AudioUnit starts. Buffer sizes are
    /// clamped to each driver's advertised range, then every write is read back.
    /// If the second endpoint fails, the first endpoint is restored as well.
    static func configureIO(
        inputDeviceID: AudioDeviceID,
        outputDeviceID: AudioDeviceID,
        sampleRate: Double,
        bufferFrameSize: UInt32,
        physicalOutputBitDepth: UInt32 = 32
    ) throws -> AudioIOConfiguration {
        guard sampleRate.isFinite, sampleRate > 0 else {
            throw AudioDeviceConfigurationError.invalidSampleRate(sampleRate)
        }
        guard bufferFrameSize > 0 else {
            throw AudioDeviceConfigurationError.invalidBufferFrameSize(bufferFrameSize)
        }

        // Preflight both devices before changing either one. This catches an
        // unsupported rate without leaving one endpoint partially reconfigured.
        let inputPlan = try makeConfigurationPlan(
            deviceID: inputDeviceID,
            sampleRate: sampleRate,
            bufferFrameSize: bufferFrameSize,
            physicalOutputBitDepth: inputDeviceID == outputDeviceID
                ? physicalOutputBitDepth
                : nil
        )
        if inputDeviceID == outputDeviceID {
            let configured = try applyConfigurationPlan(inputPlan)
            guard let runtimeOutputFormat = configured.runtimeOutputFormat else {
                restoreConfiguration(inputPlan)
                throw AudioDeviceConfigurationError.runtimeOutputFormatUnavailable(
                    deviceID: outputDeviceID,
                    details: "configuration produced no AUHAL client format"
                )
            }
            return AudioIOConfiguration(
                input: configured,
                output: configured,
                processingFormat: processingFormat,
                runtimeOutputFormat: runtimeOutputFormat
            )
        }
        let outputPlan = try makeConfigurationPlan(
            deviceID: outputDeviceID,
            sampleRate: sampleRate,
            bufferFrameSize: bufferFrameSize,
            physicalOutputBitDepth: physicalOutputBitDepth
        )

        let configuredInput = try applyConfigurationPlan(inputPlan)
        do {
            let configuredOutput = try applyConfigurationPlan(outputPlan)
            guard let runtimeOutputFormat = configuredOutput.runtimeOutputFormat else {
                restoreConfiguration(outputPlan)
                throw AudioDeviceConfigurationError.runtimeOutputFormatUnavailable(
                    deviceID: outputDeviceID,
                    details: "configuration produced no AUHAL client format"
                )
            }
            return AudioIOConfiguration(
                input: configuredInput,
                output: configuredOutput,
                processingFormat: processingFormat,
                runtimeOutputFormat: runtimeOutputFormat
            )
        } catch {
            restoreConfiguration(inputPlan)
            throw error
        }
    }

    static func getDeviceBufferFrameSize(_ deviceID: AudioDeviceID) -> UInt32? {
        try? readBufferFrameSize(deviceID)
    }

    static func getDeviceBufferFrameSizeRange(_ deviceID: AudioDeviceID) -> ClosedRange<UInt32>? {
        try? readBufferFrameSizeRange(deviceID)
    }

    static func getDeviceAvailableSampleRates(_ deviceID: AudioDeviceID) -> [ClosedRange<Double>] {
        (try? readAvailableSampleRates(deviceID)) ?? []
    }

    @discardableResult
    static func setDeviceBufferFrameSize(_ deviceID: AudioDeviceID, bufferFrameSize: UInt32) -> Bool {
        do {
            guard bufferFrameSize > 0 else {
                throw AudioDeviceConfigurationError.invalidBufferFrameSize(bufferFrameSize)
            }
            let range = try readBufferFrameSizeRange(deviceID)
            let target = min(max(bufferFrameSize, range.lowerBound), range.upperBound)
            try applyBufferFrameSize(target, to: deviceID)
            return true
        } catch {
            printError("Failed to set buffer size to \(bufferFrameSize) on device \(deviceID): \(error.localizedDescription)")
            return false
        }
    }

    static func getDeviceSampleRate(_ deviceID: AudioDeviceID) -> Double? {
        try? readSampleRate(deviceID)
    }

    /// Captures every hardware value a pipeline start may change. This method
    /// is read-only and is safe to call while the current pipeline is running.
    static func captureRuntimeState(
        for deviceID: AudioDeviceID
    ) throws -> AudioDeviceRuntimeState {
        let nominalSampleRate = try readSampleRate(deviceID)
        let sampleRateIsSettable = try isPropertySettable(
            deviceID,
            selector: kAudioDevicePropertyNominalSampleRate,
            name: "checking whether nominal sample rate is settable"
        )
        let bufferFrameSize = try readBufferFrameSize(deviceID)
        let bufferFrameSizeIsSettable = try isPropertySettable(
            deviceID,
            selector: kAudioDevicePropertyBufferFrameSize,
            name: "checking whether buffer frame size is settable"
        )
        let outputChannelCount = try readOutputChannelCount(deviceID)
        let streams: [AudioPhysicalStreamRuntimeState]
        if outputChannelCount > 0 {
            streams = try readOutputStreamIDs(deviceID).map { streamID in
                AudioPhysicalStreamRuntimeState(
                    streamID: streamID,
                    isSettable: try isPhysicalStreamFormatSettable(streamID),
                    format: try readPhysicalStreamFormat(streamID)
                )
            }
        } else {
            streams = []
        }
        return AudioDeviceRuntimeState(
            deviceID: deviceID,
            nominalSampleRate: nominalSampleRate,
            sampleRateIsSettable: sampleRateIsSettable,
            bufferFrameSize: bufferFrameSize,
            bufferFrameSizeIsSettable: bufferFrameSizeIsSettable,
            physicalOutputStreams: streams
        )
    }

    /// Restores a previously captured hardware state. Every property is
    /// attempted even if an earlier write fails, and all failures are reported
    /// together so rollback cannot silently leave a secondary endpoint altered.
    static func restoreRuntimeState(_ state: AudioDeviceRuntimeState) throws {
        var failures: [String] = []
        func attempt(_ label: String, _ operation: () throws -> Void) {
            do {
                try operation()
            } catch {
                failures.append("\(label): \(error.localizedDescription)")
            }
        }

        if state.sampleRateIsSettable {
            attempt("nominal sample rate") {
                try applySampleRate(state.nominalSampleRate, to: state.deviceID)
            }
        }
        for stream in state.physicalOutputStreams where stream.isSettable {
            attempt("physical format for stream \(stream.streamID)") {
                try writePhysicalStreamFormat(
                    stream.streamDescription,
                    streamID: stream.streamID,
                    waitForReadback: true
                )
            }
        }
        if state.bufferFrameSizeIsSettable {
            attempt("buffer frame size") {
                try applyBufferFrameSize(state.bufferFrameSize, to: state.deviceID)
            }
        }
        guard failures.isEmpty else {
            throw AudioDeviceRuntimeRestoreError(
                deviceID: state.deviceID,
                failures: failures
            )
        }
    }

    private struct DeviceConfigurationPlan {
        let deviceID: AudioDeviceID
        let requestedSampleRate: Double
        let requestedBufferFrameSize: UInt32
        let originalSampleRate: Double
        let originalBufferFrameSize: UInt32
        let sampleRateIsSettable: Bool
        let originalBufferFrameSizeIsSettable: Bool
        let physicalStreamPlans: [PhysicalStreamConfigurationPlan]
        let requestedRuntimeOutputFormat: AudioRuntimeOutputFormat?
    }

    private struct PhysicalStreamConfigurationPlan {
        let streamID: AudioStreamID
        let originalFormat: AudioStreamBasicDescription
        let targetFormat: AudioStreamBasicDescription
        let isSettable: Bool
        let requestedSampleRate: Double
        let requestedBitDepth: UInt32
    }

    private struct PhysicalOutputConfigurationPlan {
        let streamPlans: [PhysicalStreamConfigurationPlan]
        let runtimeOutputFormat: AudioRuntimeOutputFormat
    }

    private static let propertyChangeTimeout: TimeInterval = 1.0
    private static let propertyPollInterval: TimeInterval = 0.005

    private static func makeConfigurationPlan(
        deviceID: AudioDeviceID,
        sampleRate: Double,
        bufferFrameSize: UInt32,
        physicalOutputBitDepth: UInt32?
    ) throws -> DeviceConfigurationPlan {
        try validateSampleRate(sampleRate, for: deviceID)
        let originalSampleRate = try readSampleRate(deviceID)
        let originalBufferFrameSize = try readBufferFrameSize(deviceID)
        let sampleRateIsSettable = try isPropertySettable(
            deviceID,
            selector: kAudioDevicePropertyNominalSampleRate,
            name: "checking whether nominal sample rate is settable"
        )

        if !ratesMatch(originalSampleRate, sampleRate), !sampleRateIsSettable {
            throw AudioDeviceConfigurationError.propertyNotSettable(
                deviceID: deviceID,
                property: "sample rate",
                current: String(format: "%.0f Hz", originalSampleRate),
                requested: String(format: "%.0f Hz", sampleRate)
            )
        }

        let originalBufferFrameSizeIsSettable = try isPropertySettable(
            deviceID,
            selector: kAudioDevicePropertyBufferFrameSize,
            name: "checking whether buffer frame size is settable"
        )
        // Validate the current range before changing anything. It is queried
        // again after the rate change because some drivers expose a rate-specific
        // buffer range.
        if hasProperty(deviceID, selector: kAudioDevicePropertyBufferFrameSizeRange) {
            _ = try readBufferFrameSizeRange(deviceID)
        }
        let physicalStreamPlans: [PhysicalStreamConfigurationPlan]
        let requestedRuntimeOutputFormat: AudioRuntimeOutputFormat?
        if let physicalOutputBitDepth {
            let outputPlan = try makePhysicalStreamPlans(
                deviceID: deviceID,
                sampleRate: sampleRate,
                bitDepth: physicalOutputBitDepth
            )
            physicalStreamPlans = outputPlan.streamPlans
            requestedRuntimeOutputFormat = outputPlan.runtimeOutputFormat
        } else {
            physicalStreamPlans = []
            requestedRuntimeOutputFormat = nil
        }

        return DeviceConfigurationPlan(
            deviceID: deviceID,
            requestedSampleRate: sampleRate,
            requestedBufferFrameSize: bufferFrameSize,
            originalSampleRate: originalSampleRate,
            originalBufferFrameSize: originalBufferFrameSize,
            sampleRateIsSettable: sampleRateIsSettable,
            originalBufferFrameSizeIsSettable: originalBufferFrameSizeIsSettable,
            physicalStreamPlans: physicalStreamPlans,
            requestedRuntimeOutputFormat: requestedRuntimeOutputFormat
        )
    }

    private static func applyConfigurationPlan(_ plan: DeviceConfigurationPlan) throws -> AudioDeviceConfiguration {
        do {
            if plan.sampleRateIsSettable {
                try applySampleRate(plan.requestedSampleRate, to: plan.deviceID)
            }
            for streamPlan in plan.physicalStreamPlans {
                try applyPhysicalStreamFormat(streamPlan)
            }
            let currentBufferFrameSize = try readBufferFrameSize(plan.deviceID)
            let bufferFrameSizeIsSettable = try isPropertySettable(
                plan.deviceID,
                selector: kAudioDevicePropertyBufferFrameSize,
                name: "checking whether buffer frame size is settable"
            )
            let bufferRange: ClosedRange<UInt32>
            if hasProperty(plan.deviceID, selector: kAudioDevicePropertyBufferFrameSizeRange) {
                bufferRange = try readBufferFrameSizeRange(plan.deviceID)
            } else {
                bufferRange = currentBufferFrameSize...currentBufferFrameSize
            }
            if bufferFrameSizeIsSettable {
                let target = min(
                    max(plan.requestedBufferFrameSize, bufferRange.lowerBound),
                    bufferRange.upperBound
                )
                try applyBufferFrameSize(target, to: plan.deviceID)
            }
            let actualSampleRate = try readSampleRate(plan.deviceID)
            let actualBufferFrameSize = try readBufferFrameSize(plan.deviceID)
            let actualPhysicalFormats = try plan.physicalStreamPlans.map { streamPlan in
                return mapHardwareStreamFormat(
                    try readPhysicalStreamFormat(streamPlan.streamID),
                    streamID: streamPlan.streamID
                )
            }
            let actualRuntimeOutputFormat: AudioRuntimeOutputFormat?
            if plan.requestedRuntimeOutputFormat != nil {
                let runtimeFormats = try actualPhysicalFormats.map { physical -> AudioRuntimeOutputFormat in
                    guard let runtime = physical.runtimeOutputFormat(at: actualSampleRate) else {
                        throw AudioDeviceConfigurationError.runtimeOutputFormatUnavailable(
                            deviceID: plan.deviceID,
                            details: "stream \(physical.streamID) readback"
                        )
                    }
                    return runtime
                }
                guard let runtime = runtimeFormats.first,
                      runtimeFormats.dropFirst().allSatisfy({
                          runtime.hasSameSampleLayout(as: $0)
                      }) else {
                    throw AudioDeviceConfigurationError.runtimeOutputFormatUnavailable(
                        deviceID: plan.deviceID,
                        details: "physical readback streams use incompatible layouts"
                    )
                }
                actualRuntimeOutputFormat = runtime
            } else {
                actualRuntimeOutputFormat = nil
            }
            guard ratesMatch(actualSampleRate, plan.requestedSampleRate) else {
                throw AudioDeviceConfigurationError.changeTimedOut(
                    deviceID: plan.deviceID,
                    property: "sample rate",
                    requested: String(format: "%.0f Hz", plan.requestedSampleRate),
                    actual: String(format: "%.0f Hz", actualSampleRate)
                )
            }
            return AudioDeviceConfiguration(
                deviceID: plan.deviceID,
                requestedSampleRate: plan.requestedSampleRate,
                sampleRate: actualSampleRate,
                requestedBufferFrameSize: plan.requestedBufferFrameSize,
                bufferFrameSize: actualBufferFrameSize,
                bufferFrameSizeRange: bufferRange,
                physicalStreamFormats: actualPhysicalFormats,
                runtimeOutputFormat: actualRuntimeOutputFormat
            )
        } catch {
            restoreConfiguration(plan)
            throw error
        }
    }

    private static func restoreConfiguration(_ plan: DeviceConfigurationPlan) {
        // Best effort only: preserve the original error from pipeline setup.
        if plan.sampleRateIsSettable {
            do {
                try applySampleRate(plan.originalSampleRate, to: plan.deviceID)
            } catch {
                printError("Failed to restore sample rate on device \(plan.deviceID): \(error.localizedDescription)")
            }
        }
        for streamPlan in plan.physicalStreamPlans where streamPlan.isSettable {
            do {
                try writePhysicalStreamFormat(
                    streamPlan.originalFormat,
                    streamID: streamPlan.streamID,
                    waitForReadback: true
                )
            } catch {
                printError("Failed to restore physical format on stream \(streamPlan.streamID): \(error.localizedDescription)")
            }
        }
        if plan.originalBufferFrameSizeIsSettable {
            do {
                try applyBufferFrameSize(plan.originalBufferFrameSize, to: plan.deviceID)
            } catch {
                printError("Failed to restore buffer size on device \(plan.deviceID): \(error.localizedDescription)")
            }
        }
    }

    private static func validateSampleRate(_ sampleRate: Double, for deviceID: AudioDeviceID) throws {
        guard sampleRate.isFinite, sampleRate > 0 else {
            throw AudioDeviceConfigurationError.invalidSampleRate(sampleRate)
        }
        let available = try readAvailableSampleRates(deviceID)
        guard !available.isEmpty else { return }
        let supported = available.contains { range in
            sampleRate >= range.lowerBound - sampleRateTolerance(sampleRate)
                && sampleRate <= range.upperBound + sampleRateTolerance(sampleRate)
        }
        guard supported else {
            throw AudioDeviceConfigurationError.unsupportedSampleRate(
                deviceID: deviceID,
                requested: sampleRate,
                available: available
            )
        }
    }

    private static func applySampleRate(_ sampleRate: Double, to deviceID: AudioDeviceID) throws {
        let current = try readSampleRate(deviceID)
        guard !ratesMatch(current, sampleRate) else { return }
        let settable = try isPropertySettable(
            deviceID,
            selector: kAudioDevicePropertyNominalSampleRate,
            name: "checking whether nominal sample rate is settable"
        )
        guard settable else {
            throw AudioDeviceConfigurationError.propertyNotSettable(
                deviceID: deviceID,
                property: "sample rate",
                current: String(format: "%.0f Hz", current),
                requested: String(format: "%.0f Hz", sampleRate)
            )
        }

        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var rate = sampleRate
        let status = AudioObjectSetPropertyData(
            deviceID,
            &address,
            0,
            nil,
            UInt32(MemoryLayout<Float64>.size),
            &rate
        )
        guard status == noErr else {
            throw AudioDeviceConfigurationError.property(
                deviceID: deviceID,
                operation: "setting nominal sample rate to \(sampleRate)",
                status: status
            )
        }
        try waitForSampleRate(sampleRate, deviceID: deviceID)
    }

    private static func applyBufferFrameSize(_ bufferFrameSize: UInt32, to deviceID: AudioDeviceID) throws {
        let current = try readBufferFrameSize(deviceID)
        guard current != bufferFrameSize else { return }
        let settable = try isPropertySettable(
            deviceID,
            selector: kAudioDevicePropertyBufferFrameSize,
            name: "checking whether buffer frame size is settable"
        )
        guard settable else {
            throw AudioDeviceConfigurationError.propertyNotSettable(
                deviceID: deviceID,
                property: "buffer size",
                current: "\(current) frames",
                requested: "\(bufferFrameSize) frames"
            )
        }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyBufferFrameSize,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var frames = bufferFrameSize
        let status = AudioObjectSetPropertyData(
            deviceID,
            &address,
            0,
            nil,
            UInt32(MemoryLayout<UInt32>.size),
            &frames
        )
        guard status == noErr else {
            throw AudioDeviceConfigurationError.property(
                deviceID: deviceID,
                operation: "setting buffer frame size to \(bufferFrameSize)",
                status: status
            )
        }
        try waitForBufferFrameSize(bufferFrameSize, deviceID: deviceID)
    }

    private static func readSampleRate(_ deviceID: AudioDeviceID) throws -> Double {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var rate: Float64 = 0
        var dataSize = UInt32(MemoryLayout<Float64>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, &rate)
        guard status == noErr else {
            throw AudioDeviceConfigurationError.property(
                deviceID: deviceID,
                operation: "reading nominal sample rate",
                status: status
            )
        }
        return rate
    }

    private static func readAvailableSampleRates(_ deviceID: AudioDeviceID) throws -> [ClosedRange<Double>] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyAvailableNominalSampleRates,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(deviceID, &address) else { return [] }
        var dataSize: UInt32 = 0
        var status = AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &dataSize)
        guard status == noErr else {
            throw AudioDeviceConfigurationError.property(
                deviceID: deviceID,
                operation: "reading available sample-rate data size",
                status: status
            )
        }
        guard dataSize > 0 else { return [] }
        let count = Int(dataSize) / MemoryLayout<AudioValueRange>.stride
        guard count > 0 else { return [] }
        var ranges = [AudioValueRange](repeating: AudioValueRange(), count: count)
        status = ranges.withUnsafeMutableBytes { bytes in
            AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, bytes.baseAddress!)
        }
        guard status == noErr else {
            throw AudioDeviceConfigurationError.property(
                deviceID: deviceID,
                operation: "reading available sample rates",
                status: status
            )
        }
        return ranges.prefix(Int(dataSize) / MemoryLayout<AudioValueRange>.stride).compactMap { range in
            guard range.mMinimum.isFinite, range.mMaximum.isFinite,
                  range.mMinimum > 0, range.mMaximum >= range.mMinimum else { return nil }
            return range.mMinimum...range.mMaximum
        }
    }

    private static func readBufferFrameSize(_ deviceID: AudioDeviceID) throws -> UInt32 {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyBufferFrameSize,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var frames: UInt32 = 0
        var dataSize = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, &frames)
        guard status == noErr else {
            throw AudioDeviceConfigurationError.property(
                deviceID: deviceID,
                operation: "reading buffer frame size",
                status: status
            )
        }
        return frames
    }

    private static func readBufferFrameSizeRange(_ deviceID: AudioDeviceID) throws -> ClosedRange<UInt32> {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyBufferFrameSizeRange,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var range = AudioValueRange()
        var dataSize = UInt32(MemoryLayout<AudioValueRange>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, &range)
        guard status == noErr else {
            throw AudioDeviceConfigurationError.property(
                deviceID: deviceID,
                operation: "reading buffer frame size range",
                status: status
            )
        }
        let minimum = range.mMinimum.rounded(.up)
        let maximum = range.mMaximum.rounded(.down)
        guard minimum.isFinite, maximum.isFinite,
              minimum >= 1, maximum >= minimum,
              maximum <= Double(UInt32.max) else {
            throw AudioDeviceConfigurationError.invalidBufferFrameSizeRange(
                deviceID: deviceID,
                minimum: range.mMinimum,
                maximum: range.mMaximum
            )
        }
        return UInt32(minimum)...UInt32(maximum)
    }

    private static func readOutputChannelCount(_ deviceID: AudioDeviceID) throws -> UInt32 {
        try readChannelCount(deviceID, scope: kAudioObjectPropertyScopeOutput, label: "output")
    }

    private static func readInputChannelCount(_ deviceID: AudioDeviceID) throws -> UInt32 {
        try readChannelCount(deviceID, scope: kAudioObjectPropertyScopeInput, label: "input")
    }

    private static func readChannelCount(
        _ deviceID: AudioDeviceID,
        scope: AudioObjectPropertyScope,
        label: String
    ) throws -> UInt32 {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        var status = AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &dataSize)
        guard status == noErr else {
            throw AudioDeviceConfigurationError.property(
                deviceID: deviceID,
                operation: "reading \(label) stream configuration size",
                status: status
            )
        }
        guard dataSize >= UInt32(MemoryLayout<AudioBufferList>.size) else { return 0 }
        let storage = UnsafeMutableRawPointer.allocate(
            byteCount: Int(dataSize),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        storage.initializeMemory(as: UInt8.self, repeating: 0, count: Int(dataSize))
        defer { storage.deallocate() }
        status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, storage)
        guard status == noErr else {
            throw AudioDeviceConfigurationError.property(
                deviceID: deviceID,
                operation: "reading \(label) stream configuration",
                status: status
            )
        }
        let buffers = UnsafeMutableAudioBufferListPointer(
            storage.assumingMemoryBound(to: AudioBufferList.self)
        )
        return buffers.reduce(into: UInt32(0)) { total, buffer in
            total = total &+ buffer.mNumberChannels
        }
    }

    private static func readOutputStreamIDs(_ deviceID: AudioDeviceID) throws -> [AudioStreamID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        var status = AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &dataSize)
        guard status == noErr else {
            throw AudioDeviceConfigurationError.property(
                deviceID: deviceID,
                operation: "reading output-stream list size",
                status: status
            )
        }
        let count = Int(dataSize) / MemoryLayout<AudioStreamID>.stride
        guard count > 0 else { return [] }
        var streams = [AudioStreamID](repeating: 0, count: count)
        status = streams.withUnsafeMutableBytes { bytes in
            AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, bytes.baseAddress!)
        }
        guard status == noErr else {
            throw AudioDeviceConfigurationError.property(
                deviceID: deviceID,
                operation: "reading output streams",
                status: status
            )
        }
        return Array(streams.prefix(Int(dataSize) / MemoryLayout<AudioStreamID>.stride))
    }

    private static func readOutputStreamCapabilities(
        _ streamID: AudioStreamID
    ) -> AudioOutputStreamCapabilities {
        var warnings: [String] = []
        let isSettable = optionalCapability(
            "physical-format mutability for stream \(streamID)",
            default: false,
            warnings: &warnings
        ) { try isPhysicalStreamFormatSettable(streamID) }
        let current = optionalCapability(
            "current physical format for stream \(streamID)",
            warnings: &warnings
        ) {
            mapHardwareStreamFormat(
                try readPhysicalStreamFormat(streamID),
                streamID: streamID
            )
        }
        let available: [AudioHardwareStreamFormat] = optionalCapability(
            "available physical formats for stream \(streamID)",
            default: [AudioHardwareStreamFormat](),
            warnings: &warnings
        ) { () throws -> [AudioHardwareStreamFormat] in
            try readAvailablePhysicalStreamFormats(streamID).compactMap { description in
                guard let range = validSampleRateRange(description.mSampleRateRange) else {
                    return nil
                }
                return mapHardwareStreamFormat(
                    description.mFormat,
                    streamID: streamID,
                    sampleRateRange: range
                )
            }
        }
        return AudioOutputStreamCapabilities(
            streamID: streamID,
            physicalFormatIsSettable: isSettable,
            currentPhysicalFormat: current,
            availablePhysicalFormats: available,
            queryWarnings: warnings
        )
    }

    private static func readPhysicalStreamFormat(
        _ streamID: AudioStreamID
    ) throws -> AudioStreamBasicDescription {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioStreamPropertyPhysicalFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var format = AudioStreamBasicDescription()
        var dataSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let status = AudioObjectGetPropertyData(streamID, &address, 0, nil, &dataSize, &format)
        guard status == noErr else {
            throw AudioDeviceConfigurationError.property(
                deviceID: streamID,
                operation: "reading physical format for stream \(streamID)",
                status: status
            )
        }
        return format
    }

    private static func readAvailablePhysicalStreamFormats(
        _ streamID: AudioStreamID
    ) throws -> [AudioStreamRangedDescription] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioStreamPropertyAvailablePhysicalFormats,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(streamID, &address) else { return [] }
        var dataSize: UInt32 = 0
        var status = AudioObjectGetPropertyDataSize(streamID, &address, 0, nil, &dataSize)
        guard status == noErr else {
            throw AudioDeviceConfigurationError.property(
                deviceID: streamID,
                operation: "reading available physical-format data size for stream \(streamID)",
                status: status
            )
        }
        let count = Int(dataSize) / MemoryLayout<AudioStreamRangedDescription>.stride
        guard count > 0 else { return [] }
        var descriptions = [AudioStreamRangedDescription](
            repeating: AudioStreamRangedDescription(),
            count: count
        )
        status = descriptions.withUnsafeMutableBytes { bytes in
            AudioObjectGetPropertyData(streamID, &address, 0, nil, &dataSize, bytes.baseAddress!)
        }
        guard status == noErr else {
            throw AudioDeviceConfigurationError.property(
                deviceID: streamID,
                operation: "reading available physical formats for stream \(streamID)",
                status: status
            )
        }
        return Array(
            descriptions.prefix(Int(dataSize) / MemoryLayout<AudioStreamRangedDescription>.stride)
        )
    }

    private static func isPhysicalStreamFormatSettable(
        _ streamID: AudioStreamID
    ) throws -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioStreamPropertyPhysicalFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var settable: DarwinBoolean = false
        let status = AudioObjectIsPropertySettable(streamID, &address, &settable)
        guard status == noErr else {
            throw AudioDeviceConfigurationError.property(
                deviceID: streamID,
                operation: "checking whether physical format is settable for stream \(streamID)",
                status: status
            )
        }
        return settable.boolValue
    }

    private static func makePhysicalStreamPlans(
        deviceID: AudioDeviceID,
        sampleRate: Double,
        bitDepth: UInt32
    ) throws -> PhysicalOutputConfigurationPlan {
        let streamIDs = try readOutputStreamIDs(deviceID)
        guard !streamIDs.isEmpty else {
            throw AudioDeviceConfigurationError.unsupportedPhysicalOutputBitDepth(
                deviceID: deviceID,
                requested: bitDepth,
                sampleRate: sampleRate,
                available: []
            )
        }
        let streamPlans = try streamIDs.map { streamID in
            let current = try readPhysicalStreamFormat(streamID)
            let isSettable = try isPhysicalStreamFormatSettable(streamID)
            if !isSettable {
                let physical = mapHardwareStreamFormat(current, streamID: streamID)
                guard current.mBitsPerChannel == bitDepth,
                      physical.runtimeOutputFormat(at: sampleRate) != nil else {
                    throw AudioDeviceConfigurationError.physicalFormatNotSettable(
                        streamID: streamID,
                        requestedBitDepth: bitDepth
                    )
                }
                // The nominal-rate property owns rate changes for a
                // driver-managed stream. Do not manufacture an ASBD write from
                // the old exact rate; verify the resulting depth after the
                // nominal-rate transaction instead.
                return PhysicalStreamConfigurationPlan(
                    streamID: streamID,
                    originalFormat: current,
                    targetFormat: current,
                    isSettable: false,
                    requestedSampleRate: sampleRate,
                    requestedBitDepth: bitDepth
                )
            }
            let descriptions = try readAvailablePhysicalStreamFormats(streamID)
            guard var target = preferredPhysicalFormat(
                descriptions,
                streamID: streamID,
                current: current,
                sampleRate: sampleRate,
                bitDepth: bitDepth
            ) else {
                throw AudioDeviceConfigurationError.physicalFormatUnavailable(
                    streamID: streamID,
                    requestedBitDepth: bitDepth,
                    sampleRate: sampleRate
                )
            }
            target.mSampleRate = sampleRate
            return PhysicalStreamConfigurationPlan(
                streamID: streamID,
                originalFormat: current,
                targetFormat: target,
                isSettable: true,
                requestedSampleRate: sampleRate,
                requestedBitDepth: bitDepth
            )
        }
        let runtimeFormats = try streamPlans.map { streamPlan -> AudioRuntimeOutputFormat in
            let physical = mapHardwareStreamFormat(
                streamPlan.targetFormat,
                streamID: streamPlan.streamID
            )
            guard let runtime = physical.runtimeOutputFormat(at: sampleRate) else {
                throw AudioDeviceConfigurationError.runtimeOutputFormatUnavailable(
                    deviceID: deviceID,
                    details: "stream \(streamPlan.streamID), \(bitDepth)-bit target"
                )
            }
            return runtime
        }
        guard let runtimeOutputFormat = runtimeFormats.first,
              runtimeFormats.dropFirst().allSatisfy({
                  runtimeOutputFormat.hasSameSampleLayout(as: $0)
              }) else {
            throw AudioDeviceConfigurationError.runtimeOutputFormatUnavailable(
                deviceID: deviceID,
                details: "output streams require incompatible client layouts"
            )
        }
        return PhysicalOutputConfigurationPlan(
            streamPlans: streamPlans,
            runtimeOutputFormat: runtimeOutputFormat
        )
    }

    private static func preferredPhysicalFormat(
        _ descriptions: [AudioStreamRangedDescription],
        streamID: AudioStreamID,
        current: AudioStreamBasicDescription,
        sampleRate: Double,
        bitDepth: UInt32
    ) -> AudioStreamBasicDescription? {
        let candidates = descriptions.filter { description in
            let format = description.mFormat
            return format.mFormatID == kAudioFormatLinearPCM
                && format.mBitsPerChannel == bitDepth
                && rateRange(description.mSampleRateRange, contains: sampleRate)
                && mapHardwareStreamFormat(
                    format,
                    streamID: streamID,
                    sampleRateRange: sampleRate...sampleRate
                ).runtimeOutputFormat(at: sampleRate) != nil
        }
        return candidates.max { lhs, rhs in
            physicalFormatPreferenceScore(lhs.mFormat, current: current)
                < physicalFormatPreferenceScore(rhs.mFormat, current: current)
        }?.mFormat
    }

    private static func physicalFormatPreferenceScore(
        _ candidate: AudioStreamBasicDescription,
        current: AudioStreamBasicDescription
    ) -> Int {
        var score = 0
        if candidate.mFormatID == current.mFormatID { score += 32 }
        if candidate.mChannelsPerFrame == current.mChannelsPerFrame { score += 16 }
        if isInterleaved(candidate) == isInterleaved(current) { score += 8 }
        if containerBitDepth(candidate) == containerBitDepth(current) { score += 4 }
        if isMixable(candidate) == isMixable(current) { score += 2 }
        if sampleEncoding(candidate) == sampleEncoding(current) { score += 1 }
        return score
    }

    private static func applyPhysicalStreamFormat(
        _ plan: PhysicalStreamConfigurationPlan
    ) throws {
        let current = try readPhysicalStreamFormat(plan.streamID)
        if !plan.isSettable {
            guard current.mFormatID == kAudioFormatLinearPCM,
                  current.mBitsPerChannel == plan.requestedBitDepth else {
                throw AudioDeviceConfigurationError.physicalFormatUnavailable(
                    streamID: plan.streamID,
                    requestedBitDepth: plan.requestedBitDepth,
                    sampleRate: plan.requestedSampleRate
                )
            }
            return
        }
        guard !physicalFormatsMatch(current, plan.targetFormat) else { return }
        try writePhysicalStreamFormat(
            plan.targetFormat,
            streamID: plan.streamID,
            waitForReadback: true
        )
    }

    private static func writePhysicalStreamFormat(
        _ requestedFormat: AudioStreamBasicDescription,
        streamID: AudioStreamID,
        waitForReadback: Bool
    ) throws {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioStreamPropertyPhysicalFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var format = requestedFormat
        let status = AudioObjectSetPropertyData(
            streamID,
            &address,
            0,
            nil,
            UInt32(MemoryLayout<AudioStreamBasicDescription>.size),
            &format
        )
        guard status == noErr else {
            throw AudioDeviceConfigurationError.property(
                deviceID: streamID,
                operation: "setting physical stream format to \(format.mBitsPerChannel)-bit at \(format.mSampleRate) Hz",
                status: status
            )
        }
        guard waitForReadback else { return }
        let deadline = ProcessInfo.processInfo.systemUptime + propertyChangeTimeout
        var actual = try readPhysicalStreamFormat(streamID)
        while !physicalFormatsMatch(actual, requestedFormat),
              ProcessInfo.processInfo.systemUptime < deadline {
            Thread.sleep(forTimeInterval: propertyPollInterval)
            actual = try readPhysicalStreamFormat(streamID)
        }
        guard physicalFormatsMatch(actual, requestedFormat) else {
            throw AudioDeviceConfigurationError.changeTimedOut(
                deviceID: streamID,
                property: "physical stream format",
                requested: "\(requestedFormat.mBitsPerChannel)-bit @ \(String(format: "%.0f", requestedFormat.mSampleRate)) Hz",
                actual: "\(actual.mBitsPerChannel)-bit @ \(String(format: "%.0f", actual.mSampleRate)) Hz"
            )
        }
    }

    private static func mapHardwareStreamFormat(
        _ format: AudioStreamBasicDescription,
        streamID: AudioStreamID,
        sampleRateRange: ClosedRange<Double>? = nil
    ) -> AudioHardwareStreamFormat {
        let rate = max(0, format.mSampleRate)
        return AudioHardwareStreamFormat(
            streamID: streamID,
            formatID: format.mFormatID,
            encoding: sampleEncoding(format),
            sampleRateRange: sampleRateRange ?? (rate...rate),
            bitDepth: format.mBitsPerChannel,
            containerBitDepth: containerBitDepth(format),
            channelCount: format.mChannelsPerFrame,
            isInterleaved: isInterleaved(format),
            isMixable: isMixable(format),
            formatFlags: format.mFormatFlags,
            bytesPerPacket: format.mBytesPerPacket,
            framesPerPacket: format.mFramesPerPacket,
            bytesPerFrame: format.mBytesPerFrame
        )
    }

    private static func containerBitDepth(
        _ format: AudioStreamBasicDescription
    ) -> UInt32 {
        let channels = max(1, format.mChannelsPerFrame)
        let bytesPerChannel = isInterleaved(format)
            ? format.mBytesPerFrame / channels
            : format.mBytesPerFrame
        return bytesPerChannel &* 8
    }

    private static func sampleEncoding(
        _ format: AudioStreamBasicDescription
    ) -> AudioSampleEncoding {
        guard format.mFormatID == kAudioFormatLinearPCM else {
            return .other(formatID: format.mFormatID)
        }
        if format.mFormatFlags & kAudioFormatFlagIsFloat != 0 { return .floatPCM }
        if format.mFormatFlags & kAudioFormatFlagIsSignedInteger != 0 {
            return .signedIntegerPCM
        }
        return .unsignedIntegerPCM
    }

    private static func isInterleaved(_ format: AudioStreamBasicDescription) -> Bool {
        format.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0
    }

    private static func isMixable(_ format: AudioStreamBasicDescription) -> Bool {
        format.mFormatFlags & kAudioFormatFlagIsNonMixable == 0
    }

    private static func physicalFormatsMatch(
        _ lhs: AudioStreamBasicDescription,
        _ rhs: AudioStreamBasicDescription
    ) -> Bool {
        ratesMatch(lhs.mSampleRate, rhs.mSampleRate)
            && lhs.mFormatID == rhs.mFormatID
            && lhs.mFormatFlags == rhs.mFormatFlags
            && lhs.mBytesPerPacket == rhs.mBytesPerPacket
            && lhs.mFramesPerPacket == rhs.mFramesPerPacket
            && lhs.mBytesPerFrame == rhs.mBytesPerFrame
            && lhs.mChannelsPerFrame == rhs.mChannelsPerFrame
            && lhs.mBitsPerChannel == rhs.mBitsPerChannel
    }

    private static func rateRange(_ range: AudioValueRange, contains rate: Double) -> Bool {
        rate >= range.mMinimum - sampleRateTolerance(rate)
            && rate <= range.mMaximum + sampleRateTolerance(rate)
    }

    private static func validSampleRateRange(
        _ range: AudioValueRange
    ) -> ClosedRange<Double>? {
        guard range.mMinimum.isFinite, range.mMaximum.isFinite,
              range.mMinimum > 0, range.mMaximum >= range.mMinimum else { return nil }
        return range.mMinimum...range.mMaximum
    }

    private static func optionalCapability<T>(
        _ label: String,
        warnings: inout [String],
        _ body: () throws -> T
    ) -> T? {
        do {
            return try body()
        } catch {
            warnings.append("Could not query \(label): \(error.localizedDescription)")
            return nil
        }
    }

    private static func optionalCapability<T>(
        _ label: String,
        default defaultValue: T,
        warnings: inout [String],
        _ body: () throws -> T
    ) -> T {
        optionalCapability(label, warnings: &warnings, body) ?? defaultValue
    }

    private static func isPropertySettable(
        _ deviceID: AudioDeviceID,
        selector: AudioObjectPropertySelector,
        name: String
    ) throws -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var settable: DarwinBoolean = false
        let status = AudioObjectIsPropertySettable(deviceID, &address, &settable)
        guard status == noErr else {
            throw AudioDeviceConfigurationError.property(
                deviceID: deviceID,
                operation: name,
                status: status
            )
        }
        return settable.boolValue
    }

    private static func hasProperty(
        _ deviceID: AudioDeviceID,
        selector: AudioObjectPropertySelector
    ) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        return AudioObjectHasProperty(deviceID, &address)
    }

    private static func waitForSampleRate(_ target: Double, deviceID: AudioDeviceID) throws {
        let deadline = ProcessInfo.processInfo.systemUptime + propertyChangeTimeout
        var actual = try readSampleRate(deviceID)
        while !ratesMatch(actual, target), ProcessInfo.processInfo.systemUptime < deadline {
            Thread.sleep(forTimeInterval: propertyPollInterval)
            actual = try readSampleRate(deviceID)
        }
        guard ratesMatch(actual, target) else {
            throw AudioDeviceConfigurationError.changeTimedOut(
                deviceID: deviceID,
                property: "sample rate",
                requested: String(format: "%.0f Hz", target),
                actual: String(format: "%.0f Hz", actual)
            )
        }
    }

    private static func waitForBufferFrameSize(_ target: UInt32, deviceID: AudioDeviceID) throws {
        let deadline = ProcessInfo.processInfo.systemUptime + propertyChangeTimeout
        var actual = try readBufferFrameSize(deviceID)
        while actual != target, ProcessInfo.processInfo.systemUptime < deadline {
            Thread.sleep(forTimeInterval: propertyPollInterval)
            actual = try readBufferFrameSize(deviceID)
        }
        guard actual == target else {
            throw AudioDeviceConfigurationError.changeTimedOut(
                deviceID: deviceID,
                property: "buffer size",
                requested: "\(target) frames",
                actual: "\(actual) frames"
            )
        }
    }

    private static func sampleRateTolerance(_ rate: Double) -> Double {
        max(0.5, abs(rate) * 1e-8)
    }

    private static func ratesMatch(_ lhs: Double, _ rhs: Double) -> Bool {
        abs(lhs - rhs) <= max(sampleRateTolerance(lhs), sampleRateTolerance(rhs))
    }
    static func findDeviceUID(name: String) -> String? {
        let lowered = name.lowercased()
        let devices = listDevices()
        return devices.first { $0.name.lowercased().contains(lowered) }?.uid
    }
    static func createAggregateDevice(inputUID: String, outputUID: String, masterUID: String) -> AudioDeviceID? {
        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey: "audiofx-bridge",
            kAudioAggregateDeviceUIDKey: "com.anjunamw.audiofx.aggregate",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [
                [kAudioSubDeviceUIDKey: inputUID, kAudioSubDeviceDriftCompensationKey: 1],
                [kAudioSubDeviceUIDKey: outputUID]
            ],
            kAudioAggregateDeviceMasterSubDeviceKey: masterUID
        ]
        var aggregateID: AudioDeviceID = 0
        let status = AudioHardwareCreateAggregateDevice(description as CFDictionary, &aggregateID)
        guard status == noErr else {
            printError("Failed to create aggregate device: OSStatus \(status)")
            return nil
        }
        CFRunLoopRunInMode(.defaultMode, 0.1, false)
        return aggregateID
    }
    // MARK: - Spatial audio configuration
    // Creates an aggregate device that wraps BlackHole and presents itself to
    // Apple Music / CoreAudio with as much "high-quality headphone" metadata as
    // a userspace process can set: binaural channel layout, explicit stereo
    // channel labels, mirrored sample rate from the real output DAC, and a
    // nominal name that downstream apps surface instead of "BlackHole 2ch".
    static func createSpatialBridgeDevice(blackholeUID: String) -> AudioDeviceID? {
        // Destroy any stale bridge left over from a previous run so the create
        // call is idempotent across daemon restarts.
        let staleUID = "com.anjunamw.audiofx.spatial-bridge" as CFString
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
            kAudioAggregateDeviceUIDKey: "com.anjunamw.audiofx.spatial-bridge",
            kAudioAggregateDeviceIsPrivateKey: 0,
            kAudioAggregateDeviceIsStackedKey: 0,
            kAudioAggregateDeviceSubDeviceListKey: [
                [
                    kAudioSubDeviceUIDKey: blackholeUID,
                    kAudioSubDeviceDriftCompensationKey: 0,
                ],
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
    private static func fourCharTransport(_ code: UInt32) -> String {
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
        let candidates = exactMatches.isEmpty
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

    private static func readDefaultInputDevice() throws -> AudioDeviceID {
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

    private static func readDefaultOutputDevice() throws -> AudioDeviceID {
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
    private static func getDeviceName(_ deviceID: AudioDeviceID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        return getCFStringProperty(deviceID, address: &address)
    }
    private static func getDeviceUID(_ deviceID: AudioDeviceID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        return getCFStringProperty(deviceID, address: &address)
    }
    private static func getCFStringProperty(_ deviceID: AudioDeviceID, address: inout AudioObjectPropertyAddress) -> String? {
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
        let usesNativeCapture = AudioFXCaptureInput.isSystemAudio(
            config.device.inputDevice
        )
        var defAddr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var defSize = UInt32(MemoryLayout<AudioDeviceID>.size)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &defAddr, 0, nil, &defSize, &savedOutputDeviceID)
        if isVerbose {
            let savedName = DeviceManager.listDevices().first { $0.id == savedOutputDeviceID }?.name ?? "unknown"
            print("[watcher] Saved current output device: \(savedName) (ID: \(savedOutputDeviceID))")
        }
        guard let bhID = DeviceManager.findDevice(name: config.device.inputDevice) else { return }
        guard let loxID = DeviceManager.findDevice(name: config.device.outputDevice) else { return }
        if usesNativeCapture {
            let newPipeline = AudioPipeline(config: config, verbose: isVerbose)
            do {
                try newPipeline.start()
                pipeline = newPipeline
                isActive = true
                print(
                    "[watcher] Native System Audio pipeline started; direct output route preserved"
                )
            } catch {
                printError(
                    "[watcher] Failed to start native System Audio pipeline: \(error.localizedDescription)"
                )
            }
            return
        }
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
           let bridgeID = DeviceManager.createSpatialBridgeDevice(blackholeUID: bhUID) {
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
        if AudioFXCaptureInput.isSystemAudio(config.device.inputDevice) {
            savedOutputDeviceID = 0
        } else if savedOutputDeviceID != 0 {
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

private func printError(_ message: String) {
    var stderr = FileHandle.standardError
    print(message, to: &stderr)
}
extension FileHandle: @retroactive TextOutputStream {
    public func write(_ string: String) {
        guard let data = string.data(using: .utf8) else { return }
        self.write(data)
    }
}
