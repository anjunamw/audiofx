import Accelerate
import AppKit
import Foundation

// MARK: - X-Y oscilloscope

/// Time-based beam→trail color fade. Mix is linear in seconds: 1 at age 0,
/// 0 at `fadeSeconds`. Samples older than the fade horizon skip this math.
enum AudioFXXYBeamFade {
    static func mix(ageSeconds: Double, fadeSeconds: Double) -> Float {
        let fade = Config.UIConfig.clampedXYBeamFade(fadeSeconds)
        guard ageSeconds.isFinite else { return 1 }
        if ageSeconds <= 0 { return 1 }
        if ageSeconds >= fade { return 0 }
        return Float(1 - ageSeconds / fade)
    }

    static func fadeSampleCount(fadeSeconds: Double, sampleRate: Double, sampleBudget: Int) -> Int {
        let fade = Config.UIConfig.clampedXYBeamFade(fadeSeconds)
        let rate = sampleRate.isFinite && sampleRate > 0 ? sampleRate : 48_000
        let horizon = max(Int((fade * rate).rounded(.up)), 1)
        return min(horizon, max(sampleBudget, 1))
    }

    /// Trail energy scaled by a live-beam boost that fades with mix, so newest
    /// samples read hotter than the trail without changing XY Decay.
    static func brightness(energy: Float, mix: Float) -> Float {
        let glow = min(max(energy, 0), 1)
        let beam = min(max(mix, 0), 1)
        return min(glow * (1.25 + 0.75 * beam), 1)
    }
}

