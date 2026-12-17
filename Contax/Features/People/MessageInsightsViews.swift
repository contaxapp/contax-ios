import CoreData
import CryptoKit
import SwiftUI

// MARK: - Message store on iPhone

/// Opens the synced Full-content message store when a Mac turned it on. The decryption key comes from the
/// Mac through iCloud Keychain; until it arrives, records still sync but can't be read.
@MainActor
enum MessageSync {
    static var kvs: NSUbiquitousKeyValueStore { .default }
    /// "metadata" / "insights" / "fullContent", as chosen on the Mac.
    static var macLevel: String? { kvs.string(forKey: "macCompanion.dataLevel") }
    static var insightsOn: Bool { kvs.bool(forKey: "macCompanion.messageInsights") }
    static var messagesSyncOn: Bool { kvs.bool(forKey: "macCompanion.messagesSync") }
    private(set) static var keyMissing = false

    static var levelTitle: String {
        switch macLevel {
        case "insights": "Insights"
        case "fullContent": messagesSyncOn ? "Full content (syncs here)" : "Full content (Mac only)"
        default: "Metadata only"
        }
    }

    private static var opening: Task<Void, Never>?

    /// Fire-and-forget (launch, becoming active). Never blocks the main thread.
    static func openIfNeeded() {
        Task { await open() }
    }

    /// Opens the store off the main thread: the Keychain read and `loadPersistentStores` of a 34k-record
    /// CloudKit-mirrored store used to run synchronously on the main thread at launch and on every
    /// foregrounding. Concurrent callers share one open.
    static func open() async {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        if let opening { await opening.value; return }
        let task = Task { await performOpen() }
        opening = task
        await task.value
        opening = nil
    }

    private static func performOpen() async {
        let interval = Perf.begin("MessageStore.open")
        defer { Perf.end(interval) }
        let syncOn = messagesSyncOn
        let existing = MessageContext.store
        let needsCrypto = existing?.crypto == nil
        let result: (hasLocal: Bool, key: SymmetricKey?, store: MessageStore?) = await Task.detached(priority: .utility) {
            let hasLocal = FileManager.default.fileExists(atPath: MessageStore.defaultURL.path)
            guard syncOn || hasLocal else { return (false, nil, nil) }
            let key = (existing == nil || needsCrypto) ? try? KeychainMessageKeyProvider.shared.key(createIfMissing: false) : nil
            if existing != nil { return (true, key, nil) }
            return (true, key, try? MessageStore(cloudSync: true, crypto: key.map(MessageCrypto.init(key:))))
        }.value
        guard syncOn || result.hasLocal else { MessageContext.store = nil; return }
        if let store = MessageContext.store {
            if store.crypto == nil, let key = result.key { store.crypto = MessageCrypto(key: key) }
            keyMissing = store.crypto == nil
            return
        }
        keyMissing = result.key == nil
        MessageContext.store = result.store
    }
}

// MARK: - Person screen: "From your messages"

/// Suggested facts (accept / dismiss) and the "lately" line, derived on a Mac by Apple's on-device model.
struct MessageInsightsSection: View {
    @ObservedObject var person: Person
    @Environment(\.managedObjectContext) private var ctx
    @Environment(AppRouter.self) private var router
    @State private var offerUpdate: (Fact, UpdateEngine.Change)?

