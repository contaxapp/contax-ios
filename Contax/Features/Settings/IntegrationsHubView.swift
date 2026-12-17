import SwiftUI

/// Every connection at a glance: a grid of tiles with live status. Simple ones toggle in place;
/// the rest open a focused setup sheet.
struct IntegrationsHubView: View {
    @State private var setup = SetupCenter.shared
    @State private var open: IntegrationKind?
    @Environment(\.managedObjectContext) private var ctx

    private let columns = [GridItem(.adaptive(minimum: 158), spacing: 12)]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if !setup.attention.isEmpty {
                    NeedsAttentionBanner()
                }
                Text("Tap a tile to set it up or change it.")
                    .font(.subheadline).foregroundStyle(.secondary)
                LazyVGrid(columns: columns, spacing: 12) {
                    ForEach(IntegrationKind.allCases) { kind in
                        IntegrationTile(kind: kind, status: setup.status(kind), quickToggle: quickToggle(for: kind)) {
                            open = kind
                        }
                    }
                }
                NavigationLink { ImportHistoryView() } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "clock.arrow.circlepath")
                            .font(.system(size: 17, weight: .semibold)).foregroundStyle(.white)
                            .frame(width: 38, height: 38)
                            .background(Color.teal.gradient, in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Import past history").font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                            Text("Calendar (2 years), WhatsApp chats, iCloud Mail").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                    }
                    .card(padding: 14)
                }
                .buttonStyle(.plain)
                .padding(.top, 8)
                MacCompanionCard()
                ConnectedAccountsSection()
                    .padding(.top, 8)
            }
            .padding(16)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("Connected apps")
        .refreshable { await setup.refresh() }
        .task { await setup.refresh() }
        .sheet(item: $open, onDismiss: { Task { await setup.refresh() } }) { SetupSheet(kind: $0) }
    }

    /// One-tap on/off for integrations that don't need a permission or explanation.
    private func quickToggle(for kind: IntegrationKind) -> Binding<Bool>? {
        switch kind {
        case .backup:
            Binding(get: { ICloudBackup.isEnabled }, set: { ICloudBackup.isEnabled = $0; Task { await setup.refresh() } })
        case .liveActivities:
            Binding(get: { LiveActivityController.meetingBriefsEnabled }, set: { on in
                LiveActivityController.meetingBriefsEnabled = on
                if !on { LiveActivityController.endMeetingBrief() } else { LiveActivityController.refreshMeetingBrief(in: ctx) }
                Task { await setup.refresh() }
            })
        default:
            nil
        }
    }
}

private struct IntegrationTile: View {
    let kind: IntegrationKind
    let status: IntegrationStatus
    let quickToggle: Binding<Bool>?
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top) {
                    Image(systemName: kind.symbol)
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 38, height: 38)
                        .background(kind.tint.gradient, in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
                    Spacer()
                    if let quickToggle, !status.isUnavailable, status != .locked {
                        Toggle("", isOn: quickToggle).labelsHidden().accessibilityLabel("\(kind.title) on or off")
                    }
                }
                Text(kind.title).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                    .lineLimit(2).minimumScaleFactor(0.85).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 5) {
                    Image(systemName: status.symbol)
                    Text(status.label).lineLimit(1)
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(status.color)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
            .opacity(status.isUnavailable ? 0.65 : 1)
            .overlay {
                if status.needsAttention {
                    RoundedRectangle(cornerRadius: Radius.card, style: .continuous).strokeBorder(.orange.opacity(0.6), lineWidth: 1.5)
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(kind.title), \(status.label)")
        .accessibilityHint("Opens setup")
    }
}
