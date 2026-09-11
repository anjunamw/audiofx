import Accelerate
import AppKit
import Foundation

// MARK: - Stage meter strip

struct AudioFXStageMeterReading {
    let inputRMSDB: Float?
    let inputPeakDB: Float?
    let outputRMSDB: Float?
    let outputPeakDB: Float?
    let inputRMSLeftDB: Float?
    let inputRMSRightDB: Float?
    let inputPeakLeftDB: Float?
    let inputPeakRightDB: Float?
    let outputRMSLeftDB: Float?
    let outputRMSRightDB: Float?
    let outputPeakLeftDB: Float?
    let outputPeakRightDB: Float?
    let changeKind: LevelsChangeKind
    let changeDB: Float?
    let gainReductionLeftDB: Float?
    let gainReductionRightDB: Float?

    init(
        inputRMSDB: Float?,
        inputPeakDB: Float?,
        outputRMSDB: Float?,
        outputPeakDB: Float?,
        changeKind: LevelsChangeKind,
        changeDB: Float?,
        inputRMSLeftDB: Float? = nil,
        inputRMSRightDB: Float? = nil,
        inputPeakLeftDB: Float? = nil,
        inputPeakRightDB: Float? = nil,
        outputRMSLeftDB: Float? = nil,
        outputRMSRightDB: Float? = nil,
        outputPeakLeftDB: Float? = nil,
        outputPeakRightDB: Float? = nil,
        gainReductionLeftDB: Float? = nil,
        gainReductionRightDB: Float? = nil
    ) {
        self.inputRMSDB = inputRMSDB
        self.inputPeakDB = inputPeakDB
        self.outputRMSDB = outputRMSDB
        self.outputPeakDB = outputPeakDB
        self.inputRMSLeftDB = inputRMSLeftDB ?? inputRMSDB
        self.inputRMSRightDB = inputRMSRightDB ?? inputRMSDB
        self.inputPeakLeftDB = inputPeakLeftDB ?? inputPeakDB
        self.inputPeakRightDB = inputPeakRightDB ?? inputPeakDB
        self.outputRMSLeftDB = outputRMSLeftDB ?? outputRMSDB
        self.outputRMSRightDB = outputRMSRightDB ?? outputRMSDB
        self.outputPeakLeftDB = outputPeakLeftDB ?? outputPeakDB
        self.outputPeakRightDB = outputPeakRightDB ?? outputPeakDB
        self.changeKind = changeKind
        self.changeDB = changeDB
        self.gainReductionLeftDB = gainReductionLeftDB ?? changeDB
        self.gainReductionRightDB = gainReductionRightDB ?? changeDB
    }
}

/// Compact live input/output level strip shown at the top of every effect
/// page: the signal entering the stage, the signal leaving it, and the
/// stage's delta, gain reduction, or automatic gain.
@MainActor
final class AudioFXStageMeterStripView: NSView {
    private var reading: AudioFXStageMeterReading?
    private var unavailableMessage = "Enable this effect to see the live signal."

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
        guard bounds.width > 60, bounds.height > 140 else { return }
        guard let reading else {
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = .center
            paragraph.lineBreakMode = .byWordWrapping
            (unavailableMessage as NSString).draw(
                in: NSRect(x: 8, y: bounds.midY - 34, width: bounds.width - 16, height: 68),
                withAttributes: [
                    .font: NSFont.systemFont(ofSize: 10),
                    .foregroundColor: AudioFXPalette.mutedText,
                    .paragraphStyle: paragraph,
                ]
            )
            return
        }

        let plotTop: CGFloat = 12
        let plotBottom = bounds.height - 62
        let plotHeight = max(30, plotBottom - plotTop)
        let scaleX: CGFloat = 4
        let scaleWidth: CGFloat = 22
        let barsLeft = scaleX + scaleWidth + 6
        let barsRight = bounds.width - 8
        let barAreaWidth = max(40, barsRight - barsLeft)
        let barWidth = min(38, (barAreaWidth - 10) / 2)
        let inX = barsLeft + barAreaWidth / 2 - barWidth - 5
        let outX = barsLeft + barAreaWidth / 2 + 5

