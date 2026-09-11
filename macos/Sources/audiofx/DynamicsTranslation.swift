import Foundation

/// Which measured Apple dynamics unit a translation applies to. The two units
/// share the threshold/headroom vocabulary but have measurably different
/// above-threshold transfer curves, so each carries its own measured table.
enum DynamicsTranslationUnit: Sendable {
    case multibandCompressor
    case dynamicsProcessor
}

/// Bidirectional translation between Apple's threshold/headroom/EQ dynamics
/// vocabulary and the standard compressor vocabulary (threshold, ratio,
/// makeup gain).
///
/// Basis: offline steady-sine characterization of the real Audio Units by
/// `tools/mbc_transfer_curve.swift` (48 kHz, band 2 at 400 Hz for the
/// multiband compressor, full band at 400 Hz for the dynamics processor).
/// Measured facts this module encodes:
/// - Apple's threshold is the standard compression onset: gain below the
///   threshold is level-independent, and the gain-reduction curve depends only
///   on the overshoot above the threshold (identical curves measured at
///   -40 dB and -20 dB thresholds).
/// - Apple's headroom selects the above-threshold curve and is therefore the
///   ratio control: small headroom limits hard, large headroom compresses
///   gently. The standard ratio is defined at a 10 dB reference overshoot.
/// - The multiband compressor reaches full limiting near headroom 1.3 dB,
///   compresses beyond unity below that, and caps gain reduction at a
///   measured ~26 dB before the curve relaxes again at high overshoot.
/// - Per-band EQ trim is post-compression makeup gain. Exactly -1.0 dB
///   triggers the documented AUMultibandCompressor band-silencing defect, so
///   makeup writes snap to -0.99 dB.
enum DynamicsTranslation {
    /// Overshoot above threshold at which the standard ratio is defined.
    static let referenceOvershootDB = 10.0
    static let ratioMinimum = 1.0
    static let ratioMaximum = 100.0
    static let headroomMinimumDB = 0.1
    static let headroomMaximumDB = 40.0
    /// Substitute for a -1.0 dB multiband band EQ, matching the startup guard
    /// for the measured band-silencing sentinel defect.
    static let makeupSentinelSubstituteDB = -0.99

    private static let headroomGridDB: [Double] = [0.1, 1.0, 2.5, 5.0, 10.0, 20.0, 30.0, 40.0]
    private static let overshootStepDB = 2.0
    private static let overshootMaximumDB = 40.0

    /// Measured gain reduction in dB (relative to the level-independent
    /// below-threshold gain) for overshoots 2...40 dB in 2 dB steps, one row
    /// per headroom grid value.
    private static let multibandGainReductionTable: [[Double]] = [
        [-1.95, -4.21, -6.53, -8.95, -11.49, -14.19, -17.08, -20.14, -23.19, -25.50, -26.11, -25.36, -24.26, -23.26, -22.45, -21.83, -21.34, -20.96, -20.67, -20.44],
        [-1.17, -3.30, -5.55, -7.91, -10.38, -13.00, -15.79, -18.78, -21.89, -24.65, -26.07, -25.79, -24.75, -23.68, -22.79, -22.09, -21.54, -21.12, -20.79, -20.54],
        [-0.50, -2.17, -4.22, -6.42, -8.76, -11.24, -13.88, -16.71, -19.74, -22.79, -25.26, -26.13, -25.52, -24.43, -23.40, -22.57, -21.92, -21.41, -21.02, -20.72],
        [-0.17, -1.13, -2.67, -4.55, -6.62, -8.85, -11.24, -13.80, -16.56, -19.52, -22.54, -25.07, -26.13, -25.64, -24.57, -23.53, -22.68, -22.00, -21.48, -21.08],
        [-0.04, -0.40, -1.19, -2.39, -3.87, -5.58, -7.49, -9.58, -11.83, -14.27, -16.91, -19.75, -22.64, -25.07, -26.12, -25.69, -24.66, -23.63, -22.77, -22.09],
        [-0.01, -0.11, -0.38, -0.87, -1.58, -2.51, -3.64, -4.98, -6.46, -8.11, -9.91, -11.88, -14.03, -16.37, -18.90, -21.56, -24.08, -25.78, -26.08, -25.35],
        [-0.00, -0.04, -0.17, -0.42, -0.80, -1.35, -2.02, -2.87, -3.85, -4.97, -6.25, -7.67, -9.21, -10.88, -12.71, -14.70, -16.87, -19.21, -21.67, -24.01],
        [-0.00, -0.02, -0.09, -0.24, -0.48, -0.81, -1.25, -1.82, -2.49, -3.28, -4.20, -5.22, -6.35, -7.61, -8.99, -10.49, -12.13, -13.88, -15.80, -17.87],
    ]

