import SwiftUI

/// For You: "Get the most out of Contax" — a short, dismissible checklist. Each item opens a
/// focused setup sheet. Disappears when everything's done or dismissed.
struct SetupChecklistCard: View {
    @State private var setup = SetupCenter.shared
    @State private var open: IntegrationKind?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if !setup.checklistDismissed, !setup.checklistComplete, setup.lastRefresh != nil {
                card
                    .transition(.asymmetric(insertion: .opacity, removal: .scale(scale: 0.95).combined(with: .opacity)))
            }
        }
        .animation(reduceMotion ? nil : .spring(duration: 0.4), value: setup.checklistComplete)
        .task { await setup.refresh() }
        .sheet(item: $open, onDismiss: { Task { await setup.refresh() } }) { SetupSheet(kind: $0) }
    }

    private var card: some View {
        let (done, total) = setup.checklistProgress
        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 14) {
                ZStack {
                    Circle().stroke(Color(.tertiarySystemFill), lineWidth: 5)
                    Circle().trim(from: 0, to: CGFloat(done) / CGFloat(max(total, 1)))
                        .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 5, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                    Text("\(done)/\(total)").font(.caption.weight(.bold)).monospacedDigit().contentTransition(.numericText())
                }
                .frame(width: 48, height: 48)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Get the most out of Contax").font(.headline)
                    Text("A few quick things, each takes a moment.").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Menu {
                    Button("Hide checklist", systemImage: "eye.slash") { setup.checklistDismissed = true }
                } label: {
                    Image(systemName: "ellipsis").frame(width: 32, height: 32).glassCircle()
                }
                .accessibilityLabel("Checklist options")
            }
            VStack(spacing: 0) {
                let items = IntegrationKind.checklist
                ForEach(Array(items.enumerated()), id: \.element) { idx, kind in
                    ChecklistRow(kind: kind, status: setup.status(kind)) { open = kind }
                    if idx < items.count - 1 { Divider().padding(.leading, 44) }
                }
            }
        }
        .card(padding: 16)
    }
}

private struct ChecklistRow: View {
    let kind: IntegrationKind
    let status: IntegrationStatus
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: status.isOn ? "checkmark.circle.fill" : kind.symbol)
                    .font(.system(size: status.isOn ? 22 : 14, weight: .semibold))
                    .foregroundStyle(status.isOn ? Color.green : Color.white)
                    .frame(width: 30, height: 30)
                    .background {
                        if !status.isOn { RoundedRectangle(cornerRadius: 8, style: .continuous).fill(kind.tint.gradient) }
                    }
                    .contentTransition(.symbolEffect(.replace))
                Text(kind.checklistTitle)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(status.isOn ? .secondary : .primary)
                    .strikethrough(status.isOn, color: .secondary)
                Spacer()
                if status.needsAttention {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                } else if !status.isOn {
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                }
            }
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .animation(reduceMotion ? nil : .spring(duration: 0.35), value: status.isOn)
        .accessibilityLabel("\(kind.checklistTitle), \(status.label)")
    }
}

/// For You: a gentle banner when something the user turned on stopped working.
struct NeedsAttentionBanner: View {
    @State private var setup = SetupCenter.shared
    @State private var open: IntegrationKind?

    var body: some View {
        Group {
            if let (kind, message) = setup.attention.first {
                Button { open = kind } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.title3)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(message).font(.subheadline.weight(.semibold)).foregroundStyle(.primary).multilineTextAlignment(.leading)
                            if setup.attention.count > 1 {
                                Text("+\(setup.attention.count - 1) more in Integrations").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        Text("Fix").font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 14).padding(.vertical, 6)
                            .glassCapsule(tint: .orange)
                    }
                    .padding(14)
                    .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                }
                .buttonStyle(.plain)
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .task { await setup.refresh() }
        .sheet(item: $open, onDismiss: { Task { await setup.refresh() } }) { SetupSheet(kind: $0) }
    }
}
