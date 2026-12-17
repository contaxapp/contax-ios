import SwiftUI
import UniformTypeIdentifiers

/// Re-export instructions plus a file importer; the import upserts by day so only new days are added.
struct WhatsAppRefreshSheet: View {
    var personName: String?
    @Environment(\.dismiss) private var dismiss
    @State private var picking = false
    @State private var picked: URL?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text(WhatsAppRefresh.explainer).font(.subheadline).foregroundStyle(.secondary)
                }
                Section("Export again") {
                    step(1, "In WhatsApp, open \(personName.map { "your chat with \($0)" } ?? "the chat") and tap the name at the top")
                    step(2, "Tap Export Chat → Without Media")
                    step(3, "Choose Contax in the share sheet, or save to Files and import it here")
                    Button { picking = true } label: { Label("Import the new export…", systemImage: "square.and.arrow.down") }
                }
                Section {
                    Text("Only new days are added and existing days get fresh counts. Nothing is duplicated.")
                        .font(.footnote).foregroundStyle(.secondary)
                    HistoryPrivacyNote(compact: true)
                }
            }
            .navigationTitle("Refresh WhatsApp history")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .fileImporter(isPresented: $picking, allowedContentTypes: [.plainText, .text, .zip, .data]) { r in
                if case .success(let url) = r { picked = url }
            }
            .sheet(item: Binding(get: { picked.map(Picked.init) }, set: { picked = $0?.url })) { WhatsAppImportSheet(source: .file($0.url)) }
        }
    }

    private struct Picked: Identifiable { let url: URL; var id: String { url.absoluteString } }

    private func step(_ n: Int, _ text: String) -> some View {
        HStack(alignment: .top, spacing: Spacing.s) {
            Text("\(n)").font(.caption.weight(.bold)).foregroundStyle(.white)
                .frame(width: 22, height: 22).background(Color.green, in: Circle())
            Text(text).font(.subheadline)
        }
    }
}

/// Person screen: a quiet row for Core/Circle people whose imported chat is getting old.
struct WhatsAppRefreshPrompt: View {
    @ObservedObject var person: Person
    @State private var open = false

    var body: some View {
        if WhatsAppRefresh.shouldNudge(person, all: [person]) {
            Button { open = true } label: {
                HStack(spacing: Spacing.s) {
                    Image(systemName: ConnectorSource.whatsapp.symbol).foregroundStyle(.green)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Refresh WhatsApp history").font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                        Text(lastImportText).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                }
                .card(padding: Spacing.s)
            }
            .buttonStyle(.plain)
            .sheet(isPresented: $open) { WhatsAppRefreshSheet(personName: person.firstName) }
        }
    }

    private var lastImportText: String {
        let when = WhatsAppRefresh.lastImport(person)?.formatted(.relative(presentation: .named)) ?? "a while ago"
        return "Last exported \(when). WhatsApp can't sync live on iPhone."
    }
}

/// For You: at most once every ~30 days.
struct WhatsAppRefreshCard: View {
    let people: [Person]
    @State private var open = false

    var body: some View {
        let stale = WhatsAppRefresh.stale(people)
        Button { open = true } label: {
            HStack(spacing: Spacing.s) {
                Image(systemName: ConnectorSource.whatsapp.symbol).font(.title2).foregroundStyle(.green)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Refresh WhatsApp history").font(.headline).foregroundStyle(.primary)
                    Text("Your chats with \(ListFormatter.localizedString(byJoining: stale.prefix(3).map(\.firstName)))\(stale.count > 3 ? " and others" : "") were exported over a month ago. WhatsApp can't sync live on iPhone: export again, or let the Mac companion keep it updated.")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .card()
        }
        .buttonStyle(.plain)
        .onAppear { WhatsAppRefresh.markOffered() }
        .sheet(isPresented: $open) { WhatsAppRefreshSheet(personName: stale.count == 1 ? stale.first?.firstName : nil) }
    }
}
