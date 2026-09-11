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
            guard
                let runtimeOutputFormat = physicalFormat.runtimeOutputFormat(
                    at: sampleRate
                )
            else { return nil }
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
            guard
                let preferred = candidates.max(by: {
                    formatAffinity($0.physicalFormat, current: stream.currentPhysicalFormat)
                        < formatAffinity($1.physicalFormat, current: stream.currentPhysicalFormat)
                })
            else { return nil }
            selected.append(preferred)
        }
        guard let runtimeOutputFormat = selected.first?.runtimeOutputFormat,
            selected.dropFirst().allSatisfy({
                runtimeOutputFormat.hasSameSampleLayout(as: $0.runtimeOutputFormat)
            })
        else { return nil }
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

    init(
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

    var streamDescription: AudioStreamBasicDescription {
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
