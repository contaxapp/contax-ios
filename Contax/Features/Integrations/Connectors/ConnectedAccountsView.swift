import AppIntents
import SwiftUI
#if canImport(JournalingSuggestions)
import JournalingSuggestions
#endif

/// "Connected accounts" in the Integrations hub: every source that can log touchpoints automatically.
struct ConnectedAccountsSection: View {
    @State private var open: ConnectorSource?
    @State private var refreshTick = 0

    private let columns = [GridItem(.adaptive(minimum: 158), spacing: 12)]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Log interactions automatically").font(.headline)
            Text("Contax only records who and when, never what was said.")
                .font(.subheadline).foregroundStyle(.secondary)
            LazyVGrid(columns: columns, spacing: 12) {
                ForEach(ConnectorSource.automatic) { source in
                    ConnectorTile(source: source, tick: refreshTick) { open = source }
                }
            }
        }
        .sheet(item: $open, onDismiss: { refreshTick += 1 }) { ConnectorSheet(source: $0) }
    }
}

private struct ConnectorTile: View {
    let source: ConnectorSource
    let tick: Int
    let open: () -> Void

    var body: some View {
        let status = ConnectorStatus.of(source)
        Button(action: open) {
            VStack(alignment: .leading, spacing: 10) {
                Image(systemName: source.symbol)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 38, height: 38)
                    .background(ConnectorStatus.tint(source).gradient, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                Text(source.title).font(.subheadline.weight(.semibold)).foregroundStyle(.primary).lineLimit(2)
                Label(status.label, systemImage: status.symbol)
                    .font(.caption.weight(.medium)).foregroundStyle(status.color).lineLimit(1)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
        .buttonStyle(.plain)
        .id(tick)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(source.title), \(status.label)")
        .accessibilityHint("Opens settings for this source")
    }
}

struct ConnectorStatus {
    var label: String
    var symbol: String
    var color: Color

    @MainActor
    static func of(_ source: ConnectorSource) -> ConnectorStatus {
        let state = ConnectorStateStore.shared.state(source)
        if let err = state.lastError, !err.isEmpty { return .init(label: "Needs attention", symbol: "exclamationmark.triangle.fill", color: .orange) }
        switch source {
        case .calendar:
            return CalendarConnector.shared.isEnabled ? .init(label: "On", symbol: "checkmark.circle.fill", color: .green) : off
        case .outlook where !OutlookConnector.isConfigured, .gmail where !GmailConnector.isConfigured:
            return .init(label: "Coming soon", symbol: "clock", color: .secondary)
        case .calls:
            return .init(label: "Automatic", symbol: "checkmark.circle.fill", color: .green)
        default:
            return state.enabled ? .init(label: "On", symbol: "checkmark.circle.fill", color: .green) : off
        }
    }

    static let off = ConnectorStatus(label: "Off", symbol: "circle", color: .secondary)

    static func tint(_ s: ConnectorSource) -> Color {
        switch s {
        case .calendar: .red
        case .shortcuts: .indigo
        case .journal: .purple
        case .outlook: .blue
        case .gmail: .pink
        case .imap: .cyan
        case .calls: .green
        case .whatsapp: .green
        case .estimate: .gray
        case .macMessages, .macCalls, .macWhatsApp: .teal
        }
    }
}

/// Focused per-source sheet: what it does, connect/disconnect, last sync, how many touchpoints it added.
struct ConnectorSheet: View {
    let source: ConnectorSource
    @Environment(\.dismiss) private var dismiss
    @Environment(\.managedObjectContext) private var ctx
    @State private var busy = false
    @State private var message: String?
    @State private var confirmDisconnect = false
    @State private var tick = 0

    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        Image(systemName: source.symbol)
                            .font(.title2.weight(.semibold)).foregroundStyle(.white)
                            .frame(width: 52, height: 52)
                            .background(ConnectorStatus.tint(source).gradient, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        Text(explainer).font(.subheadline).foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 6)
                }
                content
                if [.calendar, .imap, .gmail, .outlook, .shortcuts, .journal].contains(source) {
                    Section { HistoryPrivacyNote(compact: true).padding(.vertical, 2) }
                }
                stats
                if let message { Section { Text(message).font(.footnote).foregroundStyle(.secondary) } }
            }
            .id(tick)
            .navigationTitle(source.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .confirmationDialog("Disconnect \(source.title)?", isPresented: $confirmDisconnect, titleVisibility: .visible) {
                Button("Disconnect and delete imported touchpoints", role: .destructive) { disconnect() }
            } message: {
                Text("Contax will stop logging from \(source.title) and remove the \(InteractionImporter.importedCount(from: source, in: ctx)) touchpoints it added.")
            }
        }
    }

    private var explainer: String {
        switch source {
        case .calendar: "Meetings you attended are logged automatically: you organised them or accepted, they've ended, and they include people in Contax. Video calls (Zoom, Meet, Teams, FaceTime) are marked as such."
        case .shortcuts: "iOS doesn't let apps read Messages or Mail. A Shortcuts automation can tell Contax each time someone messages or emails you: you choose who, and only the time is recorded."
        case .journal: "Apple's Journaling Suggestions can show who you've been spending time and talking with. You pick a moment; Contax logs it for the people in it. Nothing is read without you choosing it."
        case .outlook: "Connect Outlook or Microsoft 365 to count emails with your people. Contax reads only sender, recipients and dates, never subjects or message content."
        case .gmail: "Connect Gmail to count emails with your people. Contax reads only sender, recipients and dates (Gmail's metadata permission), never subjects or message content."
        case .imap: "Works with iCloud Mail, Fastmail, Yahoo and most providers using an app-specific password. Contax reads only envelopes (who and when) from your Inbox and Sent folders, directly on this device."
        case .calls: "Calls you start from Contax are logged automatically, and when they end Contax adds how long you talked. iOS doesn't share your call history with apps."
        case .whatsapp: "Export a chat from WhatsApp and share it to Contax. Only the dates, how many messages and who sent them are kept, never the messages themselves."
        case .estimate: "Your answers to “When did you last talk?”. They're marked as estimates."
        case .macMessages, .macCalls, .macWhatsApp: "Logged by Contax for Mac from \(source == .macMessages ? "Messages" : source == .macCalls ? "call history" : "WhatsApp for Mac") on your Mac, and synced through your iCloud. \(MacCompanionInfo.promise)"
        }
    }

    @ViewBuilder
    private var content: some View {
        switch source {
        case .calendar:
            Section {
                Toggle("Log meetings automatically", isOn: Binding(get: { CalendarService.autoLogMeetings }, set: { v in
                    CalendarService.autoLogMeetings = v
                    if v { Task { await enableCalendar() } }
                    tick += 1
                }))
                if !CalendarService.shared.hasAccess {
                    Button("Allow calendar access") { Task { await enableCalendar() } }
                }
                syncNowButton
            }
        case .shortcuts:
            Section { NavigationLink("Set up automations") { ShortcutsAutomationGuide() } }
        case .journal:
            Section { JournalingCatchUpButton() }
        case .outlook, .gmail:
            let configured = source == .outlook ? OutlookConnector.isConfigured : GmailConnector.isConfigured
            Section {
                if !configured {
                    Label("Not configured in this build yet.", systemImage: "clock").foregroundStyle(.secondary)
                } else if ConnectorStateStore.shared.state(source).enabled {
                    syncNowButton
                    disconnectButton
                } else {
                    Button { Task { await connectOAuth() } } label: {
                        Label("Sign in with \(source == .outlook ? "Microsoft" : "Google")", systemImage: "person.badge.key")
                    }
                    .disabled(busy)
                }
            } footer: {
                if source == .gmail { Text("Gmail's metadata permission requires Google's verification before public launch.") }
            }
        case .imap:
            if IMAPConnector.account != nil {
                Section { syncNowButton; disconnectButton }
            } else {
                IMAPSetupForm { tick += 1 }
            }
        case .calls, .estimate:
            EmptyView()
        case .macMessages, .macCalls, .macWhatsApp:
            Section { MacCompanionRow() }
        case .whatsapp:
            Section { NavigationLink("Import a chat") { ImportHistoryView() } }
        }
        if [.calendar, .shortcuts, .journal, .whatsapp].contains(source), InteractionImporter.importedCount(from: source, in: ctx) > 0 {
            Section { disconnectButton }
        }
    }

    @ViewBuilder
    private var stats: some View {
        let state = ConnectorStateStore.shared.state(source)
        Section("Activity") {
            LabeledContent("Touchpoints added", value: "\(InteractionImporter.importedCount(from: source, in: ctx))")
            if let last = state.lastSync {
                LabeledContent("Last synced", value: last.formatted(.relative(presentation: .named)))
            }
            if let account = state.account { LabeledContent("Account", value: account) }
            if let err = state.lastError, !err.isEmpty {
                Label(err, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.footnote)
            }
        }
    }

    private var syncNowButton: some View {
        Button {
            Task { await syncNow() }
        } label: {
            HStack { Label("Sync now", systemImage: "arrow.clockwise"); if busy { Spacer(); ProgressView() } }
        }
        .disabled(busy)
    }

    private var disconnectButton: some View {
        Button("Disconnect…", role: .destructive) { confirmDisconnect = true }
    }

    private func enableCalendar() async {
        if !CalendarService.shared.hasAccess { _ = await CalendarService.shared.requestAccess() }
        await syncNow()
    }

    private func connectOAuth() async {
        busy = true
        defer { busy = false; tick += 1 }
        do {
            if source == .outlook { try await OutlookConnector.connect() } else { try await GmailConnector.connect() }
            await syncNow()
        } catch {
            message = error.localizedDescription
        }
    }

    private func syncNow() async {
        busy = true
        defer { busy = false; tick += 1 }
        do {
            let tps: [ImportedTouchpoint]
            switch source {
            case .calendar:
                let n = await CalendarConnector.shared.importNow()
                message = n == 0 ? "You're up to date." : "Logged \(n) meetings."
                return
            case .outlook: tps = try await OutlookConnector.sync()
            case .gmail: tps = try await GmailConnector.sync()
            case .imap: tps = try await IMAPConnector.sync()
            default: return
            }
            let r = await InteractionImporter.ingest(tps)
            ConnectorStateStore.shared.update(source) { $0.lastError = nil; $0.lastSync = .now }
            message = r.total == 0 ? "You're up to date." : "Logged \(r.total) touchpoints with people in Contax."
        } catch {
            ConnectorStateStore.shared.update(source) { $0.lastError = error.localizedDescription }
            message = error.localizedDescription
        }
    }

    private func disconnect() {
        let removed = InteractionImporter.deleteImported(from: source, in: ctx)
        switch source {
        case .outlook, .gmail: TokenStore.save(nil, for: source)
        case .imap: IMAPConnector.disconnect()
        case .calendar: CalendarService.autoLogMeetings = false
        default: break
        }
        message = "Disconnected. Removed \(removed) touchpoints."
        tick += 1
    }
}

