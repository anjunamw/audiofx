import CoreAudio
import Foundation

extension DeviceManager {
    static func readOutputStreamIDs(_ deviceID: AudioDeviceID) throws -> [AudioStreamID] {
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

    static func readOutputStreamCapabilities(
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

    static func readPhysicalStreamFormat(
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

    static func readAvailablePhysicalStreamFormats(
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

    static func isPhysicalStreamFormatSettable(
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

    static func makePhysicalStreamPlans(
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
                    physical.runtimeOutputFormat(at: sampleRate) != nil
                else {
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
            guard
                var target = preferredPhysicalFormat(
                    descriptions,
                    streamID: streamID,
                    current: current,
                    sampleRate: sampleRate,
                    bitDepth: bitDepth
                )
            else {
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
            })
        else {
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

    static func preferredPhysicalFormat(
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

    static func physicalFormatPreferenceScore(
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

    static func applyPhysicalStreamFormat(
        _ plan: PhysicalStreamConfigurationPlan
    ) throws {
        let current = try readPhysicalStreamFormat(plan.streamID)
        if !plan.isSettable {
            guard current.mFormatID == kAudioFormatLinearPCM,
                current.mBitsPerChannel == plan.requestedBitDepth
            else {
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

    static func writePhysicalStreamFormat(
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
            ProcessInfo.processInfo.systemUptime < deadline
        {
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

    static func mapHardwareStreamFormat(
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

    static func containerBitDepth(
        _ format: AudioStreamBasicDescription
    ) -> UInt32 {
        let channels = max(1, format.mChannelsPerFrame)
        let bytesPerChannel =
            isInterleaved(format)
            ? format.mBytesPerFrame / channels
            : format.mBytesPerFrame
        return bytesPerChannel &* 8
    }

    static func sampleEncoding(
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

    static func isInterleaved(_ format: AudioStreamBasicDescription) -> Bool {
        format.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0
    }

    static func isMixable(_ format: AudioStreamBasicDescription) -> Bool {
        format.mFormatFlags & kAudioFormatFlagIsNonMixable == 0
    }

    static func physicalFormatsMatch(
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

    static func rateRange(_ range: AudioValueRange, contains rate: Double) -> Bool {
        rate >= range.mMinimum - sampleRateTolerance(rate)
            && rate <= range.mMaximum + sampleRateTolerance(rate)
    }

    static func validSampleRateRange(
        _ range: AudioValueRange
    ) -> ClosedRange<Double>? {
        guard range.mMinimum.isFinite, range.mMaximum.isFinite,
            range.mMinimum > 0, range.mMaximum >= range.mMinimum
        else { return nil }
        return range.mMinimum...range.mMaximum
    }

    static func optionalCapability<T>(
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

    static func optionalCapability<T>(
        _ label: String,
        default defaultValue: T,
        warnings: inout [String],
        _ body: () throws -> T
    ) -> T {
        optionalCapability(label, warnings: &warnings, body) ?? defaultValue
    }

    static func isPropertySettable(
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

    static func hasProperty(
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

    static func waitForSampleRate(_ target: Double, deviceID: AudioDeviceID) throws {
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

    static func waitForBufferFrameSize(_ target: UInt32, deviceID: AudioDeviceID) throws {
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

    static func sampleRateTolerance(_ rate: Double) -> Double {
        max(0.5, abs(rate) * 1e-8)
    }

    static func ratesMatch(_ lhs: Double, _ rhs: Double) -> Bool {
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
            kAudioAggregateDeviceUIDKey: "com.marshall.audiofx.aggregate",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [
                [kAudioSubDeviceUIDKey: inputUID, kAudioSubDeviceDriftCompensationKey: 1],
                [kAudioSubDeviceUIDKey: outputUID],
            ],
            kAudioAggregateDeviceMasterSubDeviceKey: masterUID,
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
}
