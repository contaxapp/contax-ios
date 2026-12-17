import CoreData
import SwiftUI

/// What the iPhone knows about Contax for Mac (the menu bar companion that reads Messages,
/// call history and WhatsApp for Mac and syncs touchpoints here through iCloud).
enum MacCompanionInfo {
    /// The same one-line promise the Mac app shows.
    static let promise = "Private · syncs only to your iCloud"
    /// Where people download the Mac app (Developer ID build, outside the Mac App Store).
    static let downloadURL = URL(string: "https://contax.app/mac")!
    /// Written by the Mac companion to the shared iCloud key-value store after each scan that reached iCloud.
    static let lastSyncKey = "macCompanion.lastSync"
    /// A Mac counts as "active" when it synced within this window.
    static let activeWindow: TimeInterval = 3 * 86_400

    /// The newest of: the Mac's own iCloud marker, and the newest Mac-sourced interaction that's arrived.
    @MainActor
    static func lastSeen(in ctx: NSManagedObjectContext, kvs: NSUbiquitousKeyValueStore = .default) -> Date? {
        let marker = kvs.object(forKey: lastSyncKey) as? Date
        let req = NSFetchRequest<Interaction>(entityName: "Interaction")
        req.predicate = NSPredicate(format: "source IN %@", ConnectorSource.mac.map(\.rawValue))
        req.sortDescriptors = [NSSortDescriptor(key: "date", ascending: false)]
        req.fetchLimit = 1
        let newest = (try? ctx.fetch(req))?.first?.date
        return [marker, newest].compactMap { $0 }.max()
    }

    @MainActor
    static func importedCount(in ctx: NSManagedObjectContext) -> Int {
        ConnectorSource.mac.reduce(0) { $0 + InteractionImporter.importedCount(from: $1, in: ctx) }
    }
}

/// Card in Connected apps that opens the Mac companion page.
struct MacCompanionCard: View {
    @Environment(\.managedObjectContext) private var ctx

    var body: some View {
        let last = MacCompanionInfo.lastSeen(in: ctx)
        let active = last.map { Date.now.timeIntervalSince($0) < MacCompanionInfo.activeWindow } ?? false
        NavigationLink { MacCompanionView() } label: {
            HStack(spacing: 12) {
                Image(systemName: "laptopcomputer")
                    .font(.system(size: 17, weight: .semibold)).foregroundStyle(.white)
                    .frame(width: 38, height: 38)
                    .background(Color.teal.gradient, in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text("Mac companion").font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                    Text(active ? "Syncing · last \(last!.formatted(.relative(presentation: .named)))" : "Messages, calls and WhatsApp from your Mac")
                        .font(.caption).foregroundStyle(active ? .green : .secondary)
                    Label(MacCompanionInfo.promise, systemImage: "lock.fill").font(.caption2).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .card(padding: 14)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
    }
}

/// Status line used inside a Mac source's connector sheet.
struct MacCompanionRow: View {
    @Environment(\.managedObjectContext) private var ctx

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let last = MacCompanionInfo.lastSeen(in: ctx) {
                LabeledContent("Mac last synced", value: last.formatted(.relative(presentation: .named)))
            } else {
                Text("No Mac has synced yet.").foregroundStyle(.secondary)
            }
            Label(MacCompanionInfo.promise, systemImage: "lock.fill").font(.footnote).foregroundStyle(.secondary)
        }
    }
}

/// Settings → Connected apps → Mac companion.
struct MacCompanionView: View {
    @Environment(\.managedObjectContext) private var ctx
    @Environment(\.openURL) private var openURL
    @State private var confirmDelete = false
    @State private var deletedMessage: String?
    @State private var tick = 0
    @State private var confirmDeleteInsights = false
    @State private var insightsMessage: String?

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 10) {
                    Image(systemName: "laptopcomputer")
                        .font(.title2.weight(.semibold)).foregroundStyle(.white)
                        .frame(width: 52, height: 52)
                        .background(Color.teal.gradient, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    Text("iPhone doesn't let apps see Messages or your call history. Contax for Mac can: it reads who you talked with and when from Messages, calls (including iPhone calls synced to your Mac) and WhatsApp for Mac, and keeps “last talked” fresh here.")
                        .font(.subheadline).foregroundStyle(.secondary)
                    Label(MacCompanionInfo.promise, systemImage: "lock.fill").font(.subheadline.weight(.medium))
                }
                .padding(.vertical, 6)
            }

