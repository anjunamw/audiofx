import AppKit
import Foundation

/// UI-only projection used by the response graph. The configuration editor
/// adapts canonical EQ band records into this small immutable value.
struct AudioFXEQGraphBand: Sendable {
    let filterType: String
    let frequency: Double
    let gainDB: Double
    let bandwidth: Double
}

enum AudioFXEQGraphEditKind: Sendable, Equatable {
    case frequencyAndGain
    case bandwidth
}

@MainActor
final class AudioFXEQResponseGraphView: NSView {
    var bands: [AudioFXEQGraphBand] = [] {
        didSet {
            NSAccessibility.post(element: self, notification: .valueChanged)
            needsDisplay = true
        }
    }
    var sampleRate: Double = 48_000 {
        didSet { needsDisplay = true }
    }
    var preampGainDB: Double = 0 {
        didSet { needsDisplay = true }
    }
    var selectedBandIndex: Int? {
        didSet { needsDisplay = true }
    }
    var onSelectBand: ((Int) -> Void)?
    var onEditBand: ((Int, AudioFXEQGraphBand, AudioFXEQGraphEditKind) -> Void)?

    /// Live spectrum backdrop (dBFS display bins). The pre-EQ spectrum draws
    /// as a dim fill and the post-EQ spectrum as a brighter trace beneath the
    /// response curve, on an implicit -100...0 dBFS scale.
    private var spectrumBinFrequencies: [Double] = []
    private var spectrumPreDB: [Float]?
    private var spectrumPostDB: [Float]?

    func updateSpectrum(preBinsDB: [Float]?, postBinsDB: [Float]?, binFrequencies: [Double]) {
        spectrumBinFrequencies = binFrequencies
        spectrumPreDB = preBinsDB
        spectrumPostDB = postBinsDB
        needsDisplay = true
    }

    private var dragBandIndex: Int?
    private var dragOrigin = NSPoint.zero
    private var dragOriginalBand: AudioFXEQGraphBand?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = AudioFXPalette.recessedSurface.cgColor
        layer?.cornerRadius = 10
        layer?.borderWidth = 1
        layer?.borderColor = AudioFXPalette.border.cgColor
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Equalizer response graph")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard bounds.width >= 180, bounds.height >= 120 else { return }

