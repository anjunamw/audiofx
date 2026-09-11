import AppKit
import Foundation

// MARK: - Meter canvas

@MainActor
final class LevelsMeterView: NSView {
    private var configuration: LevelsWindowConfiguration
    private var snapshot: LevelsWindowSnapshot?
    private var expandedBandStages: Set<String> = []
    private var bandToggleTargets: [(rect: NSRect, key: String)] = []
    private let outputSpectrumView = AudioFXSpectrumView()

    private let titleFont = NSFont.monospacedSystemFont(ofSize: 17, weight: .bold)
    private let routeFont = NSFont.systemFont(ofSize: 13, weight: .medium)
    private let headerFont = NSFont.systemFont(ofSize: 10, weight: .semibold)
    private let nameFont = NSFont.systemFont(ofSize: 12.5, weight: .medium)
    private let valueFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
    private let smallFont = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    init(configuration: LevelsWindowConfiguration) {
        self.configuration = configuration
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = LevelsPalette.background.cgColor
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        addSubview(outputSpectrumView)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("audiofx live levels")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(_ snapshot: LevelsWindowSnapshot) {
        self.snapshot = snapshot
        if let spectrum = snapshot.spectrum, spectrum.stageID == "output" {
            outputSpectrumView.update(
                preBinsDB: nil,
                postBinsDB: spectrum.postBinsDB,
                binFrequencies: spectrum.binFrequencies
            )
        } else {
            outputSpectrumView.markIdle()
        }
        setAccessibilityValue(accessibilitySummary(snapshot))
        needsDisplay = true
    }

    func updateConfiguration(_ configuration: LevelsWindowConfiguration) {
        self.configuration = configuration
        needsDisplay = true
    }

    /// Natural (unscaled) content height for the current snapshot, honoring
    /// each multiband row's expand/collapse state so collapsed bands cost no
    /// vertical space.
    private func contentHeight() -> CGFloat {
        guard let snapshot else { return bounds.height }
        let bandCount = snapshot.rows.reduce(into: 0) { total, row in
            total += isBandsExpanded(row) ? row.bands.count : 0
        }
        return 552 + CGFloat(snapshot.rows.count * 49 + bandCount * 32)
            + max(0, summaryHeight(for: bounds.width) - 58)
    }

    /// Uniform shrink factor that makes the natural content height fit the
    /// current viewport so Levels never needs a vertical scroller. Content that
    /// already fits keeps full size (factor 1).
    private func contentScale(for logicalHeight: CGFloat) -> CGFloat {
        guard logicalHeight > bounds.height, logicalHeight > 0 else { return 1 }
        return bounds.height / logicalHeight
    }

    private func isBandsExpanded(_ row: LevelsRowSnapshot) -> Bool {
        expandedBandStages.contains(bandStageKey(row))
    }

    private func bandStageKey(_ row: LevelsRowSnapshot) -> String {
        row.stageID ?? row.name
    }

    override func layout() {
        super.layout()
        let logicalHeight = contentHeight()
        let scale = contentScale(for: logicalHeight)
        outputSpectrumView.frame = NSRect(
            x: 14 * scale,
            y: max(0, (logicalHeight - 232) * scale),
            width: max(0, (bounds.width - 28) * scale),
            height: 206 * scale
        )
    }

    override func mouseDown(with event: NSEvent) {
        guard !bandToggleTargets.isEmpty else {
            super.mouseDown(with: event)
            return
        }
        let point = convert(event.locationInWindow, from: nil)
        let scale = max(contentScale(for: contentHeight()), 0.0001)
        let logical = NSPoint(x: point.x / scale, y: point.y / scale)
        for target in bandToggleTargets where target.rect.contains(logical) {
            if expandedBandStages.contains(target.key) {
                expandedBandStages.remove(target.key)
            } else {
                expandedBandStages.insert(target.key)
            }
            needsLayout = true
            needsDisplay = true
            return
        }
        super.mouseDown(with: event)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        LevelsPalette.background.setFill()
        dirtyRect.fill()

        let width = bounds.width
        guard width > 200 else { return }

        guard snapshot != nil else {
            drawHeader(width: width)
            drawText(
                "Waiting for audio meter data…",
                in: NSRect(x: 28, y: 180, width: width - 56, height: 30),
                font: routeFont,
                color: LevelsPalette.secondaryText
            )
            return
        }

        let logicalHeight = contentHeight()
        let scale = contentScale(for: logicalHeight)
        if scale < 1 {
            NSGraphicsContext.saveGraphicsState()
            let transform = NSAffineTransform()
            transform.scale(by: scale)
            transform.concat()
            drawContent(width: width, height: logicalHeight)
            NSGraphicsContext.restoreGraphicsState()
        } else {
            drawContent(width: width, height: logicalHeight)
        }
    }

    private func drawContent(width: CGFloat, height: CGFloat) {
        drawHeader(width: width)
        guard let snapshot else { return }
        drawMeters(snapshot, width: width)
        drawText(
            "POST-EFFECT OUTPUT SPECTRUM",
            in: NSRect(x: 18, y: height - 258, width: width - 36, height: 16),
            font: headerFont,
            color: LevelsPalette.accent
        )
    }

    private func drawHeader(width: CGFloat) {
        let headerRect = NSRect(x: 0, y: 0, width: width, height: 132)
        LevelsPalette.header.setFill()
        headerRect.fill()

        let dotRect = NSRect(x: 25, y: 36, width: 9, height: 9)
        LevelsPalette.good.setFill()
        NSBezierPath(ovalIn: dotRect).fill()

        drawText(
            "AUDIOFX  /  LEVELS",
            in: NSRect(x: 44, y: 28, width: 300, height: 25),
            font: titleFont,
            color: LevelsPalette.primaryText
        )

        drawText(
            configuration.inputDevice + "   →   " + configuration.outputDevice,
            in: NSRect(x: 25, y: 63, width: max(260, width - 50), height: 20),
            font: routeFont,
            color: LevelsPalette.secondaryText
        )

        var chipX: CGFloat = 25
        chipX = drawChip(sampleRateText(), x: chipX, y: 94, color: LevelsPalette.accent)
        chipX = drawChip("\(configuration.channelCount) CHANNEL", x: chipX, y: 94, color: LevelsPalette.secondaryText)

        let actualFrames = configuration.hardwareBufferFrames ?? configuration.configuredBufferFrames
        let durationMS =
            configuration.sampleRate > 0
            ? Double(actualFrames) / configuration.sampleRate * 1_000
            : 0
        chipX = drawChip(
            "BUFFER \(actualFrames) FRAMES  ·  " + String(format: "%.2f MS", durationMS),
            x: chipX,
            y: 94,
            color: LevelsPalette.secondaryText
        )

        if let actual = configuration.hardwareBufferFrames,
            actual != configuration.configuredBufferFrames
        {
            _ = drawChip(
                "CONFIG \(configuration.configuredBufferFrames) ≠ HAL \(actual)",
                x: chipX,
                y: 94,
                color: LevelsPalette.warning
            )
        }

        LevelsPalette.separator.setFill()
        NSRect(x: 0, y: 131, width: width, height: 1).fill()
    }

    private func drawMeters(_ snapshot: LevelsWindowSnapshot, width: CGFloat) {
        bandToggleTargets.removeAll(keepingCapacity: true)
        let columns = MeterColumns(width: width)
        var y: CGFloat = 145

        drawColumnHeader("STAGE", x: columns.nameX, width: columns.nameWidth, y: y)
        drawColumnHeader("LEVEL L/R", x: columns.meterX, width: columns.meterWidth, y: y)
        drawColumnHeader("RMS DB", x: columns.rmsX, width: columns.rmsWidth, y: y, alignment: .right)
        drawColumnHeader("PEAK", x: columns.peakX, width: columns.peakWidth, y: y, alignment: .right)
        drawColumnHeader("CHANGE", x: columns.changeX, width: columns.changeWidth, y: y, alignment: .right)
        drawColumnHeader("CLIPS", x: columns.clipX, width: columns.clipWidth, y: y, alignment: .right)
        y += 25

        for (index, row) in snapshot.rows.enumerated() {
            let hasBands = !row.bands.isEmpty
            let expanded = hasBands && isBandsExpanded(row)
            let rowRect = NSRect(x: 14, y: y, width: width - 28, height: 47)
            if index.isMultiple(of: 2) {
                LevelsPalette.alternateRow.setFill()
                NSBezierPath(roundedRect: rowRect, xRadius: 7, yRadius: 7).fill()
            }

            let nameColor = index == snapshot.rows.count - 1 ? LevelsPalette.accent : LevelsPalette.primaryText
            if hasBands {
                drawText(
                    expanded ? "▼" : "▶",
                    in: NSRect(x: columns.nameX, y: y + 15, width: 13, height: 17),
                    font: smallFont,
                    color: LevelsPalette.accent
                )
                drawText(
                    AudioFXDisplayFormatter.stageName(row.name),
                    in: NSRect(x: columns.nameX + 15, y: y + 14, width: columns.nameWidth - 15, height: 19),
                    font: nameFont,
                    color: nameColor,
                    truncating: true
                )
                if !expanded {
                    drawText(
                        "\(row.bands.count) bands",
                        in: NSRect(x: columns.nameX + 15, y: y + 30, width: columns.nameWidth - 15, height: 13),
                        font: NSFont.monospacedDigitSystemFont(ofSize: 8.5, weight: .regular),
                        color: LevelsPalette.mutedText
                    )
                }
                bandToggleTargets.append((NSRect(x: columns.nameX, y: y, width: columns.nameWidth, height: 47), bandStageKey(row)))
            } else {
                drawText(
                    AudioFXDisplayFormatter.stageName(row.name),
                    in: NSRect(x: columns.nameX, y: y + 14, width: columns.nameWidth, height: 19),
                    font: nameFont,
                    color: nameColor,
                    truncating: true
                )
            }

            drawLevelBar(row: row, rect: NSRect(x: columns.meterX, y: y + 14, width: columns.meterWidth, height: 17))
            drawDB(row.rmsDB, x: columns.rmsX, width: columns.rmsWidth, y: y + 13, color: rmsColor(row.rmsDB))
            drawDB(row.peakDB, x: columns.peakX, width: columns.peakWidth, y: y + 13, color: peakColor(row.peakDB))
            drawChange(row, x: columns.changeX, width: columns.changeWidth, y: y + 13)
            drawClips(row.clipCount, x: columns.clipX, width: columns.clipWidth, y: y + 13)
            y += 49

            if expanded {
                for (bandIndex, band) in row.bands.enumerated() {
                    drawBandRow(band, index: bandIndex, columns: columns, y: y)
                    y += 32
                }
            }
        }

        drawRulers(columns: columns, y: y + 2)
        y += 34
        drawSummary(snapshot, width: width, y: y)
    }

    private func drawBandRow(_ band: LevelsBandSnapshot, index: Int, columns: MeterColumns, y: CGFloat) {
        let guideX = columns.nameX + 7
        LevelsPalette.separator.setFill()
        NSRect(x: guideX, y: y - 3, width: 1, height: 27).fill()

        drawText(
            band.label,
            in: NSRect(x: guideX + 12, y: y + 3, width: columns.nameWidth - 19, height: 17),
            font: smallFont,
            color: AudioFXPalette.bandColor(index),
            truncating: true
        )

        // Green→yellow→red input-level bar for this band (item 3), aligned to
        // the parent RMS LEVEL column so bands read as a breakdown of the row.
        AudioFXMeterDraw.splitHorizontal(
            in: NSRect(x: columns.meterX, y: y + 4, width: columns.meterWidth, height: 12),
            leftDB: band.inputLeftDB,
            rightDB: band.inputRightDB,
            leftReductionDB: band.gainReductionLeftDB,
            rightReductionDB: band.gainReductionRightDB
        )

        drawDB(band.inputDB, x: columns.rmsX, width: columns.rmsWidth, y: y + 3, color: rmsColor(band.inputDB))

        let thresholdText = "THR " + String(format: "%+.1f", band.thresholdDB) + (band.thresholdWasClamped ? " ⚠" : "")
        drawText(
            thresholdText,
            in: NSRect(x: columns.peakX, y: y + 3, width: columns.peakWidth, height: 17),
            font: smallFont,
            color: band.thresholdWasClamped ? LevelsPalette.warning : LevelsPalette.secondaryText,
            alignment: .right
        )

        drawText(
            dbText(band.gainReductionDB),
            in: NSRect(x: columns.changeX, y: y + 3, width: columns.changeWidth, height: 17),
            font: smallFont,
            color: changeColor(band.gainReductionDB),
            alignment: .right
        )
    }

    private func drawLevelBar(row: LevelsRowSnapshot, rect: NSRect) {
        let leftGR = row.changeKind == .gainReduction ? row.gainReductionLeftDB : nil
        let rightGR = row.changeKind == .gainReduction ? row.gainReductionRightDB : nil
        AudioFXMeterDraw.splitHorizontal(
            in: rect,
            leftDB: row.rmsLeftDB,
            rightDB: row.rmsRightDB,
            leftPeakDB: row.peakLeftDB,
            rightPeakDB: row.peakRightDB,
            leftReductionDB: leftGR,
            rightReductionDB: rightGR
        )
    }

    private func drawChange(_ row: LevelsRowSnapshot, x: CGFloat, width: CGFloat, y: CGFloat) {
        switch row.changeKind {
        case .gainReduction:
            drawText(
                "GR " + dbText(row.gainReductionDB),
                in: NSRect(x: x, y: y, width: width, height: 19),
                font: valueFont,
                color: changeColor(row.gainReductionDB),
                alignment: .right
            )
        case .automaticGain:
            drawText(
                "AG " + dbText(row.changeDB),
                in: NSRect(x: x, y: y, width: width, height: 19),
                font: valueFont,
                color: changeColor(row.changeDB),
                alignment: .right
            )
        case .delta:
            drawText(
                "Δ " + dbText(row.changeDB),
                in: NSRect(x: x, y: y, width: width, height: 19),
                font: valueFont,
                color: changeColor(row.changeDB),
                alignment: .right
            )
        case .none:
            drawText(
                "—",
                in: NSRect(x: x, y: y, width: width, height: 19),
                font: valueFont,
                color: LevelsPalette.mutedText,
                alignment: .right
            )
        }
    }

    private func drawDB(_ value: Float?, x: CGFloat, width: CGFloat, y: CGFloat, color: NSColor) {
        drawText(dbText(value), in: NSRect(x: x, y: y, width: width, height: 19), font: valueFont, color: color, alignment: .right)
    }

    private func drawClips(_ value: Int?, x: CGFloat, width: CGFloat, y: CGFloat) {
        let count = max(0, value ?? 0)
        let text = count > 9_999_999 ? "9.9M+" : count.formatted()
        drawText(
            value == nil ? "—" : text,
            in: NSRect(x: x, y: y, width: width, height: 19),
            font: valueFont,
            color: count > 0 ? LevelsPalette.danger : LevelsPalette.secondaryText,
            alignment: .right
        )
    }

    private func drawRulers(columns: MeterColumns, y: CGFloat) {
        AudioFXMeterDraw.ticksHorizontal(
            in: NSRect(x: columns.meterX, y: y, width: columns.meterWidth, height: 18),
            y: y
        )
    }

    private func drawSummary(_ snapshot: LevelsWindowSnapshot, width: CGFloat, y: CGFloat) {
        let height = summaryHeight(for: width)
        let rect = NSRect(x: 14, y: y, width: width - 28, height: height)
        LevelsPalette.header.setFill()
        NSBezierPath(roundedRect: rect, xRadius: 9, yRadius: 9).fill()

        let items: [(String, String, NSColor)] = [
            ("NET CHAIN", dbText(snapshot.netChainDB), changeColor(snapshot.netChainDB)),
            ("SESSION PEAK", dbText(snapshot.sessionPeakDB), peakColor(snapshot.sessionPeakDB)),
            ("CLIPS", snapshot.clipCount.formatted(), snapshot.clipCount > 0 ? LevelsPalette.danger : LevelsPalette.good),
            ("FIFO", "\(compactFrameCount(snapshot.bufferFillFrames)) / \(compactFrameCount(snapshot.bufferTargetFrames))", fifoColor(snapshot)),
            (
                "XRUN FRAMES", "U \(compactFrameCount(snapshot.underrunFrames)) · O \(compactFrameCount(snapshot.overrunFrames))",
                (snapshot.underrunFrames + snapshot.overrunFrames) > 0 ? LevelsPalette.danger : LevelsPalette.good
            ),
            ("DRIFT", "\(snapshot.driftCorrectionFrames >= 0 ? "+" : "")\(compactFrameCount(snapshot.driftCorrectionFrames)) fr", LevelsPalette.secondaryText),
            ("UPTIME", uptimeText(snapshot.uptime), LevelsPalette.primaryText),
        ]

        let groups: [[(String, String, NSColor)]]
        if height > 58 {
            groups = [Array(items.prefix(4)), Array(items.dropFirst(4))]
        } else {
            groups = [items]
        }
        let rowHeight: CGFloat = 58
        for (rowIndex, group) in groups.enumerated() {
            let rowY = rect.minY + CGFloat(rowIndex) * rowHeight
            if rowIndex > 0 {
                LevelsPalette.separator.setFill()
                NSRect(x: rect.minX + 12, y: rowY, width: rect.width - 24, height: 1).fill()
            }
            let itemWidth = rect.width / CGFloat(group.count)
            for (index, item) in group.enumerated() {
                let itemX = rect.minX + CGFloat(index) * itemWidth
                if index > 0 {
                    LevelsPalette.separator.setFill()
                    NSRect(x: itemX, y: rowY + 11, width: 1, height: rowHeight - 22).fill()
                }
                drawText(item.0, in: NSRect(x: itemX + 15, y: rowY + 10, width: itemWidth - 30, height: 13), font: headerFont, color: LevelsPalette.mutedText, truncating: true)
                drawText(item.1, in: NSRect(x: itemX + 15, y: rowY + 28, width: itemWidth - 30, height: 20), font: valueFont, color: item.2, truncating: true)
            }
        }
    }

    private func drawColumnHeader(_ text: String, x: CGFloat, width: CGFloat, y: CGFloat, alignment: NSTextAlignment = .left) {
        drawText(text, in: NSRect(x: x, y: y, width: width, height: 15), font: headerFont, color: LevelsPalette.mutedText, alignment: alignment)
    }

    @discardableResult
    private func drawChip(_ text: String, x: CGFloat, y: CGFloat, color: NSColor) -> CGFloat {
        let textSize = (text as NSString).size(withAttributes: [.font: headerFont])
        let width = ceil(textSize.width) + 18
        let rect = NSRect(x: x, y: y, width: width, height: 23)
        color.withAlphaComponent(0.10).setFill()
        NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6).fill()
        drawText(text, in: NSRect(x: x + 9, y: y + 5, width: width - 18, height: 13), font: headerFont, color: color)
        return rect.maxX + 8
    }

