import AppKit
import Foundation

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
        (text as NSString).draw(
            in: rect,
            withAttributes: [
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
    let gainReductionLeftDB: Float?
    let gainReductionRightDB: Float?
    let detail: String?

    init(
        label: String,
        color: NSColor,
        gainReductionDB: Float?,
        gainReductionLeftDB: Float? = nil,
        gainReductionRightDB: Float? = nil,
        detail: String?
    ) {
        self.label = label
        self.color = color
        self.gainReductionDB = gainReductionDB
        self.gainReductionLeftDB = gainReductionLeftDB ?? gainReductionDB
        self.gainReductionRightDB = gainReductionRightDB ?? gainReductionDB
        self.detail = detail
    }
}

@MainActor
final class AudioFXGainReductionBarsView: NSView {
    var entries: [AudioFXGainReductionEntry] = [] {
        didSet {
            needsDisplay = true
            invalidateIntrinsicContentSize()
        }
    }

    private static let rowHeight: CGFloat = 28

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
                color: entry.color
            )
            let barRect = NSRect(
                x: 14 + labelWidth + 10,
                y: y + 3,
                width: bounds.width - labelWidth - valueWidth - 48,
                height: 12
            )
            AudioFXMeterDraw.splitHorizontal(
                in: barRect,
                leftDB: entry.gainReductionLeftDB,
                rightDB: entry.gainReductionRightDB
            )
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
        (text as NSString).draw(
            in: rect,
            withAttributes: [
                .font: font,
                .foregroundColor: color,
                .paragraphStyle: paragraph,
            ])
    }
}
