import AppKit
import Foundation

enum AudioFXMeterScale {
    static let floorDB: Double = -60
    static let ceilingDB: Double = 3
    private static let stretch: Double = 1.15

    static let faderTicks: [Double] = [
        3, 0, -1, -2, -3, -6, -9, -12, -18, -24, -36, -48, -60,
    ]

    static let labeledTicks: [Double] = [3, 0, -3, -6, -12, -24, -48, -60]

    static func position(db: Double) -> Double {
        let clamped = min(max(db, floorDB), ceilingDB)
        let t = (clamped - floorDB) / (ceilingDB - floorDB)
        let numerator = pow(10, t * stretch) - 1
        let denominator = pow(10, stretch) - 1
        return numerator / denominator
    }

    static func positionCGFloat(db: Float) -> CGFloat {
        CGFloat(position(db: Double(db)))
    }

    static func label(for db: Double) -> String {
        if db <= floorDB { return "−∞" }
        if db > 0 { return String(format: "+%.0f", db) }
        if db == 0 { return "0" }
        return String(format: "−%.0f", abs(db))
    }

    static func gainReductionOverlay(reductionDB: Double) -> (start: Double, end: Double) {
        let zero = position(db: 0)
        guard reductionDB < 0 else { return (zero, zero) }
        let start = position(db: reductionDB)
        return (min(start, zero), max(start, zero))
    }
}

@MainActor
enum AudioFXMeterDraw {
    static var gradient: NSGradient {
        NSGradient(colors: [AudioFXPalette.teal, AudioFXPalette.yellow, AudioFXPalette.coral])
            ?? NSGradient(colors: [NSColor.systemGreen, NSColor.systemYellow, NSColor.systemRed])!
    }

    static func splitHorizontal(
        in rect: NSRect,
        leftDB: Float?,
        rightDB: Float?,
        leftPeakDB: Float? = nil,
        rightPeakDB: Float? = nil,
        leftReductionDB: Float? = nil,
        rightReductionDB: Float? = nil
    ) {
        let path = NSBezierPath(roundedRect: rect, xRadius: min(5, rect.height / 2), yRadius: min(5, rect.height / 2))
        AudioFXPalette.recessedSurface.setFill()
        path.fill()
        let gap: CGFloat = 1
        let half = max(2, (rect.height - gap) / 2)
        let top = NSRect(x: rect.minX, y: rect.minY, width: rect.width, height: half)
        let bottom = NSRect(x: rect.minX, y: rect.maxY - half, width: rect.width, height: half)
        NSGraphicsContext.saveGraphicsState()
        path.addClip()
        fillHorizontal(track: rect, clip: top, db: leftDB, peakDB: leftPeakDB, reductionDB: leftReductionDB)
        fillHorizontal(track: rect, clip: bottom, db: rightDB, peakDB: rightPeakDB, reductionDB: rightReductionDB)
        AudioFXPalette.charcoal.setFill()
        NSRect(x: rect.minX, y: rect.minY + half, width: rect.width, height: gap).fill()
        NSGraphicsContext.restoreGraphicsState()
    }

    static func splitVertical(
        in rect: NSRect,
        leftDB: Float?,
        rightDB: Float?,
        leftPeakDB: Float? = nil,
        rightPeakDB: Float? = nil,
        leftReductionDB: Float? = nil,
        rightReductionDB: Float? = nil
    ) {
        let path = NSBezierPath(roundedRect: rect, xRadius: 5, yRadius: 5)
        AudioFXPalette.charcoal.setFill()
        path.fill()
        let gap: CGFloat = 1
        let half = max(2, (rect.width - gap) / 2)
        let leftRect = NSRect(x: rect.minX, y: rect.minY, width: half, height: rect.height)
        let rightRect = NSRect(x: rect.maxX - half, y: rect.minY, width: half, height: rect.height)
        NSGraphicsContext.saveGraphicsState()
        path.addClip()
        fillVertical(track: rect, clip: leftRect, db: leftDB, peakDB: leftPeakDB, reductionDB: leftReductionDB)
        fillVertical(track: rect, clip: rightRect, db: rightDB, peakDB: rightPeakDB, reductionDB: rightReductionDB)
        AudioFXPalette.recessedSurface.setFill()
        NSRect(x: rect.minX + half, y: rect.minY, width: gap, height: rect.height).fill()
        NSGraphicsContext.restoreGraphicsState()
        let zeroY = y(for: 0, in: rect)
        AudioFXPalette.offWhite.withAlphaComponent(0.35).setFill()
        NSRect(x: rect.minX, y: zeroY, width: rect.width, height: 1).fill()
    }

    static func ticksHorizontal(in rect: NSRect, y: CGFloat, height: CGFloat = 18) {
        AudioFXPalette.border.setFill()
        NSRect(x: rect.minX, y: y + 2, width: rect.width, height: 1).fill()
        for db in AudioFXMeterScale.faderTicks {
            let x = rect.minX + rect.width * AudioFXMeterScale.position(db: db)
            let major = AudioFXMeterScale.labeledTicks.contains(db)
            NSRect(x: x, y: y, width: 1, height: major ? 5 : 3).fill()
            if major {
                let labelWidth: CGFloat = 28
                drawTickLabel(
                    AudioFXMeterScale.label(for: db),
                    in: NSRect(
                        x: min(max(x - labelWidth / 2, rect.minX), rect.maxX - labelWidth),
                        y: y + 6,
                        width: labelWidth,
                        height: height - 6
                    )
                )
            }
        }
    }