    private func drawText(
        _ text: String,
        in rect: NSRect,
        font: NSFont,
        color: NSColor,
        alignment: NSTextAlignment = .left,
        truncating: Bool = false
    ) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = alignment
        paragraph.lineBreakMode = truncating ? .byTruncatingTail : .byClipping
        (text as NSString).draw(
            in: rect,
            withAttributes: [
                .font: font,
                .foregroundColor: color,
                .paragraphStyle: paragraph,
            ]
        )
    }

    private func sampleRateText() -> String {
        if configuration.sampleRate >= 1_000 {
            let kHz = configuration.sampleRate / 1_000
            return kHz.rounded() == kHz ? String(format: "%.0f KHZ", kHz) : String(format: "%.1f KHZ", kHz)
        }
        return String(format: "%.0f HZ", configuration.sampleRate)
    }

    private func dbText(_ value: Float?) -> String {
        guard let value = finiteDB(value), value > -99 else { return "−∞" }
        return String(format: "%+.1f dB", value)
    }

    private func finiteDB(_ value: Float?) -> Float? {
        guard let value, value.isFinite else { return nil }
        return value
    }

    private func rmsColor(_ value: Float?) -> NSColor {
        guard let value else { return LevelsPalette.mutedText }
        if value > -6 { return LevelsPalette.danger }
        if value > -12 { return LevelsPalette.warning }
        return LevelsPalette.good
    }

    private func peakColor(_ value: Float?) -> NSColor {
        guard let value else { return LevelsPalette.mutedText }
        if value > -3 { return LevelsPalette.danger }
        if value > -6 { return LevelsPalette.warning }
        return LevelsPalette.good
    }

    private func changeColor(_ value: Float?) -> NSColor {
        guard let value else { return LevelsPalette.mutedText }
        if abs(value) < 0.05 { return LevelsPalette.secondaryText }
        if value <= -6 { return LevelsPalette.danger }
        if value < 0 { return LevelsPalette.warning }
        return LevelsPalette.good
    }

    private func fifoColor(_ snapshot: LevelsWindowSnapshot) -> NSColor {
        guard snapshot.bufferTargetFrames > 0 else { return LevelsPalette.mutedText }
        let ratio = Double(snapshot.bufferFillFrames) / Double(snapshot.bufferTargetFrames)
        return (0.4...2.0).contains(ratio) ? LevelsPalette.good : LevelsPalette.warning
    }

    private func uptimeText(_ interval: TimeInterval) -> String {
        let seconds = max(0, Int(interval))
        return String(format: "%02d:%02d:%02d", seconds / 3_600, (seconds % 3_600) / 60, seconds % 60)
    }

    private func summaryHeight(for width: CGFloat) -> CGFloat {
        width < 1_100 ? 116 : 58
    }

    private func compactFrameCount(_ value: Int) -> String {
        let magnitude = Double(value.magnitude)
        let sign = value < 0 ? "−" : ""
        if magnitude >= 1_000_000 {
            return sign + String(format: "%.1fM", magnitude / 1_000_000)
        }
        if magnitude >= 1_000 {
            return sign + String(format: "%.1fk", magnitude / 1_000)
        }
        return sign + String(Int(magnitude))
    }

    private func accessibilitySummary(_ snapshot: LevelsWindowSnapshot) -> String {
        let output = snapshot.rows.last
        return
            "Output RMS \(dbText(output?.rmsDB)), peak \(dbText(output?.peakDB)), \(snapshot.clipCount) clips, \(snapshot.underrunFrames) underrun frames, \(snapshot.overrunFrames) overrun frames, uptime \(uptimeText(snapshot.uptime))"
    }
}

