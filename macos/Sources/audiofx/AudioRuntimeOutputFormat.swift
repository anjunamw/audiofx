import AudioToolbox
import Foundation

enum AudioRuntimeSampleEncoding: Sendable, Hashable {
    case floatPCM
    case signedIntegerPCM

    var displayName: String {
        switch self {
        case .floatPCM:
            return "Float"
        case .signedIntegerPCM:
            return "Integer"
        }
    }
}

/// The actual sample representation audiofx supplies to AUHAL on bus 0. This
/// is separate from the AVAudioEngine graph format, which remains planar
/// Float32. Integer instances are derived from one exact physical-device ASBD,
/// preserving container size, packing, alignment, endian, and interleaving.
struct AudioRuntimeOutputFormat: Sendable, Hashable {
    let sampleRate: Double
    let encoding: AudioRuntimeSampleEncoding
    let bitDepth: UInt32
    let containerBitDepth: UInt32
    let channelCount: UInt32
    let formatFlags: AudioFormatFlags
    let bytesPerPacket: UInt32
    let framesPerPacket: UInt32
    let bytesPerFrame: UInt32

    var isInterleaved: Bool {
        formatFlags & kAudioFormatFlagIsNonInterleaved == 0
    }

    var isPacked: Bool {
        formatFlags & kAudioFormatFlagIsPacked != 0
    }

    var isAlignedHigh: Bool {
        formatFlags & kAudioFormatFlagIsAlignedHigh != 0
    }

    var isBigEndian: Bool {
        formatFlags & kAudioFormatFlagIsBigEndian != 0
    }

    var bytesPerSample: UInt32 {
        containerBitDepth / 8
    }

    var streamDescription: AudioStreamBasicDescription {
        AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: formatFlags,
            mBytesPerPacket: bytesPerPacket,
            mFramesPerPacket: framesPerPacket,
            mBytesPerFrame: bytesPerFrame,
            mChannelsPerFrame: channelCount,
            mBitsPerChannel: bitDepth,
            mReserved: 0
        )
    }

    func exactlyMatches(_ format: AudioStreamBasicDescription) -> Bool {
        abs(sampleRate - format.mSampleRate) <= 0.5
            && format.mFormatID == kAudioFormatLinearPCM
            && format.mFormatFlags == formatFlags
            && format.mBytesPerPacket == bytesPerPacket
            && format.mFramesPerPacket == framesPerPacket
            && format.mBytesPerFrame == bytesPerFrame
            && format.mChannelsPerFrame == channelCount
            && format.mBitsPerChannel == bitDepth
    }

    var summary: String {
        let encodingText = encoding == .signedIntegerPCM ? "signed integer" : "float"
        let layoutText = isInterleaved ? "interleaved" : "noninterleaved"
        let endianText = isBigEndian ? "big-endian" : "little-endian"
        let packingText: String
        if isPacked {
            packingText = "packed"
        } else if isAlignedHigh {
            packingText = "\(containerBitDepth)-bit container, high-aligned"
        } else {
            packingText = "\(containerBitDepth)-bit container, low-aligned"
        }
        return "\(bitDepth)-bit \(encodingText), \(packingText), \(layoutText), \(endianText), flags 0x\(String(format: "%X", formatFlags))"
    }

    /// Formats accepted by the allocation-free bridge converter. Both Float32
    /// and the supported signed-integer layouts are safe for live device
    /// selection; the render path handles interleaved and planar buffers.
    var isConverterSupported: Bool {
        guard sampleRate.isFinite, sampleRate > 0,
            channelCount == 2,
            framesPerPacket == 1,
            containerBitDepth.isMultiple(of: 8),
            bytesPerSample > 0,
            bytesPerFrame == bytesPerSample * (isInterleaved ? channelCount : 1),
            bytesPerPacket == bytesPerFrame
        else { return false }

        switch encoding {
        case .floatPCM:
            return bitDepth == 32
                && containerBitDepth == 32
                && formatFlags & kAudioFormatFlagIsFloat != 0
        case .signedIntegerPCM:
            guard formatFlags & kAudioFormatFlagIsSignedInteger != 0,
                formatFlags & kAudioFormatFlagIsFloat == 0
            else { return false }
            let supportedContainer: Bool
            switch bitDepth {
            case 16:
                supportedContainer = containerBitDepth == 16 || containerBitDepth == 32
            case 24:
                supportedContainer = containerBitDepth == 24 || containerBitDepth == 32
            case 32:
                supportedContainer = containerBitDepth == 32
            default:
                supportedContainer = false
            }
            guard supportedContainer else { return false }
            // Packed means every container bit is meaningful; padded formats
            // must describe their low/high alignment explicitly via flags.
            return !isPacked || bitDepth == containerBitDepth
        }
    }

    func hasSameSampleLayout(as other: AudioRuntimeOutputFormat) -> Bool {
        encoding == other.encoding
            && bitDepth == other.bitDepth
            && containerBitDepth == other.containerBitDepth
            && channelCount == other.channelCount
            && formatFlags == other.formatFlags
            && bytesPerPacket == other.bytesPerPacket
            && framesPerPacket == other.framesPerPacket
            && bytesPerFrame == other.bytesPerFrame
    }

    static func float32Stereo(sampleRate: Double) -> AudioRuntimeOutputFormat {
        AudioRuntimeOutputFormat(
            sampleRate: sampleRate,
            encoding: .floatPCM,
            bitDepth: 32,
            containerBitDepth: 32,
            channelCount: 2,
            formatFlags: kAudioFormatFlagsNativeFloatPacked
                | kAudioFormatFlagIsNonInterleaved,
            bytesPerPacket: 4,
            framesPerPacket: 1,
            bytesPerFrame: 4
        )
    }
}

/// Real-time-safe, single-producer/single-consumer audio bridge.
///
/// BlackHole and a USB DAC have independent hardware clocks even when both
/// advertise the same nominal sample rate. A plain FIFO therefore eventually
/// underruns or overruns. This buffer keeps monotonic positions (so full and
/// empty are never ambiguous), performs bulk copies on the normal path, and
/// occasionally stretches or contracts one frame across an entire render
/// quantum to keep the FIFO near its target fill. At a 4096-frame quantum the
/// correction is far below audibility while preventing long-running drift.
