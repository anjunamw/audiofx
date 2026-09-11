import CoreAudio
import Testing

@testable import audiofx

@Suite("CoreAudio capability and replacement preflight")
struct DeviceManagerCapabilityTests {
    @Test
    func testDriverManagedDepthRemainsSelectableAcrossNominalRates() {
        let stream = AudioOutputStreamCapabilities(
            streamID: 7,
            physicalFormatIsSettable: false,
            currentPhysicalFormat: hardwareFormat(
                streamID: 7,
                rates: 48_000...48_000,
                depth: 24
            ),
            availablePhysicalFormats: [],
            queryWarnings: []
        )

        // A fixed physical ASBD often follows a separate nominal-rate change.
        #expect(stream.selectablePhysicalBitDepths(at: 384_000) == [24])
    }

    @Test
    func testSettableDepthsAreFilteredByAdvertisedRate() {
        let stream = AudioOutputStreamCapabilities(
            streamID: 8,
            physicalFormatIsSettable: true,
            currentPhysicalFormat: nil,
            availablePhysicalFormats: [
                hardwareFormat(streamID: 8, rates: 44_100...96_000, depth: 16),
                hardwareFormat(streamID: 8, rates: 44_100...384_000, depth: 24),
                hardwareFormat(streamID: 8, rates: 192_000...384_000, depth: 32),
            ],
            queryWarnings: []
        )

        #expect(stream.selectablePhysicalBitDepths(at: 48_000) == [16, 24])
        #expect(stream.selectablePhysicalBitDepths(at: 384_000) == [24, 32])
    }

