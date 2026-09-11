import CoreAudio
import Foundation

extension DeviceManager {
    static let propertyChangeTimeout: TimeInterval = 1.0
    static let propertyPollInterval: TimeInterval = 0.005

    static func makeConfigurationPlan(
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

    static func applyConfigurationPlan(_ plan: DeviceConfigurationPlan) throws -> AudioDeviceConfiguration {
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
                    })
                else {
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

    static func restoreConfiguration(_ plan: DeviceConfigurationPlan) {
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

    static func validateSampleRate(_ sampleRate: Double, for deviceID: AudioDeviceID) throws {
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

    static func applySampleRate(_ sampleRate: Double, to deviceID: AudioDeviceID) throws {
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

    static func applyBufferFrameSize(_ bufferFrameSize: UInt32, to deviceID: AudioDeviceID) throws {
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

    static func readSampleRate(_ deviceID: AudioDeviceID) throws -> Double {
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

    static func readAvailableSampleRates(_ deviceID: AudioDeviceID) throws -> [ClosedRange<Double>] {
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
                range.mMinimum > 0, range.mMaximum >= range.mMinimum
            else { return nil }
            return range.mMinimum...range.mMaximum
        }
    }

    static func readBufferFrameSize(_ deviceID: AudioDeviceID) throws -> UInt32 {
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

    static func readBufferFrameSizeRange(_ deviceID: AudioDeviceID) throws -> ClosedRange<UInt32> {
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
            maximum <= Double(UInt32.max)
        else {
            throw AudioDeviceConfigurationError.invalidBufferFrameSizeRange(
                deviceID: deviceID,
                minimum: range.mMinimum,
                maximum: range.mMaximum
            )
        }
        return UInt32(minimum)...UInt32(maximum)
    }

    static func readOutputChannelCount(_ deviceID: AudioDeviceID) throws -> UInt32 {
        try readChannelCount(deviceID, scope: kAudioObjectPropertyScopeOutput, label: "output")
    }

    static func readInputChannelCount(_ deviceID: AudioDeviceID) throws -> UInt32 {
        try readChannelCount(deviceID, scope: kAudioObjectPropertyScopeInput, label: "input")
    }

    static func readChannelCount(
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

}