    static func ticksVertical(
        plotTop: CGFloat,
        plotBottom: CGFloat,
        plotHeight: CGFloat,
        labelX: CGFloat,
        lineLeft: CGFloat,
        lineRight: CGFloat
    ) {
        let plot = NSRect(x: lineLeft, y: plotTop, width: max(0, lineRight - lineLeft), height: plotHeight)
        for db in AudioFXMeterScale.faderTicks {
            let y = AudioFXMeterDraw.y(for: Float(db), in: plot)
            let major = AudioFXMeterScale.labeledTicks.contains(db)
            AudioFXPalette.border.withAlphaComponent(major ? 0.85 : 0.35).setFill()
            NSRect(x: lineLeft, y: y, width: max(0, lineRight - lineLeft), height: major ? 0.8 : 0.4).fill()
            if major {
                drawTickLabel(
                    AudioFXMeterScale.label(for: db),
                    in: NSRect(x: labelX - 2, y: y - 6, width: 30, height: 11),
                    alignment: .right
                )
            }
        }
    }

    private static func fillHorizontal(track: NSRect, clip: NSRect, db: Float?, peakDB: Float?, reductionDB: Float?) {
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: clip).addClip()
        if let db, db.isFinite {
            let proportion = AudioFXMeterScale.positionCGFloat(db: db)
            if proportion > 0 {
                NSGraphicsContext.saveGraphicsState()
                NSBezierPath(
                    rect: NSRect(
                        x: track.minX,
                        y: clip.minY,
                        width: max(clip.height, track.width * proportion),
                        height: clip.height
                    )
                ).addClip()
                gradient.draw(in: track, angle: 0)
                NSGraphicsContext.restoreGraphicsState()
            }
        }
        overlayReductionHorizontal(track: track, clip: clip, reductionDB: reductionDB)
        NSGraphicsContext.restoreGraphicsState()
        if let peakDB, peakDB.isFinite {
            let peakX = track.minX + track.width * AudioFXMeterScale.positionCGFloat(db: peakDB)
            AudioFXPalette.offWhite.setFill()
            NSRect(
                x: min(max(peakX - 1, track.minX), track.maxX - 2),
                y: clip.minY,
                width: 2,
                height: clip.height
            ).fill()
        }
    }

    private static func fillVertical(track: NSRect, clip: NSRect, db: Float?, peakDB: Float?, reductionDB: Float?) {
        if let db, db.isFinite {
            let proportion = AudioFXMeterScale.positionCGFloat(db: db)
            if proportion > 0 {
                let fillHeight = track.height * proportion
                NSGraphicsContext.saveGraphicsState()
                NSBezierPath(rect: clip).addClip()
                NSBezierPath(
                    rect: NSRect(
                        x: clip.minX,
                        y: track.maxY - fillHeight,
                        width: clip.width,
                        height: fillHeight
                    )
                ).addClip()
                gradient.draw(in: track, angle: 90)
                NSGraphicsContext.restoreGraphicsState()
            }
        }
        overlayReductionVertical(track: track, clip: clip, reductionDB: reductionDB)
        if let peakDB, peakDB.isFinite {
            let peakY = y(for: peakDB, in: track)
            AudioFXPalette.offWhite.setFill()
            NSRect(
                x: clip.minX,
                y: min(max(peakY - 1, track.minY), track.maxY - 2),
                width: clip.width,
                height: 2
            ).fill()
        }
    }

    private static func overlayReductionHorizontal(track: NSRect, clip: NSRect, reductionDB: Float?) {
        guard let reductionDB, reductionDB.isFinite, reductionDB < 0 else { return }
        let span = AudioFXMeterScale.gainReductionOverlay(reductionDB: Double(reductionDB))
        let width = track.width * CGFloat(span.end - span.start)
        guard width > 0.5 else { return }
        AudioFXPalette.gainReductionBlue.setFill()
        NSRect(
            x: track.minX + track.width * CGFloat(span.start),
            y: clip.minY,
            width: width,
            height: clip.height
        ).fill()
    }

    private static func overlayReductionVertical(track: NSRect, clip: NSRect, reductionDB: Float?) {
        guard let reductionDB, reductionDB.isFinite, reductionDB < 0 else { return }
        let top = y(for: 0, in: track)
        let bottom = y(for: reductionDB, in: track)
        let height = abs(bottom - top)
        guard height > 0.5 else { return }
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: clip).addClip()
        AudioFXPalette.gainReductionBlue.setFill()
        NSRect(
            x: clip.minX,
            y: min(top, bottom),
            width: clip.width,
            height: height
        ).fill()
        NSGraphicsContext.restoreGraphicsState()
    }

    private static func y(for db: Float, in track: NSRect) -> CGFloat {
        track.maxY - track.height * AudioFXMeterScale.positionCGFloat(db: db)
    }

    private static func drawTickLabel(_ text: String, in rect: NSRect, alignment: NSTextAlignment = .center) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = alignment
        (text as NSString).draw(
            in: rect,
            withAttributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 8, weight: .regular),
                .foregroundColor: AudioFXPalette.mutedText,
                .paragraphStyle: paragraph,
            ])
    }
}
