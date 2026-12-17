import SwiftUI

/// NavigationLink that zooms from its label into the destination (iOS 18), falling back to a
/// plain push when Reduce Motion is on.
struct ZoomLink<Label: View, Destination: View>: View {
    let id: AnyHashable
    let namespace: Namespace.ID
    @ViewBuilder var destination: () -> Destination
    @ViewBuilder var label: () -> Label

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        NavigationLink {
            if reduceMotion {
                destination()
            } else {
                destination().navigationTransition(.zoom(sourceID: id, in: namespace))
            }
        } label: {
            if reduceMotion {
                label()
            } else {
                label().matchedTransitionSource(id: id, in: namespace)
            }
        }
    }
}

/// Person row with the relationship-warmth ring around the avatar.
struct WarmPersonRow: View {
    @ObservedObject var person: Person
    var detail: String? = nil

    var body: some View {
        HStack(spacing: 12) {
            WarmthAvatar(person: person, size: 46)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(person.displayName).font(.body.weight(.medium)).lineLimit(1)
                    if person.isFavorite {
                        Image(systemName: "star.fill").font(.caption2).foregroundStyle(.yellow)
                            .accessibilityLabel("Favorite")
                    }
                }
                let line = detail ?? person.subtitle
                if !line.isEmpty {
                    Text(line).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// Soft animated mesh tinted with a colour, used behind group headers.
struct TintedMeshBackground: View {
    let color: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 20, paused: reduceMotion)) { ctx in
            let t = reduceMotion ? 0 : ctx.date.timeIntervalSinceReferenceDate
            let wobble = Float(sin(t * 0.35)) * 0.08
            let wobble2 = Float(cos(t * 0.27)) * 0.08
            MeshGradient(
                width: 3, height: 3,
                points: [
                    [0, 0], [0.5, 0], [1, 0],
                    [0, 0.5], [0.5 + wobble, 0.5 + wobble2], [1, 0.5],
                    [0, 1], [0.5, 1], [1, 1],
                ],
                colors: [
                    color.opacity(0.55), color.opacity(0.35), Color.accentColor.opacity(0.25),
                    color.opacity(0.25), color.opacity(0.45), color.opacity(0.2),
                    Color(.systemGroupedBackground), color.opacity(0.12), Color(.systemGroupedBackground),
                ])
        }
        .opacity(scheme == .dark ? 0.85 : 1)
        .accessibilityHidden(true)
    }
}
