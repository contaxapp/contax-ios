import CoreData
import SwiftUI
import UniformTypeIdentifiers

/// Settings → Connected apps → Import past history: calendar (two years), WhatsApp chats, iCloud Mail.
struct ImportHistoryView: View {
    @Environment(\.managedObjectContext) private var ctx
    @State private var backfill = HistoryBackfill.shared
    @State private var calendarMessage: String?
    @State private var pickingFile = false
    @State private var picked: URL?
    @State private var mailOpen = false
    @State private var mailMessage: String?
    @State private var mailBusy = false
    @State private var showSort = false
    @State private var tick = 0

    var body: some View {
        List {
            Section {
                Text("Contax only keeps who and when (and how many messages), never what was said. iOS doesn't let apps read Messages or call history, so these are the ways to bring your past in.")
                    .font(.subheadline).foregroundStyle(.secondary)
                if let s = HistoryBackfillSummary.load(), s.touchpoints > 0 {
                    Label(s.text, systemImage: "checkmark.seal.fill").font(.subheadline).foregroundStyle(.green)
                        .id(tick)
                }
            }
            Section {
                HistoryPrivacyNote(sources: [.calendar, .whatsapp, .imap, .estimate])
                    .padding(.vertical, 4)
                    .id(tick)
            }

            Section {
                Button { Task { await runCalendar() } } label: {
                    HStack {
                        Label(HistoryBackfill.calendarDone ? "Look through my calendar again" : "Look back 2 years", systemImage: "calendar")
                        if backfill.isRunning { Spacer(); ProgressView(value: backfill.progress).frame(width: 70) }
                    }
                }
                .disabled(backfill.isRunning)
                if let calendarMessage { Text(calendarMessage).font(.footnote).foregroundStyle(.secondary) }
            } header: {
                Text("Calendar")
            } footer: {
                Text("Finds meetings with people in Contax and personal events that name them, like “Dinner with Mom” or “Call Rahul”. Skips holidays, birthdays and routine blocks like gym or focus time.")
            }

            Section {
                step(1, "In WhatsApp, open a chat (or group) and tap its name at the top")
                step(2, "Scroll down and tap Export Chat → Without Media")
                step(3, "Choose Contax in the share sheet, or save to Files and import it here")
                Button { pickingFile = true } label: { Label("Import a chat file…", systemImage: "square.and.arrow.down") }
            } header: {
                Text("WhatsApp")
            } footer: {
                Text("Contax reads the dates, how many messages and who sent them. Message text is never stored. Group chats count for everyone in Contax who posted.")
            }

            Section {
                if IMAPConnector.account != nil {
                    Button { Task { await runMail() } } label: {
                        HStack { Label("Read the last year of mail", systemImage: "tray.full"); if mailBusy { Spacer(); ProgressView() } }
                    }
                    .disabled(mailBusy)
                } else {
                    Button { mailOpen = true } label: { Label("Connect iCloud Mail", systemImage: "tray.full") }
                }
                if let mailMessage { Text(mailMessage).font(.footnote).foregroundStyle(.secondary) }
            } header: {
                Text("iCloud Mail")
            } footer: {
                Text("Reads only senders, recipients and dates from your Inbox and Sent folders, a year back.")
            }

            if CircleSuggester.shouldOffer(people: DataStore.allPeople(in: ctx)) {
                Section {
                    Button { showSort = true } label: { Label("Sort everyone into circles", systemImage: "circle.hexagongrid.fill") }
                }
            }
        }
        .navigationTitle("Import past history")
        .navigationBarTitleDisplayMode(.inline)
        .fileImporter(isPresented: $pickingFile, allowedContentTypes: [.plainText, .text, .zip, .data]) { result in
            if case .success(let url) = result { picked = url }
        }
        .sheet(item: Binding(get: { picked.map(PickedFile.init) }, set: { picked = $0?.url }), onDismiss: { tick += 1 }) { f in
            WhatsAppImportSheet(source: .file(f.url))
        }
        .sheet(isPresented: $mailOpen, onDismiss: { tick += 1 }) { ConnectorSheet(source: .imap) }
        .sheet(isPresented: $showSort) { SortEveryoneSheet() }
    }

    private struct PickedFile: Identifiable { let url: URL; var id: String { url.absoluteString } }

