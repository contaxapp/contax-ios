import CoreData
import SwiftUI

/// The three data levels, with honest copy, as radio rows. Changing level goes through `LevelChangeConfirmation`.
struct DataLevelPicker: View {
    @ObservedObject var model: CompanionModel
    @Binding var pending: DataLevel?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(DataLevel.allCases) { level in
                Button { if level != model.messageSettings.level { pending = level } } label: {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: model.messageSettings.level == level ? "largecircle.fill.circle" : "circle")
                            .foregroundStyle(model.messageSettings.level == level ? CompanionTheme.emerald : .secondary)
                            .font(.title3)
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(level.title).font(.body.weight(.semibold))
                                if level == .metadata { Text("Default").font(.caption2.weight(.semibold)).foregroundStyle(.secondary) }
                            }
                            Text(level.summary).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            if level == .fullContent && model.messageSettings.level != .fullContent {
                                Text("Syncs to your iPhone through your iCloud unless you choose to keep it on this Mac only.")
                                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(model.messageSettings.level == level ? .isSelected : [])
            }
        }
    }
}

/// Confirmation before a level change: the iCloud estimate for Full content, or deleting stored text when leaving it.
struct LevelChangeConfirmation: ViewModifier {
    @ObservedObject var model: CompanionModel
    @Binding var pending: DataLevel?
    @State private var requirement: LevelChange = .none
    @State private var showDialog = false
    @State private var target: DataLevel?

    func body(content: Content) -> some View {
        content
            .onChange(of: pending) { _, level in
                guard let level else { return }
                pending = nil
                target = level
                requirement = model.changeRequirement(to: level)
                if requirement == .none { Task { await model.setLevel(level) } } else { showDialog = true }
            }
            .confirmationDialog(title, isPresented: $showDialog, titleVisibility: .visible) {
                Button(confirmTitle, role: isDestructive ? .destructive : nil) {
                    if let target { Task { await model.setLevel(target) } }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(message)
            }
    }

    private var isDestructive: Bool { if case .confirmDeleteStoredText = requirement { true } else { false } }
    private var title: String {
        switch requirement {
        case .confirmFullContent: "Copy your message history into Contax?"
        case .confirmDeleteStoredText: "Delete stored messages?"
        case .none: ""
        }
    }
    private var confirmTitle: String {
        switch requirement {
        case .confirmFullContent: "Turn on Full content"
        case .confirmDeleteStoredText(let n): "Delete \(n.formatted()) messages"
        case .none: "OK"
        }
    }
    private var message: String {
        switch requirement {
        case .confirmFullContent(let bytes):
            var s = "Your full message history is copied into Contax on this Mac (encrypted)"
            s += model.messageSettings.keepOnMacOnly ? "." : " and your iCloud, so Contax on your iPhone can use it."
            s += " Text only — no photos, videos, voice notes or files. Other people's messages are included; only you can see them."
            if !model.messageSettings.keepOnMacOnly {
                s += bytes.map { " About \(ByteCountFormatter.string(fromByteCount: max($0, 1_000_000), countStyle: .file)) of your iCloud storage." } ?? " Size unknown until the first copy."
            }
            return s
        case .confirmDeleteStoredText:
            return "Leaving Full content deletes the message text stored by Contax on this Mac" + (model.messageSettings.syncsMessages ? " and in your iCloud" : "") + ". Your Messages and WhatsApp aren't touched. It can't be undone."
        case .none: return ""
        }
    }
}

/// Scope, Mac-only toggle, status and delete buttons for the text levels.
struct MessageLevelDetails: View {
    @ObservedObject var model: CompanionModel
    @State private var choosing = false
    @State private var confirmDeleteInsights = false
    @State private var confirmDeleteMessages = false
    @State private var result: String?

    private var s: MessageSettings { model.messageSettings }

    var body: some View {
        Group { rows }
            .onAppear { model.refreshStoredMessageCount() }
            .sheet(isPresented: $choosing) { ChosenPeopleSheet(model: model) }
            .confirmationDialog("Delete all message insights?", isPresented: $confirmDeleteInsights, titleVisibility: .visible) {
                Button("Delete message insights", role: .destructive) {
                    Task { let n = await model.deleteMessageInsights(); result = "Removed insights for \(n) people." }
                }
            } message: {
                Text("Removes every note and “lately” line Contax made from your messages, on all your devices. Facts you added yourself stay.")
            }
            .confirmationDialog("Delete stored messages?", isPresented: $confirmDeleteMessages, titleVisibility: .visible) {
                Button("Delete stored messages", role: .destructive) {
                    Task { let n = await model.deleteStoredMessages(); result = "Deleted \(n.formatted()) stored messages." }
                }
            } message: {
                Text("Deletes the message text Contax stored on this Mac" + (s.syncsMessages ? " and in your iCloud" : "") + ". Your Messages and WhatsApp aren't touched. While Full content is on, Contax copies new messages again; switch to another level to stop.")
            }
    }

