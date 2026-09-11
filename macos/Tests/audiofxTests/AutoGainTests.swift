import Foundation
import Testing

@testable import audiofx

@Suite("Auto Gain windowed AGC")
struct AutoGainTests {
    @Test
    func singleSetpointMatchesLegacyTargetMinusLoudness() {
        #expect(
            AutoGainAudioUnit.desiredGainDB(
                targetDB: -18,
                meanDB: -18,
                loudnessDB: -6,
                currentGainDB: 3,
                minimumGainDB: -24,
                maximumGainDB: 8,
                ceilingDB: -1,
                peakDB: -6
            ) == -12)
    }

    @Test
    func holdWindowStopsHuntingBetweenMeanAndTarget() {
        let held = AutoGainAudioUnit.desiredGainDB(
            targetDB: -1,
            meanDB: -3,
            loudnessDB: -4,
            currentGainDB: 2,
            minimumGainDB: -24,
            maximumGainDB: 8,
            ceilingDB: 0,
            peakDB: -6
        )
        #expect(held == 2)
    }

    @Test
    func belowMeanHuntsTowardTarget() {
        let desired = AutoGainAudioUnit.desiredGainDB(
            targetDB: -1,
            meanDB: -3,
            loudnessDB: -20,
            currentGainDB: 0,
            minimumGainDB: -24,
            maximumGainDB: 8,
            ceilingDB: 0,
            peakDB: -20
        )
        #expect(desired == 8)
    }

    @Test
    func aboveTargetCutsTowardTarget() {
        let desired = AutoGainAudioUnit.desiredGainDB(
            targetDB: -1,
            meanDB: -3,
            loudnessDB: 0,
            currentGainDB: 0,
            minimumGainDB: -20,
            maximumGainDB: 0,
            ceilingDB: 0,
            peakDB: -6
        )
        #expect(desired == -1)
    }

    @Test
    func peakCeilingCutsImmediatelyEvenInsideTheWindow() {
        let desired = AutoGainAudioUnit.desiredGainDB(
            targetDB: -1,
            meanDB: -3,
            loudnessDB: -4,
            currentGainDB: 2,
            minimumGainDB: -24,
            maximumGainDB: 0,
            ceilingDB: 0,
            peakDB: 1
        )
        #expect(desired == -1)
    }

    @Test
    func gatedPeakCeilingStillClamps() {
        let clamped = AutoGainAudioUnit.clampGainDB(
            proposedGainDB: 0,
            minimumGainDB: -20,
            maximumGainDB: 0,
            ceilingDB: 0,
            peakDB: 3
        )
        #expect(clamped == -3)
    }

    @Test
    func swappedMeanAndTargetStillFormAWindow() {
        let held = AutoGainAudioUnit.desiredGainDB(
            targetDB: -3,
            meanDB: -1,
            loudnessDB: -4,
            currentGainDB: 2,
            minimumGainDB: -24,
            maximumGainDB: 8,
            ceilingDB: 0,
            peakDB: -6
        )
        #expect(held == 2)
    }

    @Test
    func speedMapsOntoTheHistoricalPIDPresets() {
        let slow = AutoGainAudioUnit.pidGains(speed: 0.001)
        #expect(abs(slow.kp - 0.001) < 1e-9)
        #expect(abs(slow.ki - 5) < 0.01)
        #expect(abs(slow.kd - 0.00001) < 1e-12)
        let fast = AutoGainAudioUnit.pidGains(speed: 15)
        #expect(abs(fast.kp - 15) < 1e-9)
        #expect(abs(fast.ki - 2.1875) < 0.01)
        #expect(fast.kd == 0)
        let windows = AutoGainAudioUnit.detectorTimeConstants(averagingTime: 3)
        #expect(abs(windows.slow - 3) < 1e-12)
        #expect(abs(windows.medium - 0.3) < 1e-12)
        #expect(abs(windows.peak - 0.2) < 1e-12)
    }

    @Test @MainActor
    func catalogAcceptsLimiterStyleGateAndSpeed() throws {
        let catalog = EffectCatalog.runtime()
        let autoGain = try #require(catalog.effect(typeID: "auto_gain"))
        let gate = try #require(autoGain.parameter(forConfigKey: "gate_db"))
        let speed = try #require(autoGain.parameter(forConfigKey: "speed"))
        #expect(gate.contains(-5))
        #expect(gate.contains(0))
        #expect(gate.contains(-80))
        #expect(!gate.contains(-81))
        #expect(speed.contains(15))
        #expect(speed.contains(0.001))
        let config = Config(
            device: Config.DeviceConfig(
                inputDevice: "In",
                outputDevice: "Out",
                sampleRate: 48_000,
                bitDepth: 32,
                bufferSize: 512,
                monitorRate: 0.1,
                peakHoldMs: 1_500
            ),
            preamp: Config.PreampConfig(gainDB: 0),
            eqBands: [],
            effects: [
                "auto_gain": Config.EffectConfig(
                    enabled: true,
                    preGainDB: 0,
                    effectType: "auto_gain",
                    parameters: [
                        "gate_db": -5,
                        "maximum_db": 0,
                        "mean_db": -3,
                        "target_db": -1,
                        "max_gain_db": 0,
                        "min_gain_db": -20,
                        "speed": 8,
                        "averaging_time": 3,
                    ]
                )
            ],
            effectOrder: ["auto_gain"]
        )
        let issues = ConfigurationValidator.validate(config, catalog: catalog)
        #expect(!issues.contains { $0.severity == .error })
    }

    @Test
    func displayNamePrefersCustomName() {
        #expect(
            AudioFXDisplayFormatter.instanceDisplayName(
                instanceID: "auto_gain_2",
                typeID: "auto_gain",
                customName: "Friday Peak Limiter",
                typeLabel: "Auto Gain"
            ) == "Friday Peak Limiter"
        )
        #expect(
            AudioFXDisplayFormatter.instanceDisplayName(
                instanceID: "auto_gain",
                typeID: "auto_gain",
                customName: nil,
                typeLabel: "Auto Gain"
            ) == "Auto Gain"
        )
        #expect(
            AudioFXDisplayFormatter.instanceDisplayName(
                instanceID: "auto_gain_2",
                typeID: "auto_gain",
                customName: "  ",
                typeLabel: "Auto Gain"
            ) == "Auto Gain 2"
        )
    }
}
