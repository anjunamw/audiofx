import Foundation

enum AudioFXSidechainSourceMetric: RawRepresentable, Sendable, Equatable {
    case automaticGainDB
    case gainReductionDB
    case stageDeltaDB
    case outputRMSDB
    case outputPeakDB
    case bandGainReductionDB(Int)
    case parameter(String)

    init?(rawValue: String) {
        switch rawValue {
        case "automatic_gain_db": self = .automaticGainDB
        case "gain_reduction_db": self = .gainReductionDB
        case "stage_delta_db": self = .stageDeltaDB
        case "output_rms_db": self = .outputRMSDB
        case "output_peak_db": self = .outputPeakDB
        default:
            if rawValue.hasPrefix("parameter:"), rawValue.count > "parameter:".count {
                self = .parameter(String(rawValue.dropFirst("parameter:".count)))
                return
            }
            guard
                let index = (0..<TrueMultibandCompressorAudioUnit.maximumBandCount).first(where: {
                    rawValue == "band_\($0 + 1)_gain_reduction_db"
                })
            else { return nil }
            self = .bandGainReductionDB(index)
        }
    }

    var rawValue: String {
        switch self {
        case .automaticGainDB: return "automatic_gain_db"
        case .gainReductionDB: return "gain_reduction_db"
        case .stageDeltaDB: return "stage_delta_db"
        case .outputRMSDB: return "output_rms_db"
        case .outputPeakDB: return "output_peak_db"
        case .bandGainReductionDB(let index): return "band_\(index + 1)_gain_reduction_db"
        case .parameter(let key): return "parameter:\(key)"
        }
    }

    var label: String {
        switch self {
        case .automaticGainDB: return "Automatic Gain"
        case .gainReductionDB: return "Gain Reduction"
        case .stageDeltaDB: return "Stage Delta"
        case .outputRMSDB: return "Output RMS"
        case .outputPeakDB: return "Output Peak"
        case .bandGainReductionDB(let index): return "Band \(index + 1) Gain Reduction"
        case .parameter(let key): return AudioFXDisplayFormatter.parameterName(key)
        }
    }
}

struct Config: Sendable, Equatable {
    struct DeviceConfig: Sendable, Equatable {
        var inputDevice: String
        var outputDevice: String
        var sampleRate: Double
        var bitDepth: UInt32
        var bufferSize: UInt32
        var monitorRate: Double
        var peakHoldMs: Double
        var micDevice: String? = nil

        static let monitorFPSMinimum = 1.0
        static let monitorFPSMaximum = 240.0
        static let monitorFPSDefault = 120.0
        static var monitorRateMinimum: Double { 1.0 / monitorFPSMaximum }
        static var monitorRateMaximum: Double { 1.0 / monitorFPSMinimum }
        static var monitorRateDefault: Double { 1.0 / monitorFPSDefault }

        static func clampedMonitorRate(_ value: Double) -> Double {
            guard value.isFinite, value > 0 else { return monitorRateDefault }
            return min(max(value, monitorRateMinimum), monitorRateMaximum)
        }

        static func fps(fromMonitorRate rate: Double) -> Double {
            let clamped = clampedMonitorRate(rate)
            return min(max(1.0 / clamped, monitorFPSMinimum), monitorFPSMaximum)
        }

        static func monitorRate(fromFPS fps: Double) -> Double {
            guard fps.isFinite, fps > 0 else { return monitorRateDefault }
            let clampedFPS = min(max(fps, monitorFPSMinimum), monitorFPSMaximum)
            return 1.0 / clampedFPS
        }
    }

    struct PreampConfig: Sendable, Equatable {
        var gainDB: Double
    }

    struct EQBand: Sendable, Equatable {
        var frequency: Double
        var gainDB: Double
        var bandwidth: Double
        var filterType: String
    }

    struct EffectConfig: Sendable, Equatable {
        var enabled: Bool
        var preGainDB: Double
        var effectType: String?
        var parameters: [String: Double]
        var name: String? = nil
    }

    struct SidechainRoute: Sendable, Equatable {
        static let minimumAmountPercent = 0.0
        static let minimumActiveMultiplier = 0.01
        static let maximumMultiplier = 40.0
        static let maximumAmountPercent = maximumMultiplier * 100
        static let amountValidationMessage = "Sidechain amount must be 0 (mute) or between 0.01 and 40× (1–4,000%)."

        static func isValidMultiplier(_ value: Double) -> Bool {
            value.isFinite && (value == 0 || (minimumActiveMultiplier...maximumMultiplier).contains(value))
        }
        static let minimumAttackMs = 0.1
        static let maximumAttackMs = 2_000.0
        static let defaultAttackMs = 20.0
        static let minimumReleaseMs = 1.0
        static let maximumReleaseMs = 5_000.0
        static let defaultReleaseMs = 250.0

        var source: String
        var target: String
        var parameter: String
        var sourceMetric: String
        var amountPercent: Double
        var attackMs: Double
        var releaseMs: Double
        var inverted: Bool

        var amountMultiplier: Double {
            get { amountPercent / 100 }
            set { amountPercent = newValue * 100 }
        }

        init(
            source: String,
            target: String,
            parameter: String,
            amountPercent: Double,
            sourceMetric: String = AudioFXSidechainSourceMetric.stageDeltaDB.rawValue,
            attackMs: Double = SidechainRoute.defaultAttackMs,
            releaseMs: Double = SidechainRoute.defaultReleaseMs,
            inverted: Bool = false
        ) {
            self.source = source
            self.target = target
            self.parameter = parameter
            self.sourceMetric = sourceMetric
            self.amountPercent = amountPercent
            self.attackMs = attackMs
            self.releaseMs = releaseMs
            self.inverted = inverted
        }
    }