    @ViewBuilder private var rows: some View {
        if s.level.readsText {
            Picker("Whose messages", selection: Binding(get: { s.scope }, set: { model.setScope($0) })) {
                ForEach(InsightScope.allCases) { Text($0.title).tag($0) }
            }
            if s.scope == .chosen {
                Button("Choose people… (\(s.chosenPeople.count))") { choosing = true }
            }
            if InsightRuntime.hasLocalModel { InsightModelSection(store: model.modelStore) }
            if let why = model.insightsAvailability.reason {
                Text("\(why). Contax never uses a cloud service for this.").font(.caption).foregroundStyle(.secondary)
            } else if let p = model.insightProgress {
                LabeledContent("Insights", value: "\(p.done) of \(p.total) people")
            } else if let r = model.lastInsightsReport {
                LabeledContent("Last run", value: "\(r.peopleProcessed) people · \(r.factsAdded) new notes")
            }
            InsightSampleRow()
        }
        if s.level == .fullContent {
            Toggle("Keep on this Mac only", isOn: Binding(get: { s.keepOnMacOnly }, set: { on in Task { await model.setKeepOnMacOnly(on) } }))
            Text(s.keepOnMacOnly ? "Messages stay on this Mac, encrypted. Contax on iPhone can't use them." : "Messages also sync to Contax on your iPhone through your iCloud (uses your iCloud storage). Turn this on if you're short on space.")
                .font(.caption).foregroundStyle(.secondary)
            LabeledContent("Stored messages", value: model.storedMessageCount.formatted())
            Button("Delete stored messages…", role: .destructive) { confirmDeleteMessages = true }
        }
        if s.level.readsText || model.lastInsightsReport != nil {
            Button("Delete all message insights…", role: .destructive) { confirmDeleteInsights = true }
        }
        if let result { Text(result).font(.caption).foregroundStyle(.secondary) }
    }
}

/// What an insight looks like, so the choice is concrete.
struct InsightSampleRow: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Example of what syncs").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 4) {
                Label("Work: Started a new job at Acme", systemImage: "briefcase.fill")
                Label("You said you'd: send her the deck", systemImage: "checklist")
                Text("Lately you've talked about her new job and planning a Goa trip in December.").italic()
            }
            .font(.callout)
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }
}

/// Picks the people whose messages are read for "Chosen people".
struct ChosenPeopleSheet: View {
    @ObservedObject var model: CompanionModel
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var people: [(id: UUID, name: String)] = []

    var body: some View {
        VStack(spacing: 0) {
            TextField("Search", text: $query).textFieldStyle(.roundedBorder).padding(12)
            List(people.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) }, id: \.id) { p in
                Toggle(p.name, isOn: Binding(get: { model.messageSettings.chosenPeople.contains(p.id) }, set: { model.setChosen(p.id, $0) }))
            }
            HStack { Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.defaultAction) }.padding(12)
        }
        .frame(width: 380, height: 480)
        .onAppear {
            let ctx = PersistenceController.shared.viewContext
            people = DataStore.fetchPeople(in: ctx, predicate: NSPredicate(format: "isArchived == NO AND isMe == NO"))
                .map { ($0.uuid, $0.displayName) }.sorted { $0.name < $1.name }
        }
    }
}

/// The local insights model: where it is, its size, and download / remove.
struct InsightModelSection: View {
    @ObservedObject var store: InsightModelStore
    @State private var confirmRemove = false

    var body: some View {
        LabeledContent("Insights model") {
            HStack(spacing: 6) {
                Text(status).foregroundStyle(.secondary)
                ModelDownloadControls(store: store)
            }
        }
        if case .downloading(let d, let t) = store.state, t > 0 {
            ProgressView(value: Double(d), total: Double(t))
        }
        if case .ready(_, let bundled) = store.state, !bundled {
            Button("Remove model…", role: .destructive) { confirmRemove = true }
                .confirmationDialog("Remove the insights model?", isPresented: $confirmRemove, titleVisibility: .visible) {
                    Button("Remove model", role: .destructive) { store.remove() }
                } message: {
                    Text("Frees about 4.3 GB. Insights stop until it's downloaded again. Notes already made stay.")
                }
        }
        Text("\(InsightModelSpec.displayName), \(InsightModelSpec.license). Runs on this Mac with MLX. The model is downloaded once; your messages never leave this Mac.")
            .font(.caption).foregroundStyle(.secondary)
    }

    private var status: String {
        switch store.state {
        case .notDownloaded: "Not downloaded (about \(InsightsStatusRow.gb(InsightModelSpec.approximateBytes)))"
        case .downloading(let d, let t): "Downloading… \(InsightsStatusRow.gb(d)) of \(InsightsStatusRow.gb(t))"
        case .paused(let d, let t): "Paused at \(InsightsStatusRow.gb(d)) of \(InsightsStatusRow.gb(t))"
        case .ready(let b, let bundled): "\(InsightsStatusRow.gb(b))" + (bundled ? " · included with Contax" : " on disk")
        case .failed(let why): why
        }
    }
}