    private static let dynamicsGainReductionTable: [[Double]] = [
        [-1.76, -3.75, -5.75, -7.75, -9.75, -11.75, -13.75, -15.75, -17.75, -19.75, -21.75, -23.75, -25.75, -27.75, -29.75, -31.75, -33.75, -35.75, -37.75, -39.75],
        [-1.06, -2.96, -4.92, -6.90, -8.89, -10.89, -12.88, -14.88, -16.88, -18.87, -20.87, -22.87, -24.87, -26.87, -28.87, -30.87, -32.87, -34.86, -36.86, -38.86],
        [-0.47, -1.97, -3.78, -5.67, -7.61, -9.57, -11.53, -13.51, -15.49, -17.48, -19.47, -21.46, -23.45, -25.44, -27.44, -29.43, -31.43, -33.42, -35.42, -37.42],
        [-0.16, -1.03, -2.42, -4.07, -5.85, -7.69, -9.58, -11.48, -13.41, -15.36, -17.31, -19.28, -21.24, -23.21, -25.19, -27.17, -29.15, -31.13, -33.12, -35.11],
        [-0.03, -0.37, -1.10, -2.17, -3.49, -4.97, -6.58, -8.27, -10.03, -11.83, -13.66, -15.52, -17.40, -19.29, -21.19, -23.11, -25.04, -26.97, -28.91, -30.86],
        [-0.01, -0.10, -0.36, -0.80, -1.45, -2.29, -3.29, -4.45, -5.73, -7.10, -8.56, -10.08, -11.66, -13.29, -14.97, -16.68, -18.43, -20.19, -21.98, -23.79],
        [-0.00, -0.04, -0.16, -0.39, -0.74, -1.22, -1.84, -2.61, -3.47, -4.46, -5.55, -6.73, -7.99, -9.32, -10.70, -12.15, -13.65, -15.18, -16.75, -18.37],
        [-0.00, -0.02, -0.09, -0.22, -0.43, -0.75, -1.15, -1.65, -2.26, -2.97, -3.78, -4.66, -5.64, -6.68, -7.81, -9.01, -10.26, -11.57, -12.92, -14.31],
    ]

    private static func table(for unit: DynamicsTranslationUnit) -> [[Double]] {
        switch unit {
        case .multibandCompressor: return multibandGainReductionTable
        case .dynamicsProcessor: return dynamicsGainReductionTable
        }
    }

