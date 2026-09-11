import AVFAudio
import AudioToolbox
import CoreAudio
import Foundation

extension AudioPipeline {
    // MARK: - Private: Device configuration
    func configureDevices() throws {
        let availableDevices = DeviceManager.listDevices()
        let inputDeviceID: AudioDeviceID
        let outputDeviceID: AudioDeviceID
        let resolvedRoute: AudioPipelineDeviceRoute
        if let route = deviceRouteOverride {
            guard let input = availableDevices.first(where: { $0.id == route.inputDeviceID }) else {
                throw PipelineError.deviceNotFound(route.inputDeviceName)
            }
            guard
                let output = availableDevices.first(where: {
                    $0.id == route.outputDeviceID && $0.uid == route.outputDeviceUID
                })
            else {
                throw PipelineError.deviceNotFound(route.outputDeviceName)
            }
            inputDeviceID = input.id
            outputDeviceID = output.id
            resolvedRoute = AudioPipelineDeviceRoute(
                inputDeviceID: input.id,
                outputDeviceID: output.id,
                inputDeviceName: input.name,
                outputDeviceName: output.name,
                outputDeviceUID: output.uid
            )
        } else {
            guard
                let input = availableDevices.first(where: {
                    $0.name.localizedCaseInsensitiveContains(config.device.inputDevice)
                })
            else {
                printAvailableDevices()
                throw PipelineError.deviceNotFound(config.device.inputDevice)
            }
            guard
                let output = availableDevices.first(where: {
                    $0.name.localizedCaseInsensitiveContains(config.device.outputDevice)
                })
            else {
                printAvailableDevices()
                throw PipelineError.deviceNotFound(config.device.outputDevice)
            }
            inputDeviceID = input.id
            outputDeviceID = output.id
            resolvedRoute = AudioPipelineDeviceRoute(
                inputDeviceID: input.id,
                outputDeviceID: output.id,
                inputDeviceName: input.name,
                outputDeviceName: output.name,
                outputDeviceUID: output.uid
            )
        }
        let io = try DeviceManager.configureIO(
            inputDeviceID: inputDeviceID,
            outputDeviceID: outputDeviceID,
            sampleRate: config.device.sampleRate,
            bufferFrameSize: config.device.bufferSize,
            physicalOutputBitDepth: config.device.bitDepth
        )
        ioConfiguration = io
        activeDeviceRoute = resolvedRoute
        effectiveInputBufferFrames = io.input.bufferFrameSize
        effectiveOutputBufferFrames = io.output.bufferFrameSize
        maximumInputSliceFrames = io.input.bufferFrameSizeRange.upperBound
        maximumOutputSliceFrames = io.output.bufferFrameSizeRange.upperBound

        if isVerbose || enableMonitor {
            print("[audiofx] Input:  \(config.device.inputDevice) (ID: \(inputDeviceID), rate: \(io.input.sampleRate), buffer: \(io.input.bufferFrameSize) frames)")
            let physicalDepths = io.output.physicalStreamFormats.map(\.bitDepth)
            let depthText =
                physicalDepths.isEmpty
                ? "driver-managed"
                : physicalDepths.map { "\($0)-bit" }.joined(separator: ", ")
            print(
                "[audiofx] Output: \(config.device.outputDevice) (ID: \(outputDeviceID), rate: \(io.output.sampleRate), buffer: \(io.output.bufferFrameSize) frames, physical: \(depthText), HAL client: \(io.runtimeOutputFormat.summary), DSP: Float32 planar)"
            )
        }
        for (label, endpoint) in [("input", io.input), ("output", io.output)] where endpoint.bufferFrameSizeWasClamped {
            print(
                "[audiofx] Buffer request for \(label) was \(endpoint.requestedBufferFrameSize) frames; CoreAudio supports \(endpoint.bufferFrameSizeRange.lowerBound)...\(endpoint.bufferFrameSizeRange.upperBound), using \(endpoint.bufferFrameSize)"
            )
        }

        guard let inputAU = engine.inputNode.audioUnit else {
            throw PipelineError.audioUnitNotAvailable("inputNode")
        }
        var bhID = inputDeviceID
        let inputStatus = AudioUnitSetProperty(inputAU, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &bhID, UInt32(MemoryLayout<AudioDeviceID>.size))
        guard inputStatus == noErr else {
            throw PipelineError.osStatus(inputStatus, "setting \(config.device.inputDevice) on input node")
        }

        var maximumInputFrames = maximumInputSliceFrames
        let maximumInputStatus = AudioUnitSetProperty(
            inputAU,
            kAudioUnitProperty_MaximumFramesPerSlice,
            kAudioUnitScope_Global,
            0,
            &maximumInputFrames,
            UInt32(MemoryLayout<UInt32>.size)
        )
        guard maximumInputStatus == noErr else {
            throw PipelineError.osStatus(maximumInputStatus, "setting input maximum frames per slice")
        }

        try createHALOutput(
            deviceID: outputDeviceID,
            runtimeOutputFormat: io.runtimeOutputFormat
        )
    }
    func createHALOutput(
        deviceID: AudioDeviceID,
        runtimeOutputFormat: AudioRuntimeOutputFormat
    ) throws {
        let outputFrames = Int(effectiveOutputBufferFrames)
        let maximumSliceFrames = Int(max(maximumInputSliceFrames, maximumOutputSliceFrames))
        ringBuffer = AudioRingBuffer(
            capacity: max(outputFrames * 32, maximumSliceFrames * 8),
            channels: 2,
            targetFill: outputFrames * 3,
            outputFormat: runtimeOutputFormat
        )
        var halDesc = AudioComponentDescription(
            componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput, componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        guard let comp = AudioComponentFindNext(nil, &halDesc) else {
            throw PipelineError.audioUnitNotAvailable("HALOutput component not found")
        }
        var unit: AudioComponentInstance?
        var status = AudioComponentInstanceNew(comp, &unit)
        guard status == noErr, let halUnit = unit else {
            throw PipelineError.osStatus(status, "creating HAL output unit")
        }
        var keepUnit = false
        var retainedRingRefCon: UnsafeMutableRawPointer?
        defer {
            if !keepUnit {
                AudioComponentInstanceDispose(halUnit)
                if let refCon = retainedRingRefCon {
                    Unmanaged<AudioRingBuffer>.fromOpaque(refCon).release()
                }
            }
        }
        var enableIO: UInt32 = 1
        status = AudioUnitSetProperty(halUnit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &enableIO, UInt32(MemoryLayout<UInt32>.size))
        guard status == noErr else { throw PipelineError.osStatus(status, "enabling HAL output") }
        var disableInput: UInt32 = 0
        status = AudioUnitSetProperty(halUnit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &disableInput, UInt32(MemoryLayout<UInt32>.size))
        guard status == noErr else { throw PipelineError.osStatus(status, "disabling HAL input") }
        var devID = deviceID
        status = AudioUnitSetProperty(halUnit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &devID, UInt32(MemoryLayout<AudioDeviceID>.size))
        guard status == noErr else { throw PipelineError.osStatus(status, "setting \(config.device.outputDevice) on HAL output") }
        var maximumOutputFrames = maximumOutputSliceFrames
        status = AudioUnitSetProperty(
            halUnit,
            kAudioUnitProperty_MaximumFramesPerSlice,
            kAudioUnitScope_Global,
            0,
            &maximumOutputFrames,
            UInt32(MemoryLayout<UInt32>.size)
        )
        guard status == noErr else { throw PipelineError.osStatus(status, "setting HAL maximum frames per slice") }
        var streamFormat = runtimeOutputFormat.streamDescription
        status = AudioUnitSetProperty(halUnit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &streamFormat, UInt32(MemoryLayout<AudioStreamBasicDescription>.size))
        guard status == noErr else { throw PipelineError.osStatus(status, "setting HAL input stream format") }
        var acceptedFormat = AudioStreamBasicDescription()
        var acceptedFormatSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        status = AudioUnitGetProperty(
            halUnit,
            kAudioUnitProperty_StreamFormat,
            kAudioUnitScope_Input,
            0,
            &acceptedFormat,
            &acceptedFormatSize
        )
        guard status == noErr else {
            throw PipelineError.osStatus(status, "reading back HAL input stream format")
        }
        guard runtimeOutputFormat.exactlyMatches(acceptedFormat) else {
            throw PipelineError.halClientFormatMismatch(
                requested: runtimeOutputFormat.summary,
                actual: "\(acceptedFormat.mBitsPerChannel)-bit, \(acceptedFormat.mBytesPerFrame) bytes/frame, flags 0x\(String(format: "%X", acceptedFormat.mFormatFlags))"
            )
        }
        guard let rb = ringBuffer else {
            throw PipelineError.audioUnitNotAvailable("ring buffer not created")
        }
        let ringBufPtr = Unmanaged.passRetained(rb).toOpaque()
        retainedRingRefCon = ringBufPtr
        var renderCallback = AURenderCallbackStruct(inputProc: halOutputRenderCallback, inputProcRefCon: ringBufPtr)
        status = AudioUnitSetProperty(halUnit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &renderCallback, UInt32(MemoryLayout<AURenderCallbackStruct>.size))
        guard status == noErr else { throw PipelineError.osStatus(status, "setting render callback on HAL output") }
        status = AudioUnitInitialize(halUnit)
        guard status == noErr else { throw PipelineError.osStatus(status, "initializing HAL output") }
        halOutputUnit = halUnit
        halRingRefCon = ringBufPtr
        keepUnit = true
        if isVerbose || enableMonitor {
            print("[audiofx] HAL output unit initialized for device \(deviceID) with \(runtimeOutputFormat.summary)")
        }
    }

    func startHALOutputAfterPrefill() throws {
        guard let unit = halOutputUnit, let ringBuffer else {
            throw PipelineError.audioUnitNotAvailable("HAL output or ring buffer")
        }

        // Starting the consumer before AVAudioEngine has produced its first
        // buffers guarantees a startup underrun. Prime three output quanta so
        // ordinary scheduling jitter and the two independent device clocks do
        // not immediately drain the bridge.
        let deadline = DispatchTime.now().uptimeNanoseconds + 1_000_000_000
        var diagnostics = ringBuffer.diagnostics()
        while diagnostics.availableFrames < diagnostics.targetFillFrames,
            DispatchTime.now().uptimeNanoseconds < deadline
        {
            usleep(1_000)
            diagnostics = ringBuffer.diagnostics()
        }
        guard diagnostics.availableFrames >= diagnostics.targetFillFrames else {
            throw PipelineError.ringPrefillTimedOut(
                available: diagnostics.availableFrames,
                target: diagnostics.targetFillFrames
            )
        }

        let status = AudioOutputUnitStart(unit)
        guard status == noErr else {
            throw PipelineError.osStatus(status, "starting HAL output")
        }
        halOutputStarted = true
        if isVerbose || enableMonitor {
            print("[audiofx] HAL output started with \(diagnostics.availableFrames)/\(diagnostics.targetFillFrames) prefilled frames")
        }
    }
}
