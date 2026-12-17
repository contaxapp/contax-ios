import SwiftUI

// Liquid Glass on iOS 26, system materials on iOS 18–25.
// Guideline: glass is for the floating control layer (buttons, bars, chips over content);
// content itself sits on grouped backgrounds.

extension View {
    /// Floating glass surface for controls.
    @ViewBuilder
    func glassSurface<S: Shape>(in shape: S, interactive: Bool = false, tint: Color? = nil) -> some View {
        if #available(iOS 26.0, *) {
            // A light tint keeps tinted glass readable when its content uses the same colour.
            let glass: Glass = tint.map { Glass.regular.tint($0.opacity(0.3)) } ?? .regular
            self.glassEffect(interactive ? glass.interactive() : glass, in: shape)
        } else {
            self.background {
                ZStack {
                    shape.fill(.ultraThinMaterial)
                    if let tint { shape.fill(tint.opacity(0.18)) }
                    shape.stroke(Color.white.opacity(0.18), lineWidth: 0.5)
                }
            }
        }
    }

    func glassCapsule(interactive: Bool = true, tint: Color? = nil) -> some View {
        glassSurface(in: Capsule(), interactive: interactive, tint: tint)
    }

    func glassCircle(interactive: Bool = true, tint: Color? = nil) -> some View {
        glassSurface(in: Circle(), interactive: interactive, tint: tint)
    }

    /// Content card on grouped backgrounds.
    func card(padding: CGFloat = Spacing.m, radius: CGFloat = Radius.card) -> some View {
        self.padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: radius, style: .continuous))
    }

    @ViewBuilder
    func prominentButtonStyle() -> some View {
        if #available(iOS 26.0, *) {
            self.buttonStyle(.glassProminent)
        } else {
            self.buttonStyle(.borderedProminent)
        }
    }

    @ViewBuilder
    func glassButtonStyle() -> some View {
        if #available(iOS 26.0, *) {
            self.buttonStyle(.glass)
        } else {
            self.buttonStyle(.bordered)
        }
    }
}

/// Groups glass shapes so they blend/morph together on iOS 26.
struct GlassGroup<Content: View>: View {
    var spacing: CGFloat = 12
    @ViewBuilder var content: Content

    var body: some View {
        if #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) { content }
        } else {
            content
        }
    }
}

extension View {
    /// Keeps scrolled content from colliding with the inline navigation title.
    /// iOS 26: the soft (blended) scroll-edge effect, so the bar fades into the content instead of
    /// showing a separate band; iOS 18: the bar stays transparent at rest and only frosts once content scrolls under it.
    @ViewBuilder
    func clearTopEdge() -> some View {
        if #available(iOS 26.0, *) {
            self.scrollEdgeEffectStyle(.soft, for: .top)
        } else {
            self.toolbarBackground(.automatic, for: .navigationBar)
        }
    }
}