    /// Measured gain reduction at the given overshoot above threshold. Returns
    /// zero at and below the threshold. Overshoot beyond the measured 40 dB
    /// extends the final table segment linearly; headroom interpolates in
    /// log(headroom) between measured grid rows.
    static func gainReductionDB(
        overshootDB: Double,
        headroomDB: Double,
        unit: DynamicsTranslationUnit
    ) -> Double {
        guard overshootDB > 0 else { return 0 }
        let clampedHeadroom = min(max(headroomDB, headroomMinimumDB), headroomMaximumDB)
        let rows = table(for: unit)
        let logH = log(clampedHeadroom)
        var lower = 0
        while lower + 1 < headroomGridDB.count - 1, headroomGridDB[lower + 1] <= clampedHeadroom {
            lower += 1
        }
        let upper = min(lower + 1, headroomGridDB.count - 1)
        let logLower = log(headroomGridDB[lower])
        let logUpper = log(headroomGridDB[upper])
        let t =
            logUpper > logLower
            ? min(max((logH - logLower) / (logUpper - logLower), 0), 1)
            : 0
        let lowerValue = rowGainReduction(rows[lower], overshootDB: overshootDB)
        let upperValue = rowGainReduction(rows[upper], overshootDB: overshootDB)
        return lowerValue + t * (upperValue - lowerValue)
    }

    private static func rowGainReduction(_ row: [Double], overshootDB: Double) -> Double {
        let position = overshootDB / overshootStepDB
        if position <= 1 {
            return row[0] * position
        }
        if overshootDB >= overshootMaximumDB {
            let slope = (row[row.count - 1] - row[row.count - 2]) / overshootStepDB
            return row[row.count - 1] + slope * (overshootDB - overshootMaximumDB)
        }
        let index = min(Int(position), row.count - 1)
        let fraction = position - Double(index)
        let lower = row[index - 1]
        let upper = row[index]
        return lower + fraction * (upper - lower)
    }

    /// The standard ratio a given headroom produces at the 10 dB reference
    /// overshoot: ratio = overshoot / (overshoot + gain reduction). A curve
    /// already at or beyond unity limiting reports `ratioMaximum`.
    static func ratio(forHeadroomDB headroomDB: Double, unit: DynamicsTranslationUnit) -> Double {
        let reduction = gainReductionDB(
            overshootDB: referenceOvershootDB,
            headroomDB: headroomDB,
            unit: unit
        )
        let rise = referenceOvershootDB + reduction
        let minimumRise = referenceOvershootDB / ratioMaximum
        guard rise > minimumRise else { return ratioMaximum }
        return min(max(referenceOvershootDB / rise, ratioMinimum), ratioMaximum)
    }

    /// Inverse of `ratio(forHeadroomDB:unit:)`: the headroom that produces the
    /// requested standard ratio at the reference overshoot. Ratios gentler
    /// than the unit can express map to maximum headroom; ratios harder than
    /// the unit can express map to the headroom where limiting begins (or the
    /// minimum headroom for the dynamics processor).
    static func headroomDB(forRatio ratio: Double, unit: DynamicsTranslationUnit) -> Double {
        let clampedRatio = min(max(ratio, ratioMinimum), ratioMaximum)
        if clampedRatio <= self.ratio(forHeadroomDB: headroomMaximumDB, unit: unit) {
            return headroomMaximumDB
        }
        if clampedRatio >= self.ratio(forHeadroomDB: headroomMinimumDB, unit: unit) {
            return headroomMinimumDB
        }
        var lower = headroomMinimumDB
        var upper = headroomMaximumDB
        for _ in 0..<80 {
            let middle = (lower + upper) / 2
            if self.ratio(forHeadroomDB: middle, unit: unit) > clampedRatio {
                lower = middle
            } else {
                upper = middle
            }
        }
        return (lower + upper) / 2
    }

    /// Static transfer-curve output level for the visualization: input level
    /// mapped through the measured curve plus post-compression makeup.
    static func outputLevelDB(
        inputDB: Double,
        thresholdDB: Double,
        headroomDB: Double,
        makeupDB: Double,
        unit: DynamicsTranslationUnit
    ) -> Double {
        inputDB
            + gainReductionDB(overshootDB: inputDB - thresholdDB, headroomDB: headroomDB, unit: unit)
            + makeupDB
    }

    /// Snaps a multiband makeup (band EQ) write away from the exact -1.0 dB
    /// value that silences the band.
    static func safeMultibandMakeupDB(_ value: Double) -> Double {
        abs(value + 1.0) < 0.005 ? makeupSentinelSubstituteDB : value
    }

