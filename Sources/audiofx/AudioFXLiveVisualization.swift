import AppKit
import Foundation

// MARK: - Shared RBJ biquad magnitude response

/// RBJ Audio EQ Cookbook magnitude response shared by the parametric EQ graph
/// and the per-effect response overlays.
enum AudioFXBiquadResponse {
    static func magnitudeDB(
        filterType: String,
        frequency: Double,
        gainDB: Double,
        bandwidth: Double,
        at probeFrequency: Double,
        sampleRate: Double
    ) -> Double {
        let fs = max(sampleRate, 40_100)
        let center = min(max(frequency, 10), fs * 0.49)
        let w0 = 2 * Double.pi * center / fs
        let sinW0 = sin(w0)
        let cosW0 = cos(w0)
        let boundedBandwidth = min(max(bandwidth, 0.05), 10)
        let safeSin = abs(sinW0) < 1e-9 ? 1e-9 : sinW0
        let alpha = sinW0 * sinh(log(2) / 2 * boundedBandwidth * w0 / safeSin)
        let a = pow(10, gainDB / 40)

        let coefficients: (Double, Double, Double, Double, Double, Double)
        switch normalizedFilterType(filterType) {
        case "low_shelf", "resonant_low_shelf":
            let sqrtA = sqrt(a)
            let twoSqrtAAlpha = 2 * sqrtA * alpha
            coefficients = (
                a * ((a + 1) - (a - 1) * cosW0 + twoSqrtAAlpha),
                2 * a * ((a - 1) - (a + 1) * cosW0),
                a * ((a + 1) - (a - 1) * cosW0 - twoSqrtAAlpha),
                (a + 1) + (a - 1) * cosW0 + twoSqrtAAlpha,
                -2 * ((a - 1) + (a + 1) * cosW0),
                (a + 1) + (a - 1) * cosW0 - twoSqrtAAlpha
            )
        case "high_shelf", "resonant_high_shelf":
            let sqrtA = sqrt(a)
            let twoSqrtAAlpha = 2 * sqrtA * alpha
            coefficients = (
                a * ((a + 1) + (a - 1) * cosW0 + twoSqrtAAlpha),
                -2 * a * ((a - 1) + (a + 1) * cosW0),
                a * ((a + 1) + (a - 1) * cosW0 - twoSqrtAAlpha),
                (a + 1) - (a - 1) * cosW0 + twoSqrtAAlpha,
                2 * ((a - 1) - (a + 1) * cosW0),
                (a + 1) - (a - 1) * cosW0 - twoSqrtAAlpha
            )
        case "low_pass", "resonant_low_pass":
            coefficients = (
                (1 - cosW0) / 2, 1 - cosW0, (1 - cosW0) / 2,
                1 + alpha, -2 * cosW0, 1 - alpha
            )
        case "high_pass", "resonant_high_pass":
            coefficients = (
                (1 + cosW0) / 2, -(1 + cosW0), (1 + cosW0) / 2,
                1 + alpha, -2 * cosW0, 1 - alpha
            )
        case "band_pass":
            coefficients = (alpha, 0, -alpha, 1 + alpha, -2 * cosW0, 1 - alpha)
        case "band_stop", "notch":
            coefficients = (1, -2 * cosW0, 1, 1 + alpha, -2 * cosW0, 1 - alpha)
        default:
            coefficients = (1 + alpha * a, -2 * cosW0, 1 - alpha * a, 1 + alpha / a, -2 * cosW0, 1 - alpha / a)
        }

        let omega = min(2 * Double.pi * max(probeFrequency, 1) / fs, Double.pi)
        let z1r = cos(omega)
        let z1i = -sin(omega)
        let z2r = cos(2 * omega)
        let z2i = -sin(2 * omega)
        let (b0, b1, b2, a0, a1, a2) = coefficients
        let numeratorReal = b0 + b1 * z1r + b2 * z2r
        let numeratorImag = b1 * z1i + b2 * z2i
        let denominatorReal = a0 + a1 * z1r + a2 * z2r
        let denominatorImag = a1 * z1i + a2 * z2i
        let numerator = numeratorReal * numeratorReal + numeratorImag * numeratorImag
        let denominator = denominatorReal * denominatorReal + denominatorImag * denominatorImag
        guard numerator > 1e-24, denominator > 1e-24 else { return -120 }
        return 10 * log10(numerator / denominator)
    }

