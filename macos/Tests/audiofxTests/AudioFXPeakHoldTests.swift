import Foundation
import Testing

@testable import audiofx

@Suite("Independent per-channel peak hold")
struct AudioFXPeakHoldTests {
    private let holdSeconds: TimeInterval = 1.5
    private let decayDBPerSecond: Float = 20
    private let poll: TimeInterval = 0.05

    @Test func leftSpikeDoesNotOverwriteQuietRightHold() {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        var left = AudioFXPeakHold().advanced(
            peakDB: -6,
            now: t0,
            holdSeconds: holdSeconds,
            decayDBPerSecond: decayDBPerSecond,
            elapsed: poll
        )
        var right = AudioFXPeakHold().advanced(
            peakDB: -40,
            now: t0,
            holdSeconds: holdSeconds,
            decayDBPerSecond: decayDBPerSecond,
            elapsed: poll
        )
        #expect(abs(left.heldDB - (-6)) < 1e-6)
        #expect(abs(right.heldDB - (-40)) < 1e-6)

        let t1 = t0.addingTimeInterval(poll)
        left = left.advanced(
            peakDB: -3,
            now: t1,
            holdSeconds: holdSeconds,
            decayDBPerSecond: decayDBPerSecond,
            elapsed: poll
        )
        right = right.advanced(
            peakDB: -50,
            now: t1,
            holdSeconds: holdSeconds,
            decayDBPerSecond: decayDBPerSecond,
            elapsed: poll
        )
        #expect(abs(left.heldDB - (-3)) < 1e-6)
        #expect(abs(right.heldDB - (-40)) < 1e-6)
        #expect(right.heldSince == t0)
        #expect(left.heldSince == t1)
    }

    @Test func rightSpikeDoesNotResetLeftHold() {
        let t0 = Date(timeIntervalSince1970: 1_700_000_100)
        var left = AudioFXPeakHold().advanced(
            peakDB: -8,
            now: t0,
            holdSeconds: holdSeconds,
            decayDBPerSecond: decayDBPerSecond,
            elapsed: poll
        )
        var right = AudioFXPeakHold().advanced(
            peakDB: -30,
            now: t0,
            holdSeconds: holdSeconds,
            decayDBPerSecond: decayDBPerSecond,
            elapsed: poll
        )
        let t1 = t0.addingTimeInterval(poll)
        left = left.advanced(
            peakDB: -18,
            now: t1,
            holdSeconds: holdSeconds,
            decayDBPerSecond: decayDBPerSecond,
            elapsed: poll
        )
        right = right.advanced(
            peakDB: -2,
            now: t1,
            holdSeconds: holdSeconds,
            decayDBPerSecond: decayDBPerSecond,
            elapsed: poll
        )
        #expect(abs(left.heldDB - (-8)) < 1e-6)
        #expect(left.heldSince == t0)
        #expect(abs(right.heldDB - (-2)) < 1e-6)
        #expect(right.heldSince == t1)
    }

    @Test func channelsDecayIndependentlyAfterHoldExpires() {
        let t0 = Date(timeIntervalSince1970: 1_700_000_200)
        var left = AudioFXPeakHold().advanced(
            peakDB: -4,
            now: t0,
            holdSeconds: holdSeconds,
            decayDBPerSecond: decayDBPerSecond,
            elapsed: poll
        )
        var right = AudioFXPeakHold().advanced(
            peakDB: -12,
            now: t0,
            holdSeconds: holdSeconds,
            decayDBPerSecond: decayDBPerSecond,
            elapsed: poll
        )
        let t1 = t0.addingTimeInterval(holdSeconds + poll)
        left = left.advanced(
            peakDB: -30,
            now: t1,
            holdSeconds: holdSeconds,
            decayDBPerSecond: decayDBPerSecond,
            elapsed: poll
        )
        right = right.advanced(
            peakDB: -24,
            now: t1,
            holdSeconds: holdSeconds,
            decayDBPerSecond: decayDBPerSecond,
            elapsed: poll
        )
        let decay = decayDBPerSecond * Float(poll)
        #expect(abs(left.heldDB - (-4 - decay)) < 1e-5)
        #expect(abs(right.heldDB - (-12 - decay)) < 1e-5)
        #expect(left.heldSince == t0)
        #expect(right.heldSince == t0)
    }
}