    static func formattedRatio(_ ratio: Double) -> String {
        if ratio >= ratioMaximum { return "∞:1" }
        return String(format: "%.2f:1", ratio)
    }
}

/// The textbook feed-forward compressor gain law shared by the True Multiband
/// Compressor's DSP, its transfer-curve display, and the acceptance tests, so
/// all three agree by construction: unity below the knee, a quadratic soft
/// knee of the given width centered on the threshold, and a constant
/// 1/ratio slope above it.
enum StandardCompressorMath {
    static func gainReductionDB(overshootDB: Double, ratio: Double, kneeWidthDB: Double) -> Double {
        let boundedRatio = max(ratio, 1)
        let slope = 1 / boundedRatio - 1
        let knee = max(kneeWidthDB, 0)
        if knee <= 0 {
            return overshootDB > 0 ? slope * overshootDB : 0
        }
        if overshootDB <= -knee / 2 { return 0 }
        if overshootDB >= knee / 2 { return slope * overshootDB }
        let kneeInput = overshootDB + knee / 2
        return slope * kneeInput * kneeInput / (2 * knee)
    }
}

/// AUMultibandCompressor's static band-split insertion loss at fully neutral
/// settings (thresholds 0, headroom 40, EQ 0), measured by
/// `tools/mbc_insertion_loss.swift`: steady sines, 20 Hz–20 kHz, identical at
/// -30 and -15 dBFS (level-invariant, so it is pure linear filtering, not
/// compression). The loss dips ≈ -1.4 dB at crossover 1, ≈ -4.6 dB at
/// crossover 2, and ≈ -2.7 dB at crossover 3, and the curve tracks the
/// configured crossover frequencies (a sweep at 240/1800/8000 Hz reproduces
/// the 120/900/4000 Hz shape shifted; band-average model error ≤ 0.3 dB).
///
/// The display-side gain-reduction derivation subtracts these per-band
/// averages so a neutral compressor reads ≈ 0 dB GR instead of its own
/// plumbing loss. The physical loss itself still appears in the IN/OUT levels.
enum MultibandInsertionLoss {
    static let referenceCrossovers: [Double] = [120, 900, 4000]
    static let minimumFrequency = 20.0
    static let maximumFrequency = 20_000.0

    private static let referenceFrequencies: [Double] = [
        20.0, 23.2, 26.8, 31.1, 36.0, 41.7, 48.3, 56.0, 64.8, 75.1, 87.0, 100.7,
        116.7, 135.2, 156.5, 181.3, 210.0, 243.3, 281.8, 326.4, 378.1, 438.0,
        507.3, 587.6, 680.7, 788.5, 913.3, 1057.9, 1225.4, 1419.4, 1644.1,
        1904.4, 2205.9, 2555.1, 2959.7, 3428.3, 3971.0, 4599.7, 5328.0, 6171.5,
        7148.6, 8280.4, 9591.4, 11109.9, 12868.9, 14906.3, 17266.3, 20000.0,
    ]

    private static let referenceLossDB: [Double] = [
        0.059, -0.001, -0.021, -0.004, -0.023, -0.046, -0.074, -0.093, -0.203,
        -0.341, -0.597, -0.928, -1.277, -1.424, -1.330, -1.110, -0.899, -0.748,
        -0.669, -0.661, -0.743, -0.920, -1.256, -1.818, -2.699, -3.823, -4.553,
        -4.177, -3.245, -2.466, -1.998, -1.806, -1.840, -2.066, -2.414, -2.658,
        -2.429, -1.742, -1.042, -0.566, -0.292, -0.145, -0.068, -0.030, -0.012,
        -0.004, -0.001, -0.000,
    ]