    /// Bandwidth in octaves for a resonance/Q-style parameter in dB, matching
    /// the RBJ resonant-filter convention used by Apple's filter units.
    static func bandwidthOctaves(forResonanceDB resonance: Double) -> Double {
        let q = max(0.05, 0.7071067811865476 * pow(10, resonance / 20))
        return bandwidthOctaves(forQ: q)
    }

    static func bandwidthOctaves(forQ q: Double) -> Double {
        let bounded = max(q, 0.025)
        return min(max((2 / log(2)) * asinh(1 / (2 * bounded)), 0.05), 10)
    }

    private static func normalizedFilterType(_ value: String) -> String {
        value.lowercased().replacingOccurrences(of: "-", with: "_")
    }
}

// MARK: - Stage meter strip

struct AudioFXStageMeterReading {
    let inputRMSDB: Float?
    let inputPeakDB: Float?
    let outputRMSDB: Float?
    let outputPeakDB: Float?
    let changeKind: LevelsChangeKind
    let changeDB: Float?

    /// Total RMS change through the stage. On dynamics stages this differs
    /// from the gain-reduction value by the stage's static gains (makeup, band
    /// trims, and the multiband unit's inherent band-split insertion loss),
    /// so the strip shows both and level drops are never mistaken for
    /// compression.
    var netDeltaDB: Float? {
        guard let inputRMSDB, let outputRMSDB,
              inputRMSDB.isFinite, outputRMSDB.isFinite,
              inputRMSDB > -99, outputRMSDB > -99 else { return nil }
        return outputRMSDB - inputRMSDB
    }
}