    var body: some View {
        let suggestions = person.messageSuggestions
        let lately = person.latelySummary ?? ""
        if !suggestions.isEmpty || !lately.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("From your messages", systemImage: "bubble.left.and.text.bubble.right").font(.subheadline.weight(.semibold))
                    Spacer()
                    OnDeviceMacBadge()
                }
                if !lately.isEmpty {
                    Text(lately).font(.callout).fixedSize(horizontal: false, vertical: true)
                }
                ForEach(suggestions.prefix(5)) { f in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: f.kind?.symbol ?? "sparkles").foregroundStyle(.tint).font(.caption)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(f.label ?? "").font(.caption).foregroundStyle(.secondary)
                            Text(f.value ?? "").font(.subheadline)
                        }
                        Spacer(minLength: 4)
                        Button { accept(f) } label: { Image(systemName: "checkmark.circle.fill").font(.title3) }
                            .accessibilityLabel("Keep")
                        Button { dismiss(f) } label: { Image(systemName: "xmark.circle.fill").font(.title3).foregroundStyle(.secondary) }
                            .accessibilityLabel("Dismiss")
                    }
                    .buttonStyle(.plain)
                }
            }
            .card(padding: 14, radius: 20)
            .alert("Update \(person.firstName)'s contact?", isPresented: Binding(get: { offerUpdate != nil }, set: { if !$0 { offerUpdate = nil } })) {
                Button("Suggest update") {
                    if let (_, change) = offerUpdate {
                        UpdateEngine.propose([change], for: person, source: .messages, detail: "From your messages")
                        ctx.saveIfNeeded()
                        router.push(.updates)
                    }
                    offerUpdate = nil
                }
                Button("Not now", role: .cancel) { offerUpdate = nil }
            } message: {
                if let (_, c) = offerUpdate { Text("\(c.field.title): \(c.newValue)") }
            }
        }
    }

    private func accept(_ f: Fact) {
        withAnimation(.snappy) { f.factStatus = .accepted }
        person.modifiedAt = .now
        ctx.saveIfNeeded()
        if let change = Self.contactChange(for: f, person: person) { offerUpdate = (f, change) }
    }

    private func dismiss(_ f: Fact) {
        withAnimation(.snappy) { f.factStatus = .dismissed }
        ctx.saveIfNeeded()
    }

    /// A job or city insight that differs from the contact card becomes a proposed update.
    static func contactChange(for f: Fact, person: Person) -> UpdateEngine.Change? {
        guard let kind = f.kind, kind.isSingleValued, let value = f.value else { return nil }
        func tail(after words: [String]) -> String? {
            let lower = value.lowercased()
            for w in words {
                if let r = lower.range(of: " \(w) ", options: .backwards) {
                    let t = value[r.upperBound...].trimmingCharacters(in: CharacterSet(charactersIn: " ."))
                    return t.isEmpty || t.count > 40 ? nil : t
                }
            }
            return nil
        }
        switch kind {
        case .job:
            guard let org = tail(after: ["at", "joined"]), org.folded != (person.organization ?? "").folded else { return nil }
            return .init(field: .organization, oldValue: person.organization ?? "", newValue: org)
        case .location:
            guard let city = tail(after: ["to", "in"]), city.folded != (person.city ?? "").folded else { return nil }
            return .init(field: .city, oldValue: person.city ?? "", newValue: city)
        default: return nil
        }
    }
}

/// "From your messages · on-device" with a Mac and a lock.
struct OnDeviceMacBadge: View {
    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "laptopcomputer")
            Image(systemName: "lock.fill")
            Text("on-device")
        }
        .font(.caption2.weight(.semibold))
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("From your messages, processed on your Mac")
    }
}

// MARK: - History → Messages

/// A person's synced messages (Full content): text only, newest first, searchable, read-only.
struct PersonMessagesView: View {
    let person: Person
    @State private var query = ""
    @State private var messages: [StoredMessage] = []
    @State private var loaded = false
    @State private var exhausted = false

    private var filtered: [StoredMessage] {
        let q = query.trimmingCharacters(in: .whitespaces)
        return q.isEmpty ? messages : messages.filter { $0.text.localizedCaseInsensitiveContains(q) }
    }

    var body: some View {
        List {
            if loaded && messages.isEmpty {
                ContentUnavailableView(MessageSync.keyMissing ? "Waiting for your Mac" : "No messages",
                                       systemImage: "bubble.left.and.text.bubble.right",
                                       description: Text(MessageSync.keyMissing
                                                         ? "Messages arrive once iCloud Keychain brings the key from Contax for Mac."
                                                         : "Turn on Full content in Contax for Mac to see your messages with \(person.firstName) here."))
            }
            ForEach(filtered, id: \.externalKey) { m in
                let isLast = m.externalKey == messages.last?.externalKey
                VStack(alignment: m.fromMe ? .trailing : .leading, spacing: 3) {
                    Text(m.text).font(.body).textSelection(.enabled)
                        .padding(.horizontal, 12).padding(.vertical, 8)
                        .background(m.fromMe ? Color.accentColor.opacity(0.18) : Color(.secondarySystemFill), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    Text("\(m.fromMe ? "You" : person.firstName)\(m.isGroup ? " · group" : "") · \(m.source.title) · \(m.date.formatted(date: .abbreviated, time: .shortened))")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: m.fromMe ? .trailing : .leading)
                .listRowSeparator(.hidden)
                .onAppear { if isLast { loadMore() } }
            }
        }
        .listStyle(.plain)
        .searchable(text: $query, prompt: "Search messages")
        .navigationTitle("Messages")
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom) {
            Label("Text only, from Contax for Mac. Private to you.", systemImage: "lock.fill")
                .font(.caption).foregroundStyle(.secondary).padding(8).frame(maxWidth: .infinity).background(.bar)
        }
        .task {
            await MessageSync.open()
            await load(limit: Self.pageSize)
        }
        .task(id: query.isEmpty) {
            // Searching covers the whole history the screen offers, not just the loaded page.
            if !query.isEmpty, !exhausted { await load(limit: Self.maxMessages) }
        }
    }

    /// Decrypting is the cost: load a page, then more as the list reaches the end.
    static let pageSize = 200
    static let maxMessages = 3000

