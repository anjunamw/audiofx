import Foundation
import Testing

@testable import audiofx

@Suite("Native parameter value formatting")
struct AudioFXParameterValueCodecTests {
    @Test
    func smallAUValuesKeepMeaningfulPrecision() {
        let descriptor = Self.descriptor(
            minimum: Double(Float(0.0001)),
            maximum: 2,
            unit: .seconds
        )

        #expect(AudioFXParameterValueCodec.format(descriptor.minimumValue, descriptor: descriptor) == "0.0001")
        #expect(AudioFXParameterValueCodec.format(Double(Float(0.001)), descriptor: descriptor) == "0.001")
        #expect(AudioFXParameterValueCodec.format(Double(Float(0.1)), descriptor: descriptor) == "0.1")

        let committed = AudioFXParameterValueCodec.committedValue(0.0001, descriptor: descriptor)
        #expect(committed != nil)
        #expect(Float(committed ?? 0) == Float(descriptor.minimumValue))
    }

    @Test
    func displayedEndpointsSnapToRawAUBoundsOnly() {
        let minimum = Double(Float(0.1))
        let maximum = Double(Float(40).nextDown)
        let descriptor = Self.descriptor(
            minimum: minimum,
            maximum: maximum,
            unit: .decibels
        )

        #expect(AudioFXParameterValueCodec.format(minimum, descriptor: descriptor) == "0.1")
        #expect(AudioFXParameterValueCodec.format(maximum, descriptor: descriptor) == "40")
        #expect(AudioFXParameterValueCodec.committedValue(0.1, descriptor: descriptor) == minimum)
        #expect(AudioFXParameterValueCodec.committedValue(40, descriptor: descriptor) == maximum)

        #expect(AudioFXParameterValueCodec.committedValue(0.0999, descriptor: descriptor) == nil)
        #expect(AudioFXParameterValueCodec.committedValue(40.0001, descriptor: descriptor) == nil)
    }

    @Test
    func unitSuffixesAreParsedWithoutRescalingValues() {
        let seconds = Self.descriptor(minimum: 0, maximum: 2, unit: .seconds)
        let percent = Self.descriptor(minimum: 0, maximum: 100, unit: .percent)
        let ratio = Self.descriptor(minimum: 1, maximum: 50, unit: .ratio)
        let milliseconds = Self.descriptor(minimum: 0, maximum: 500, unit: .milliseconds)

        #expect(AudioFXParameterValueCodec.parse("0.001 s", descriptor: seconds) == 0.001)
        #expect(AudioFXParameterValueCodec.parse("50%", descriptor: percent) == 50)
        #expect(AudioFXParameterValueCodec.parse("2:1", descriptor: ratio) == 2)
        #expect(AudioFXParameterValueCodec.parse("1ms2", descriptor: milliseconds) == nil)
        #expect(AudioFXParameterValueCodec.committedValue(50, descriptor: percent) == 50)
    }

    @Test
    func indexedControlsOnlyProduceDiscreteValues() {
        let indexed = Self.descriptor(
            kind: .choice,
            minimum: 0,
            maximum: 3,
            unit: .indexed
        )

        #expect(AudioFXParameterValueCodec.isDiscreteNumeric(indexed))
        #expect(AudioFXParameterValueCodec.discreteTickCount(indexed) == 4)
        #expect(AudioFXParameterValueCodec.format(1.75, descriptor: indexed) == "2")
        #expect(AudioFXParameterValueCodec.committedValue(1.6, descriptor: indexed) == 2)
        #expect(AudioFXParameterValueCodec.committedValue(3.1, descriptor: indexed) == nil)

        let listed = Self.descriptor(
            kind: .choice,
            minimum: 0,
            maximum: 4,
            unit: .indexed,
            choices: [
                EffectParameterChoice(value: 0, label: "Off"),
                EffectParameterChoice(value: 2, label: "Medium"),
                EffectParameterChoice(value: 4, label: "High"),
            ]
        )
        #expect(AudioFXParameterValueCodec.committedValue(2, descriptor: listed) == 2)
        #expect(AudioFXParameterValueCodec.committedValue(1, descriptor: listed) == nil)
    }

    @Test
    func auValuesSerializeCompactlyWhileNativeDoublesKeepPrecision() {
        let rawMinimum = Double(Float(0.1))
        let auDescriptor = Self.descriptor(
            minimum: rawMinimum,
            maximum: 40,
            unit: .decibels,
            address: 7
        )
        let nativeDescriptor = Self.descriptor(
            minimum: 0,
            maximum: 1,
            unit: .generic,
            address: nil
        )

        #expect(AudioFXParameterValueCodec.configurationValue(rawMinimum, descriptor: auDescriptor) == 0.1)
        #expect(AudioFXParameterValueCodec.presentationValue(0.1, descriptor: auDescriptor) == rawMinimum)

        let precise = 0.1234567890123
        #expect(AudioFXParameterValueCodec.configurationValue(precise, descriptor: nativeDescriptor) == precise)
    }

    private static func descriptor(
        kind: EffectParameterValueKind = .number,
        minimum: Double,
        maximum: Double,
        unit: EffectParameterUnit,
        address: UInt64? = 1,
        choices: [EffectParameterChoice] = []
    ) -> EffectParameterDescriptor {
        EffectParameterDescriptor(
            key: "test",
            label: "Test",
            auAddress: address,
            valueKind: kind,
            minimumValue: minimum,
            maximumValue: maximum,
            defaultValue: minimum,
            unit: unit,
            displayScale: .linear,
            choices: choices,
            aliases: [],
            help: nil,
            isWritable: true
        )
    }
}
