import AppKit
import Foundation

// MARK: - Live spectrum

/// Log-frequency spectrum of the focused stage: the signal entering the effect
/// (dim fill), the signal leaving it (bright trace), and an optional filter
/// response overlay on a ±24 dB scale.
@MainActor
final class AudioFXSpectrumView: NSView {
    var responseOverlay: [(frequency: Double, db: Double)]? {
        didSet { needsDisplay = true }
    }

    /// Slow-falling peak trace drawn above the live spectrum. Used by the
    /// dedicated Spectrum Analyzer page.
    var showsPeakHold = false

    var titleOverlay: String?

    var decayPerTickDB: Float = Float(Config.UIConfig.default.spectrumDecayDB)
    var peakHoldDecayPerTickDB: Float = Float(Config.UIConfig.default.spectrumPeakDecayDB)

    private var binFrequencies: [Double] = []
    private var preBinsDB: [Float]?
    private var displayedPostDB: [Float]?
    private var displayedPreDB: [Float]?
    private var peakHoldDB: [Float]?
    private var hasLiveData = false
    private static let floorDB: Float = -100

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = AudioFXPalette.recessedSurface.cgColor
        layer?.cornerRadius = 8
        layer?.borderWidth = 1
        layer?.borderColor = AudioFXPalette.border.cgColor
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Live frequency spectrum")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(preBinsDB: [Float]?, postBinsDB: [Float]?, binFrequencies: [Double]) {
        self.binFrequencies = binFrequencies
        hasLiveData = postBinsDB != nil
        displayedPostDB = smoothed(previous: displayedPostDB, next: postBinsDB, decay: decayPerTickDB)
        displayedPreDB = smoothed(previous: displayedPreDB, next: preBinsDB, decay: decayPerTickDB)
        if showsPeakHold {
            peakHoldDB = smoothed(previous: peakHoldDB, next: postBinsDB, decay: peakHoldDecayPerTickDB)
        } else {
            peakHoldDB = nil
        }
        needsDisplay = true
    }

    func markIdle() {
        hasLiveData = false
        needsDisplay = true
    }

    func apply(_ ui: Config.UIConfig) {
        decayPerTickDB = Float(Config.UIConfig.clampedSpectrumDecayDB(ui.spectrumDecayDB))
        peakHoldDecayPerTickDB = Float(Config.UIConfig.clampedSpectrumPeakDecayDB(ui.spectrumPeakDecayDB))
    }

    private func smoothed(previous: [Float]?, next: [Float]?, decay: Float) -> [Float]? {
        guard let next else { return previous }
        guard var result = previous, result.count == next.count else { return next }
        for index in 0..<result.count {
            let decayed = result[index] - decay
            result[index] = max(next[index], max(decayed, Self.floorDB))
        }
        return result
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard bounds.width >= 200, bounds.height >= 90 else { return }
        let plot = bounds.insetBy(dx: 44, dy: 24)
        drawGrid(in: plot)
        if let pre = displayedPreDB, pre.count == binFrequencies.count {
            drawSpectrum(pre, in: plot, stroke: nil, fill: AudioFXPalette.offWhite.withAlphaComponent(0.10))
        }
        if let post = displayedPostDB, post.count == binFrequencies.count {
            drawSpectrum(
                post,
                in: plot,
                stroke: AudioFXPalette.teal.withAlphaComponent(hasLiveData ? 0.95 : 0.35),
                fill: AudioFXPalette.teal.withAlphaComponent(hasLiveData ? 0.22 : 0.08)
            )
        }
        if showsPeakHold, let peaks = peakHoldDB, peaks.count == binFrequencies.count {
            drawSpectrum(
                peaks,
                in: plot,
                stroke: AudioFXPalette.coral.withAlphaComponent(hasLiveData ? 0.95 : 0.4),
                fill: nil
            )
        }
        if let titleOverlay, !titleOverlay.isEmpty {
            drawLabel(
                titleOverlay,
                rect: NSRect(x: plot.minX + 6, y: plot.minY + 6, width: plot.width - 12, height: 14),
                alignment: .left,
                color: AudioFXPalette.teal.withAlphaComponent(0.85)
            )
        }
        if let overlay = responseOverlay, overlay.count > 1 {
            drawOverlay(overlay, in: plot)
        }
        if !hasLiveData {
            drawLabel(
                displayedPostDB == nil
                    ? "Waiting for live audio on this stage…"
                    : "Stage inactive — showing the last spectrum.",
                rect: NSRect(x: plot.minX + 6, y: plot.minY + 6, width: plot.width - 12, height: 14),
                alignment: .left
            )
        }
        let border = NSBezierPath(roundedRect: plot, xRadius: 4, yRadius: 4)
        border.lineWidth = 1
        AudioFXPalette.strongBorder.setStroke()
        border.stroke()
    }

    private func drawGrid(in plot: NSRect) {
        let frequencies: [(Double, String)] = [
            (20, "20"), (50, "50"), (100, "100"), (200, "200"), (500, "500"),
            (1_000, "1k"), (2_000, "2k"), (5_000, "5k"), (10_000, "10k"), (20_000, "20k"),
        ]
        for (frequency, label) in frequencies {
            let x = x(forFrequency: frequency, plot: plot)
            let path = NSBezierPath()
            path.move(to: NSPoint(x: x, y: plot.minY))
            path.line(to: NSPoint(x: x, y: plot.maxY))
            path.lineWidth = 0.5
            AudioFXPalette.border.setStroke()
            path.stroke()
            drawLabel(label, rect: NSRect(x: x - 18, y: plot.maxY + 5, width: 36, height: 12), alignment: .center)
        }
        for db in stride(from: -100, through: 0, by: 20) {
            let y = y(forSpectrumDB: Float(db), plot: plot)
            let path = NSBezierPath()
            path.move(to: NSPoint(x: plot.minX, y: y))
            path.line(to: NSPoint(x: plot.maxX, y: y))
            path.lineWidth = db == 0 ? 1 : 0.5
            AudioFXPalette.border.setStroke()
            path.stroke()
            drawLabel("\(db)", rect: NSRect(x: plot.minX - 36, y: y - 6, width: 30, height: 12), alignment: .right)
        }
    }

    private func drawSpectrum(_ bins: [Float], in plot: NSRect, stroke: NSColor?, fill: NSColor?) {
        let path = NSBezierPath()
        for (index, value) in bins.enumerated() {
            let point = NSPoint(
                x: x(forFrequency: binFrequencies[index], plot: plot),
                y: y(forSpectrumDB: value, plot: plot)
            )
            index == 0 ? path.move(to: point) : path.line(to: point)
        }
        if let fill, let filled = path.copy() as? NSBezierPath {
            filled.line(to: NSPoint(x: plot.maxX, y: plot.maxY))
            filled.line(to: NSPoint(x: plot.minX, y: plot.maxY))
            filled.close()
            fill.setFill()
            filled.fill()
        }
        if let stroke {
            path.lineWidth = 1.8
            path.lineJoinStyle = .round
            stroke.setStroke()
            path.stroke()
        }
    }

    private func drawOverlay(_ overlay: [(frequency: Double, db: Double)], in plot: NSRect) {
        let path = NSBezierPath()
        for (index, sample) in overlay.enumerated() {
            let clamped = min(max(sample.db, -24), 24)
            let point = NSPoint(
                x: x(forFrequency: sample.frequency, plot: plot),
                y: plot.maxY - CGFloat((clamped + 24) / 48) * plot.height
            )
            index == 0 ? path.move(to: point) : path.line(to: point)
        }
        path.lineWidth = 1.6
        path.setLineDash([5, 3], count: 2, phase: 0)
        AudioFXPalette.yellow.withAlphaComponent(0.85).setStroke()
        path.stroke()
        drawLabel(
            "response ±24 dB",
            rect: NSRect(x: plot.maxX - 96, y: plot.minY + 4, width: 92, height: 12),
            alignment: .right,
            color: AudioFXPalette.yellow.withAlphaComponent(0.8)
        )
    }

    private func x(forFrequency frequency: Double, plot: NSRect) -> CGFloat {
        let t = (log10(min(max(frequency, 20), 20_000)) - log10(20)) / (log10(20_000) - log10(20))
        return plot.minX + CGFloat(t) * plot.width
    }

    private func y(forSpectrumDB db: Float, plot: NSRect) -> CGFloat {
        let clamped = min(max(db, Self.floorDB), 0)
        let t = CGFloat((clamped - Self.floorDB) / -Self.floorDB)
        return plot.maxY - t * plot.height
    }

    private func drawLabel(
        _ text: String,
        rect: NSRect,
        alignment: NSTextAlignment,
        color: NSColor = AudioFXPalette.mutedText
    ) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = alignment
        (text as NSString).draw(
            in: rect,
            withAttributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .regular),
                .foregroundColor: color,
                .paragraphStyle: paragraph,
            ])
    }
}