    private func load(limit: Int) async {
        guard limit > messages.count || !loaded else { return }
        let id = person.uuid
        let page = await Task.detached(priority: .userInitiated) { MessageContext.store?.messages(personID: id, limit: limit) ?? [] }.value
        messages = page
        exhausted = page.count < limit || limit >= Self.maxMessages
        loaded = true
    }

    private func loadMore() {
        guard loaded, !exhausted, query.isEmpty else { return }
        Task { await load(limit: min(messages.count + Self.pageSize * 2, Self.maxMessages)) }
    }
}

/// Link from History to the person's messages, shown when there are any.
struct PersonMessagesLink: View {
    let person: Person
    @State private var count = 0

    var body: some View {
        Group {
            if count > 0 {
                NavigationLink { PersonMessagesView(person: person) } label: {
                    Label("Messages · \(count.formatted())", systemImage: "bubble.left.and.text.bubble.right.fill")
                }
            }
        }
        .task {
            let id = person.uuid
            count = await Task.detached { MessageContext.store?.count(personID: id) ?? 0 }.value
        }
    }
}

// MARK: - For You: one open loop

enum OpenLoops {
    /// The newest open loop (a promise you made, or something they asked) across people, not yet done.
    @MainActor
    static func next(in people: [Person]) -> (Person, Fact)? {
        var best: (Person, Fact)?
        for p in people where !p.isArchived {
            guard let f = p.openLoopFacts.first(where: { !doneKeys.contains(key($0)) }) else { continue }
            if (f.evidenceDate ?? .distantPast) > (best?.1.evidenceDate ?? .distantPast) { best = (p, f) }
        }
        return best
    }

    static func key(_ f: Fact) -> String { f.externalKey ?? f.objectID.uriRepresentation().absoluteString }
    private static let doneDefaultsKey = "openLoops.done"
    static var doneKeys: Set<String> { Set(UserDefaults.standard.stringArray(forKey: doneDefaultsKey) ?? []) }
    static func markDone(_ f: Fact) {
        UserDefaults.standard.set(Array(doneKeys.union([key(f)])), forKey: doneDefaultsKey)
        // Accepted or suggested, it's resolved: hide it from suggestions too.
        if f.factStatus == .suggested { f.factStatus = .dismissed }
    }

    static func title(_ f: Fact, person: Person) -> String {
        if let framed = PromiseFramer.cached(key(f)) { return framed }
        return PromisePhrasing.title(value: f.value ?? "", kind: f.kind == .promiseMade ? .youPromised : .theyAsked,
                              firstName: person.firstName, nameWords: [person.givenName, person.familyName, person.nickname].compactMap { $0 }.filter { !$0.isEmpty })
    }
}

struct OpenLoopCard: View {
    @ObservedObject var person: Person
    let fact: Fact
    var onChange: () -> Void
    @Environment(\.managedObjectContext) private var ctx
    @Environment(AppRouter.self) private var router

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            HStack {
                Label("Open loop", systemImage: fact.kind?.symbol ?? "checklist").font(.subheadline.weight(.semibold))
                Spacer()
                OnDeviceMacBadge()
            }
            Button { router.openPerson(id: person.uuid) } label: {
                Text(OpenLoops.title(fact, person: person)).font(.headline).multilineTextAlignment(.leading)
            }
            .buttonStyle(.plain)
            HStack {
                Button("Done") {
                    OpenLoops.markDone(fact)
                    ctx.saveIfNeeded()
                    onChange()
                }
                .prominentButtonStyle()
                Button("Remind me") {
                    let r = Reminder(context: ctx)
                    r.title = OpenLoops.title(fact, person: person)
                    r.dueDate = Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: .now))?.addingTimeInterval(9 * 3600)
                    r.person = person
                    OpenLoops.markDone(fact)
                    ctx.saveIfNeeded()
                    Task { _ = await NotificationScheduler.shared.requestAuthorization(); NotificationScheduler.shared.reschedule(force: true) }
                    router.show(toast: "I'll remind you tomorrow at 9 AM")
                    onChange()
                }
                .buttonStyle(.bordered)
            }
            .controlSize(.small)
        }
        .card()
    }
}


/// Turns whatever the extractor wrote ("you promised to buy rasgulla…", "Satyam will submit the app…",
/// "I'll send the deck") into one clean line, and notices when the commitment is actually theirs.
enum PromisePhrasing {
    enum Kind { case youPromised, theyAsked }

