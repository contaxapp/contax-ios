import CoreData
import SwiftUI

/// The short "your data is safe" note shown wherever history is imported.
/// Honest about storage: Contax keeps imports in the user's private CloudKit database, which Apple
/// encrypts in transit and at rest, and end-to-end only when Advanced Data Protection is on.
struct HistoryPrivacyNote: View {
    /// Sources this screen imports from; each gets a "Delete imported history" action when it has data.
    var sources: [ConnectorSource] = []
    var compact = false

    @Environment(\.managedObjectContext) private var ctx
    @State private var confirm: ConnectorSource?
    @State private var deletedMessage: String?
    @State private var tick = 0

    static let lines: [(String, String)] = [
        ("iphone", "Stays on your iPhone and your private iCloud, encrypted by Apple in transit and at rest (end-to-end with Advanced Data Protection)."),
        ("eye.slash", "Only who, when and how often — never message text."),
        ("server.rack", "No Contax servers, nobody else can see it."),
        ("trash", "Delete imported history anytime."),
    ]

    var body: some View {
        let _ = tick
        VStack(alignment: .leading, spacing: Spacing.xs) {
            Label("Your history stays private", systemImage: "lock.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.green)
            if !compact {
                ForEach(Self.lines, id: \.1) { symbol, text in
                    Label { Text(text) } icon: { Image(systemName: symbol).foregroundStyle(.secondary) }
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else {
                Text(Self.lines.map(\.1).joined(separator: " "))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if CloudAI.isAvailable {
                Text("Cloud suggestions are on: they never include imported titles or chats, only a short redacted summary.")
                    .font(.caption2).foregroundStyle(.tertiary)
            }
            ForEach(sources.filter { InteractionImporter.importedCount(from: $0, in: ctx) > 0 }) { source in
                Button(role: .destructive) { confirm = source } label: {
                    Label("Delete imported \(Self.noun(source)) history", systemImage: "trash")
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(.borderless)
            }
            if let deletedMessage { Text(deletedMessage).font(.caption).foregroundStyle(.secondary) }
        }
        .accessibilityElement(children: .contain)
        .confirmationDialog(confirm.map { "Delete imported \(Self.noun($0)) history?" } ?? "",
                            isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } }), titleVisibility: .visible) {
            if let source = confirm {
                Button("Delete \(InteractionImporter.importedCount(from: source, in: ctx)) touchpoints", role: .destructive) { delete(source) }
            }
        } message: {
            Text(confirm == .imap ? "This also disconnects iCloud Mail. It can't be undone, but you can import again." : "It can't be undone, but you can import again.")
        }
    }

    static func noun(_ s: ConnectorSource) -> String {
        switch s {
        case .calendar: "calendar"
        case .whatsapp: "WhatsApp"
        case .imap: "mail"
        case .estimate: "estimate"
        default: s.title
        }
    }

    private func delete(_ source: ConnectorSource) {
        let n = InteractionImporter.deleteImported(from: source, in: ctx)
        if source == .imap { IMAPConnector.disconnect() }
        HistoryBackfillSummary.reset()
        deletedMessage = "Deleted \(n) touchpoints."
        confirm = nil
        tick += 1
    }
}
