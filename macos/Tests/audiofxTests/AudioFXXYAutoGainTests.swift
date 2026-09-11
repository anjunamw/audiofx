import AppKit
import Foundation
import Testing

@testable import audiofx

@Suite("XY scaling preserves stereo geometry")
struct AudioFXXYAutoGainTests {
    @Test func quietSignalGrowsAndLoudSignalFitsImmediately() {
        var automatic = AudioFXXYAutoGain()
        for _ in 0..<120 { _ = automatic.update(peak: 0.1, elapsed: 1.0 / 60) }
        #expect(automatic.gain > 7)
        #expect(automatic.gain < 8.5)
        let gain = automatic.update(peak: 2, elapsed: 1.0 / 60)
        #expect(abs(gain * 2 - AudioFXXYAutoGain.targetPeak) < 1e-9)
    }

    @Test func silenceAndInvalidSamplesNeverMagnifyNoiseOrPoisonGain() {
        var automatic = AudioFXXYAutoGain()
        let initial = automatic.update(peak: 0.05, elapsed: 1)
        for peak in [0.0, 0.0001, Double.nan, Double.infinity] {
            #expect(automatic.update(peak: peak, elapsed: 1) == initial)
        }
        #expect(AudioFXXYAutoGain.peak(left: [0.2, .nan, .infinity], right: [-0.5, 1, 1], start: 0) == 0.5)
        for _ in 0..<20 { _ = automatic.update(peak: 0.002, elapsed: 1) }
        #expect(automatic.gain <= 64)
    }

    @Test func responseIsIndependentOfDisplayRefresh() {
        var slow = AudioFXXYAutoGain()
        var fast = AudioFXXYAutoGain()
        for _ in 0..<30 { _ = slow.update(peak: 0.1, elapsed: 1.0 / 30) }
        for _ in 0..<120 { _ = fast.update(peak: 0.1, elapsed: 1.0 / 120) }
        #expect(abs(slow.gain - fast.gain) < 1e-9)
    }

    @Test func axesStayIndependentAndUseOneScale() throws {
        let horizontal = try #require(AudioFXXYGeometry.point(left: 0.5, right: 0, gain: 1, resolution: 1_001))
        #expect(horizontal.x == 750 && horizontal.y == 500)
        let vertical = try #require(AudioFXXYGeometry.point(left: 0, right: 0.5, gain: 1, resolution: 1_001))
        #expect(vertical.x == 500 && vertical.y == 250)
        let scaled = try #require(AudioFXXYGeometry.point(left: 0.2, right: 0.1, gain: 2, resolution: 1_001))
        #expect(scaled.x - 500 == 2 * (500 - scaled.y))
        #expect(AudioFXXYGeometry.point(left: .nan, right: 0, gain: 1, resolution: 512) == nil)
    }

    @Test @MainActor func autoGainTogglePersistsAndRestoresManualGain() throws {
        var config = try TOMLParser.parse(
            source: """
                [device]
                input = "Input"
                output = "Output"
                [preamp]
                gain_db = 0
                [ui]
                xy_gain = 3
                xy_auto_gain = true
                """)
        #expect(config.ui.xyAutoGain)
        let directory = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".work")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("xy-auto-gain-\(UUID().uuidString).toml")
        var document = try ConfigurationDocument.create(config: config, at: url)
        #expect(try ConfigurationDocument.open(url: url).savedConfig == config)
        config.ui.xyAutoGain = false
        try document.save(config)
        #expect(try ConfigurationDocument.open(url: url).savedConfig.ui.xyGain == 3)
        #expect(try ConfigurationDocument.open(url: url).savedConfig.ui.xyAutoGain == false)

        let model = AudioFXEditorModel(config: config)
        let page = AudioFXSpectrumAnalyzerPageViewController(model: model)
        page.loadView()
        func views(in root: NSView) -> [NSView] { [root] + root.subviews.flatMap { views(in: $0) } }
        let toggle = try #require(views(in: page.view).compactMap { $0 as? NSSwitch }.first { $0.accessibilityLabel() == "Auto XY Gain" })
        toggle.state = .on
        #expect(toggle.sendAction(toggle.action, to: toggle.target))
        #expect(model.config.ui.xyAutoGain)
        #expect(model.config.ui.xyGain == 3)
    }
}
