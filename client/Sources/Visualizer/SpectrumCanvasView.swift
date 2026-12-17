import AppKit
import SwiftUI

/// Multi-preset, multi-color Cava-style audio spectrum visualizer rendered via SwiftUI `Canvas`.
public struct SpectrumCanvasView: View {
    public var bands: [Double]
    public var preset: VisualizerPreset
    public var colorTheme: VisualizerColorTheme
    public var artworkData: Data?
    public var height: CGFloat

    @State private var peaks: [Double] = []
    @State private var adaptiveColors: [Color] = Self.defaultCyberPalette

    public init(
        bands: [Double],
        preset: VisualizerPreset = .bars,
        colorTheme: VisualizerColorTheme = .neonCyber,
        artworkData: Data? = nil,
        height: CGFloat = 58
    ) {
        self.bands = bands
        self.preset = preset
        self.colorTheme = colorTheme
        self.artworkData = artworkData
        self.height = height
    }

    public var body: some View {
        Group {
            if preset != .off {
                let palette = resolvedPalette
                Canvas { context, size in
                    guard !bands.isEmpty else { return }
                    let boosted = bands.map(boostLevel)
                    let boostedPeaks = peaks.count == boosted.count
                        ? peaks.map(boostLevel)
                        : boosted

                    switch preset {
                    case .bars:
                        drawClassicBars(context: context, size: size, levels: boosted, peaks: boostedPeaks, palette: palette)
                    case .ledBlocks:
                        drawLedBlocks(context: context, size: size, levels: boosted, peaks: boostedPeaks, palette: palette)
                    case .mirrored:
                        drawMirroredWave(context: context, size: size, levels: boosted, palette: palette)
                    case .ribbon:
                        drawNeonRibbon(context: context, size: size, levels: boosted, palette: palette)
                    case .glow:
                        drawAmbientGlow(context: context, size: size, levels: boosted, palette: palette)
                    case .radial:
                        drawArcBurst(context: context, size: size, levels: boosted, peaks: boostedPeaks, palette: palette)
                    case .dots:
                        drawParticlePeaks(context: context, size: size, levels: boosted, peaks: boostedPeaks, palette: palette)
                    case .off:
                        break
                    }
                }
                .frame(height: height)
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.black.opacity(0.22))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.08), lineWidth: 0.75)
                        )
                )
                .onChange(of: bands) { _, newBands in
                    updatePeaks(for: newBands)
                }
                .onChange(of: artworkData) { _, newData in
                    adaptiveColors = Self.extractPalette(from: newData) ?? Self.defaultCyberPalette
                }
                .onAppear {
                    adaptiveColors = Self.extractPalette(from: artworkData) ?? Self.defaultCyberPalette
                }
                .accessibilityLabel("Audio Spectrum Visualizer (\(preset.rawValue), \(colorTheme.rawValue))")
            }
        }
    }

    // MARK: - Signal Shaping & Peak Physics

    private func boostLevel(_ raw: Double) -> Double {
        let clamped = min(max(raw, 0.0), 1.0)
        // Perceptual curve keeps visualizer vibrant even at low listening volumes.
        let shaped = pow(clamped, 0.72) * 1.16
        return min(max(shaped, 0.04), 1.0)
    }

    private func updatePeaks(for newBands: [Double]) {
        if peaks.count != newBands.count {
            peaks = newBands
            return
        }
        peaks = zip(peaks, newBands).map { oldPeak, level in
            if level >= oldPeak {
                return level
            }
            return max(level, oldPeak - 0.028)
        }
    }

    // MARK: - Color Palettes

    public static let defaultCyberPalette: [Color] = [
        Color(red: 0.00, green: 0.90, blue: 1.00), // Electric Cyan
        Color(red: 0.44, green: 0.36, blue: 1.00), // Vivid Indigo
        Color(red: 0.95, green: 0.22, blue: 0.78), // Hot Magenta
    ]

    public var resolvedPalette: [Color] {
        switch colorTheme {
        case .neonCyber:
            return Self.defaultCyberPalette
        case .sunsetSynth:
            return [
                Color(red: 0.56, green: 0.16, blue: 0.90), // Deep Purple
                Color(red: 1.00, green: 0.28, blue: 0.54), // Coral Pink
                Color(red: 1.00, green: 0.58, blue: 0.18), // Warm Orange
                Color(red: 1.00, green: 0.86, blue: 0.28), // Gold
            ]
        case .aurora:
            return [
                Color(red: 0.10, green: 0.95, blue: 0.68), // Mint Emerald
                Color(red: 0.08, green: 0.78, blue: 0.96), // Turquoise
                Color(red: 0.35, green: 0.45, blue: 1.00), // Royal Blue
                Color(red: 0.76, green: 0.42, blue: 1.00), // Soft Violet
            ]
        case .studioVU:
            return [
                Color(red: 0.12, green: 0.88, blue: 0.42), // Studio Green
                Color(red: 0.65, green: 0.94, blue: 0.22), // Lime
                Color(red: 1.00, green: 0.76, blue: 0.10), // Amber
                Color(red: 1.00, green: 0.22, blue: 0.28), // Peak Red
            ]
        case .fire:
            return [
                Color(red: 0.88, green: 0.12, blue: 0.22), // Crimson
                Color(red: 1.00, green: 0.44, blue: 0.08), // Blaze Orange
                Color(red: 1.00, green: 0.82, blue: 0.18), // Molten Gold
                Color(red: 1.00, green: 0.96, blue: 0.74), // White-Hot
            ]
        case .oceanic:
            return [
                Color(red: 0.18, green: 0.24, blue: 0.95), // Deep Cobalt
                Color(red: 0.06, green: 0.64, blue: 0.98), // Cerulean
                Color(red: 0.12, green: 0.92, blue: 0.86), // Aqua
                Color(red: 0.62, green: 1.00, blue: 0.90), // Seafoam
            ]
        case .rainbow:
            return [
                Color(hue: 0.00, saturation: 0.88, brightness: 1.0),
                Color(hue: 0.12, saturation: 0.90, brightness: 1.0),
                Color(hue: 0.28, saturation: 0.85, brightness: 0.95),
                Color(hue: 0.50, saturation: 0.88, brightness: 0.98),
                Color(hue: 0.66, saturation: 0.85, brightness: 1.0),
                Color(hue: 0.84, saturation: 0.88, brightness: 1.0),
            ]
        case .adaptive:
            return adaptiveColors
        case .accent:
            return [Color.accentColor.opacity(0.75), Color.accentColor]
        }
    }

    private func sampleColor(t: Double, palette: [Color]) -> Color {
        guard palette.count > 1 else { return palette.first ?? .accentColor }
        let clamped = min(max(t, 0.0), 1.0)
        let scaled = clamped * Double(palette.count - 1)
        let idx = min(Int(scaled), palette.count - 2)
        let frac = scaled - Double(idx)
        return blend(palette[idx], palette[idx + 1], fraction: frac)
    }

    private func blend(_ a: Color, _ b: Color, fraction: Double) -> Color {
        let nsA = NSColor(a).usingColorSpace(.deviceRGB) ?? NSColor.systemBlue
        let nsB = NSColor(b).usingColorSpace(.deviceRGB) ?? NSColor.systemPurple
        let f = CGFloat(min(max(fraction, 0.0), 1.0))
        let r = nsA.redComponent + (nsB.redComponent - nsA.redComponent) * f
        let g = nsA.greenComponent + (nsB.greenComponent - nsA.greenComponent) * f
        let bl = nsA.blueComponent + (nsB.blueComponent - nsA.blueComponent) * f
        return Color(red: Double(r), green: Double(g), blue: Double(bl))
    }

    // MARK: - 1. Classic Bars (Multi-color Cava with Peak Caps)

    private func drawClassicBars(
        context: GraphicsContext,
        size: CGSize,
        levels: [Double],
        peaks: [Double],
        palette: [Color]
    ) {
        let spacing: CGFloat = 3
        let totalSpacing = spacing * CGFloat(max(levels.count - 1, 0))
        let barWidth = max((size.width - totalSpacing) / CGFloat(levels.count), 2)
        let useVerticalVU = (colorTheme == .studioVU || colorTheme == .fire)

        for (index, level) in levels.enumerated() {
            let t = levels.count > 1 ? Double(index) / Double(levels.count - 1) : 0.5
            let barHeight = size.height * CGFloat(level)
            let x = CGFloat(index) * (barWidth + spacing)
            let y = size.height - barHeight
            let rect = CGRect(x: x, y: y, width: barWidth, height: barHeight)
            let path = Path(roundedRect: rect, cornerRadius: barWidth / 2)

            if useVerticalVU {
                context.fill(
                    path,
                    with: .linearGradient(
                        Gradient(colors: palette.reversed()),
                        startPoint: CGPoint(x: x, y: 0),
                        endPoint: CGPoint(x: x, y: size.height)
                    )
                )
            } else {
                let baseColor = sampleColor(t: t, palette: palette)
                let tipColor = blend(baseColor, .white, fraction: 0.28)
                context.fill(
                    path,
                    with: .linearGradient(
                        Gradient(colors: [tipColor, baseColor.opacity(0.92), baseColor.opacity(0.45)]),
                        startPoint: CGPoint(x: x, y: y),
                        endPoint: CGPoint(x: x, y: size.height)
                    )
                )
            }

            // Glowing peak-hold cap
            let peakLevel = peaks[index]
            let peakY = max(0, size.height - size.height * CGFloat(peakLevel) - 2.5)
            let capColor = useVerticalVU
                ? sampleColor(t: peakLevel, palette: palette)
                : blend(sampleColor(t: t, palette: palette), .white, fraction: 0.45)
            context.fill(
                Path(roundedRect: CGRect(x: x, y: peakY, width: barWidth, height: 2.2), cornerRadius: 1.1),
                with: .color(capColor)
            )
        }
    }

    // MARK: - 2. LED Meter (Segmented Hi-Fi Equalizer)

    private func drawLedBlocks(
        context: GraphicsContext,
        size: CGSize,
        levels: [Double],
        peaks: [Double],
        palette: [Color]
    ) {
        let rows = 10
        let colSpacing: CGFloat = 3
        let rowSpacing: CGFloat = 2
        let colW = max((size.width - colSpacing * CGFloat(max(levels.count - 1, 0))) / CGFloat(levels.count), 2)
        let rowH = max((size.height - rowSpacing * CGFloat(rows - 1)) / CGFloat(rows), 2)
        let useVerticalColor = (colorTheme == .studioVU || colorTheme == .fire)

        for (index, level) in levels.enumerated() {
            let colT = levels.count > 1 ? Double(index) / Double(levels.count - 1) : 0.5
            let litRows = Int((level * Double(rows)).rounded())
            let peakRow = min(rows - 1, max(0, Int((peaks[index] * Double(rows)).rounded()) - 1))
            let x = CGFloat(index) * (colW + colSpacing)

            for r in 0..<rows {
                let rowT = Double(r) / Double(max(rows - 1, 1))
                let y = size.height - CGFloat(r + 1) * rowH - CGFloat(r) * rowSpacing
                let rect = CGRect(x: x, y: y, width: colW, height: rowH)
                let segPath = Path(roundedRect: rect, cornerRadius: 1.5)

                if r < litRows {
                    let color = useVerticalColor
                        ? sampleColor(t: rowT, palette: palette)
                        : sampleColor(t: (colT * 0.72 + rowT * 0.28), palette: palette)
                    context.fill(segPath, with: .color(color.opacity(0.95)))
                } else if r == peakRow && peaks[index] > 0.08 {
                    let color = useVerticalColor
                        ? sampleColor(t: rowT, palette: palette)
                        : blend(sampleColor(t: colT, palette: palette), .white, fraction: 0.4)
                    context.fill(segPath, with: .color(color))
                } else {
                    context.fill(segPath, with: .color(Color.white.opacity(0.05)))
                }
            }
        }
    }

    // MARK: - 3. Mirrored Wave

    private func drawMirroredWave(
        context: GraphicsContext,
        size: CGSize,
        levels: [Double],
        palette: [Color]
    ) {
        let spacing: CGFloat = 3
        let barWidth = max((size.width - spacing * CGFloat(max(levels.count - 1, 0))) / CGFloat(levels.count), 2)
        let midY = size.height / 2

        // Subtle horizon line
        context.fill(
            Path(CGRect(x: 0, y: midY - 0.5, width: size.width, height: 1)),
            with: .color(Color.white.opacity(0.10))
        )

        for (index, level) in levels.enumerated() {
            let t = levels.count > 1 ? Double(index) / Double(levels.count - 1) : 0.5
            let halfH = max(2, (size.height * 0.48) * CGFloat(level))
            let x = CGFloat(index) * (barWidth + spacing)
            let base = sampleColor(t: t, palette: palette)
            let bright = blend(base, .white, fraction: 0.25)

            let rect = CGRect(x: x, y: midY - halfH, width: barWidth, height: halfH * 2)
            let path = Path(roundedRect: rect, cornerRadius: barWidth / 2)
            context.fill(
                path,
                with: .linearGradient(
                    Gradient(colors: [base.opacity(0.55), bright, base.opacity(0.55)]),
                    startPoint: CGPoint(x: x, y: midY - halfH),
                    endPoint: CGPoint(x: x, y: midY + halfH)
                )
            )
        }
    }

    // MARK: - 4. Neon Ribbon (Dual Harmonic Smooth Curves)

    private func drawNeonRibbon(
        context: GraphicsContext,
        size: CGSize,
        levels: [Double],
        palette: [Color]
    ) {
        guard levels.count >= 2 else { return }

        let primary = smoothCurvePath(levels: levels, size: size, verticalScale: 0.88, yBias: 0.0, closeToBottom: false)
        let primaryFill = smoothCurvePath(levels: levels, size: size, verticalScale: 0.88, yBias: 0.0, closeToBottom: true)

        // Secondary harmonic curve (reversed & softened)
        let secondaryLevels = levels.reversed().map { $0 * 0.65 }
        let secondary = smoothCurvePath(levels: secondaryLevels, size: size, verticalScale: 0.78, yBias: 4.0, closeToBottom: false)

        let horizGrad = Gradient(colors: palette)

        context.fill(
            primaryFill,
            with: .linearGradient(
                Gradient(colors: palette.map { $0.opacity(0.28) }),
                startPoint: CGPoint(x: 0, y: 0),
                endPoint: CGPoint(x: size.width, y: 0)
            )
        )

        context.stroke(
            secondary,
            with: .linearGradient(
                Gradient(colors: palette.reversed().map { $0.opacity(0.55) }),
                startPoint: CGPoint(x: 0, y: 0),
                endPoint: CGPoint(x: size.width, y: 0)
            ),
            style: StrokeStyle(lineWidth: 1.5, lineCap: .round)
        )

        // Outer neon halo + crisp core stroke
        context.stroke(
            primary,
            with: .linearGradient(
                Gradient(colors: palette.map { $0.opacity(0.35) }),
                startPoint: CGPoint(x: 0, y: 0),
                endPoint: CGPoint(x: size.width, y: 0)
            ),
            style: StrokeStyle(lineWidth: 6, lineCap: .round)
        )
        context.stroke(
            primary,
            with: .linearGradient(
                horizGrad,
                startPoint: CGPoint(x: 0, y: 0),
                endPoint: CGPoint(x: size.width, y: 0)
            ),
            style: StrokeStyle(lineWidth: 2.2, lineCap: .round)
        )
    }

    // MARK: - 5. Ambient Glow (Multi-color Luminous Area)

    private func drawAmbientGlow(
        context: GraphicsContext,
        size: CGSize,
        levels: [Double],
        palette: [Color]
    ) {
        guard levels.count >= 2 else { return }
        let fillPath = smoothCurvePath(levels: levels, size: size, verticalScale: 0.92, yBias: 0, closeToBottom: true)
        let topEdge = smoothCurvePath(levels: levels, size: size, verticalScale: 0.92, yBias: 0, closeToBottom: false)

        context.fill(
            fillPath,
            with: .linearGradient(
                Gradient(colors: palette.map { $0.opacity(0.68) }),
                startPoint: CGPoint(x: 0, y: 0),
                endPoint: CGPoint(x: size.width, y: 0)
            )
        )
        context.stroke(
            topEdge,
            with: .linearGradient(
                Gradient(colors: palette.map { blend($0, .white, fraction: 0.35) }),
                startPoint: CGPoint(x: 0, y: 0),
                endPoint: CGPoint(x: size.width, y: 0)
            ),
            style: StrokeStyle(lineWidth: 2.0, lineCap: .round)
        )
    }

    // MARK: - 6. Arc Burst (180° Horizon Synthwave Equalizer)

    private func drawArcBurst(
        context: GraphicsContext,
        size: CGSize,
        levels: [Double],
        peaks: [Double],
        palette: [Color]
    ) {
        let center = CGPoint(x: size.width / 2, y: size.height - 4)
        let innerR = min(size.width * 0.22, size.height * 0.42)
        let maxBarLen = min(size.height - innerR - 6, size.width * 0.28)
        let count = max(levels.count, 1)

        // Inner glowing arc
        var arc = Path()
        arc.addArc(center: center, radius: innerR - 2, startAngle: .degrees(180), endAngle: .degrees(360), clockwise: false)
        context.stroke(
            arc,
            with: .linearGradient(
                Gradient(colors: palette.map { $0.opacity(0.65) }),
                startPoint: CGPoint(x: center.x - innerR, y: center.y),
                endPoint: CGPoint(x: center.x + innerR, y: center.y)
            ),
            style: StrokeStyle(lineWidth: 1.5, lineCap: .round)
        )

        for (index, level) in levels.enumerated() {
            let t = count > 1 ? Double(index) / Double(count - 1) : 0.5
            let angle = Double.pi + t * Double.pi // 180° -> 360° (left to right upper arc)
            let len = max(3, CGFloat(level) * maxBarLen)
            let p1 = CGPoint(
                x: center.x + cos(angle) * innerR,
                y: center.y + sin(angle) * innerR
            )
            let p2 = CGPoint(
                x: center.x + cos(angle) * (innerR + len),
                y: center.y + sin(angle) * (innerR + len)
            )

            var ray = Path()
            ray.move(to: p1)
            ray.addLine(to: p2)

            let col = sampleColor(t: t, palette: palette)
            context.stroke(ray, with: .color(col.opacity(0.95)), style: StrokeStyle(lineWidth: 3.0, lineCap: .round))

            // Peak dot
            let peakLen = CGFloat(peaks[index]) * maxBarLen + 3
            let dotCenter = CGPoint(
                x: center.x + cos(angle) * (innerR + peakLen),
                y: center.y + sin(angle) * (innerR + peakLen)
            )
            let dotRect = CGRect(x: dotCenter.x - 1.4, y: dotCenter.y - 1.4, width: 2.8, height: 2.8)
            context.fill(Path(ellipseIn: dotRect), with: .color(blend(col, .white, fraction: 0.45)))
        }
    }

    // MARK: - 7. Particle Peaks (Luminous Stems + Floating Orbs)

    private func drawParticlePeaks(
        context: GraphicsContext,
        size: CGSize,
        levels: [Double],
        peaks: [Double],
        palette: [Color]
    ) {
        let count = max(levels.count, 1)
        let step = size.width / CGFloat(count)

        for (index, level) in levels.enumerated() {
            let t = count > 1 ? Double(index) / Double(count - 1) : 0.5
            let cx = step * (CGFloat(index) + 0.5)
            let y = size.height - CGFloat(level) * (size.height - 8) - 4
            let peakY = size.height - CGFloat(peaks[index]) * (size.height - 8) - 4
            let col = sampleColor(t: t, palette: palette)

            // Soft vertical laser trail
            var stem = Path()
            stem.move(to: CGPoint(x: cx, y: size.height))
            stem.addLine(to: CGPoint(x: cx, y: y))
            context.stroke(
                stem,
                with: .linearGradient(
                    Gradient(colors: [col.opacity(0.65), col.opacity(0.06)]),
                    startPoint: CGPoint(x: cx, y: y),
                    endPoint: CGPoint(x: cx, y: size.height)
                ),
                style: StrokeStyle(lineWidth: 2, lineCap: .round)
            )

            // Outer glow + bright orb
            let radius = max(2.2, min(step * 0.34, 4.2))
            let halo = CGRect(x: cx - radius * 1.7, y: y - radius * 1.7, width: radius * 3.4, height: radius * 3.4)
            context.fill(Path(ellipseIn: halo), with: .color(col.opacity(0.28)))

            let orb = CGRect(x: cx - radius, y: y - radius, width: radius * 2, height: radius * 2)
            context.fill(Path(ellipseIn: orb), with: .color(blend(col, .white, fraction: 0.3)))

            // Floating peak sparkle
            if peakY < y - 2 {
                let pRect = CGRect(x: cx - 1.5, y: peakY - 1.5, width: 3, height: 3)
                context.fill(Path(ellipseIn: pRect), with: .color(.white.opacity(0.85)))
            }
        }
    }

    // MARK: - Smooth Bezier Helper

    private func smoothCurvePath(
        levels: [Double],
        size: CGSize,
        verticalScale: CGFloat,
        yBias: CGFloat,
        closeToBottom: Bool
    ) -> Path {
        var path = Path()
        let step = size.width / CGFloat(max(levels.count - 1, 1))
        let points: [CGPoint] = levels.enumerated().map { i, lvl in
            let x = CGFloat(i) * step
            let y = min(size.height - 1, size.height - CGFloat(lvl) * size.height * verticalScale + yBias)
            return CGPoint(x: x, y: max(2, y))
        }

        guard let first = points.first else { return path }
        if closeToBottom {
            path.move(to: CGPoint(x: 0, y: size.height))
            path.addLine(to: first)
        } else {
            path.move(to: first)
        }

        for i in 1..<points.count {
            let prev = points[i - 1]
            let curr = points[i]
            let midX = (prev.x + curr.x) / 2
            path.addCurve(
                to: curr,
                control1: CGPoint(x: midX, y: prev.y),
                control2: CGPoint(x: midX, y: curr.y)
            )
        }

        if closeToBottom {
            path.addLine(to: CGPoint(x: size.width, y: size.height))
            path.closeSubpath()
        }
        return path
    }

    // MARK: - Adaptive Album Art Palette Extraction

    public static func extractPalette(from data: Data?) -> [Color]? {
        guard let data, let nsImage = NSImage(data: data),
              let cgImage = nsImage.cgImage(forProposedRect: nil, context: nil, hints: nil)
        else { return nil }

        let sampleSize = 8
        var pixels = [UInt8](repeating: 0, count: sampleSize * sampleSize * 4)
        guard let ctx = CGContext(
            data: &pixels,
            width: sampleSize,
            height: sampleSize,
            bitsPerComponent: 8,
            bytesPerRow: sampleSize * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        ctx.interpolationQuality = .medium
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: sampleSize, height: sampleSize))

        struct Candidate {
            let hue: CGFloat
            let sat: CGFloat
            let bri: CGFloat
            let score: CGFloat
        }

        var candidates: [Candidate] = []
        for i in stride(from: 0, to: pixels.count, by: 4) {
            let r = CGFloat(pixels[i]) / 255.0
            let g = CGFloat(pixels[i + 1]) / 255.0
            let b = CGFloat(pixels[i + 2]) / 255.0
            let col = NSColor(calibratedRed: r, green: g, blue: b, alpha: 1.0)
            var h: CGFloat = 0, s: CGFloat = 0, v: CGFloat = 0, a: CGFloat = 0
            col.getHue(&h, saturation: &s, brightness: &v, alpha: &a)
            let score = s * 0.7 + v * 0.3
            if v > 0.12 {
                candidates.append(Candidate(hue: h, sat: s, bri: v, score: score))
            }
        }

        guard !candidates.isEmpty else { return nil }
        candidates.sort { $0.score > $1.score }

        var chosen: [Candidate] = []
        for c in candidates {
            let farEnough = chosen.allSatisfy { existing in
                let d = abs(existing.hue - c.hue)
                return min(d, 1.0 - d) > 0.14
            }
            if farEnough {
                chosen.append(c)
                if chosen.count == 3 { break }
            }
        }

        while chosen.count < 3, let first = chosen.first {
            let shiftedHue = (first.hue + CGFloat(chosen.count) * 0.18).truncatingRemainder(dividingBy: 1.0)
            chosen.append(Candidate(hue: shiftedHue, sat: max(first.sat, 0.72), bri: max(first.bri, 0.85), score: 0.5))
        }

        return chosen.map { c in
            Color(
                hue: Double(c.hue),
                saturation: Double(max(c.sat, 0.65)),
                brightness: Double(max(c.bri, 0.82))
            )
        }
    }
}
