import CoreAudio
import Foundation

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
        guard
            let outputFormatSelection = capabilities.outputFormatSelection(
                at: request.sampleRate,
                bitDepth: request.physicalOutputBitDepth
            )
        else {
            throw AudioDeviceConfigurationError.unsupportedPhysicalOutputBitDepth(
                deviceID: outputDeviceID,
                requested: request.physicalOutputBitDepth,
                sampleRate: request.sampleRate,
                available: physicalDepths
            )
        }

        let inputName =
            listDevices().first { $0.id == inputDeviceID }?.name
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

    struct DeviceConfigurationPlan {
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

    struct PhysicalStreamConfigurationPlan {
        let streamID: AudioStreamID
        let originalFormat: AudioStreamBasicDescription
        let targetFormat: AudioStreamBasicDescription
        let isSettable: Bool
        let requestedSampleRate: Double
        let requestedBitDepth: UInt32
    }

    struct PhysicalOutputConfigurationPlan {
        let streamPlans: [PhysicalStreamConfigurationPlan]
        let runtimeOutputFormat: AudioRuntimeOutputFormat
    }

}
