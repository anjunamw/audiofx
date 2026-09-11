import AppKit
import Foundation

// MARK: - VFD spectrum

/// Old-school vacuum-fluorescent bar graph: discrete columns of segmented
/// cells, unlit matrix visible, peak-hold as a single brighter cap. Used by
/// the Spectrum Analyzer page so it does not repeat the Levels line plot.
@MainActor
final class AudioFXVFDSpectrumView: NSView {
    private var bars: [Float] = []
    private var peaks: [Float] = []
    private var hasLiveData = false
    private var decayDB: Float = 2.2
    private var peakDecayDB: Float = 0.35
    private var barCount = 64
    private var barColor = NSColor(srgbRed: 0.486, green: 1, blue: 0.784, alpha: 1)
    private var peakColor = NSColor(srgbRed: 0.949, green: 1, blue: 0.973, alpha: 1)
    private static let floorDB: Float = -100
    private static let segments = 22

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor(srgbRed: 0.02, green: 0.05, blue: 0.04, alpha: 1).cgColor
        layer?.cornerRadius = 8
        layer?.borderWidth = 1
        layer?.borderColor = AudioFXPalette.border.cgColor
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Vacuum fluorescent post-effect output spectrum")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func apply(_ ui: Config.UIConfig) {
        decayDB = Float(Config.UIConfig.clampedSpectrumDecayDB(ui.spectrumDecayDB))
        peakDecayDB = Float(Config.UIConfig.clampedSpectrumPeakDecayDB(ui.spectrumPeakDecayDB))
        barCount = Config.UIConfig.clampedVFDBars(ui.vfdBars)
        barColor = AudioFXPalette.color(hex: ui.vfdBarColor) ?? barColor
        peakColor = AudioFXPalette.color(hex: ui.vfdPeakColor) ?? peakColor
        if bars.count != barCount {
            bars = [Float](repeating: Self.floorDB, count: barCount)
            peaks = [Float](repeating: Self.floorDB, count: barCount)
        }
    }

    func update(postBinsDB: [Float]?, binFrequencies: [Double]) {
        hasLiveData = postBinsDB != nil
        let next = resample(postBinsDB, frequencies: binFrequencies)
        if bars.count != barCount {
            bars = next ?? [Float](repeating: Self.floorDB, count: barCount)
            peaks = bars
        } else if let next {
            for index in 0..<barCount {
                let decayed = bars[index] - decayDB
                bars[index] = max(next[index], max(decayed, Self.floorDB))
                let peakDecayed = peaks[index] - peakDecayDB
                peaks[index] = max(bars[index], max(peakDecayed, Self.floorDB))
            }
        }
        needsDisplay = true
    }

    func markIdle() {
        hasLiveData = false
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let glass = NSColor(srgbRed: 0.015, green: 0.04, blue: 0.03, alpha: 1)
        glass.setFill()
        bounds.fill()

        let plot = bounds.insetBy(dx: 14, dy: 20)
        guard plot.width > 40, plot.height > 40, barCount > 0 else { return }

        let gap: CGFloat = max(1, min(3, plot.width / CGFloat(barCount) * 0.18))
        let barWidth = max(2, (plot.width - gap * CGFloat(barCount - 1)) / CGFloat(barCount))
        let segments = Self.segments
        let segGap: CGFloat = 1.2
        let segHeight = max(2, (plot.height - 28 - segGap * CGFloat(segments - 1)) / CGFloat(segments))
        let unlit = NSColor(srgbRed: 0.05, green: 0.16, blue: 0.12, alpha: 0.9)
        let lit = barColor.usingColorSpace(.sRGB) ?? barColor
        let cap = peakColor.usingColorSpace(.sRGB) ?? peakColor

        for bar in 0..<barCount {
            let x = plot.minX + CGFloat(bar) * (barWidth + gap)
            let level = bars.indices.contains(bar) ? bars[bar] : Self.floorDB
            let peak = peaks.indices.contains(bar) ? peaks[bar] : Self.floorDB
            let litCount = segmentIndex(for: level, segments: segments)
            let peakIndex = segmentIndex(for: peak, segments: segments)
            for segment in 0..<segments {
                let y = plot.maxY - 14 - CGFloat(segment + 1) * segHeight - CGFloat(segment) * segGap
                let cell = NSRect(x: x, y: y, width: barWidth, height: segHeight)
                let path = NSBezierPath(roundedRect: cell, xRadius: 1, yRadius: 1)
                if segment == peakIndex {
                    cap.setFill()
                    path.fill()
                } else if segment < litCount {
                    let t = CGFloat(segment) / CGFloat(max(segments - 1, 1))
                    (lit.blended(withFraction: 0.35 * t, of: .white) ?? lit).setFill()
                    path.fill()
                } else {
                    unlit.setFill()
                    path.fill()
                }
            }
        }

        drawFrequencyLabels(in: plot)
        let title = hasLiveData ? "POST-EFFECT OUTPUT  ·  VFD" : "WAITING FOR LIVE OUTPUT…"
        (title as NSString).draw(
            in: NSRect(x: plot.minX, y: plot.minY, width: plot.width, height: 12),
            withAttributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .bold),
                .foregroundColor: barColor.withAlphaComponent(0.75),
            ]
        )
    }

    private func resample(_ bins: [Float]?, frequencies: [Double]) -> [Float]? {
        guard let bins, !bins.isEmpty else { return nil }
        var output = [Float](repeating: Self.floorDB, count: barCount)
        if frequencies.count == bins.count, frequencies.count > 1 {
            let logMin = log10(20.0)
            let logMax = log10(20_000.0)
            for bar in 0..<barCount {
                let lowT = Double(bar) / Double(barCount)
                let highT = Double(bar + 1) / Double(barCount)
                let lowHz = pow(10, logMin + (logMax - logMin) * lowT)
                let highHz = pow(10, logMin + (logMax - logMin) * highT)
                var peak: Float = Self.floorDB
                for (index, frequency) in frequencies.enumerated() {
                    if frequency >= lowHz, frequency < highHz {
                        peak = max(peak, bins[index])
                    }
                }
                output[bar] = peak
            }
        } else {
            let stride = max(1, bins.count / barCount)
            for bar in 0..<barCount {
                let start = bar * stride
                let end = min(bins.count, start + stride)
                guard start < end else { continue }
                output[bar] = bins[start..<end].max() ?? Self.floorDB
            }
        }
        return output
    }

    private func segmentIndex(for db: Float, segments: Int) -> Int {
        let clamped = min(max(db, Self.floorDB), 0)
        let t = (clamped - Self.floorDB) / -Self.floorDB
        return min(max(Int((t * Float(segments - 1)).rounded()), 0), segments - 1)
    }

    private func drawFrequencyLabels(in plot: NSRect) {
        let marks: [(Double, String)] = [
            (20, "20"), (100, "100"), (500, "500"),
            (1_000, "1k"), (5_000, "5k"), (20_000, "20k"),
        ]
        let logMin = log10(20.0)
        let logMax = log10(20_000.0)
        for (frequency, label) in marks {
            let t = (log10(frequency) - logMin) / (logMax - logMin)
            let x = plot.minX + CGFloat(t) * plot.width
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = .center
            (label as NSString).draw(
                in: NSRect(x: x - 16, y: plot.maxY - 12, width: 32, height: 12),
                withAttributes: [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: 8, weight: .regular),
                    .foregroundColor: AudioFXPalette.mutedText,
                    .paragraphStyle: paragraph,
                ]
            )
        }
    }
}
