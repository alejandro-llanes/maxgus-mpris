import SwiftUI

/// Cava-style audio spectrum visualizer rendered via SwiftUI `Canvas` with multiple presets
/// and smooth peak-hold caps.
public struct SpectrumCanvasView: View {
    public var bands: [Double]
    public var preset: VisualizerPreset
    public var accentColor: Color

    @State private var peaks: [Double] = []

    public init(
        bands: [Double],
        preset: VisualizerPreset = .bars,
        accentColor: Color = .accentColor
    ) {
        self.bands = bands
        self.preset = preset
        self.accentColor = accentColor
    }

    public var body: some View {
        Group {
            if preset != .off {
                Canvas { context, size in
                    guard !bands.isEmpty else { return }
                    switch preset {
                    case .bars:
                        drawClassicBars(context: context, size: size)
                    case .mirrored:
                        drawMirroredWave(context: context, size: size)
                    case .glow:
                        drawAmbientGlow(context: context, size: size)
                    case .off:
                        break
                    }
                }
                .frame(height: 40)
                .onChange(of: bands) { _, newBands in
                    updatePeaks(for: newBands)
                }
                .accessibilityLabel("Audio Spectrum Visualizer")
            }
        }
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
            return max(level, oldPeak - 0.035)
        }
    }

    private func drawClassicBars(context: GraphicsContext, size: CGSize) {
        let spacing: CGFloat = 3
        let totalSpacing = spacing * CGFloat(max(bands.count - 1, 0))
        let barWidth = max((size.width - totalSpacing) / CGFloat(bands.count), 2)

        let gradient = Gradient(colors: [
            accentColor.opacity(0.95),
            accentColor.opacity(0.65),
            accentColor.opacity(0.35),
        ])

        for (index, rawLevel) in bands.enumerated() {
            let level = min(max(rawLevel, 0.04), 1.0)
            let barHeight = size.height * CGFloat(level)
            let x = CGFloat(index) * (barWidth + spacing)
            let y = size.height - barHeight
            let rect = CGRect(x: x, y: y, width: barWidth, height: barHeight)
            let path = Path(roundedRect: rect, cornerRadius: barWidth / 2)

            context.fill(
                path,
                with: .linearGradient(
                    gradient,
                    startPoint: CGPoint(x: x, y: 0),
                    endPoint: CGPoint(x: x, y: size.height)
                )
            )

            // Peak-hold cap
            if index < peaks.count {
                let peakLevel = min(max(peaks[index], 0.06), 1.0)
                let peakY = max(0, size.height - size.height * CGFloat(peakLevel) - 2)
                let capRect = CGRect(x: x, y: peakY, width: barWidth, height: 2)
                context.fill(
                    Path(roundedRect: capRect, cornerRadius: 1),
                    with: .color(accentColor)
                )
            }
        }
    }

    private func drawMirroredWave(context: GraphicsContext, size: CGSize) {
        let spacing: CGFloat = 3
        let totalSpacing = spacing * CGFloat(max(bands.count - 1, 0))
        let barWidth = max((size.width - totalSpacing) / CGFloat(bands.count), 2)
        let midY = size.height / 2

        for (index, rawLevel) in bands.enumerated() {
            let level = min(max(rawLevel, 0.06), 1.0)
            let halfHeight = (size.height * 0.48) * CGFloat(level)
            let x = CGFloat(index) * (barWidth + spacing)
            let rect = CGRect(x: x, y: midY - halfHeight, width: barWidth, height: halfHeight * 2)
            context.fill(
                Path(roundedRect: rect, cornerRadius: barWidth / 2),
                with: .color(accentColor.opacity(0.85))
            )
        }
    }

    private func drawAmbientGlow(context: GraphicsContext, size: CGSize) {
        guard bands.count >= 2 else { return }
        var path = Path()
        let step = size.width / CGFloat(bands.count - 1)
        path.move(to: CGPoint(x: 0, y: size.height))

        for (i, raw) in bands.enumerated() {
            let level = min(max(raw, 0.04), 1.0)
            let pt = CGPoint(x: CGFloat(i) * step, y: size.height * (1.0 - CGFloat(level)))
            if i == 0 {
                path.addLine(to: pt)
            } else {
                let prevX = CGFloat(i - 1) * step
                let prevLevel = min(max(bands[i - 1], 0.04), 1.0)
                let prevPt = CGPoint(x: prevX, y: size.height * (1.0 - CGFloat(prevLevel)))
                let midX = (prevPt.x + pt.x) / 2
                path.addCurve(
                    to: pt,
                    control1: CGPoint(x: midX, y: prevPt.y),
                    control2: CGPoint(x: midX, y: pt.y)
                )
            }
        }
        path.addLine(to: CGPoint(x: size.width, y: size.height))
        path.closeSubpath()

        context.fill(
            path,
            with: .linearGradient(
                Gradient(colors: [accentColor.opacity(0.65), accentColor.opacity(0.08)]),
                startPoint: CGPoint(x: 0, y: 0),
                endPoint: CGPoint(x: 0, y: size.height)
            )
        )
    }
}