/// Compact live input/output level strip shown at the top of every effect
/// page: the signal entering the stage, the signal leaving it, and the
/// stage's delta, gain reduction, or automatic gain.
@MainActor
final class AudioFXStageMeterStripView: NSView {
    private var reading: AudioFXStageMeterReading?
    private var unavailableMessage = "Enable this effect to see the live signal."
    private let gradient = NSGradient(colors: [
        AudioFXPalette.teal,
        AudioFXPalette.yellow,
        AudioFXPalette.coral,
    ])!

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
        setAccessibilityLabel("Live stage levels")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(_ reading: AudioFXStageMeterReading?, unavailableMessage: String? = nil) {
        self.reading = reading
        if let unavailableMessage {
            self.unavailableMessage = unavailableMessage
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard bounds.width > 220 else { return }
        guard let reading else {
            drawText(
                unavailableMessage,
                in: NSRect(x: 16, y: bounds.midY - 9, width: bounds.width - 32, height: 18),
                font: .systemFont(ofSize: 11.5),
                color: AudioFXPalette.mutedText
            )
            return
        }

        let labelWidth: CGFloat = 38
        let valueWidth: CGFloat = 148
        let barX = 16 + labelWidth + 8
        let barWidth = bounds.width - barX - valueWidth - 16
        drawRow(
            label: "IN",
            rmsDB: reading.inputRMSDB,
            peakDB: reading.inputPeakDB,
            y: 12,
            barX: barX,
            barWidth: barWidth
        )
        drawRow(
            label: "OUT",
            rmsDB: reading.outputRMSDB,
            peakDB: reading.outputPeakDB,
            y: 40,
            barX: barX,
            barWidth: barWidth
        )

        let prefix: String
        switch reading.changeKind {
        case .none, .delta: prefix = "Δ"
        case .gainReduction: prefix = "GR"
        case .automaticGain: prefix = "AG"
        }
        let showsNetDelta = reading.changeKind == .gainReduction && reading.netDeltaDB != nil
        drawText(
            prefix + " " + dbText(reading.changeDB),
            in: NSRect(
                x: bounds.width - valueWidth - 8,
                y: showsNetDelta ? 18 : 26,
                width: valueWidth,
                height: 17
            ),
            font: .monospacedDigitSystemFont(ofSize: 12, weight: .semibold),
            color: changeColor(reading.changeDB),
            alignment: .center
        )
        if showsNetDelta {
            drawText(
                "net Δ " + dbText(reading.netDeltaDB),
                in: NSRect(x: bounds.width - valueWidth - 8, y: 37, width: valueWidth, height: 14),
                font: .monospacedDigitSystemFont(ofSize: 10, weight: .medium),
                color: AudioFXPalette.mutedText,
                alignment: .center
            )
        }
    }

    private func drawRow(label: String, rmsDB: Float?, peakDB: Float?, y: CGFloat, barX: CGFloat, barWidth: CGFloat) {
        drawText(
            label,
            in: NSRect(x: 16, y: y + 1, width: 38, height: 14),
            font: .systemFont(ofSize: 10, weight: .bold),
            color: AudioFXPalette.mutedText
        )
        let barRect = NSRect(x: barX, y: y, width: max(60, barWidth), height: 15)
        let path = NSBezierPath(roundedRect: barRect, xRadius: barRect.height / 2, yRadius: barRect.height / 2)
        AudioFXPalette.charcoal.setFill()
        path.fill()
        if let rmsDB, rmsDB.isFinite {
            let proportion = levelProportion(rmsDB)
            if proportion > 0 {
                NSGraphicsContext.saveGraphicsState()
                path.addClip()
                NSBezierPath(rect: NSRect(
                    x: barRect.minX,
                    y: barRect.minY,
                    width: max(barRect.height, barRect.width * proportion),
                    height: barRect.height
                )).addClip()
                gradient.draw(in: barRect, angle: 0)
                NSGraphicsContext.restoreGraphicsState()
            }
        }
        if let peakDB, peakDB.isFinite {
            let peakX = barRect.minX + barRect.width * levelProportion(peakDB)
            AudioFXPalette.offWhite.setFill()
            NSRect(
                x: min(max(peakX - 1, barRect.minX), barRect.maxX - 2),
                y: barRect.minY - 2,
                width: 2,
                height: barRect.height + 4
            ).fill()
        }
        drawText(
            dbText(rmsDB) + "  ·  pk " + dbText(peakDB),
            in: NSRect(x: barRect.maxX + 8, y: y + 1, width: bounds.width - barRect.maxX - 20, height: 15),
            font: .monospacedDigitSystemFont(ofSize: 10.5, weight: .regular),
            color: AudioFXPalette.secondaryText
        )
    }

    private func levelProportion(_ db: Float) -> CGFloat {
        CGFloat(min(max((db + 60) / 60, 0), 1))
    }

    private func dbText(_ value: Float?) -> String {
        guard let value, value.isFinite, value > -99 else { return "−∞" }
        return String(format: "%+.1f dB", value)
    }

    private func changeColor(_ value: Float?) -> NSColor {
        guard let value else { return AudioFXPalette.mutedText }
        if abs(value) < 0.05 { return AudioFXPalette.secondaryText }
        if value <= -6 { return AudioFXPalette.coral }
        if value < 0 { return AudioFXPalette.yellow }
        return AudioFXPalette.teal
    }

    private func drawText(
        _ text: String,
        in rect: NSRect,
        font: NSFont,
        color: NSColor,
        alignment: NSTextAlignment = .left
    ) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = alignment
        paragraph.lineBreakMode = .byClipping
        (text as NSString).draw(in: rect, withAttributes: [
            .font: font,
            .foregroundColor: color,
            .paragraphStyle: paragraph,
        ])
    }
}

// MARK: - Live spectrum

/// Log-frequency spectrum of the focused stage: the signal entering the effect
/// (dim fill), the signal leaving it (bright trace), and an optional filter
/// response overlay on a ±24 dB scale.
@MainActor
final class AudioFXSpectrumView: NSView {
    var responseOverlay: [(frequency: Double, db: Double)]? {
        didSet { needsDisplay = true }
    }