        let plot = bounds.insetBy(dx: 48, dy: 30)
        drawGrid(in: plot)
        drawSpectrumBackdrop(in: plot)
        drawBandCenters(in: plot)
        drawResponse(in: plot)
        drawBorder(in: plot)
    }

    private func drawSpectrumBackdrop(in plot: NSRect) {
        guard !spectrumBinFrequencies.isEmpty else { return }
        if let pre = spectrumPreDB, pre.count == spectrumBinFrequencies.count {
            drawSpectrumTrace(pre, in: plot, stroke: nil, fill: AudioFXPalette.offWhite.withAlphaComponent(0.08))
        }
        if let post = spectrumPostDB, post.count == spectrumBinFrequencies.count {
            drawSpectrumTrace(
                post,
                in: plot,
                stroke: AudioFXPalette.teal.withAlphaComponent(0.45),
                fill: AudioFXPalette.teal.withAlphaComponent(0.10)
            )
        }
    }

    private func drawSpectrumTrace(_ bins: [Float], in plot: NSRect, stroke: NSColor?, fill: NSColor?) {
        let path = NSBezierPath()
        for (index, value) in bins.enumerated() {
            let clamped = min(max(value, -100), 0)
            let point = NSPoint(
                x: x(forFrequency: spectrumBinFrequencies[index], plot: plot),
                y: plot.maxY - CGFloat((clamped + 100) / 100) * plot.height
            )
            index == 0 ? path.move(to: point) : path.line(to: point)
        }
        if let fill {
            guard let filled = path.copy() as? NSBezierPath else { return }
            filled.line(to: NSPoint(x: plot.maxX, y: plot.maxY))
            filled.line(to: NSPoint(x: plot.minX, y: plot.maxY))
            filled.close()
            fill.setFill()
            filled.fill()
        }
        if let stroke {
            path.lineWidth = 1.2
            path.lineJoinStyle = .round
            stroke.setStroke()
            path.stroke()
        }
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let plot = bounds.insetBy(dx: 48, dy: 30)
        guard plot.contains(point), !bands.isEmpty else { return }

        let nearest = bands.indices.min { lhs, rhs in
            distanceSquared(from: point, toBandAt: lhs, plot: plot)
                < distanceSquared(from: point, toBandAt: rhs, plot: plot)
        }
        if let nearest {
            selectedBandIndex = nearest
            dragBandIndex = nearest
            dragOrigin = point
            dragOriginalBand = bands[nearest]
            onSelectBand?(nearest)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let index = dragBandIndex,
            bands.indices.contains(index),
            let original = dragOriginalBand
        else { return }
        let point = convert(event.locationInWindow, from: nil)
        let plot = bounds.insetBy(dx: 48, dy: 30)

        let edited: AudioFXEQGraphBand
        let editKind: AudioFXEQGraphEditKind = event.modifierFlags.contains(.option) ? .bandwidth : .frequencyAndGain
        if editKind == .bandwidth {
            let octaveDelta = Double(point.x - dragOrigin.x) / 90
            edited = AudioFXEQGraphBand(
                filterType: original.filterType,
                frequency: original.frequency,
                gainDB: original.gainDB,
                bandwidth: min(max(original.bandwidth * pow(2, octaveDelta), 0.05), 10)
            )
        } else {
            edited = AudioFXEQGraphBand(
                filterType: original.filterType,
                frequency: frequency(atX: min(max(point.x, plot.minX), plot.maxX), plot: plot),
                gainDB: db(atY: min(max(point.y, plot.minY), plot.maxY), plot: plot),
                bandwidth: original.bandwidth
            )
        }
        bands[index] = edited
        onEditBand?(index, edited, editKind)
    }

    override func mouseUp(with event: NSEvent) {
        dragBandIndex = nil
        dragOriginalBand = nil
    }

    override func accessibilityValue() -> Any? {
        let peak = sampledResponse().map(\.db).max() ?? preampGainDB
        let trough = sampledResponse().map(\.db).min() ?? preampGainDB
        return "\(bands.count) bands, response from \(String(format: "%.1f", trough)) to \(String(format: "%.1f", peak)) decibels"
    }

    private func drawGrid(in plot: NSRect) {
        let frequencies: [(Double, String)] = [
            (5, "5"), (20, "20"), (50, "50"), (100, "100"), (200, "200"),
            (500, "500"), (1_000, "1k"), (2_000, "2k"),
            (5_000, "5k"), (10_000, "10k"), (20_000, "20k"), (40_000, "40k"),
        ]
        for (frequency, label) in frequencies where frequency >= plotMinimumHz && frequency <= plotMaximumHz {
            let x = x(forFrequency: frequency, plot: plot)
            let path = NSBezierPath()
            path.move(to: NSPoint(x: x, y: plot.minY))
            path.line(to: NSPoint(x: x, y: plot.maxY))
            path.lineWidth = frequency == 100 || frequency == 1_000 || frequency == 10_000 ? 1 : 0.5
            AudioFXPalette.border.setStroke()
            path.stroke()
            drawLabel(label, rect: NSRect(x: x - 18, y: plot.maxY + 7, width: 36, height: 13), alignment: .center)
        }

        for db in stride(from: -24, through: 24, by: 6) {
            let y = y(forDB: Double(db), plot: plot)
            let path = NSBezierPath()
            path.move(to: NSPoint(x: plot.minX, y: y))
            path.line(to: NSPoint(x: plot.maxX, y: y))
            path.lineWidth = db == 0 ? 1.5 : 0.5
            (db == 0 ? AudioFXPalette.strongBorder : AudioFXPalette.border).setStroke()
            path.stroke()
            drawLabel("\(db)", rect: NSRect(x: plot.minX - 38, y: y - 7, width: 31, height: 13), alignment: .right)
        }

        drawLabel("Hz", rect: NSRect(x: plot.maxX - 20, y: plot.maxY + 7, width: 20, height: 13), alignment: .right)
        drawLabel("dB", rect: NSRect(x: plot.minX - 38, y: plot.minY - 19, width: 31, height: 13), alignment: .right)
    }

    private func drawBandCenters(in plot: NSRect) {
        for (index, band) in bands.enumerated() {
            guard band.frequency >= plotMinimumHz, band.frequency <= plotMaximumHz else { continue }
            let x = x(forFrequency: band.frequency, plot: plot)
            let selected = index == selectedBandIndex
            let centerY = y(forDB: band.gainDB, plot: plot)
            let path = NSBezierPath()
            path.move(to: NSPoint(x: x, y: plot.minY))
            path.line(to: NSPoint(x: x, y: plot.maxY))
            path.lineWidth = selected ? 1.5 : 0.75
            handleColor(index).withAlphaComponent(selected ? 0.85 : 0.32).setStroke()
            path.stroke()

            let marker = NSRect(x: x - 9, y: centerY - 9, width: 18, height: 18)
            handleColor(index).setFill()
            NSBezierPath(ovalIn: marker).fill()
            if selected {
                let outline = NSBezierPath(ovalIn: marker.insetBy(dx: -3, dy: -3))
                outline.lineWidth = 2
                AudioFXPalette.offWhite.setStroke()
                outline.stroke()
            }
            let text = "\(index + 1)"
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = .center
            (text as NSString).draw(
                in: NSRect(x: marker.minX, y: marker.minY + 3, width: marker.width, height: 12),
                withAttributes: [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: 8, weight: .bold),
                    .foregroundColor: AudioFXPalette.charcoal,
                    .paragraphStyle: paragraph,
                ]
            )
        }
    }

    private func drawResponse(in plot: NSRect) {
        let samples = sampledResponse()
        guard samples.count > 1 else { return }

        let path = NSBezierPath()
        for (index, sample) in samples.enumerated() {
            let point = NSPoint(
                x: x(forFrequency: sample.frequency, plot: plot),
                y: y(forDB: sample.db, plot: plot)
            )
            index == 0 ? path.move(to: point) : path.line(to: point)
        }
        path.lineWidth = 2.5
        path.lineJoinStyle = .round
        AudioFXPalette.teal.setStroke()
        path.stroke()
    }

    private func drawBorder(in plot: NSRect) {
        let path = NSBezierPath(roundedRect: plot, xRadius: 4, yRadius: 4)
        path.lineWidth = 1
        AudioFXPalette.strongBorder.setStroke()
        path.stroke()
    }

    private func drawLabel(_ text: String, rect: NSRect, alignment: NSTextAlignment) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = alignment
        (text as NSString).draw(
            in: rect,
            withAttributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .regular),
                .foregroundColor: AudioFXPalette.mutedText,
                .paragraphStyle: paragraph,
            ]
        )
    }

    private func sampledResponse() -> [(frequency: Double, db: Double)] {
        let count = 360
        let minLog = log10(plotMinimumHz)
        let maxLog = log10(plotMaximumHz)
        return (0...count).map { index in
            let t = Double(index) / Double(count)
            let frequency = pow(10, minLog + (maxLog - minLog) * t)
            let response = bands.reduce(preampGainDB) { total, band in
                total + magnitudeDB(of: band, at: frequency)
            }
            return (frequency, min(max(response, -48), 48))
        }
    }

    private func magnitudeDB(of band: AudioFXEQGraphBand, at frequency: Double) -> Double {
        AudioFXBiquadResponse.magnitudeDB(
            filterType: band.filterType,
            frequency: band.frequency,
            gainDB: band.gainDB,
            bandwidth: band.bandwidth,
            at: frequency,
            sampleRate: sampleRate
        )
    }

    private func handleColor(_ index: Int) -> NSColor {
        switch index % 3 {
        case 0: return AudioFXPalette.coral
        case 1: return AudioFXPalette.yellow
        default: return AudioFXPalette.teal
        }
    }

    private func distanceSquared(from point: NSPoint, toBandAt index: Int, plot: NSRect) -> CGFloat {
        let band = bands[index]
        let dx = point.x - x(forFrequency: band.frequency, plot: plot)
        let dy = point.y - y(forDB: band.gainDB, plot: plot)
        return dx * dx + dy * dy
    }

    private var plotMinimumHz: Double { AudioFXBiquadResponse.passbandMinimumHz }
    private var plotMaximumHz: Double {
        AudioFXBiquadResponse.nyquistLimitedMaximumHz(sampleRate: max(sampleRate, 8_000))
    }

    private func x(forFrequency frequency: Double, plot: NSRect) -> CGFloat {
        let t =
            (log10(min(max(frequency, plotMinimumHz), plotMaximumHz)) - log10(plotMinimumHz))
            / (log10(plotMaximumHz) - log10(plotMinimumHz))
        return plot.minX + CGFloat(t) * plot.width
    }

    private func frequency(atX x: CGFloat, plot: NSRect) -> Double {
        let t = min(max((x - plot.minX) / plot.width, 0), 1)
        return pow(10, log10(plotMinimumHz) + Double(t) * (log10(plotMaximumHz) - log10(plotMinimumHz)))
    }

    private func y(forDB db: Double, plot: NSRect) -> CGFloat {
        let clamped = min(max(db, -24), 24)
        return plot.maxY - CGFloat((clamped + 24) / 48) * plot.height
    }

    private func db(atY y: CGFloat, plot: NSRect) -> Double {
        let t = min(max((plot.maxY - y) / plot.height, 0), 1)
        return Double(t) * 48 - 24
    }
}
