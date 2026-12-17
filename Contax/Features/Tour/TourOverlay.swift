import SwiftUI

/// Dims the app with a spotlight around the current stop and shows a glass coach card.
/// Installed once at the root; frames come from `TourAnchorRegistry` (window coordinates).
struct TourOverlay: View {
    @State private var tour = TourController.shared
    @State private var registry = TourAnchorRegistry.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geo in
            if tour.isActive, let step = tour.current {
                let bounds = CGRect(origin: .zero, size: geo.size)
                let target = registry.frames[step.stop].flatMap { r -> CGRect? in
                    guard r.width > 1, r.height > 1, bounds.intersects(r) else { return nil }
                    return r.insetBy(dx: -10, dy: -8).intersection(bounds.insetBy(dx: 4, dy: 4))
                }
                ZStack(alignment: .top) {
                    SpotlightShape(hole: target)
                        .fill(Color.black.opacity(0.58), style: FillStyle(eoFill: true))
                        .contentShape(Rectangle())
                        .onTapGesture { } // Swallow taps on the dimmed app while the tour runs.
                    if let target {
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .stroke(Color.white.opacity(0.9), lineWidth: 2)
                            .frame(width: target.width, height: target.height)
                            .position(x: target.midX, y: target.midY)
                            .allowsHitTesting(false)
                    }
                    coachLayout(step: step, target: target, size: geo.size)
                }
                .animation(reduceMotion ? nil : .spring(duration: 0.45, bounce: 0.15), value: tour.index)
                .animation(reduceMotion ? nil : .spring(duration: 0.45, bounce: 0.15), value: target)
                .transition(.opacity)
            }
        }
        .ignoresSafeArea()
        // Idle, the overlay is a full-screen GeometryReader above the tab view and its glass toolbars:
        // make sure it can never take a touch unless the tour is actually running.
        .allowsHitTesting(tour.isActive)
        .accessibilityHidden(!tour.isActive)
        .animation(.easeInOut(duration: 0.25), value: tour.isActive)
    }

    @ViewBuilder
    private func coachLayout(step: TourController.Step, target: CGRect?, size: CGSize) -> some View {
        let width = min(size.width - 32, 420)
        VStack(spacing: 0) {
            if let target {
                if target.midY < size.height * 0.55 {
                    Color.clear.frame(height: min(target.maxY + 14, size.height - 260))
                    card(step: step).frame(width: width)
                    Spacer(minLength: 0)
                } else {
                    Spacer(minLength: 0)
                    card(step: step).frame(width: width)
                    Color.clear.frame(height: max(size.height - target.minY + 14, 60))
                }
            } else {
                Spacer()
                card(step: step).frame(width: width)
                Spacer()
            }
        }
        .frame(width: size.width, height: size.height)
    }

    private func card(step: TourController.Step) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("\(tour.index + 1) of \(tour.steps.count)").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Spacer()
                Button("Skip tour") { tour.finish() }.font(.caption.weight(.semibold))
            }
            Text(step.title).font(.title3.weight(.bold))
            Text(step.message).font(.body).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 6) {
                ForEach(tour.steps.indices, id: \.self) { i in
                    Capsule()
                        .fill(i == tour.index ? Color.accentColor : Color.secondary.opacity(0.3))
                        .frame(width: i == tour.index ? 18 : 6, height: 6)
                }
                Spacer()
                if tour.index > 0 {
                    Button { tour.back() } label: { Image(systemName: "chevron.left").frame(width: 30, height: 30) }
                        .glassButtonStyle()
                        .accessibilityLabel("Previous")
                }
                Button(tour.isLast ? "Done" : "Next") { tour.next() }
                    .prominentButtonStyle()
                    .font(.subheadline.weight(.semibold))
            }
        }
        .padding(18)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .shadow(color: .black.opacity(0.25), radius: 24, y: 10)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
        .sensoryFeedback(.selection, trigger: tour.index)
    }
}

/// Full-screen rectangle with a rounded hole (filled with the even-odd rule).
private struct SpotlightShape: Shape {
    var hole: CGRect?

    func path(in rect: CGRect) -> Path {
        var p = Path(rect)
        if let hole { p.addRoundedRect(in: hole, cornerSize: CGSize(width: 18, height: 18), style: .continuous) }
        return p
    }
}