private struct MeterColumns {
    let nameX: CGFloat
    let nameWidth: CGFloat
    let meterX: CGFloat
    let meterWidth: CGFloat
    let rmsX: CGFloat
    let rmsWidth: CGFloat
    let peakX: CGFloat
    let peakWidth: CGFloat
    let changeX: CGFloat
    let changeWidth: CGFloat
    let clipX: CGFloat
    let clipWidth: CGFloat

    init(width: CGFloat) {
        let margin: CGFloat = 25
        let gap: CGFloat = 12
        nameX = margin
        nameWidth = min(max(width * 0.16, 145), 195)
        rmsWidth = 72
        peakWidth = 72
        clipWidth = 62
        changeWidth = 92

        meterX = nameX + nameWidth + gap
        let fixed = margin * 2 + nameWidth + rmsWidth + peakWidth + changeWidth + clipWidth + gap * 5
        meterWidth = max(180, width - fixed)
        rmsX = meterX + meterWidth + gap
        peakX = rmsX + rmsWidth + gap
        changeX = peakX + peakWidth + gap
        clipX = changeX + changeWidth + gap
    }
}

private enum LevelsPalette {
    static var background: NSColor { AudioFXPalette.background }
    static var header: NSColor { AudioFXPalette.recessedSurface }
    static var alternateRow: NSColor { AudioFXPalette.raisedSurface.withAlphaComponent(0.72) }
    static var meterTrack: NSColor { AudioFXPalette.recessedSurface }
    static var separator: NSColor { AudioFXPalette.border }
    static var primaryText: NSColor { AudioFXPalette.primaryText }
    static var secondaryText: NSColor { AudioFXPalette.secondaryText }
    static var mutedText: NSColor { AudioFXPalette.mutedText }
    static var accent: NSColor { AudioFXPalette.teal }
    static var good: NSColor { AudioFXPalette.teal }
    static var warning: NSColor { AudioFXPalette.yellow }
    static var danger: NSColor { AudioFXPalette.coral }
}