    private func step(_ n: Int, _ text: String) -> some View {
        HStack(alignment: .top, spacing: Spacing.s) {
            Text("\(n)").font(.caption.weight(.bold)).foregroundStyle(.white)
                .frame(width: 22, height: 22).background(Color.green, in: Circle())
            Text(text).font(.subheadline)
        }
    }

    private func runCalendar() async {
        calendarMessage = nil
        guard let r = await backfill.runCalendar(requestAccess: true) else {
            calendarMessage = CalendarService.shared.hasAccess ? nil : "Contax needs calendar access. You can allow it in Settings → Privacy → Calendars."
            return
        }
        calendarMessage = r.created == 0 ? "No new past touchpoints found. You're up to date."
            : "Found \(r.created) past touchpoint\(r.created == 1 ? "" : "s") with \(r.people.count) \(r.people.count == 1 ? "person" : "people")."
        tick += 1
    }

    private func runMail() async {
        mailBusy = true
        defer { mailBusy = false; tick += 1 }
        do {
            let r = await InteractionImporter.ingest(try await IMAPConnector.sync())
            HistoryBackfillSummary.record(r, .imap)
            mailMessage = r.total == 0 ? "You're up to date." : "Logged \(r.total) email touchpoints with \(r.people.count) people."
        } catch {
            mailMessage = error.localizedDescription
        }
    }
}

// MARK: - WhatsApp import

/// Confirms who a WhatsApp export is with, then logs per-day touchpoints.
struct WhatsAppImportSheet: View {
    enum Source { case file(URL), inbox(InboxItem) }
    let source: Source

    @Environment(\.dismiss) private var dismiss
    @Environment(\.managedObjectContext) private var ctx
    @State private var plan: WhatsAppImport.Plan?
    @State private var partnerID: UUID?
    @State private var error: String?
    @State private var result: InteractionImporter.Result?
    @State private var busy = false
    @State private var choosingPerson = false