    private var binFrequencies: [Double] = []
    private var preBinsDB: [Float]?
    private var displayedPostDB: [Float]?
    private var displayedPreDB: [Float]?
    private var hasLiveData = false
    private static let floorDB: Float = -100
    private static let decayPerTickDB: Float = 2.2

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
        displayedPostDB = smoothed(previous: displayedPostDB, next: postBinsDB)
        displayedPreDB = smoothed(previous: displayedPreDB, next: preBinsDB)
        needsDisplay = true
    }

    func markIdle() {
        hasLiveData = false
        needsDisplay = true
    }

    private func smoothed(previous: [Float]?, next: [Float]?) -> [Float]? {
        guard let next else { return previous }
        guard var result = previous, result.count == next.count else { return next }
        for index in 0..<result.count {
            let decayed = result[index] - Self.decayPerTickDB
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
                fill: AudioFXPalette.teal.withAlphaComponent(hasLiveData ? 0.16 : 0.05)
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
        (text as NSString).draw(in: rect, withAttributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .regular),
            .foregroundColor: color,
            .paragraphStyle: paragraph,
        ])
    }
}

// MARK: - Transfer curve

enum AudioFXTransferCurveShape {
    case measured(unit: DynamicsTranslationUnit, thresholdDB: Double, headroomDB: Double, makeupDB: Double)
    case standardKnee(thresholdDB: Double, ratio: Double, kneeDB: Double, makeupDB: Double)
    case brickwall(driveDB: Double)
}

struct AudioFXTransferCurveBandModel {
    let label: String
    let color: NSColor
    let shape: AudioFXTransferCurveShape
    let operatingInputDB: Float?
    let operatingGainReductionDB: Float?
}

/// Ableton-style static input/output transfer plot built from the measured
/// Audio Unit curves, with a live operating dot per band.
@MainActor
final class AudioFXTransferCurveView: NSView {
    var bands: [AudioFXTransferCurveBandModel] = [] {
        didSet { needsDisplay = true }
    }

    private static let minimumDB: Double = -60
    private static let maximumDB: Double = 0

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
        setAccessibilityLabel("Compression transfer curve")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard bounds.width >= 200, bounds.height >= 140 else { return }
        let plot = bounds.insetBy(dx: 44, dy: 26)
        drawGrid(in: plot)

        let unity = NSBezierPath()
        unity.move(to: point(inputDB: Self.minimumDB, outputDB: Self.minimumDB, plot: plot))
        unity.line(to: point(inputDB: Self.maximumDB, outputDB: Self.maximumDB, plot: plot))
        unity.lineWidth = 1
        unity.setLineDash([3, 3], count: 2, phase: 0)
        AudioFXPalette.strongBorder.setStroke()
        unity.stroke()

        for band in bands {
            drawCurve(band, in: plot)
        }
        for band in bands {
            drawOperatingPoint(band, in: plot)
        }