        AudioFXMeterDraw.ticksVertical(
            plotTop: plotTop,
            plotBottom: plotBottom,
            plotHeight: plotHeight,
            labelX: scaleX,
            lineLeft: barsLeft,
            lineRight: outX + barWidth
        )
        drawVerticalBar(
            label: "IN",
            leftDB: reading.inputRMSLeftDB,
            rightDB: reading.inputRMSRightDB,
            leftPeakDB: reading.inputPeakLeftDB,
            rightPeakDB: reading.inputPeakRightDB,
            combinedDB: reading.inputRMSDB,
            combinedPeakDB: reading.inputPeakDB,
            x: inX,
            width: barWidth,
            plotTop: plotTop,
            plotBottom: plotBottom,
            plotHeight: plotHeight
        )
        let outLeftGR = reading.changeKind == .gainReduction ? reading.gainReductionLeftDB : nil
        let outRightGR = reading.changeKind == .gainReduction ? reading.gainReductionRightDB : nil
        drawVerticalBar(
            label: "OUT",
            leftDB: reading.outputRMSLeftDB,
            rightDB: reading.outputRMSRightDB,
            leftPeakDB: reading.outputPeakLeftDB,
            rightPeakDB: reading.outputPeakRightDB,
            combinedDB: reading.outputRMSDB,
            combinedPeakDB: reading.outputPeakDB,
            leftReductionDB: outLeftGR,
            rightReductionDB: outRightGR,
            x: outX,
            width: barWidth,
            plotTop: plotTop,
            plotBottom: plotBottom,
            plotHeight: plotHeight
        )

        let prefix: String
        switch reading.changeKind {
        case .none, .delta: prefix = "Δ"
        case .gainReduction: prefix = "GR"
        case .automaticGain: prefix = "AG"
        }
        drawText(
            prefix + " " + dbText(reading.changeDB),
            in: NSRect(x: 4, y: plotBottom + 36, width: bounds.width - 8, height: 15),
            font: .monospacedDigitSystemFont(ofSize: 11, weight: .semibold),
            color: changeColor(reading.changeDB),
            alignment: .center
        )
    }

    private func drawVerticalBar(
        label: String,
        leftDB: Float?,
        rightDB: Float?,
        leftPeakDB: Float?,
        rightPeakDB: Float?,
        combinedDB: Float?,
        combinedPeakDB: Float?,
        leftReductionDB: Float? = nil,
        rightReductionDB: Float? = nil,
        x: CGFloat,
        width: CGFloat,
        plotTop: CGFloat,
        plotBottom: CGFloat,
        plotHeight: CGFloat
    ) {
        let track = NSRect(x: x, y: plotTop, width: width, height: plotHeight)
        AudioFXMeterDraw.splitVertical(
            in: track,
            leftDB: leftDB,
            rightDB: rightDB,
            leftPeakDB: leftPeakDB,
            rightPeakDB: rightPeakDB,
            leftReductionDB: leftReductionDB,
            rightReductionDB: rightReductionDB
        )
        drawText(
            "L",
            in: NSRect(x: x, y: plotTop + 2, width: width / 2, height: 9),
            font: .systemFont(ofSize: 7, weight: .bold),
            color: AudioFXPalette.mutedText,
            alignment: .center
        )
        drawText(
            "R",
            in: NSRect(x: x + width / 2, y: plotTop + 2, width: width / 2, height: 9),
            font: .systemFont(ofSize: 7, weight: .bold),
            color: AudioFXPalette.mutedText,
            alignment: .center
        )
        drawText(
            label,
            in: NSRect(x: x - 10, y: plotBottom + 3, width: width + 20, height: 12),
            font: .systemFont(ofSize: 9, weight: .bold),
            color: AudioFXPalette.mutedText,
            alignment: .center
        )
        drawText(
            dbText(combinedDB),
            in: NSRect(x: x - 22, y: plotBottom + 13, width: width + 44, height: 12),
            font: .monospacedDigitSystemFont(ofSize: 8.5, weight: .regular),
            color: AudioFXPalette.secondaryText,
            alignment: .center
        )
        drawText(
            "pk " + dbText(combinedPeakDB),
            in: NSRect(x: x - 22, y: plotBottom + 23, width: width + 44, height: 11),
            font: .monospacedDigitSystemFont(ofSize: 8, weight: .regular),
            color: AudioFXPalette.mutedText,
            alignment: .center
        )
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
        (text as NSString).draw(
            in: rect,
            withAttributes: [
                .font: font,
                .foregroundColor: color,
                .paragraphStyle: paragraph,
            ])
    }
}