    struct UIConfig: Sendable, Equatable {
        static let minimumColumns = 1
        static let maximumColumns = 16
        static let `default` = UIConfig(
            columns: 2,
            accentCoral: "#ff5d8a",
            accentYellow: "#7eb6ff",
            accentTeal: "#2ee6c8",
            accentCharcoal: "#0a0c14",
            accentOffWhite: "#c5d2e8",
            multibandMeterLow: "#4d7cff",
            multibandMeterMid: "#2ee6c8",
            multibandMeterHigh: "#ff5d8a",
            xyGain: 1,
            xyDecay: 0.88,
            xyBeamFade: 0.02,
            xyBeam: 1.6,
            xyIntensity: 0.35,
            xySamples: 2_048,
            xyConnect: false,
            xyTrailColor: "#3dff6a",
            xyBeamColor: "#4d9fff",
            spectrumDecayDB: 2.2,
            spectrumPeakDecayDB: 0.35,
            vfdBarColor: "#7cffc8",
            vfdPeakColor: "#f2fff8",
            vfdBars: 64
        )
        var columns: Int
        var accentCoral: String
        var accentYellow: String
        var accentTeal: String
        var accentCharcoal: String
        var accentOffWhite: String
        var multibandMeterLow: String
        var multibandMeterMid: String
        var multibandMeterHigh: String
        var xyGain: Double
        var xyDecay: Double
        var xyBeamFade: Double
        var xyBeam: Double
        var xyIntensity: Double
        var xySamples: Int
        var xyConnect: Bool
        var xyTrailColor: String
        var xyBeamColor: String
        var spectrumDecayDB: Double
        var spectrumPeakDecayDB: Double
        var vfdBarColor: String
        var vfdPeakColor: String
        var vfdBars: Int
        var xyAutoGain: Bool = false

        static let xyBeamFadeMinimum = 0.000001
        static let xyBeamFadeMaximum = 1.0
        static func clampedXYGain(_ value: Double) -> Double { min(max(value, 0.05), 64) }
        static func clampedXYDecay(_ value: Double) -> Double { min(max(value, 0.05), 0.999) }
        static func clampedXYBeamFade(_ value: Double) -> Double {
            min(max(value, xyBeamFadeMinimum), xyBeamFadeMaximum)
        }
        static func clampedXYBeam(_ value: Double) -> Double { min(max(value, 0.15), 32) }
        static func clampedXYIntensity(_ value: Double) -> Double { min(max(value, 0.001), 16) }
        static func clampedXYSamples(_ value: Int) -> Int { min(max(value, 16), 8_192) }
        static func clampedSpectrumDecayDB(_ value: Double) -> Double { min(max(value, 0.01), 48) }
        static func clampedSpectrumPeakDecayDB(_ value: Double) -> Double { min(max(value, 0.005), 24) }
        static func clampedVFDBars(_ value: Int) -> Int { min(max(value, 8), 120) }

        func requiresEditorRebuild(versus other: UIConfig) -> Bool {
            columns != other.columns
                || accentCoral != other.accentCoral
                || accentYellow != other.accentYellow
                || accentTeal != other.accentTeal
                || accentCharcoal != other.accentCharcoal
                || accentOffWhite != other.accentOffWhite
                || multibandMeterLow != other.multibandMeterLow
                || multibandMeterMid != other.multibandMeterMid
                || multibandMeterHigh != other.multibandMeterHigh
        }
    }

    var device: DeviceConfig
    var preamp: PreampConfig
    var eqBands: [EQBand]
    var effects: [String: EffectConfig]
    var effectOrder: [String]
    var ui: UIConfig = .default
    var sidechainRoutes: [SidechainRoute] = []
}

enum TOMLValue: Sendable {
    case string(String)
    case integer(Int)
    case float(Double)
    case boolean(Bool)
    case array([TOMLValue])
    case table([String: TOMLValue])
}

enum TOMLError: Error, LocalizedError {
    case invalidSyntax(line: Int, message: String)
    case fileNotFound(String)
    case missingKey(String)
    case typeMismatch(key: String, expected: String)
    case invalidValue(key: String, message: String)

    var errorDescription: String? {
        switch self {
        case .invalidSyntax(let line, let message):
            return "TOML syntax error at line \(line): \(message)"
        case .fileNotFound(let path):
            return "Configuration file not found: \(path)"
        case .missingKey(let key):
            return "Missing required configuration key: \(key)"
        case .typeMismatch(let key, let expected):
            return "Type mismatch for key '\(key)': expected \(expected)"
        case .invalidValue(let key, let message):
            return "Invalid value for '\(key)': \(message)"
        }
    }
}

extension Config {
    func completeProcessingOrder(catalog: EffectCatalog? = nil) -> [String] {
        var available = ["preamp", "eq"]
        if let catalog {
            for descriptor in catalog.effects {
                let instances = effects.compactMap { instanceID, effect -> String? in
                    (effect.effectType ?? instanceID) == descriptor.typeID ? instanceID : nil
                }.sorted()
                available.append(contentsOf: instances)
            }
        }
        let consumed = Set(available)
        available.append(contentsOf: effects.keys.filter { !consumed.contains($0) }.sorted())
        let availableSet = Set(available)
        var result: [String] = []
        func append(_ value: String) {
            guard availableSet.contains(value), !result.contains(value) else { return }
            result.append(value)
        }
        effectOrder.forEach(append)
        available.forEach(append)
        return result
    }
}
