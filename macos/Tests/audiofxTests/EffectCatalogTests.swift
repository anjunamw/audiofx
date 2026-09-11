import AudioToolbox
import Testing

@testable import audiofx

@Suite("Runtime Audio Unit metadata catalog")
struct EffectCatalogTests {
    @Test @MainActor
    func discoversEveryBuiltInWithSaneStableMetadata() {
        let catalog = EffectCatalog.runtime()
        let expectedIDs: Set<String> = [
            "high_pass", "low_pass", "band_pass_filter", "high_shelf_filter",
            "low_shelf_filter", "multiband_compressor", "true_multiband_compressor",
            "parametric_eq", "nband_eq", "graphic_eq", "filter", "dynamics_processor",
            "delay", "sample_delay", "pitch", "reverb", "reverb2",
            "sound_isolation", "bass_mono", "tube_warmth", "stereo_width", "peak_limiter", "auto_gain",
        ]

        #expect(catalog.effects.count == expectedIDs.count)
        #expect(Set(catalog.effects.map(\.typeID)) == expectedIDs)
        #expect(EffectCatalog.knownTypeIDs == expectedIDs)
        #expect(Set(EffectCatalog.componentIdentities.map(\.typeID)) == expectedIDs)

        for effect in catalog.effects {
            let identity = EffectCatalog.componentIdentity(for: effect.typeID)
            #expect(identity?.componentSubType == effect.componentSubType)
            #expect(identity?.componentManufacturer == effect.componentManufacturer)
            let component = EffectCatalog.componentDescription(for: effect.typeID)
            #expect(component?.componentType == kAudioUnitType_Effect)
            #expect(component?.componentSubType == effect.componentSubType)
            #expect(component?.componentManufacturer == effect.componentManufacturer)
            #expect(!effect.label.isEmpty)
            #expect(effect.componentSubType != 0)
            #expect(effect.componentManufacturer != 0)
            if effect.availabilityError == nil {
                #expect(!effect.parameters.isEmpty)
            }

            #expect(Set(effect.parameters.map(\.key)).count == effect.parameters.count)
            let addresses = effect.parameters.compactMap(\.auAddress)
            #expect(Set(addresses).count == addresses.count)
            for parameter in effect.parameters {
                #expect(!parameter.key.isEmpty)
                #expect(!parameter.label.isEmpty)
                #expect(parameter.minimumValue.isFinite)
                #expect(parameter.maximumValue.isFinite)
                #expect(parameter.defaultValue.isFinite)
                #expect(parameter.minimumValue <= parameter.maximumValue)
                #expect(parameter.contains(parameter.defaultValue))
            }
        }
    }

    @Test @MainActor
    func canonicalizesFloatMetadataAndValidatesInAUValueSpace() throws {
        let catalog = EffectCatalog.runtime()
        let dynamics = try #require(catalog.effect(typeID: "dynamics_processor"))
        let dynamicsHeadroom = try #require(dynamics.parameter(forConfigKey: "headroom"))

        #expect(dynamicsHeadroom.minimumValue == 0.1)
        #expect(dynamicsHeadroom.maximumValue == 40)
        #expect(dynamicsHeadroom.contains(0.1))
        #expect(dynamicsHeadroom.contains(40))
        #expect(!dynamicsHeadroom.contains(Double(AUValue(0.1).nextDown)))
        #expect(!dynamicsHeadroom.contains(Double(AUValue(40).nextUp)))

        let multiband = try #require(catalog.effect(typeID: "multiband_compressor"))
        for number in 1...4 {
            let headroom = try #require(multiband.parameter(forConfigKey: "headroom_\(number)"))
            #expect(headroom.minimumValue == 0.1)
            #expect(headroom.maximumValue == 40)
            #expect(headroom.contains(0.1))
            #expect(headroom.contains(40))
        }

        // Every discovered endpoint must round-trip through the runtime Float
        // domain, while the adjacent out-of-range Float remains invalid.
        for effect in catalog.effects where effect.availabilityError == nil {
            for parameter in effect.parameters {
                let minimum = AUValue(parameter.minimumValue)
                let maximum = AUValue(parameter.maximumValue)
                #expect(parameter.contains(Double(minimum)))
                #expect(parameter.contains(Double(maximum)))
                if minimum.nextDown.isFinite {
                    #expect(!parameter.contains(Double(minimum.nextDown)))
                }
                if maximum.nextUp.isFinite {
                    #expect(!parameter.contains(Double(maximum.nextUp)))
                }
            }
        }
    }

