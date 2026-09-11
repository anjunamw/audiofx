import Foundation

/// Shared EQ math. The graph still evaluates the RBJ cookbook in the z-plane
/// (cheap, exact). The render unit uses a linear-trapezoidal (TPT) SVF so
/// 5 Hz…40 kHz stays well-conditioned at every supported sample rate without
/// oversampling. 0 dB peaking/shelf sections are identity and are skipped.
enum AudioFXBiquadResponse {
    static let passbandMinimumHz = 5.0
    static let passbandMaximumHz = 40_000.0

    static func nyquistLimitedMaximumHz(sampleRate: Double) -> Double {
        min(passbandMaximumHz, max(sampleRate * 0.49, passbandMinimumHz))
    }

    static func clampFrequency(_ frequency: Double, sampleRate: Double) -> Double {
        min(max(frequency, passbandMinimumHz), nyquistLimitedMaximumHz(sampleRate: sampleRate))
    }

    /// Cytomic linear-trapezoidal SVF. `y = m0*x + m1*v1 + m2*v2`.
    struct TPTSection: Equatable {
        var a1: Double
        var a2: Double
        var a3: Double
        var m0: Double
        var m1: Double
        var m2: Double
    }

    struct Coefficients: Equatable {
        var b0: Double
        var b1: Double
        var b2: Double
        var a0: Double
        var a1: Double
        var a2: Double

        var normalized: (b0: Double, b1: Double, b2: Double, a1: Double, a2: Double) {
            let inverse = a0 == 0 ? 1 : 1 / a0
            return (b0 * inverse, b1 * inverse, b2 * inverse, a1 * inverse, a2 * inverse)
        }

        var isIdentity: Bool {
            let n = normalized
            return abs(n.b0 - 1) < 1e-12
                && abs(n.b1) < 1e-12
                && abs(n.b2) < 1e-12
                && abs(n.a1) < 1e-12
                && abs(n.a2) < 1e-12
        }
    }

    static func coefficients(
        filterType: String,
        frequency: Double,
        gainDB: Double,
        bandwidth: Double,
        sampleRate: Double
    ) -> Coefficients {
        let fs = max(sampleRate, 1)
        let center = clampFrequency(frequency, sampleRate: fs)
        let w0 = 2 * Double.pi * center / fs
        let sinW0 = sin(w0)
        let cosW0 = cos(w0)
        let boundedBandwidth = min(max(bandwidth, 0.05), 10)
        let safeSin = abs(sinW0) < 1e-9 ? 1e-9 : sinW0
        let alpha = sinW0 * sinh(log(2) / 2 * boundedBandwidth * w0 / safeSin)
        let a = pow(10, gainDB / 40)

        switch normalizedFilterType(filterType) {
        case "low_shelf", "resonant_low_shelf":
            let sqrtA = sqrt(a)
            let twoSqrtAAlpha = 2 * sqrtA * alpha
            return Coefficients(
                b0: a * ((a + 1) - (a - 1) * cosW0 + twoSqrtAAlpha),
                b1: 2 * a * ((a - 1) - (a + 1) * cosW0),
                b2: a * ((a + 1) - (a - 1) * cosW0 - twoSqrtAAlpha),
                a0: (a + 1) + (a - 1) * cosW0 + twoSqrtAAlpha,
                a1: -2 * ((a - 1) + (a + 1) * cosW0),
                a2: (a + 1) + (a - 1) * cosW0 - twoSqrtAAlpha
            )
        case "high_shelf", "resonant_high_shelf":
            let sqrtA = sqrt(a)
            let twoSqrtAAlpha = 2 * sqrtA * alpha
            return Coefficients(
                b0: a * ((a + 1) + (a - 1) * cosW0 + twoSqrtAAlpha),
                b1: -2 * a * ((a - 1) + (a + 1) * cosW0),
                b2: a * ((a + 1) + (a - 1) * cosW0 - twoSqrtAAlpha),
                a0: (a + 1) - (a - 1) * cosW0 + twoSqrtAAlpha,
                a1: 2 * ((a - 1) - (a + 1) * cosW0),
                a2: (a + 1) - (a - 1) * cosW0 - twoSqrtAAlpha
            )
        case "low_pass", "resonant_low_pass":
            return Coefficients(
                b0: (1 - cosW0) / 2, b1: 1 - cosW0, b2: (1 - cosW0) / 2,
                a0: 1 + alpha, a1: -2 * cosW0, a2: 1 - alpha
            )
        case "high_pass", "resonant_high_pass":
            return Coefficients(
                b0: (1 + cosW0) / 2, b1: -(1 + cosW0), b2: (1 + cosW0) / 2,
                a0: 1 + alpha, a1: -2 * cosW0, a2: 1 - alpha
            )
        case "band_pass":
            return Coefficients(
                b0: alpha, b1: 0, b2: -alpha,
                a0: 1 + alpha, a1: -2 * cosW0, a2: 1 - alpha
            )
        case "band_stop", "notch":
            return Coefficients(
                b0: 1, b1: -2 * cosW0, b2: 1,
                a0: 1 + alpha, a1: -2 * cosW0, a2: 1 - alpha
            )
        default:
            return Coefficients(
                b0: 1 + alpha * a, b1: -2 * cosW0, b2: 1 - alpha * a,
                a0: 1 + alpha / a, a1: -2 * cosW0, a2: 1 - alpha / a
            )
        }
    }