    /// Modeled insertion loss at `frequency` for the given crossover
    /// configuration: the measured reference curve with its frequency axis
    /// warped piecewise log-linearly so each crossover-delimited segment maps
    /// onto the corresponding reference segment.
    static func lossDB(atFrequency frequency: Double, crossovers: [Double]) -> Double {
        referenceLoss(at: warpedFrequency(frequency, crossovers: sanitized(crossovers)))
    }

    /// Flat log-frequency average of the modeled loss inside each of the four
    /// crossover-delimited bands. This is the static baseline the per-band
    /// gain-reduction display subtracts.
    static func bandAverageLossDB(crossovers: [Double]) -> [Double] {
        let bounded = sanitized(crossovers)
        let edges = [minimumFrequency, bounded[0], bounded[1], bounded[2], maximumFrequency]
        let samplesPerBand = 64
        return (0..<4).map { band in
            let lower = edges[band]
            let upper = edges[band + 1]
            guard upper > lower else { return 0 }
            let logLower = log(lower)
            let logUpper = log(upper)
            var sum = 0.0
            for sample in 0..<samplesPerBand {
                let t = (Double(sample) + 0.5) / Double(samplesPerBand)
                let frequency = exp(logLower + (logUpper - logLower) * t)
                sum += referenceLoss(at: warpedFrequency(frequency, crossovers: bounded))
            }
            return sum / Double(samplesPerBand)
        }
    }

    private static func sanitized(_ crossovers: [Double]) -> [Double] {
        var result = [
            crossovers.count > 0 ? crossovers[0] : referenceCrossovers[0],
            crossovers.count > 1 ? crossovers[1] : referenceCrossovers[1],
            crossovers.count > 2 ? crossovers[2] : referenceCrossovers[2],
        ]
        for index in 0..<3 {
            let floorValue =
                index == 0
                ? minimumFrequency * 1.01
                : result[index - 1] * 1.01
            if !result[index].isFinite || result[index] < floorValue {
                result[index] = floorValue
            }
            if result[index] > maximumFrequency * 0.99 {
                result[index] = maximumFrequency * 0.99
            }
        }
        if result[1] <= result[0] { result[1] = result[0] * 1.01 }
        if result[2] <= result[1] { result[2] = result[1] * 1.01 }
        return result
    }

    private static func warpedFrequency(_ frequency: Double, crossovers: [Double]) -> Double {
        let bounded = min(max(frequency, minimumFrequency), maximumFrequency)
        let edges = [minimumFrequency, crossovers[0], crossovers[1], crossovers[2], maximumFrequency]
        let referenceEdges = [
            minimumFrequency,
            referenceCrossovers[0],
            referenceCrossovers[1],
            referenceCrossovers[2],
            maximumFrequency,
        ]
        var segment = 0
        while segment < 3, bounded > edges[segment + 1] {
            segment += 1
        }
        let logLower = log(edges[segment])
        let logUpper = log(edges[segment + 1])
        let t =
            logUpper > logLower
            ? (log(bounded) - logLower) / (logUpper - logLower)
            : 0
        let referenceLogLower = log(referenceEdges[segment])
        let referenceLogUpper = log(referenceEdges[segment + 1])
        return exp(referenceLogLower + (referenceLogUpper - referenceLogLower) * t)
    }

    private static func referenceLoss(at frequency: Double) -> Double {
        let bounded = min(max(frequency, referenceFrequencies[0]), referenceFrequencies[referenceFrequencies.count - 1])
        var upper = 1
        while upper < referenceFrequencies.count - 1, referenceFrequencies[upper] < bounded {
            upper += 1
        }
        let lower = upper - 1
        let logLower = log(referenceFrequencies[lower])
        let logUpper = log(referenceFrequencies[upper])
        let t =
            logUpper > logLower
            ? (log(bounded) - logLower) / (logUpper - logLower)
            : 0
        return referenceLossDB[lower] + t * (referenceLossDB[upper] - referenceLossDB[lower])
    }
}
