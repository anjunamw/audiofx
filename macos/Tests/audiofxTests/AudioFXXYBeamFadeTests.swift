import Foundation
import Testing

@testable import audiofx

@Suite("X-Y beam color fade")
struct AudioFXXYBeamFadeTests {
    @Test
    func mixIsLinearFromBeamToTrail() {
        #expect(AudioFXXYBeamFade.mix(ageSeconds: 0, fadeSeconds: 0.5) == 1)
        #expect(AudioFXXYBeamFade.mix(ageSeconds: -1, fadeSeconds: 0.5) == 1)
        #expect(AudioFXXYBeamFade.mix(ageSeconds: 0.25, fadeSeconds: 0.5) == 0.5)
        #expect(AudioFXXYBeamFade.mix(ageSeconds: 0.5, fadeSeconds: 0.5) == 0)
        #expect(AudioFXXYBeamFade.mix(ageSeconds: 0.9, fadeSeconds: 0.5) == 0)
        #expect(AudioFXXYBeamFade.mix(ageSeconds: 0.0000005, fadeSeconds: 0.000001) == 0.5)
        #expect(AudioFXXYBeamFade.mix(ageSeconds: 1, fadeSeconds: 1) == 0)
        #expect(AudioFXXYBeamFade.mix(ageSeconds: 0, fadeSeconds: 1) == 1)
    }

    @Test
    func fadeChunkSkipsSamplesOlderThanTheHorizon() {
        #expect(
            AudioFXXYBeamFade.fadeSampleCount(fadeSeconds: 0.000001, sampleRate: 48_000, sampleBudget: 8_192) == 1
        )
        #expect(
            AudioFXXYBeamFade.fadeSampleCount(fadeSeconds: 0.1, sampleRate: 48_000, sampleBudget: 8_192) == 4_800
        )
        #expect(
            AudioFXXYBeamFade.fadeSampleCount(fadeSeconds: 1, sampleRate: 48_000, sampleBudget: 8_192) == 8_192
        )
        #expect(
            AudioFXXYBeamFade.fadeSampleCount(fadeSeconds: 1, sampleRate: 48_000, sampleBudget: 16) == 16
        )
        #expect(
            AudioFXXYBeamFade.fadeSampleCount(fadeSeconds: 0.02, sampleRate: 48_000, sampleBudget: 2_048) == 960
        )
    }

    @Test
    func clampMatchesTheAdvertisedRange() {
        #expect(Config.UIConfig.clampedXYBeamFade(0.000001) == 0.000001)
        #expect(Config.UIConfig.clampedXYBeamFade(1) == 1)
        #expect(Config.UIConfig.clampedXYBeamFade(0) == Config.UIConfig.xyBeamFadeMinimum)
        #expect(Config.UIConfig.clampedXYBeamFade(4) == Config.UIConfig.xyBeamFadeMaximum)
        #expect(Config.UIConfig.default.xyBeamFade == 0.02)
    }

    @Test
    func liveBeamIsHotterThanTrailAtTheSameEnergy() {
        let energy: Float = 0.4
        let trail = AudioFXXYBeamFade.brightness(energy: energy, mix: 0)
        let beam = AudioFXXYBeamFade.brightness(energy: energy, mix: 1)
        let mid = AudioFXXYBeamFade.brightness(energy: energy, mix: 0.5)
        #expect(trail == energy * 1.25)
        #expect(beam == energy * 2)
        #expect(mid == energy * 1.625)
        #expect(beam > mid)
        #expect(mid > trail)
        #expect(AudioFXXYBeamFade.brightness(energy: 1, mix: 1) == 1)
    }

    @Test
    func fadeHorizonTracksTheLiveStreamRate() {
        #expect(
            AudioFXXYBeamFade.fadeSampleCount(fadeSeconds: 0.1, sampleRate: 96_000, sampleBudget: 8_192) == 8_192
        )
        #expect(
            AudioFXXYBeamFade.fadeSampleCount(fadeSeconds: 0.1, sampleRate: 48_000, sampleBudget: 8_192) == 4_800
        )
        #expect(
            AudioFXXYBeamFade.fadeSampleCount(fadeSeconds: 0.1, sampleRate: 192_000, sampleBudget: 8_192) == 8_192
        )
    }
}