    static func tptSection(
        filterType: String,
        frequency: Double,
        gainDB: Double,
        bandwidth: Double,
        sampleRate: Double
    ) -> TPTSection {
        let fs = max(sampleRate, 1)
        let f = clampFrequency(frequency, sampleRate: fs)
        let w0 = 2 * Double.pi * f / fs
        let sinW0 = sin(w0)
        let boundedBandwidth = min(max(bandwidth, 0.05), 10)
        let safeSin = abs(sinW0) < 1e-12 ? 1e-12 : sinW0
        let q = max(0.025, 1 / (2 * sinh(log(2) / 2 * boundedBandwidth * w0 / safeSin)))
        let amplitude = pow(10, gainDB / 40)

        func packed(g: Double, k: Double, m0: Double, m1: Double, m2: Double) -> TPTSection {
            let a1 = 1 / (1 + g * (g + k))
            let a2 = g * a1
            return TPTSection(a1: a1, a2: a2, a3: g * a2, m0: m0, m1: m1, m2: m2)
        }

        let g0 = tan(Double.pi * f / fs)
        switch normalizedFilterType(filterType) {
        case "low_shelf", "resonant_low_shelf":
            let k = 1 / q
            return packed(g: g0 / sqrt(amplitude), k: k, m0: 1, m1: k * (amplitude - 1), m2: amplitude * amplitude - 1)
        case "high_shelf", "resonant_high_shelf":
            let k = 1 / q
            return packed(
                g: g0 * sqrt(amplitude),
                k: k,
                m0: amplitude * amplitude,
                m1: k * (1 - amplitude) * amplitude,
                m2: 1 - amplitude * amplitude
            )
        case "low_pass", "resonant_low_pass":
            let k = 1 / q
            return packed(g: g0, k: k, m0: 0, m1: 0, m2: 1)
        case "high_pass", "resonant_high_pass":
            let k = 1 / q
            return packed(g: g0, k: k, m0: 1, m1: -k, m2: -1)
        case "band_pass":
            let k = 1 / q
            return packed(g: g0, k: k, m0: 0, m1: 1, m2: 0)
        case "band_stop", "notch":
            let k = 1 / q
            return packed(g: g0, k: k, m0: 1, m1: -k, m2: 0)
        default:
            let k = 1 / (q * amplitude)
            return packed(g: g0, k: k, m0: 1, m1: k * (amplitude * amplitude - 1), m2: 0)
        }
    }

    static func magnitudeDB(
        filterType: String,
        frequency: Double,
        gainDB: Double,
        bandwidth: Double,
        at probeFrequency: Double,
        sampleRate: Double
    ) -> Double {
        let fs = max(sampleRate, 40_100)
        let c = coefficients(
            filterType: filterType,
            frequency: frequency,
            gainDB: gainDB,
            bandwidth: bandwidth,
            sampleRate: fs
        )
        let omega = min(2 * Double.pi * max(probeFrequency, 1) / fs, Double.pi)
        let z1r = cos(omega)
        let z1i = -sin(omega)
        let z2r = cos(2 * omega)
        let z2i = -sin(2 * omega)
        let numeratorReal = c.b0 + c.b1 * z1r + c.b2 * z2r
        let numeratorImag = c.b1 * z1i + c.b2 * z2i
        let denominatorReal = c.a0 + c.a1 * z1r + c.a2 * z2r
        let denominatorImag = c.a1 * z1i + c.a2 * z2i
        let numerator = numeratorReal * numeratorReal + numeratorImag * numeratorImag
        let denominator = denominatorReal * denominatorReal + denominatorImag * denominatorImag
        guard numerator > 1e-24, denominator > 1e-24 else { return -120 }
        return 10 * log10(numerator / denominator)
    }

    /// Bandwidth in octaves for a resonance/Q-style parameter in dB, matching
    /// the RBJ resonant-filter convention used by Apple's filter units.
    static func bandwidthOctaves(forResonanceDB resonance: Double) -> Double {
        let q = max(0.05, 0.7071067811865476 * pow(10, resonance / 20))
        return bandwidthOctaves(forQ: q)
    }

    static func bandwidthOctaves(forQ q: Double) -> Double {
        let bounded = max(q, 0.025)
        return min(max((2 / log(2)) * asinh(1 / (2 * bounded)), 0.05), 10)
    }

    static func normalizedFilterType(_ value: String) -> String {
        value.lowercased().replacingOccurrences(of: "-", with: "_")
    }

    /// Peaking and shelf sections at 0 dB are algebraically identity. Pass
    /// filters are not, even at 0 dB of "gain".
    static func isGainIdentity(filterType: String, gainDB: Double) -> Bool {
        guard abs(gainDB) < 1e-9 else { return false }
        switch normalizedFilterType(filterType) {
        case "low_pass", "high_pass", "resonant_low_pass", "resonant_high_pass",
            "band_pass", "band_stop", "notch":
            return false
        default:
            return true
        }
    }
}