        let border = NSBezierPath(roundedRect: plot, xRadius: 4, yRadius: 4)
        border.lineWidth = 1
        AudioFXPalette.strongBorder.setStroke()
        border.stroke()
        drawLabel("in dB", rect: NSRect(x: plot.maxX + 4, y: plot.maxY + 6, width: 38, height: 12), alignment: .left)
        drawLabel("out dB", rect: NSRect(x: plot.minX - 40, y: plot.minY - 18, width: 40, height: 12), alignment: .right)
    }

    private func drawGrid(in plot: NSRect) {
        for db in stride(from: Int(Self.minimumDB), through: 0, by: 10) {
            let x = x(forInputDB: Double(db), plot: plot)
            let vertical = NSBezierPath()
            vertical.move(to: NSPoint(x: x, y: plot.minY))
            vertical.line(to: NSPoint(x: x, y: plot.maxY))
            vertical.lineWidth = 0.5
            AudioFXPalette.border.setStroke()
            vertical.stroke()
            drawLabel("\(db)", rect: NSRect(x: x - 15, y: plot.maxY + 5, width: 30, height: 12), alignment: .center)

            let y = y(forOutputDB: Double(db), plot: plot)
            let horizontal = NSBezierPath()
            horizontal.move(to: NSPoint(x: plot.minX, y: y))
            horizontal.line(to: NSPoint(x: plot.maxX, y: y))
            horizontal.lineWidth = 0.5
            AudioFXPalette.border.setStroke()
            horizontal.stroke()
            drawLabel("\(db)", rect: NSRect(x: plot.minX - 36, y: y - 6, width: 30, height: 12), alignment: .right)
        }
    }

    private func drawCurve(_ band: AudioFXTransferCurveBandModel, in plot: NSRect) {
        let thresholdDB: Double
        switch band.shape {
        case .measured(_, let threshold, _, _):
            thresholdDB = threshold
        case .standardKnee(let threshold, _, _, _):
            thresholdDB = threshold
        case .brickwall(let driveDB):
            thresholdDB = -driveDB
        }
        if thresholdDB > Self.minimumDB, thresholdDB < Self.maximumDB {
            let x = x(forInputDB: thresholdDB, plot: plot)
            let marker = NSBezierPath()
            marker.move(to: NSPoint(x: x, y: plot.minY))
            marker.line(to: NSPoint(x: x, y: plot.maxY))
            marker.lineWidth = 0.75
            marker.setLineDash([2, 3], count: 2, phase: 0)
            band.color.withAlphaComponent(0.4).setStroke()
            marker.stroke()
        }

        let path = NSBezierPath()
        let sampleCount = 180
        for index in 0...sampleCount {
            let inputDB = Self.minimumDB + (Self.maximumDB - Self.minimumDB) * Double(index) / Double(sampleCount)
            let outputDB = outputLevel(band.shape, inputDB: inputDB)
            let sample = point(inputDB: inputDB, outputDB: outputDB, plot: plot)
            index == 0 ? path.move(to: sample) : path.line(to: sample)
        }
        path.lineWidth = 2
        path.lineJoinStyle = .round
        band.color.setStroke()
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: plot.insetBy(dx: -1, dy: -1)).addClip()
        path.stroke()
        NSGraphicsContext.restoreGraphicsState()
    }

    private func drawOperatingPoint(_ band: AudioFXTransferCurveBandModel, in plot: NSRect) {
        guard let inputDB = band.operatingInputDB, inputDB.isFinite, inputDB > -99 else { return }
        let makeupDB: Double
        switch band.shape {
        case .measured(_, _, _, let makeup): makeupDB = makeup
        case .standardKnee(_, _, _, let makeup): makeupDB = makeup
        case .brickwall(let driveDB): makeupDB = driveDB
        }
        let reduction = Double(band.operatingGainReductionDB ?? 0)
        let outputDB = Double(inputDB) + reduction + makeupDB
        let center = point(inputDB: Double(inputDB), outputDB: outputDB, plot: plot)
        guard plot.insetBy(dx: -6, dy: -6).contains(center) else { return }
        let dot = NSRect(x: center.x - 5, y: center.y - 5, width: 10, height: 10)
        band.color.setFill()
        NSBezierPath(ovalIn: dot).fill()
        let outline = NSBezierPath(ovalIn: dot.insetBy(dx: -2, dy: -2))
        outline.lineWidth = 1.5
        AudioFXPalette.offWhite.withAlphaComponent(0.85).setStroke()
        outline.stroke()
    }

    private func outputLevel(_ shape: AudioFXTransferCurveShape, inputDB: Double) -> Double {
        switch shape {
        case .measured(let unit, let thresholdDB, let headroomDB, let makeupDB):
            return DynamicsTranslation.outputLevelDB(
                inputDB: inputDB,
                thresholdDB: thresholdDB,
                headroomDB: headroomDB,
                makeupDB: makeupDB,
                unit: unit
            )
        case .standardKnee(let thresholdDB, let ratio, let kneeDB, let makeupDB):
            return inputDB
                + StandardCompressorMath.gainReductionDB(
                    overshootDB: inputDB - thresholdDB,
                    ratio: ratio,
                    kneeWidthDB: kneeDB
                )
                + makeupDB
        case .brickwall(let driveDB):
            return min(inputDB + driveDB, 0)
        }
    }

    private func x(forInputDB db: Double, plot: NSRect) -> CGFloat {
        let t = (db - Self.minimumDB) / (Self.maximumDB - Self.minimumDB)
        return plot.minX + CGFloat(min(max(t, 0), 1)) * plot.width
    }

    private func y(forOutputDB db: Double, plot: NSRect) -> CGFloat {
        let t = (db - Self.minimumDB) / (Self.maximumDB - Self.minimumDB)
        return plot.maxY - CGFloat(min(max(t, 0), 1)) * plot.height
    }

    private func point(inputDB: Double, outputDB: Double, plot: NSRect) -> NSPoint {
        NSPoint(x: x(forInputDB: inputDB, plot: plot), y: y(forOutputDB: outputDB, plot: plot))
    }

    private func drawLabel(_ text: String, rect: NSRect, alignment: NSTextAlignment) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = alignment
        (text as NSString).draw(in: rect, withAttributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .regular),
            .foregroundColor: AudioFXPalette.mutedText,
            .paragraphStyle: paragraph,
        ])
    }
}

