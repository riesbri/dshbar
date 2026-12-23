import AppKit
import SwiftUI

/// Glass styling for popover content.
///
/// The popover window already supplies the system material (Liquid Glass on macOS 26 and later,
/// vibrancy before that). Content therefore uses translucent fills and lit edges on top of it
/// instead of stacking a second blur or glass layer, which costs legibility and GPU time. Under
/// Reduce Transparency surfaces become opaque; under Increase Contrast edges become solid.
enum GlassMetrics {
    static let cardRadius: CGFloat = 12
    static let controlRadius: CGFloat = 8
}

/// Rounded translucent surface with a highlight that fades from the top edge down.
struct GlassSurface: View {
    var cornerRadius: CGFloat = GlassMetrics.cardRadius
    /// Extra foreground tint, used by controls for hover, pressed and open states.
    var highlight: Double = 0

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
    }

    private var fill: Color {
        if reduceTransparency { return Color(nsColor: .controlBackgroundColor) }
        return Color.white.opacity(colorScheme == .dark ? 0.07 : 0.42)
    }

    private var edge: AnyShapeStyle {
        if contrast == .increased { return AnyShapeStyle(Color.primary.opacity(0.55)) }
        if reduceTransparency { return AnyShapeStyle(Color(nsColor: .separatorColor)) }
        let top = colorScheme == .dark ? 0.26 : 0.95
        let bottom = colorScheme == .dark ? 0.06 : 0.35
        return AnyShapeStyle(LinearGradient(colors: [.white.opacity(top), .white.opacity(bottom)],
                                            startPoint: .top, endPoint: .bottom))
    }

    var body: some View {
        shape
            .fill(fill)
            .overlay(shape.fill(Color.primary.opacity(highlight)))
            .overlay(shape.strokeBorder(edge, lineWidth: contrast == .increased ? 1 : 0.75))
            .overlay {
                // A white edge disappears on a light popover; a faint outer line keeps the shape.
                if colorScheme == .light, contrast != .increased, !reduceTransparency {
                    shape.stroke(Color.black.opacity(0.08), lineWidth: 0.5)
                }
            }
            .accessibilityHidden(true)
    }
}

/// Soft wash of the current state color behind the popover header. Decorative only: the state
/// is always written out next to its symbol.
struct GlassStateWash: View {
    let color: NSColor?

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        if let color, !reduceTransparency, contrast != .increased {
            RadialGradient(colors: [Color(nsColor: color).opacity(colorScheme == .dark ? 0.24 : 0.20),
                                    .clear],
                           center: .topLeading, startRadius: 0, endRadius: 260)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

/// Capsule gauge used for context. The percentage is always printed beside it.
struct GlassGauge: View {
    /// Fraction in `0...1`; values outside are clamped.
    let fraction: Double
    let color: Color

    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        GeometryReader { proxy in
            let clamped = min(max(fraction, 0), 1)
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(contrast == .increased ? 0.30 : 0.12))
                if clamped > 0 {
                    Capsule()
                        .fill(LinearGradient(colors: [color.opacity(0.75), color],
                                             startPoint: .leading, endPoint: .trailing))
                        .frame(width: max(proxy.size.height, proxy.size.width * clamped))
                }
            }
        }
        .frame(height: 6)
        .accessibilityHidden(true)
    }
}

extension View {
    /// Groups related popover content on one glass surface.
    func glassCard() -> some View {
        padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(GlassSurface())
    }
}