    static func title(value raw: String, kind: Kind, firstName: String, nameWords: [String]) -> String {
        var v = raw.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        let names = Set(nameWords.map { $0.lowercased() } + [firstName.lowercased()]).filter { !$0.isEmpty }

        // Their commitment: "Satyam will submit the app", "Satyam to send…", "he'll share…".
        let lower = v.lowercased()
        for n in names {
            for lead in ["\(n) will ", "\(n)'ll ", "\(n) is going to ", "\(n) to ", "\(n) said he'd ", "\(n) said she'd ", "\(n) promised to "]
            where lower.hasPrefix(lead) {
                return "\(firstName) said they'd \(lowerFirst(String(v.dropFirst(lead.count))))"
            }
        }
        for lead in ["he will ", "she will ", "they will ", "he'll ", "she'll ", "they'll "] where lower.hasPrefix(lead) {
            return "\(firstName) said they'd \(lowerFirst(String(v.dropFirst(lead.count))))"
        }

        // Strip a subject or framing the model added ("you promised to", "I'll", "will").
        let leads = ["you promised to ", "you promised ", "you said you'd ", "you said you would ", "you'd ", "you will ",
                     "you'll ", "you to ", "i promised to ", "i will ", "i'll ", "i'd ", "will ", "to ",
                     "asked you to ", "asked to ", "wants you to ", "\(firstName.lowercased()) asked you to "]
        var changed = true
        while changed {
            changed = false
            for lead in leads where v.lowercased().hasPrefix(lead) {
                v = String(v.dropFirst(lead.count)); changed = true
            }
        }
        v = lowerFirst(v)
        switch kind {
        case .youPromised: return "You promised \(firstName) you'd \(v)"
        case .theyAsked: return "\(firstName) asked you to \(v)"
        }
    }

    /// Lowercases a leading verb ("Buy rasgulla" → "buy rasgulla") but keeps names and acronyms.
    static func lowerFirst(_ s: String) -> String {
        guard let first = s.split(separator: " ").first else { return s }
        let w = String(first)
        if w == w.uppercased() && w.count > 1 { return s }          // "UPI", "PR"
        if w.first?.isUppercase == true, w.dropFirst().contains(where: \.isUppercase) { return s }
        return RelationshipBrief.lowerFirst(s)
    }
}

/// Apple Intelligence (on-device only, since promises come from your messages) rewrites each promise into
/// one clean line: who owes what to whom. Results are cached per promise; the rules version shows until then,
/// and anything that fails grounding (new names, numbers or dates) is thrown away.
@MainActor
enum PromiseFramer {
    private static let cacheKey = "promiseFramer.v1"
    private static var cache: [String: String] = (UserDefaults.standard.dictionary(forKey: cacheKey) as? [String: String]) ?? [:]
    private static var inFlight = Set<String>()

    /// Readable from any thread (the For You builder runs on a background context).
    nonisolated static func cached(_ key: String) -> String? {
        (UserDefaults.standard.dictionary(forKey: "promiseFramer.v1") as? [String: String])?[key]
    }

    static let instructions = """
    Rewrite a promise noted from a private chat into ONE short line for a to-do list. \
    Say clearly who owes what to whom, speaking to the reader as "you". \
    Use exactly one of these shapes: "You promised <Name> you'd <do something>", \
    "<Name> asked you to <do something>", or "<Name> said they'd <do something>". \
    Keep every name, place and item exactly as given. Never add details. No quotes, no trailing period.
    """

    /// Frames the given promises in the background; calls `done` if anything changed.
    static func frame(_ items: [(key: String, value: String, kind: OpenLoopKindHint, firstName: String, names: [String])],
                      done: @escaping () -> Void) {
        guard Intelligence.onDeviceModelAvailable else { return }
        let todo = items.filter { cache[$0.key] == nil && !inFlight.contains($0.key) }
        guard !todo.isEmpty else { return }
        todo.forEach { inFlight.insert($0.key) }
        Task {
            var changed = false
            for item in todo {
                defer { inFlight.remove(item.key) }
                let hint = item.kind == .youPromised ? "noted as something you promised" : "noted as something they asked of you"
                let prompt = "Person: \(item.firstName)\nNote (\(hint)): \(item.value)"
                guard let out = try? await OnDeviceLLM.text(instructions: instructions, prompt: prompt) else { continue }
                let line = out.split(separator: "\n").first.map(String.init)?
                    .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\".")))
                    ?? ""
                let lower = line.lowercased()
                let shapeOK = lower.hasPrefix("you promised") || lower.contains(" asked you to ") || lower.contains(" said they'd ")
                guard shapeOK, line.count >= 10, line.count <= 160,
                      Grounding.isGrounded(line, context: prompt + " you promised asked said they'd", names: item.names, options: .brief)
                else { continue }
                cache[item.key] = line
                changed = true
            }
            if changed {
                UserDefaults.standard.set(cache, forKey: cacheKey)
                done()
            }
        }
    }
}

enum OpenLoopKindHint { case youPromised, theyAsked }
