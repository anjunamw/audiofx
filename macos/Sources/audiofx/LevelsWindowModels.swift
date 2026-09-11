import Foundation

// MARK: - Native levels window data contract

/// Immutable configuration displayed above the live meters.
///
/// `hardwareBufferFrames` should be the value read back from CoreAudio after
/// device negotiation. Keeping it separate from `configuredBufferFrames`
/// makes a mismatch visible without coupling the UI to device setup.
struct LevelsWindowConfiguration: Sendable {
    let inputDevice: String
    let outputDevice: String
    let sampleRate: Double
    let configuredBufferFrames: UInt32
    let hardwareBufferFrames: UInt32?
    let channelCount: UInt32
    let refreshInterval: TimeInterval

    init(
        inputDevice: String,
        outputDevice: String,
        sampleRate: Double,
        configuredBufferFrames: UInt32,
        hardwareBufferFrames: UInt32? = nil,
        channelCount: UInt32 = 2,
        refreshInterval: TimeInterval = Config.DeviceConfig.monitorRateDefault
    ) {
        self.inputDevice = inputDevice
        self.outputDevice = outputDevice
        self.sampleRate = sampleRate
        self.configuredBufferFrames = configuredBufferFrames
        self.hardwareBufferFrames = hardwareBufferFrames
        self.channelCount = channelCount
        self.refreshInterval = Config.DeviceConfig.clampedMonitorRate(refreshInterval)
    }
}

enum LevelsChangeKind: Sendable {
    case none
    case delta
    case gainReduction
    case automaticGain
}

struct LevelsBandSnapshot: Sendable {
    let label: String
    let inputDB: Float?
    let inputLeftDB: Float?
    let inputRightDB: Float?
    let thresholdDB: Float
    let thresholdWasClamped: Bool
    let gainReductionDB: Float?
    let gainReductionLeftDB: Float?
    let gainReductionRightDB: Float?

    init(
        label: String,
        inputDB: Float?,
        inputLeftDB: Float? = nil,
        inputRightDB: Float? = nil,
        thresholdDB: Float,
        thresholdWasClamped: Bool,
        gainReductionDB: Float?,
        gainReductionLeftDB: Float? = nil,
        gainReductionRightDB: Float? = nil
    ) {
        self.label = label
        self.inputDB = inputDB
        self.inputLeftDB = inputLeftDB ?? inputDB
        self.inputRightDB = inputRightDB ?? inputDB
        self.thresholdDB = thresholdDB
        self.thresholdWasClamped = thresholdWasClamped
        self.gainReductionDB = gainReductionDB
        self.gainReductionLeftDB = gainReductionLeftDB ?? gainReductionDB
        self.gainReductionRightDB = gainReductionRightDB ?? gainReductionDB
    }
}

struct LevelsRowSnapshot: Sendable {
    let name: String
    /// Stable stage identity for page-level consumers: "input", "output",
    /// "preamp", "eq", an effect instance ID, or "pregain:<instance>".
    let stageID: String?
    let rmsDB: Float?
    let rmsLeftDB: Float?
    let rmsRightDB: Float?
    let peakDB: Float?
    let peakLeftDB: Float?
    let peakRightDB: Float?
    let changeKind: LevelsChangeKind
    let changeDB: Float?
    let gainReductionDB: Float?
    let gainReductionLeftDB: Float?
    let gainReductionRightDB: Float?
    let clipCount: Int?
    let bands: [LevelsBandSnapshot]

    init(
        name: String,
        stageID: String? = nil,
        rmsDB: Float?,
        rmsLeftDB: Float? = nil,
        rmsRightDB: Float? = nil,
        peakDB: Float?,
        peakLeftDB: Float? = nil,
        peakRightDB: Float? = nil,
        changeKind: LevelsChangeKind = .delta,
        changeDB: Float? = nil,
        gainReductionDB: Float? = nil,
        gainReductionLeftDB: Float? = nil,
        gainReductionRightDB: Float? = nil,
        clipCount: Int? = nil,
        bands: [LevelsBandSnapshot] = []
    ) {
        self.name = name
        self.stageID = stageID
        self.rmsDB = rmsDB
        self.rmsLeftDB = rmsLeftDB ?? rmsDB
        self.rmsRightDB = rmsRightDB ?? rmsDB
        self.peakDB = peakDB
        self.peakLeftDB = peakLeftDB ?? peakDB
        self.peakRightDB = peakRightDB ?? peakDB
        self.changeKind = changeKind
        self.changeDB = changeDB
        self.gainReductionDB = gainReductionDB
        self.gainReductionLeftDB = gainReductionLeftDB ?? gainReductionDB
        self.gainReductionRightDB = gainReductionRightDB ?? gainReductionDB
        self.clipCount = clipCount
        self.bands = bands
    }
}

/// Pre/post spectrum of the focused stage, in display bins aligned with
/// `AudioFXSpectrumAnalyzer.displayBinFrequencies`.
struct LevelsSpectrumSnapshot: Sendable {
    let stageID: String
    let preBinsDB: [Float]?
    let postBinsDB: [Float]
    let binFrequencies: [Double]
}

struct LevelsOscilloscopeSnapshot: Sendable {
    let left: [Float]
    let right: [Float]
    /// Sample rate of the tapped post-effect stream in Hz. Fade time is
    /// converted to samples from this value.
    let sampleRate: Double
}

struct LevelsWindowSnapshot: Sendable {
    let rows: [LevelsRowSnapshot]
    let netChainDB: Float?
    let sessionPeakDB: Float?
    let clipCount: Int
    let bufferFillFrames: Int
    let bufferTargetFrames: Int
    let underrunFrames: Int
    let overrunFrames: Int
    let driftCorrectionFrames: Int
    let uptime: TimeInterval
    let focusedStageID: String?
    let spectrum: LevelsSpectrumSnapshot?
    let oscilloscope: LevelsOscilloscopeSnapshot?
    let sidechainOffsetsByRoute: [String: Float]
    let sidechainSourceValuesByRoute: [String: Double]
    let sidechainTargetValues: [String: Double]?

    init(
        rows: [LevelsRowSnapshot],
        netChainDB: Float?,
        sessionPeakDB: Float?,
        clipCount: Int,
        bufferFillFrames: Int,
        bufferTargetFrames: Int,
        underrunFrames: Int,
        overrunFrames: Int,
        driftCorrectionFrames: Int,
        uptime: TimeInterval,
        focusedStageID: String? = nil,
        spectrum: LevelsSpectrumSnapshot? = nil,
        oscilloscope: LevelsOscilloscopeSnapshot? = nil,
        sidechainOffsetsByRoute: [String: Float] = [:],
        sidechainSourceValuesByRoute: [String: Double] = [:],
        sidechainTargetValues: [String: Double]? = nil
    ) {
        self.rows = rows
        self.netChainDB = netChainDB
        self.sessionPeakDB = sessionPeakDB
        self.clipCount = clipCount
        self.bufferFillFrames = bufferFillFrames
        self.bufferTargetFrames = bufferTargetFrames
        self.underrunFrames = underrunFrames
        self.overrunFrames = overrunFrames
        self.driftCorrectionFrames = driftCorrectionFrames
        self.uptime = uptime
        self.focusedStageID = focusedStageID
        self.spectrum = spectrum
        self.oscilloscope = oscilloscope
        self.sidechainOffsetsByRoute = sidechainOffsetsByRoute
        self.sidechainSourceValuesByRoute = sidechainSourceValuesByRoute
        self.sidechainTargetValues = sidechainTargetValues
    }
}