/// iCloud Mail / IMAP connection form with app-specific password guidance.
struct IMAPSetupForm: View {
    var onConnected: () -> Void
    @State private var preset: IMAPPreset = .icloud
    @State private var host = IMAPPreset.icloud.host
    @State private var email = ""
    @State private var password = ""
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        Section {
            Picker("Provider", selection: $preset) {
                ForEach(IMAPPreset.allCases) { Text($0.title).tag($0) }
            }
            .onChange(of: preset) { _, p in host = p.host }
            if preset == .custom { TextField("IMAP server (port 993)", text: $host).textInputAutocapitalization(.never).autocorrectionDisabled() }
            TextField("Email address", text: $email).keyboardType(.emailAddress).textContentType(.username)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            SecureField("App-specific password", text: $password).textContentType(.password)
            Button {
                Task { await connect() }
            } label: {
                HStack { Text("Connect"); if busy { Spacer(); ProgressView() } }
            }
            .disabled(busy || email.isEmpty || password.isEmpty || host.isEmpty)
            if let error { Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.footnote) }
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                Text("Use an app-specific password, not your main password. It only lets Contax read mail headers and can be revoked anytime.")
                if let url = preset.passwordHelpURL { Link("Create an app-specific password", destination: url) }
            }
        }
    }

    private func connect() async {
        busy = true
        defer { busy = false }
        let username = preset == .icloud ? (email.split(separator: "@").first.map(String.init) ?? email) : email
        do {
            try await IMAPConnector.connect(IMAPAccount(preset: preset, host: host, username: username), password: password)
            ConnectorStateStore.shared.update(.imap) { $0.account = email }
            let tps = try await IMAPConnector.sync()
            await InteractionImporter.ingest(tps)
            onConnected()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// "Track iMessage & Mail automatically": step-by-step Shortcuts automation setup.
struct ShortcutsAutomationGuide: View {
    @FetchRequest(sortDescriptors: [NSSortDescriptor(key: "givenName", ascending: true)], predicate: DataStore.activePeoplePredicate)
    private var people: FetchedResults<Person>

    private var closePeople: [Person] {
        people.filter { ($0.accessLevel?.accessRank ?? 99) <= 2 }
    }

    var body: some View {
        List {
            Section {
                Text("Create a personal automation once per trigger. It runs quietly and only tells Contax who and when.")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            Section("Messages") {
                step(1, "Open Shortcuts → Automation → New Automation", "square.stack.3d.forward.dottedline.fill")
                step(2, "Choose Message, pick who (or anyone), and set Run Immediately", "message.fill")
                step(3, "Add action: Contax → Log Interaction from Sender, set Sender to the Shortcut Input's sender", "plus.app.fill")
            }
            Section("Mail") {
                step(1, "New Automation → Email, choose senders or accounts", "envelope.fill")
                step(2, "Run Immediately, then add Contax → Log Email in Contax with Sender", "plus.app.fill")
            }
            Section {
                ShortcutsLink().shortcutsLinkStyle(.automaticOutline)
            }
            if !closePeople.isEmpty {
                Section {
                    ForEach(closePeople.prefix(12)) { p in
                        HStack {
                            AvatarView(person: p, size: 30)
                            Text(p.displayName)
                            Spacer()
                            if let phone = p.phoneList.first?.value { Text(phone).font(.caption).foregroundStyle(.secondary) }
                        }
                    }
                } header: {
                    Text("Start with your Core & Circle")
                } footer: {
                    Text("Add these people as senders in your Message automation.")
                }
            }
        }
        .navigationTitle("Track Messages & Mail")
    }

    private func step(_ n: Int, _ text: String, _ symbol: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol).foregroundStyle(.tint).frame(width: 26)
            Text("\(n). ").bold() + Text(text)
        }
        .font(.subheadline)
    }
}

/// "Catch up on recent moments" via Apple's Journaling Suggestions (iOS 17.2+, device only, needs Apple's entitlement).
struct JournalingCatchUpButton: View {
    @State private var message: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            #if canImport(JournalingSuggestions)
            if #available(iOS 17.2, *) {
                JournalingSuggestionsPicker {
                    Label("Catch up on recent moments", systemImage: "book.closed.fill")
                } onCompletion: { suggestion in
                    let n = await JournalingImporter.importSuggestion(suggestion)
                    message = n == 0 ? "No one in that moment is in Contax yet." : "Logged \(n) touchpoint\(n == 1 ? "" : "s")."
                }
            }
            #else
            Label("Available on iPhone (iOS 17.2+).", systemImage: "iphone").foregroundStyle(.secondary)
            #endif
            if let message { Text(message).font(.footnote).foregroundStyle(.secondary) }
        }
    }
}

#if canImport(JournalingSuggestions)
@available(iOS 17.2, *)
enum JournalingImporter {
    /// Maps a chosen suggestion's contacts to touchpoints: a moment with a place counts as time together,
    /// otherwise as a conversation.
    @MainActor
    static func importSuggestion(_ suggestion: JournalingSuggestion) async -> Int {
        let contacts = await suggestion.content(forType: JournalingSuggestion.Contact.self)
        guard !contacts.isEmpty else { return 0 }
        let places = await suggestion.content(forType: JournalingSuggestion.Location.self)
        let date = suggestion.date?.start ?? .now
        let channel: ImportedTouchpoint.Channel = places.isEmpty ? .message : .meeting
        let tps = contacts.map { c in
            ImportedTouchpoint(handles: [], names: [c.name], date: date, channel: channel, direction: .both, source: .journal,
                               externalID: "\(suggestion.title)|\(Int(date.timeIntervalSince1970))|\(c.name)", title: places.isEmpty ? "" : suggestion.title)
        }
        let r = await InteractionImporter.ingest(tps)
        ConnectorStateStore.shared.update(.journal) { $0.enabled = true; $0.lastSync = .now }
        return r.total
    }
}
#endif