/// Left channel drives X, right channel drives Y on a square CRT-style
/// phosphor. Persistence, beam size, intensity, gain, and sample count come
/// from `Config.UIConfig` so the hairball of stacked polylines is tunable
/// instead of hardcoded.
@MainActor
final class AudioFXXYOscilloscopeView: NSView {
    private static let maxResolution = 1_024
    private var resolution = 512
    private var energy: [Float]
    private var hot: [Float]
    private var rgba: [UInt8]
    private var hasLiveData = false
    private var gain: Float = 1
    private var manualGain: Float = 1
    private var autoGainEnabled = false
    private var autoGain = AudioFXXYAutoGain()
    private var lastAutoGainTime: CFAbsoluteTime?
    private var decay: Float = 0.88
    private var beam: Float = 1.6
    private var intensity: Float = 0.35
    private var sampleBudget = 2_048
    private var connectSamples = false
    private var beamFade = Config.UIConfig.default.xyBeamFade
    private var lastStampTime: CFAbsoluteTime?
    private var trailColor = NSColor(srgbRed: 0.24, green: 1, blue: 0.416, alpha: 1)
    private var beamColor = NSColor(srgbRed: 0.302, green: 0.624, blue: 1, alpha: 1)

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
    }

    override init(frame frameRect: NSRect) {
        let cells = 512 * 512
        energy = [Float](repeating: 0, count: cells)
        hot = [Float](repeating: 0, count: cells)
        rgba = [UInt8](repeating: 0, count: cells * 4)
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = AudioFXPalette.recessedSurface.cgColor
        layer?.cornerRadius = 8
        layer?.borderWidth = 1
        layer?.borderColor = AudioFXPalette.border.cgColor
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("X-Y oscilloscope. Left channel is X, right channel is Y.")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func apply(_ ui: Config.UIConfig) {
        manualGain = Float(Config.UIConfig.clampedXYGain(ui.xyGain))
        if autoGainEnabled != ui.xyAutoGain {
            autoGain = AudioFXXYAutoGain()
            lastAutoGainTime = nil
        }
        autoGainEnabled = ui.xyAutoGain
        gain = autoGainEnabled ? Float(autoGain.gain) : manualGain
        decay = Float(Config.UIConfig.clampedXYDecay(ui.xyDecay))
        beam = Float(Config.UIConfig.clampedXYBeam(ui.xyBeam))
        intensity = Float(Config.UIConfig.clampedXYIntensity(ui.xyIntensity))
        sampleBudget = Config.UIConfig.clampedXYSamples(ui.xySamples)
        connectSamples = ui.xyConnect
        beamFade = Config.UIConfig.clampedXYBeamFade(ui.xyBeamFade)
        trailColor = AudioFXPalette.color(hex: ui.xyTrailColor) ?? trailColor
        beamColor = AudioFXPalette.color(hex: ui.xyBeamColor) ?? beamColor
    }

    func update(left: [Float], right: [Float], sampleRate: Double) {
        guard left.count == right.count, !left.isEmpty else { return }
        hasLiveData = true
        var decayValue = decay
        vDSP_vsmul(energy, 1, &decayValue, &energy, 1, vDSP_Length(energy.count))
        decayBeamMix(now: CFAbsoluteTimeGetCurrent())
        let count = min(left.count, right.count)
        let start = max(0, count - sampleBudget)
        let now = CFAbsoluteTimeGetCurrent()
        if autoGainEnabled {
            gain = Float(
                autoGain.update(
                    peak: AudioFXXYAutoGain.peak(left: left, right: right, start: start),
                    elapsed: lastAutoGainTime.map { now - $0 } ?? Config.DeviceConfig.monitorRateDefault
                ))
        }
        lastAutoGainTime = now
        let fadeCount = AudioFXXYBeamFade.fadeSampleCount(
            fadeSeconds: beamFade,
            sampleRate: sampleRate,
            sampleBudget: min(sampleBudget, count - start)
        )
        let fadeStart = max(start, count - fadeCount)
        let rate = sampleRate.isFinite && sampleRate > 0 ? sampleRate : 48_000
        var previousX: Int?
        var previousY: Int?
        var previousMix: Float = 0
        if start < fadeStart {
            for index in start..<fadeStart {
                guard let point = AudioFXXYGeometry.point(left: left[index], right: right[index], gain: gain, resolution: resolution) else {
                    previousX = nil
                    previousY = nil
                    continue
                }
                if connectSamples, let previousX, let previousY {
                    stampSegment(
                        fromX: previousX, fromY: previousY, toX: point.x, toY: point.y,
                        mixFrom: 0, mixTo: 0
                    )
                } else {
                    stamp(x: point.x, y: point.y, mix: 0)
                }
                previousX = point.x
                previousY = point.y
                previousMix = 0
            }
        }
        let newest = count - 1
        for index in fadeStart..<count {
            let age = Double(newest - index) / rate
            let mix = AudioFXXYBeamFade.mix(ageSeconds: age, fadeSeconds: beamFade)
            guard let point = AudioFXXYGeometry.point(left: left[index], right: right[index], gain: gain, resolution: resolution) else {
                previousX = nil
                previousY = nil
                continue
            }
            if connectSamples, let previousX, let previousY {
                stampSegment(
                    fromX: previousX, fromY: previousY, toX: point.x, toY: point.y,
                    mixFrom: previousMix, mixTo: mix
                )
            } else {
                stamp(x: point.x, y: point.y, mix: mix)
            }
            previousX = point.x
            previousY = point.y
            previousMix = mix
        }
        needsDisplay = true
    }

    func markIdle() {
        hasLiveData = false
        lastAutoGainTime = nil
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        ensurePhosphorResolution()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        ensurePhosphorResolution()
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        ensurePhosphorResolution()
        let plot = squarePlot
        guard plot.width > 40 else { return }

        AudioFXPalette.background.setFill()
        NSBezierPath(roundedRect: plot, xRadius: 4, yRadius: 4).fill()

        if let image = phosphorImage() {
            NSGraphicsContext.saveGraphicsState()
            let backing = window?.backingScaleFactor ?? 2
            NSGraphicsContext.current?.imageInterpolation =
                CGFloat(resolution) >= plot.width * backing - 1 ? .none : .high
            NSBezierPath(roundedRect: plot, xRadius: 4, yRadius: 4).addClip()
            let nsImage = NSImage(cgImage: image, size: plot.size)
            nsImage.draw(in: plot, from: .zero, operation: .plusLighter, fraction: 1)
            NSGraphicsContext.restoreGraphicsState()
        }

        drawCrosshair(in: plot)

        let border = NSBezierPath(roundedRect: plot, xRadius: 4, yRadius: 4)
        border.lineWidth = 1
        AudioFXPalette.strongBorder.setStroke()
        border.stroke()

        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        let caption =
            hasLiveData
            ? "X-Y  ·  L → X   R → Y" + (autoGainEnabled ? String(format: "  ·  AUTO %.2f×", gain) : "")
            : "Waiting for post-effect output…"
        (caption as NSString).draw(
            in: NSRect(x: plot.minX, y: plot.maxY + 4, width: plot.width, height: 14),
            withAttributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .regular),
                .foregroundColor: AudioFXPalette.mutedText,
                .paragraphStyle: paragraph,
            ]
        )
        drawAxisLabel("L −", rect: NSRect(x: plot.minX, y: plot.maxY - 16, width: 28, height: 12), alignment: .left)
        drawAxisLabel("L +", rect: NSRect(x: plot.maxX - 28, y: plot.maxY - 16, width: 28, height: 12), alignment: .right)
        drawAxisLabel("R +", rect: NSRect(x: plot.minX + 4, y: plot.minY + 4, width: 28, height: 12), alignment: .left)
        drawAxisLabel("R −", rect: NSRect(x: plot.minX + 4, y: plot.maxY - 28, width: 28, height: 12), alignment: .left)
    }

    private var squarePlot: NSRect {
        let inset: CGFloat = 10
        let available = bounds.insetBy(dx: inset, dy: inset)
        let side = min(available.width, available.height)
        return NSRect(
            x: available.midX - side / 2,
            y: available.midY - side / 2,
            width: side,
            height: side
        )
    }

    private func ensurePhosphorResolution() {
        let side = squarePlot.width
        guard side > 8 else { return }
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let wanted = min(max(Int((side * scale).rounded()), 256), Self.maxResolution)
        guard wanted != resolution else { return }
        resolution = wanted
        let cells = wanted * wanted
        energy = [Float](repeating: 0, count: cells)
        hot = [Float](repeating: 0, count: cells)
        rgba = [UInt8](repeating: 0, count: cells * 4)
    }

    private func decayBeamMix(now: CFAbsoluteTime) {
        let dt: Double
        if let lastStampTime {
            dt = max(now - lastStampTime, 0)
        } else {
            lastStampTime = now
            return
        }
        lastStampTime = now
        let fade = max(beamFade, Config.UIConfig.xyBeamFadeMinimum)
        let drop = Float(min(dt / fade, 1))
        guard drop > 0 else { return }
        if drop >= 1 {
            var zero: Float = 0
            vDSP_vfill(&zero, &hot, 1, vDSP_Length(hot.count))
            return
        }
        var neg = -drop
        vDSP_vsadd(hot, 1, &neg, &hot, 1, vDSP_Length(hot.count))
        var lower: Float = 0
        var upper: Float = 1
        vDSP_vclip(hot, 1, &lower, &upper, &hot, 1, vDSP_Length(hot.count))
    }

    private func stamp(x: Int, y: Int, mix: Float) {
        let scaledBeam = max(beam * Float(resolution) / 512, 0.4)
        let radius = max(Int(scaledBeam.rounded(.up)), 1)
        let sigma = max(Double(scaledBeam) * 0.6, 0.35)
        let twoSigma2 = 2 * sigma * sigma
        let writeMix = mix > 0
        for dy in -radius...radius {
            let py = y + dy
            guard py >= 0, py < resolution else { continue }
            for dx in -radius...radius {
                let px = x + dx
                guard px >= 0, px < resolution else { continue }
                let weight = Float(Foundation.exp(-(Double(dx * dx + dy * dy)) / twoSigma2))
                let index = py * resolution + px
                energy[index] = min(energy[index] + intensity * weight, 8)
                if writeMix {
                    hot[index] = mix
                }
            }
        }
    }

    private func stampSegment(fromX: Int, fromY: Int, toX: Int, toY: Int, mixFrom: Float, mixTo: Float) {
        let steps = max(abs(toX - fromX), abs(toY - fromY), 1)
        if steps > resolution / 3 {
            stamp(x: toX, y: toY, mix: mixTo)
            return
        }
        for step in 0...steps {
            let t = Float(step) / Float(steps)
            let x = Int((Float(fromX) + t * Float(toX - fromX)).rounded())
            let y = Int((Float(fromY) + t * Float(toY - fromY)).rounded())
            stamp(x: x, y: y, mix: mixFrom + t * (mixTo - mixFrom))
        }
    }

    private func phosphorImage() -> CGImage? {
        let trail = (trailColor.usingColorSpace(.sRGB) ?? trailColor)
        let beam = (beamColor.usingColorSpace(.sRGB) ?? beamColor)
        let tr = Float(trail.redComponent)
        let tg = Float(trail.greenComponent)
        let tb = Float(trail.blueComponent)
        let br = Float(beam.redComponent)
        let bg = Float(beam.greenComponent)
        let bb = Float(beam.blueComponent)
        for py in 0..<resolution {
            let destRow = resolution - 1 - py
            for px in 0..<resolution {
                let index = py * resolution + px
                let trailGlow = min(energy[index], 1)
                let mix = min(max(hot[index], 0), 1)
                let boosted = AudioFXXYBeamFade.brightness(energy: trailGlow, mix: mix)
                let red = (tr * (1 - mix) + br * mix) * boosted
                let green = (tg * (1 - mix) + bg * mix) * boosted
                let blue = (tb * (1 - mix) + bb * mix) * boosted
                let offset = (destRow * resolution + px) * 4
                rgba[offset] = UInt8((min(red, 1) * 255).rounded())
                rgba[offset + 1] = UInt8((min(green, 1) * 255).rounded())
                rgba[offset + 2] = UInt8((min(blue, 1) * 255).rounded())
                rgba[offset + 3] = UInt8((boosted * 255).rounded())
            }
        }
        let bytesPerRow = resolution * 4
        let data = Data(rgba)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(
            width: resolution,
            height: resolution,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }

    private func drawCrosshair(in plot: NSRect) {
        let path = NSBezierPath()
        path.move(to: NSPoint(x: plot.midX, y: plot.minY))
        path.line(to: NSPoint(x: plot.midX, y: plot.maxY))
        path.move(to: NSPoint(x: plot.minX, y: plot.midY))
        path.line(to: NSPoint(x: plot.maxX, y: plot.midY))
        path.lineWidth = 0.6
        AudioFXPalette.border.setStroke()
        path.stroke()
    }

    private func drawAxisLabel(_ text: String, rect: NSRect, alignment: NSTextAlignment) {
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
