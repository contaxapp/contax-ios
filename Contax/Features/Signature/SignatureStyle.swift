import SwiftUI

/// Shared visual language for the signature experiences.
enum SignatureStyle {
    /// Soft animated-feeling mesh background (iOS 18 MeshGradient).
    static func mesh(_ colors: [Color]) -> some View {
        let c = colors.count >= 3 ? colors : [.teal, .indigo, .purple]
        return MeshGradient(
            width: 3, height: 3,
            points: [
                [0, 0], [0.5, 0], [1, 0],
                [0, 0.5], [0.55, 0.45], [1, 0.5],
                [0, 1], [0.5, 1], [1, 1],
            ],
            colors: [
                c[0], c[1], c[2 % c.count],
                c[1], c[2 % c.count], c[0],
                c[2 % c.count], c[0], c[1],
            ])
    }
}

/// Backdrop for Orbit: deep in dark mode, airy in light mode.
struct OrbitBackdrop: View {
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        Group {
            if scheme == .dark {
                SignatureStyle.mesh([Color(red: 0.03, green: 0.05, blue: 0.12), Color(red: 0.07, green: 0.10, blue: 0.22), Color(red: 0.02, green: 0.12, blue: 0.16)])
            } else {
                SignatureStyle.mesh([Color(red: 0.93, green: 0.96, blue: 1.0), Color(red: 0.97, green: 0.94, blue: 1.0), Color(red: 0.92, green: 0.99, blue: 0.97)])
            }
        }
        .ignoresSafeArea()
    }
}

/// Placeholder shimmer for async content.
struct Shimmer: ViewModifier {
    @State private var phase: CGFloat = -1
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func body(content: Content) -> some View {
        content
            .overlay {
                if !reduceMotion {
                    GeometryReader { geo in
                        LinearGradient(colors: [.clear, .white.opacity(0.45), .clear], startPoint: .leading, endPoint: .trailing)
                            .frame(width: geo.size.width * 0.6)
                            .offset(x: phase * geo.size.width * 1.4)
                    }
                    .mask(content)
                }
            }
            .onAppear {
                withAnimation(.linear(duration: 1.3).repeatForever(autoreverses: false)) { phase = 1 }
            }
    }
}

extension View {
    func shimmering() -> some View { modifier(Shimmer()) }
}

/// Rounded "skeleton" line.
struct SkeletonLine: View {
    var width: CGFloat? = nil
    var body: some View {
        Capsule().fill(Color.secondary.opacity(0.18)).frame(width: width, height: 12)
    }
}
