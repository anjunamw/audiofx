import AVFAudio
import Foundation
import Testing

@testable import audiofx

@Suite("Slow sidechain modulation reaches DSP")
@MainActor
struct SidechainSlowModulationTests {
    @Test func smallStepsAccumulateUntilTheDestinationUpdates() throws {
        let config = try TOMLParser.parse(
            source: """
                [device]
                input = "Input"
                output = "Output"
                [preamp]
                gain_db = 0
                [effects.auto_gain]
                enabled = true
                target_db = 0
                """)
        AutoGainAudioUnit.register()
        let node = AVAudioUnitEffect(audioComponentDescription: AutoGainAudioUnit.componentDescription)
        let tree = try #require(node.auAudioUnit.parameterTree)
        let parameter = try #require(tree.allParameters.first { $0.identifier == "target_db" })
        let target = AudioFXSidechainTarget.effectParameter(instanceID: "auto_gain", parameterKey: "target_db")
        let pipeline = AudioPipeline(config: config, verbose: false)
        pipeline.effectNodes["auto_gain"] = node
        pipeline.sidechainParameterBaselines[target] = 0
        pipeline.applySidechainOffsets([target: 0])
        for tick in 1...1_000 {
            pipeline.applySidechainOffsets([target: -Double(tick) * 0.0001])
        }
        #expect(abs(Double(parameter.value) + 0.1) <= 0.001)
        pipeline.applySidechainOffsets([:])
        #expect(parameter.value == 0)
    }
}
