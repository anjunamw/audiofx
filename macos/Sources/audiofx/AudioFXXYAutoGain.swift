import Foundation

struct AudioFXXYAutoGain {
    static let targetPeak = 0.85
    static let silenceFloor = 0.001
    private static let releaseSeconds = 0.8
    private(set) var gain = 1.0

    mutating func update(peak: Double, elapsed: Double) -> Double {
        guard peak.isFinite, peak > Self.silenceFloor else { return gain }
        let target = Config.UIConfig.clampedXYGain(Self.targetPeak / peak)
        if target < gain {
            gain = target
        } else {
            let duration = elapsed.isFinite ? min(max(elapsed, 0), 1) : 0
            let alpha = 1 - exp(-duration / Self.releaseSeconds)
            gain += alpha * (target - gain)
        }
        return gain
    }

    static func peak(left: [Float], right: [Float], start: Int) -> Double {
        guard left.count == right.count, start >= 0, start < left.count else { return 0 }
        var peak: Float = 0
        for index in start..<left.count where left[index].isFinite && right[index].isFinite {
            peak = max(peak, abs(left[index]), abs(right[index]))
        }
        return Double(peak)
    }
}

enum AudioFXXYGeometry {
    static func point(left: Float, right: Float, gain: Float, resolution: Int) -> (x: Int, y: Int)? {
        guard left.isFinite, right.isFinite, gain.isFinite, gain > 0, resolution > 1 else { return nil }
        let xNorm = (min(max(Double(left) * Double(gain), -1), 1) + 1) * 0.5
        let yNorm = (min(max(Double(right) * Double(gain), -1), 1) + 1) * 0.5
        let maxIndex = Double(resolution - 1)
        return (Int((xNorm * maxIndex).rounded()), Int(((1 - yNorm) * maxIndex).rounded()))
    }
}
