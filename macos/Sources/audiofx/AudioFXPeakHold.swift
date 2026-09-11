import Foundation

struct AudioFXPeakHold: Equatable, Sendable {
    var heldDB: Float
    var heldSince: Date

    init(heldDB: Float = -100, heldSince: Date = .distantPast) {
        self.heldDB = heldDB
        self.heldSince = heldSince
    }

    func advanced(
        peakDB: Float,
        now: Date,
        holdSeconds: TimeInterval,
        decayDBPerSecond: Float,
        elapsed: TimeInterval
    ) -> AudioFXPeakHold {
        if peakDB >= heldDB {
            return AudioFXPeakHold(heldDB: peakDB, heldSince: now)
        }
        if now.timeIntervalSince(heldSince) <= holdSeconds {
            return self
        }
        let decay = decayDBPerSecond * Float(max(elapsed, 0))
        return AudioFXPeakHold(
            heldDB: max(peakDB, heldDB - decay),
            heldSince: heldSince
        )
    }
}