            Section("Status") {
                if let last = MacCompanionInfo.lastSeen(in: ctx) {
                    let active = Date.now.timeIntervalSince(last) < MacCompanionInfo.activeWindow
                    Label(active ? "A Mac is syncing" : "No recent sync from a Mac",
                          systemImage: active ? "checkmark.circle.fill" : "exclamationmark.circle")
                        .foregroundStyle(active ? .green : .orange)
                    LabeledContent("Last synced", value: last.formatted(.relative(presentation: .named)))
                } else {
                    Label("Not set up", systemImage: "circle").foregroundStyle(.secondary)
                }
                ForEach(ConnectorSource.mac) { s in
                    LabeledContent(s.title, value: "\(InteractionImporter.importedCount(from: s, in: ctx)) touchpoints")
                }
            }

            Section {
                LabeledContent("Data level", value: MessageSync.levelTitle)
                LabeledContent("Message insights", value: MessageSync.insightsOn ? "On" : "Off")
                if MessageSync.macLevel == "fullContent" {
                    Text(MessageSync.messagesSyncOn
                         ? "Your message text syncs here, encrypted, for briefs and Ask Contax. It's only used by Apple's on-device model, never a cloud service. Find it under History on a person."
                         : "Your message text stays on your Mac only.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Button("Delete message insights…", role: .destructive) { confirmDeleteInsights = true }
                if let insightsMessage { Text(insightsMessage).font(.footnote).foregroundStyle(.secondary) }
            } header: {
                Text("Messages")
            } footer: {
                Text("Choose the data level in Contax for Mac → Settings. Insights are short notes (like a new job or a promise) made on your Mac by Apple's on-device model; your messages never leave your devices and iCloud.")
            }

            Section {
                Text("1. On your Mac, download Contax for Mac.")
                Text("2. Open it and allow Full Disk Access when asked. It explains why first.")
                Text("3. Sign in to the same iCloud account as this iPhone. Touchpoints appear here within minutes.")
                Button { openURL(MacCompanionInfo.downloadURL) } label: {
                    Label("Get Contax for Mac", systemImage: "arrow.down.circle.fill")
                }
                ShareLink(item: MacCompanionInfo.downloadURL) { Label("Send the link to your Mac", systemImage: "square.and.arrow.up") }
            } header: {
                Text("Set up")
            } footer: {
                Text("Requires macOS 15 or later.")
            }

            Section {
                Label("Stays on your devices and your private iCloud.", systemImage: "lock.icloud.fill")
                Label(MessageSync.macLevel == nil || MessageSync.macLevel == "metadata" ? "Only who, when and how often — never what you said." : "Message text is read only on your Mac (and, for Full content, stored encrypted). Only you can see it.", systemImage: "person.2.wave.2.fill")
                Label("No Contax servers, no accounts, nobody else can see it, not even us.", systemImage: "eye.slash.fill")
                Label("Read-only: Contax never changes, sends, deletes or marks anything in Messages, WhatsApp or your call history.", systemImage: "doc.text.magnifyingglass")
            } header: {
                Text("Privacy")
            } footer: {
                Text("Saved in your private iCloud database for Contax. Encrypted in transit and at rest by Apple; end-to-end encrypted if you turn on Advanced Data Protection.")
            }

            if MacCompanionInfo.importedCount(in: ctx) > 0 {
                Section {
                    Button("Delete Mac-imported history…", role: .destructive) { confirmDelete = true }
                    if let deletedMessage { Text(deletedMessage).font(.footnote).foregroundStyle(.secondary) }
                } footer: {
                    Text("Removes touchpoints from Messages, Calls and WhatsApp on a Mac, on all your devices. Turn off scanning in the Mac app too, or it will add them again.")
                }
            }
        }
        .id(tick)
        .navigationTitle("Mac companion")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Delete Mac-imported history?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete \(MacCompanionInfo.importedCount(in: ctx)) touchpoints", role: .destructive) {
                let n = ConnectorSource.mac.reduce(0) { $0 + InteractionImporter.deleteImported(from: $1, in: ctx) }
                deletedMessage = "Deleted \(n) touchpoints."
                tick += 1
            }
        } message: {
            Text("It can't be undone. Your Messages, call history and WhatsApp are not touched.")
        }
        .confirmationDialog("Delete message insights?", isPresented: $confirmDeleteInsights, titleVisibility: .visible) {
            Button("Delete message insights", role: .destructive) {
                let n = MessageInsightsStore.deleteAll(in: ctx)
                insightsMessage = "Removed insights for \(n) people."
                tick += 1
            }
        } message: {
            Text("Removes every note and “lately” line made from your messages, on all your devices. Facts you added yourself stay. Switch Contax for Mac to Metadata only, or it will make new ones.")
        }
    }
}