    var body: some View {
        NavigationStack {
            Group {
                if let error {
                    ContentUnavailableView("Couldn't read this chat", systemImage: "exclamationmark.bubble", description: Text(error))
                } else if let plan {
                    form(plan)
                } else {
                    ProgressView("Reading dates…").frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .navigationTitle("WhatsApp chat")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(result == nil ? "Cancel" : "Done") { finish() }
                }
                if result == nil, let plan {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Import") { Task { await run(plan) } }
                            .fontWeight(.semibold)
                            .disabled(busy || !canImport(plan))
                    }
                }
            }
            .task { load() }
            .sheet(isPresented: $choosingPerson) {
                PersonPickerSheet { partnerID = $0?.uuid }
            }
        }
    }

    @ViewBuilder
    private func form(_ plan: WhatsAppImport.Plan) -> some View {
        let chat = plan.chat
        List {
            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Text(chat.chatName.map { plan.isGroup ? $0 : "Chat with \($0)" } ?? "WhatsApp chat").font(.headline)
                    Text(statsLine(chat)).font(.subheadline).foregroundStyle(.secondary)
                }
            }
            Section { HistoryPrivacyNote(sources: result == nil ? [] : [.whatsapp]).padding(.vertical, 4) }
            if let result {
                Section {
                    Label(result.total == 0 ? "Already imported. Nothing new." : "Logged \(result.created) days of messages with \(result.people.count) \(result.people.count == 1 ? "person" : "people").",
                          systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                }
            } else if !plan.isGroup {
                Section("Who is this chat with?") {
                    Button { choosingPerson = true } label: {
                        HStack {
                            if let p = partner(plan) {
                                AvatarView(person: p, size: 32)
                                Text(p.displayName).foregroundStyle(.primary)
                            } else {
                                Text("Choose a person").foregroundStyle(.tint)
                            }
                            Spacer()
                            Text(partner(plan) == nil ? "" : "Change").font(.subheadline).foregroundStyle(.tint)
                        }
                    }
                }
                if chat.senders.count == 2 {
                    Section("Which one is you?") {
                        Picker("You", selection: Binding(get: { self.plan?.me ?? "" }, set: { self.plan?.me = $0 })) {
                            ForEach(chat.senders, id: \.self) { Text($0).tag($0) }
                        }
                        .pickerStyle(.inline)
                        .labelsHidden()
                    }
                }
            } else {
                Section {
                    ForEach(chat.senders, id: \.self) { sender in
                        HStack {
                            Text(sender)
                            Spacer()
                            if sender == plan.me {
                                Text("You").foregroundStyle(.secondary)
                            } else if let id = plan.matches[sender], let p = DataStore.person(id: id, in: ctx) {
                                Label(p.firstName, systemImage: "checkmark.circle.fill").foregroundStyle(.green).font(.subheadline)
                            } else {
                                Text("Not in Contax").foregroundStyle(.tertiary).font(.subheadline)
                            }
                        }
                    }
                } header: {
                    Text("Participants")
                } footer: {
                    Text("Each person in Contax who posted gets a lighter-weight touchpoint for that day.")
                }
                Section("Which one is you?") {
                    Picker("You", selection: Binding(get: { self.plan?.me ?? "" }, set: { self.plan?.me = $0.isEmpty ? nil : $0 })) {
                        Text("Not sure").tag("")
                        ForEach(chat.senders, id: \.self) { Text($0).tag($0) }
                    }
                }
            }
        }
    }

    private func statsLine(_ chat: WhatsAppChat) -> String {
        var s = "\(chat.messageCount.formatted()) messages on \(chat.days.count) days"
        if let a = chat.firstDate, let b = chat.lastDate {
            s += " · \(a.formatted(.dateTime.month(.abbreviated).year())) – \(b.formatted(.dateTime.month(.abbreviated).year()))"
        }
        return s
    }

    private func partner(_ plan: WhatsAppImport.Plan) -> Person? {
        let id = partnerID ?? plan.partner.flatMap { plan.matches[$0] } ?? plan.matches["__partner__"]
        return id.flatMap { DataStore.person(id: $0, in: ctx) }
    }

    private func canImport(_ plan: WhatsAppImport.Plan) -> Bool {
        plan.isGroup ? !plan.matches.isEmpty : partner(plan) != nil
    }

    private func load() {
        guard plan == nil, error == nil else { return }
        let url: URL
        let name: String
        switch source {
        case .file(let u): url = u; name = u.lastPathComponent
        case .inbox(let item): url = ShareInbox.fileURL(for: item); name = item.fileName ?? ""
        }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let text = try WhatsAppChatParser.loadText(from: url)
            let chat = WhatsAppChatParser.parse(text, fileName: name)
            guard chat.messageCount > 0 else {
                error = "This doesn't look like a WhatsApp export. In WhatsApp, open the chat → Export Chat → Without Media."
                return
            }
            plan = WhatsAppImport.plan(for: chat, people: DataStore.allPeople(in: ctx), in: ctx, userName: Preferences.shared.userName)
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func run(_ plan: WhatsAppImport.Plan) async {
        busy = true
        defer { busy = false }
        // A chat partner picked by hand wins over guesses; re-derive "me" if it was the partner.
        var p = plan
        if let id = partnerID, !p.isGroup, let other = p.chat.senders.first(where: { $0 != p.me }) { p.matches[other] = id }
        result = await WhatsAppImport.run(p, partnerID: partnerID)
    }

    private func finish() {
        if case .inbox(let item) = source {
            ShareInbox.remove(item)
            dismiss()
            if let next = ShareInbox.items().first {
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(400))
                    AppRouter.shared.sheet = .inbox(next)
                }
            }
        } else {
            dismiss()
        }
    }
}

/// Searchable list of everyone, for confirming who a chat is with.
struct PersonPickerSheet: View {
    let onPick: (Person?) -> Void
    @Environment(\.dismiss) private var dismiss
    @FetchRequest(sortDescriptors: [NSSortDescriptor(key: "givenName", ascending: true)], predicate: DataStore.activePeoplePredicate)
    private var people: FetchedResults<Person>
    @State private var query = ""

    var body: some View {
        NavigationStack {
            List(people.filter { query.isEmpty || $0.displayName.localizedCaseInsensitiveContains(query) }) { p in
                Button { onPick(p); dismiss() } label: { PersonRow(person: p) }
                    .buttonStyle(.plain)
            }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always))
            .navigationTitle("Choose a person")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
    }
}