    @Test
    func testInterleavedFloat32PhysicalFormatProducesSelectableRuntimePair() throws {
        let stream = AudioOutputStreamCapabilities(
            streamID: 9,
            physicalFormatIsSettable: true,
            currentPhysicalFormat: nil,
            availablePhysicalFormats: [
                floatHardwareFormat(streamID: 9, rates: 50_000...50_000)
            ],
            queryWarnings: []
        )
        let device = AudioOutputDeviceCapabilities(
            device: AudioDevice(id: 43, name: "Float Speaker", uid: "float-speaker"),
            outputChannelCount: 2,
            currentNominalSampleRate: 50_000,
            nominalSampleRateRanges: [50_000...50_000],
            currentBufferFrameSize: 512,
            bufferFrameSizeRange: 128...4_096,
            outputStreams: [stream],
            processingFormat: .audioFXFloat32Stereo,
            queryWarnings: []
        )

        #expect(device.formatSampleRateCandidates().contains(50_000))
        let selection = try #require(
            device.outputFormatSelection(at: 50_000, bitDepth: 32)
        )
        #expect(selection.runtimeOutputFormat.encoding == .floatPCM)
        #expect(selection.runtimeOutputFormat.isInterleaved)
        #expect(selection.runtimeOutputFormat.isConverterSupported)
        #expect(selection.streamSelections.first?.physicalFormat.encoding == .floatPCM)
    }

    @Test
    func testDeviceDepthsRequireSupportOnEveryOutputStream() {
        let first = AudioOutputStreamCapabilities(
            streamID: 1,
            physicalFormatIsSettable: true,
            currentPhysicalFormat: nil,
            availablePhysicalFormats: [
                hardwareFormat(streamID: 1, rates: 48_000...384_000, depth: 24),
                hardwareFormat(streamID: 1, rates: 48_000...384_000, depth: 32),
            ],
            queryWarnings: []
        )
        let second = AudioOutputStreamCapabilities(
            streamID: 2,
            physicalFormatIsSettable: true,
            currentPhysicalFormat: nil,
            availablePhysicalFormats: [
                hardwareFormat(streamID: 2, rates: 48_000...384_000, depth: 16),
                hardwareFormat(streamID: 2, rates: 48_000...384_000, depth: 24),
            ],
            queryWarnings: []
        )
        let device = AudioOutputDeviceCapabilities(
            device: AudioDevice(id: 42, name: "Test DAC", uid: "test-dac"),
            outputChannelCount: 4,
            currentNominalSampleRate: 48_000,
            nominalSampleRateRanges: [48_000...384_000],
            currentBufferFrameSize: 512,
            bufferFrameSizeRange: 128...4_096,
            outputStreams: [first, second],
            processingFormat: .audioFXFloat32Stereo,
            queryWarnings: []
        )

        #expect(device.selectablePhysicalBitDepths(at: 384_000) == [24])
    }

    @Test
    func testReplacementRejectsConfigRequestMismatchBeforeHardwareLookup() {
        let config = testConfig(input: "BlackHole 2ch", output: "Test DAC")
        let request = AudioPipelineRouteRequest(
            inputDeviceConfigName: "Different Input",
            outputDeviceUID: "does-not-need-to-exist",
            outputDeviceConfigName: "Test DAC",
            sampleRate: 48_000,
            physicalOutputBitDepth: 24,
            bufferFrameSize: 512
        )

        do {
            _ = try AudioPipelineReplacement.preflight(
                updatedConfig: config,
                routeRequest: request
            )
            Issue.record("Expected route/config mismatch")
        } catch let error as AudioPipelineReplacementError {
            guard case .requestDoesNotMatchConfig(let field, _, _) = error else {
                Issue.record("Unexpected replacement error: \(error)")
                return
            }
            #expect(field == "input device")
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test
    func testLiveCapabilityEnumerationIsReadOnlyAndInternallyConsistent() {
        let capabilities = DeviceManager.listOutputDeviceCapabilities()
        for capability in capabilities {
            #expect(capability.outputChannelCount > 0)
            #expect(!capability.device.uid.isEmpty)
            #expect(capability.processingFormat == .audioFXFloat32Stereo)
            #expect(capability.processingFormat.encoding == .floatPCM)
            #expect(capability.processingFormat.bitDepth == 32)
            #expect(!capability.processingFormat.isInterleaved)
            for stream in capability.outputStreams {
                #expect(
                    stream.currentPhysicalFormat?.streamID == nil
                        || stream.currentPhysicalFormat?.streamID == stream.streamID)
                #expect(
                    stream.availablePhysicalFormats.allSatisfy {
                        $0.streamID == stream.streamID
                    })
            }
        }
    }

    @Test
    func testLiveLOXJIEExposesPaired24And32BitIntegerFormats() {
        guard
            let capability = DeviceManager.listOutputDeviceCapabilities().first(where: {
                $0.device.name.localizedCaseInsensitiveContains("LOXJIE")
            })
        else {
            // The USB device may be unplugged on a portable development host.
            return
        }
        let rate = 384_000.0
        guard
            capability.nominalSampleRateRanges.isEmpty
                || capability.nominalSampleRateRanges.contains(where: {
                    rate >= $0.lowerBound - 0.5 && rate <= $0.upperBound + 0.5
                })
        else {
            return
        }

        let depth24 = capability.outputFormatSelection(at: rate, bitDepth: 24)
        let depth32 = capability.outputFormatSelection(at: rate, bitDepth: 32)
        #expect(depth24 != nil)
        #expect(depth32 != nil)
        #expect(depth24?.runtimeOutputFormat.encoding == .signedIntegerPCM)
        #expect(depth24?.runtimeOutputFormat.containerBitDepth == 32)
        #expect(depth24?.runtimeOutputFormat.isAlignedHigh == true)
        #expect(depth24?.runtimeOutputFormat.isConverterSupported == true)
        #expect(depth32?.runtimeOutputFormat.encoding == .signedIntegerPCM)
        #expect(depth32?.runtimeOutputFormat.containerBitDepth == 32)
        #expect(depth32?.runtimeOutputFormat.isPacked == true)
        #expect(depth32?.runtimeOutputFormat.isConverterSupported == true)
    }

    @Test
    func testLiveOnyxExposesAdvertisedFloat32Format() throws {
        guard
            let capability = DeviceManager.listOutputDeviceCapabilities().first(where: {
                $0.device.name.localizedCaseInsensitiveContains("Onyx Studio 9")
            })
        else {
            // The Bluetooth speaker may be disconnected on another development host.
            return
        }

        let selection = try #require(
            capability.outputFormatSelection(at: 44_100, bitDepth: 32)
        )
        #expect(selection.runtimeOutputFormat.encoding == .floatPCM)
        #expect(selection.runtimeOutputFormat.isInterleaved)
        #expect(selection.runtimeOutputFormat.isConverterSupported)
    }

    private func hardwareFormat(
        streamID: AudioStreamID,
        rates: ClosedRange<Double>,
        depth: UInt32
    ) -> AudioHardwareStreamFormat {
        let containerDepth: UInt32 = depth == 24 ? 32 : depth
        let bytesPerSample = containerDepth / 8
        var flags = kAudioFormatFlagIsSignedInteger
        flags |=
            depth == containerDepth
            ? kAudioFormatFlagIsPacked
            : kAudioFormatFlagIsAlignedHigh
        return AudioHardwareStreamFormat(
            streamID: streamID,
            formatID: kAudioFormatLinearPCM,
            encoding: .signedIntegerPCM,
            sampleRateRange: rates,
            bitDepth: depth,
            containerBitDepth: containerDepth,
            channelCount: 2,
            isInterleaved: true,
            isMixable: true,
            formatFlags: flags,
            bytesPerPacket: bytesPerSample * 2,
            framesPerPacket: 1,
            bytesPerFrame: bytesPerSample * 2
        )
    }

    private func floatHardwareFormat(
        streamID: AudioStreamID,
        rates: ClosedRange<Double>
    ) -> AudioHardwareStreamFormat {
        AudioHardwareStreamFormat(
            streamID: streamID,
            formatID: kAudioFormatLinearPCM,
            encoding: .floatPCM,
            sampleRateRange: rates,
            bitDepth: 32,
            containerBitDepth: 32,
            channelCount: 2,
            isInterleaved: true,
            isMixable: true,
            formatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            bytesPerPacket: 8,
            framesPerPacket: 1,
            bytesPerFrame: 8
        )
    }

    private func testConfig(input: String, output: String) -> Config {
        Config(
            device: Config.DeviceConfig(
                inputDevice: input,
                outputDevice: output,
                sampleRate: 48_000,
                bitDepth: 24,
                bufferSize: 512,
                monitorRate: 20,
                peakHoldMs: 1_000
            ),
            preamp: Config.PreampConfig(gainDB: 0),
            eqBands: [],
            effects: [:],
            effectOrder: []
        )
    }
}