// MARK: - Gain-reduction bars

struct AudioFXGainReductionEntry {
    let label: String
    let color: NSColor
    let gainReductionDB: Float?
    let detail: String?
}

/// Horizontal per-band gain-reduction meters (full scale matches the measured
/// ~26 dB maximum reduction of the multiband compressor).
@MainActor
final class AudioFXGainReductionBarsView: NSView {
    var entries: [AudioFXGainReductionEntry] = [] {
        didSet {
            needsDisplay = true
            invalidateIntrinsicContentSize()
        }
    }

    private static let fullScaleDB: Float = 26
    private static let rowHeight: CGFloat = 26

    override var isFlipped: Bool { true }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: CGFloat(entries.count) * Self.rowHeight + 16)
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = AudioFXPalette.recessedSurface.cgColor
        layer?.cornerRadius = 8
        layer?.borderWidth = 1
        layer?.borderColor = AudioFXPalette.border.cgColor
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Per-band gain reduction")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard bounds.width > 240 else { return }
        let labelWidth: CGFloat = 132
        let valueWidth: CGFloat = 84
        for (index, entry) in entries.enumerated() {
            let y = 8 + CGFloat(index) * Self.rowHeight
            drawText(
                entry.label,
                in: NSRect(x: 14, y: y + 3, width: labelWidth, height: 14),
                font: .monospacedDigitSystemFont(ofSize: 10.5, weight: .medium),
                color: AudioFXPalette.secondaryText
            )
            let barRect = NSRect(
                x: 14 + labelWidth + 10,
                y: y + 3,
                width: bounds.width - labelWidth - valueWidth - 48,
                height: 12
            )
            let track = NSBezierPath(roundedRect: barRect, xRadius: 6, yRadius: 6)
            AudioFXPalette.charcoal.setFill()
            track.fill()
            if let reduction = entry.gainReductionDB, reduction.isFinite {
                let amount = CGFloat(min(max(-reduction, 0), Self.fullScaleDB) / Self.fullScaleDB)
                if amount > 0 {
                    NSGraphicsContext.saveGraphicsState()
                    track.addClip()
                    entry.color.setFill()
                    NSRect(
                        x: barRect.maxX - barRect.width * amount,
                        y: barRect.minY,
                        width: barRect.width * amount,
                        height: barRect.height
                    ).fill()
                    NSGraphicsContext.restoreGraphicsState()
                }
            }
            let valueText = entry.gainReductionDB.map { String(format: "%+.1f dB", $0) } ?? "—"
            drawText(
                valueText,
                in: NSRect(x: bounds.width - valueWidth - 14, y: y + 2, width: valueWidth, height: 15),
                font: .monospacedDigitSystemFont(ofSize: 11, weight: .semibold),
                color: entry.gainReductionDB.map { $0 < -0.5 ? AudioFXPalette.yellow : AudioFXPalette.secondaryText }
                    ?? AudioFXPalette.mutedText,
                alignment: .right
            )
            if let detail = entry.detail {
                drawText(
                    detail,
                    in: NSRect(x: 14 + labelWidth + 10, y: y + 16, width: barRect.width, height: 11),
                    font: .monospacedDigitSystemFont(ofSize: 8.5, weight: .regular),
                    color: AudioFXPalette.mutedText
                )
            }
        }
    }

    private func drawText(
        _ text: String,
        in rect: NSRect,
        font: NSFont,
        color: NSColor,
        alignment: NSTextAlignment = .left
    ) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = alignment
        paragraph.lineBreakMode = .byTruncatingTail
        (text as NSString).draw(in: rect, withAttributes: [
            .font: font,
            .foregroundColor: color,
            .paragraphStyle: paragraph,
        ])
    }
}