    @Test @MainActor
    func validationAcceptsExactHeadroomEndpointsAndFormatsRangeCleanly() throws {
        let catalog = EffectCatalog.runtime()
        for endpoint in [0.1, 40.0] {
            let dynamics = Self.config(
                instanceID: "dynamics_processor",
                typeID: "dynamics_processor",
                parameters: ["headroom": endpoint]
            )
            let dynamicsIssues = ConfigurationValidator.validate(dynamics, catalog: catalog)
            #expect(!dynamicsIssues.contains { $0.severity == .error })

            let multiband = Self.config(
                instanceID: "multiband_compressor",
                typeID: "multiband_compressor",
                parameters: Dictionary(
                    uniqueKeysWithValues: (1...4).map {
                        ("headroom_\($0)", endpoint)
                    })
            )
            let multibandIssues = ConfigurationValidator.validate(multiband, catalog: catalog)
            #expect(!multibandIssues.contains { $0.severity == .error })
        }

        let invalid = Self.config(
            instanceID: "dynamics_processor",
            typeID: "dynamics_processor",
            parameters: ["headroom": 0.09]
        )
        let issue = try #require(
            ConfigurationValidator.validate(invalid, catalog: catalog).first {
                $0.code == "effect_range"
            })
        #expect(issue.path == "effects.dynamics_processor.headroom")
        #expect(issue.message == "Dynamics Processor — Headroom must be between 0.1 and 40 dB.")
        #expect(!issue.message.contains("0.100000001"))
    }

    @Test @MainActor
    func audioFXUnitsUseTheirAUIdentifiersAsTheOnlyConfigKeys() throws {
        let catalog = EffectCatalog.runtime()
        let trueMultiband = try #require(catalog.effect(typeID: "true_multiband_compressor"))
        let bandKeys = ["start", "end", "threshold", "ratio", "attack", "release", "makeup"]
        for band in 1...TrueMultibandCompressorAudioUnit.maximumBandCount {
            for baseKey in bandKeys {
                let configKey = "\(baseKey)_\(band)"
                let parameter = try #require(
                    trueMultiband.parameter(forConfigKey: configKey),
                    "\(configKey) must resolve so the editor and config.toml share the same identifier"
                )
                #expect(parameter.key == configKey)
                #expect(parameter.aliases.isEmpty)
                #expect(parameter.auAddress != nil)
                #expect(
                    trueMultiband.parameter(forConfigKey: "band_\(band)_\(baseKey)") == nil,
                    "display-name-derived 'band_\(band)_\(baseKey)' must not resolve; the AU identifier is the single key form"
                )
            }
        }
        for variant in ["start-1", "Start_1", "START-1", "start 1"] {
            #expect(
                trueMultiband.parameter(forConfigKey: variant) == nil,
                "case/punctuation variant '\(variant)' must not resolve; only the exact identifier is a key"
            )
        }
        for key in ["band_count", "knee", "output_gain", "speed", "punch", "band_1_mono"] {
            let parameter = try #require(trueMultiband.parameter(forConfigKey: key))
            #expect(parameter.key == key)
            #expect(parameter.aliases.isEmpty)
        }

        let autoGain = try #require(catalog.effect(typeID: "auto_gain"))
        for key in [
            "target_db", "mean_db", "maximum_db", "max_gain_db", "gate_db",
            "min_gain_db", "speed", "averaging_time",
        ] {
            let parameter = try #require(autoGain.parameter(forConfigKey: key))
            #expect(parameter.key == key)
            #expect(parameter.aliases.isEmpty)
        }

        let bassMono = try #require(catalog.effect(typeID: "bass_mono"))
        let cutoff = try #require(bassMono.parameter(forConfigKey: "cutoff_frequency"))
        #expect(cutoff.key == "cutoff_frequency")
        #expect(cutoff.aliases.isEmpty)
        #expect(bassMono.parameter(forConfigKey: "cutoff-frequency") == nil)
        #expect(bassMono.parameter(forConfigKey: "Cutoff Frequency") == nil)

        let tubeWarmth = try #require(catalog.effect(typeID: "tube_warmth"))
        for key in [
            "drive_db", "warmth_percent", "air_cutoff_hz",
            "air_smoothing_percent", "mix_percent", "output_db",
        ] {
            let parameter = try #require(tubeWarmth.parameter(forConfigKey: key))
            #expect(parameter.key == key)
            #expect(parameter.aliases.isEmpty)
        }

        let stereoWidth = try #require(catalog.effect(typeID: "stereo_width"))
        for key in ["width_percent", "enhancement_low_hz", "enhancement_high_hz", "speed", "output_db"] {
            let parameter = try #require(stereoWidth.parameter(forConfigKey: key))
            #expect(parameter.key == key)
            #expect(parameter.aliases.isEmpty)
        }
    }

    @Test @MainActor
    func trueMultibandValidatorUsesAUDefaultsAndRejectsVariantSpellings() throws {
        let catalog = EffectCatalog.runtime()
        let descriptor = try #require(catalog.effect(typeID: "true_multiband_compressor"))
        let start5 = try #require(descriptor.parameter(forConfigKey: "start_5"))
        #expect(start5.defaultValue == 10_000)

        let partial = Self.config(
            instanceID: "true_multiband_compressor",
            typeID: "true_multiband_compressor",
            parameters: ["band_count": 5, "end_5": 8_000]
        )
        let partialIssues = ConfigurationValidator.validate(partial, catalog: catalog)
        #expect(
            partialIssues.contains {
                $0.code == "true_multiband_range"
                    && $0.path == "effects.true_multiband_compressor.start_5"
            },
            "an omitted start_5 means the AU default 10 kHz, which is above end_5 = 8 kHz"
        )

        let variant = Self.config(
            instanceID: "true_multiband_compressor",
            typeID: "true_multiband_compressor",
            parameters: ["band_count": 1, "start-1": 5_000, "end-1": 200]
        )
        let variantIssues = ConfigurationValidator.validate(variant, catalog: catalog)
        #expect(variantIssues.contains { $0.code == "unknown_parameter" && $0.path.hasSuffix("start-1") })
        #expect(variantIssues.contains { $0.code == "unknown_parameter" && $0.path.hasSuffix("end-1") })
        #expect(!variantIssues.contains { $0.code == "true_multiband_range" })
    }

    @Test @MainActor
    func preservesUnitSemanticsForRatiosCrossfadesAndCustomRates() throws {
        let catalog = EffectCatalog.runtime()
        let dynamics = try #require(catalog.effect(typeID: "dynamics_processor"))
        #expect(dynamics.parameter(forConfigKey: "expansion_ratio")?.unit == .ratio)

        for (effectID, parameterKey) in [
            ("delay", "dry_wet_mix"),
            ("pitch", "effect_blend"),
            ("reverb", "dry_wet_mix"),
        ] {
            let effect = try #require(catalog.effect(typeID: effectID))
            #expect(effect.parameter(forConfigKey: parameterKey)?.unit == .percent)
        }

        let autoGain = try #require(catalog.effect(typeID: "auto_gain"))
        #expect(autoGain.parameter(forConfigKey: "speed") != nil)
        #expect(autoGain.parameter(forConfigKey: "averaging_time") != nil)
        #expect(autoGain.parameter(forConfigKey: "pid_kp") == nil)
        #expect(autoGain.parameter(forConfigKey: "pid_ki") == nil)
        #expect(autoGain.parameter(forConfigKey: "pid_kd") == nil)
        #expect(autoGain.parameter(forConfigKey: "speed")?.minimumValue == 0.0001)
        #expect(autoGain.parameter(forConfigKey: "speed")?.maximumValue == 40)
        #expect(autoGain.parameter(forConfigKey: "averaging_time")?.unit == .seconds)
        #expect(autoGain.parameter(forConfigKey: "min_gain_db")?.minimumValue == -60)
        #expect(autoGain.parameter(forConfigKey: "gate_db")?.minimumValue == -80)
        #expect(autoGain.parameter(forConfigKey: "gate_db")?.maximumValue == 0)
        #expect(autoGain.parameter(forConfigKey: "maximum_db")?.minimumValue == -40)
        #expect(autoGain.parameter(forConfigKey: "maximum_db")?.maximumValue == 0)
        #expect(autoGain.parameter(forConfigKey: "mean_db") != nil)
        #expect(autoGain.parameter(forConfigKey: "guard_ceiling_db") == nil)
        #expect(
            AutoGainAudioUnit.desiredGainDB(
                targetDB: -18,
                meanDB: -18,
                loudnessDB: -6,
                currentGainDB: 0,
                minimumGainDB: -24,
                maximumGainDB: 8,
                ceilingDB: -1,
                peakDB: -6
            ) == -12)

        #expect(TubeWarmthAudioUnit.normalizedTriode(0, bias: 0.2) == 0)
        let tubeWarmth = try #require(catalog.effect(typeID: "tube_warmth"))
        #expect(tubeWarmth.parameter(forConfigKey: "drive_db")?.unit == .decibels)
        #expect(tubeWarmth.parameter(forConfigKey: "warmth_percent")?.unit == .percent)
        #expect(tubeWarmth.parameter(forConfigKey: "air_cutoff_hz")?.unit == .hertz)
        #expect(tubeWarmth.parameter(forConfigKey: "mix_percent")?.unit == .percent)

        let stereoWidth = try #require(catalog.effect(typeID: "stereo_width"))
        #expect(stereoWidth.parameter(forConfigKey: "width_percent")?.unit == .percent)
        #expect(stereoWidth.parameter(forConfigKey: "enhancement_low_hz")?.unit == .hertz)
        #expect(stereoWidth.parameter(forConfigKey: "enhancement_high_hz")?.unit == .hertz)
        #expect(stereoWidth.parameter(forConfigKey: "speed") != nil)
        #expect(stereoWidth.parameter(forConfigKey: "bass_mono_frequency") == nil)
    }

    @Test
    func tubeWarmthAndStereoWidthMathUseTheExpectedSignalTopology() {
        #expect(TubeWarmthAudioUnit.normalizedTriode(0, bias: 0.2) == 0)
        let positive = TubeWarmthAudioUnit.triodeResponse(
            input: 0.8,
            driveDB: 12,
            warmthPercent: 100
        )
        let negative = TubeWarmthAudioUnit.triodeResponse(
            input: -0.8,
            driveDB: 12,
            warmthPercent: 100
        )
        #expect(abs(positive) < 0.8)
        #expect(abs(negative) < 0.8)
        #expect(abs(positive + negative) > 0.01, "A biased triode stage must be asymmetric.")

        let expanded = StereoWidthAudioUnit.widened(
            left: 1,
            right: -1,
            lowSide: 0,
            width: 1.25
        )
        #expect(abs(expanded.left - 1.25) < 0.0001)
        #expect(abs(expanded.right + 1.25) < 0.0001)

        let centered = StereoWidthAudioUnit.widened(
            left: 1,
            right: -1,
            lowSide: 1,
            width: 1.25
        )
        #expect(abs(centered.left) < 0.0001)
        #expect(abs(centered.right) < 0.0001)
    }

    @Test @MainActor
    func decodesDisplayCurveAsMaskedEnumRatherThanIndependentFlags() throws {
        #expect(EffectCatalog.parameterDisplayScale(.flag_DisplayLogarithmic) == .logarithmic)
        #expect(EffectCatalog.parameterDisplayScale(.flag_DisplaySquareRoot) == .squareRoot)
        #expect(EffectCatalog.parameterDisplayScale(.flag_DisplaySquared) == .squared)
        #expect(EffectCatalog.parameterDisplayScale(.flag_DisplayCubeRoot) == .cubeRoot)
        #expect(EffectCatalog.parameterDisplayScale(.flag_DisplayCubed) == .cubed)
        #expect(EffectCatalog.parameterDisplayScale(.flag_DisplayExponential) == .exponential)

        let catalog = EffectCatalog.runtime()
        let reverb = try #require(catalog.effect(typeID: "reverb2"))
        #expect(reverb.parameter(forConfigKey: "low_freq_decay_time")?.displayScale == .exponential)
    }

    @Test @MainActor
    func validationRejectsFractionalBooleanIndexedAndSampleFrameValues() {
        let catalog = EffectCatalog.runtime()
        let cases: [(String, String, String)] = [
            ("nband_eq", "bypass_1", "0 or 1"),
            ("graphic_eq", "number_of_bands", "whole indexed value"),
            ("sample_delay", "in_to_out_delay", "whole number"),
        ]

        for (effectID, parameterKey, expectedRequirement) in cases {
            let config = Self.config(
                instanceID: effectID,
                typeID: effectID,
                parameters: [parameterKey: 0.5]
            )
            let issues = ConfigurationValidator.validate(config, catalog: catalog)
            #expect(
                issues.contains {
                    $0.code == "effect_discrete_value"
                        && $0.path == "effects.\(effectID).\(parameterKey)"
                        && $0.message.contains(expectedRequirement)
                })
        }
    }

    @Test @MainActor
    func parameterListingUsesExactCatalogKeysAndUnits() throws {
        let catalog = EffectCatalog.runtime()
        for effectID in [
            "delay", "nband_eq", "graphic_eq", "dynamics_processor", "auto_gain",
        ] {
            let effect = try #require(catalog.effect(typeID: effectID))
            let listing = AudioPipeline.parameterListing(effectName: effectID, catalog: catalog)
            #expect(Self.listedKeys(in: listing) == effect.parameters.map(\.key))
        }

        let delayKeys = Self.listedKeys(
            in: AudioPipeline.parameterListing(effectName: "delay", catalog: catalog)
        )
        #expect(delayKeys.contains("dry_wet_mix"))
        #expect(!delayKeys.contains("dry/wet_mix"))

        let nBandKeys = Self.listedKeys(
            in: AudioPipeline.parameterListing(effectName: "nband_eq", catalog: catalog)
        )
        #expect(nBandKeys.contains("bypass_1"))
        #expect(nBandKeys.contains("bypass_8"))
        #expect(nBandKeys.contains("frequency_1"))
        #expect(nBandKeys.contains("frequency_8"))

        let graphicKeys = Self.listedKeys(
            in: AudioPipeline.parameterListing(effectName: "graphic_eq", catalog: catalog)
        )
        #expect(graphicKeys.contains("20_0_hz"))
        #expect(!graphicKeys.contains("20.0_hz"))

        let dynamicsListing = AudioPipeline.parameterListing(
            effectName: "dynamics_processor",
            catalog: catalog
        )
        let autoGainListing = AudioPipeline.parameterListing(
            effectName: "auto_gain",
            catalog: catalog
        )
        #expect(
            dynamicsListing.split(separator: "\n").contains {
                $0.hasPrefix("expansion_ratio") && $0.hasSuffix(":1")
            })
        #expect(
            autoGainListing.split(separator: "\n").contains {
                $0.hasPrefix("speed")
            })
        #expect(
            autoGainListing.split(separator: "\n").contains {
                $0.hasPrefix("averaging_time")
            })
    }

    private static func config(
        instanceID: String,
        typeID: String,
        parameters: [String: Double]
    ) -> Config {
        Config(
            device: Config.DeviceConfig(
                inputDevice: "Test Input",
                outputDevice: "Test Output",
                sampleRate: 48_000,
                bitDepth: 32,
                bufferSize: 512,
                monitorRate: 0.1,
                peakHoldMs: 1_500
            ),
            preamp: Config.PreampConfig(gainDB: 0),
            eqBands: [],
            effects: [
                instanceID: Config.EffectConfig(
                    enabled: true,
                    preGainDB: 0,
                    effectType: typeID,
                    parameters: parameters
                )
            ],
            effectOrder: [instanceID]
        )
    }

    private static func listedKeys(in listing: String) -> [String] {
        listing.split(separator: "\n").dropFirst(4).compactMap { line in
            line.split(whereSeparator: { $0.isWhitespace }).first.map { String($0) }
        }
    }
}
