import CoreData
import Foundation

/// Sources that can log touchpoints automatically. Only metadata is ever stored: who, when,
/// which channel and direction. Never message bodies or subjects.
enum ConnectorSource: String, CaseIterable, Identifiable, Codable, Sendable {
    case calendar, shortcuts, journal, outlook, gmail, imap, calls
    /// Exported WhatsApp chats (only per-day counts and direction are kept).
    case whatsapp
    /// The user's own answer to "When did you last talk?". Not a connector; marks estimated touchpoints.
    case estimate
    /// Logged by the Contax companion app on a Mac (Messages, call history, WhatsApp for Mac) and
    /// synced here through iCloud. Metadata only, like every other source.
    case macMessages, macCalls, macWhatsApp

    var id: String { rawValue }

    /// Sources that log automatically and appear in the "Log interactions automatically" grid.
    static var automatic: [ConnectorSource] { [.calendar, .shortcuts, .journal, .outlook, .gmail, .imap, .calls] }

    /// Sources written by the Mac companion.
    static var mac: [ConnectorSource] { [.macMessages, .macCalls, .macWhatsApp] }
    var isMac: Bool { Self.mac.contains(self) }

    var title: String {
        switch self {
        case .calendar: "Calendar"
        case .shortcuts: "Messages & Mail (Shortcuts)"
        case .journal: "Journaling Suggestions"
        case .outlook: "Outlook"
        case .gmail: "Gmail"
        case .imap: "iCloud Mail & IMAP"
        case .calls: "Calls"
        case .whatsapp: "WhatsApp"
        case .estimate: "Your estimate"
        case .macMessages: "Messages (Mac)"
        case .macCalls: "Calls (Mac)"
        case .macWhatsApp: "WhatsApp (Mac)"
        }
    }

    var symbol: String {
        switch self {
        case .calendar: "calendar"
        case .shortcuts: "square.stack.3d.forward.dottedline.fill"
        case .journal: "book.closed.fill"
        case .outlook: "envelope.badge.fill"
        case .gmail: "envelope.open.fill"
        case .imap: "tray.full.fill"
        case .calls: "phone.connection.fill"
        case .whatsapp: "bubble.left.and.text.bubble.right.fill"
        case .estimate: "clock.badge.questionmark"
        case .macMessages: "message.fill"
        case .macCalls: "phone.fill"
        case .macWhatsApp: "bubble.left.and.text.bubble.right.fill"
        }
    }
}

/// One observed touchpoint from a source, before it's matched to a person.
struct ImportedTouchpoint: Hashable, Sendable {
    enum Channel: String, Sendable { case email, message, call, meeting, video }
    enum Direction: String, Sendable { case incoming = "in", outgoing = "out", both }

    /// The other party's addresses: emails and/or phone numbers.
    var handles: [String]
    /// Display names, used only as a fallback when no handle matches (unique full-name match).
    var names: [String] = []
    var date: Date
    var channel: Channel
    var direction: Direction
    var source: ConnectorSource
    /// Stable per-source ID (message ID, event ID, UID…) for de-duplication.
    var externalID: String
    /// Meeting title (calendar only). Email subjects are never passed in.
    var title: String = ""
    var durationSeconds: Int = 0
    /// People already identified by the source (title matching, a confirmed WhatsApp chat). Skips handle matching.
    var personIDs: [UUID] = []
    /// How many messages this touchpoint stands for (a WhatsApp day can be dozens).
    var count: Int = 1
    /// Replaces the generated summary, e.g. "Group chat".
    var summary: String? = nil
    /// `externalID` is the interaction's own deterministic key: an existing interaction with that key is
    /// updated with this touchpoint's count/direction/date (fresh values win) instead of being skipped or
    /// collapsed. Used by WhatsApp so re-exports are incremental and other devices converge.
    var upsert = false

    var kind: InteractionKind {
        switch channel {
        case .email: .email
        case .message: .message
        case .call: .call
        case .meeting: .meeting
        case .video: .video
        }
    }
}

/// Matches touchpoints to people and records them as interactions.
///  - Emails/messages collapse into one interaction per person, channel and day (with a count),
///    keyed deterministically so two devices importing the same mailbox converge after iCloud sync.
///  - Meetings/calls/video are one interaction per event per person.
///  - Each source keeps a per-device record of the message IDs it has already counted.
enum InteractionImporter {
    struct Result: Equatable {
        var created = 0
        var merged = 0
        var unmatched = 0
        var duplicates = 0
        /// Everyone who got a new or updated touchpoint.
        var people = Set<UUID>()
        var total: Int { created + merged }
    }

    // MARK: Ingest

    @discardableResult
    static func ingest(_ touchpoints: [ImportedTouchpoint], persistence: PersistenceController = .shared) async -> Result {
        guard !touchpoints.isEmpty else { return Result() }
        let ctx = persistence.newBackgroundContext()
        let result = await ctx.perform { ingest(touchpoints, in: ctx) }
        await MainActor.run {
            for source in Set(touchpoints.map(\.source)) {
                ConnectorStateStore.shared.update(source) { $0.importedCount += result.created + result.merged; $0.lastSync = .now }
            }
            if result.total > 0 { SyncCoordinator.shared.scheduleDerivedRefresh() }
        }
        return result
    }

    /// Synchronous core, runs on the given context's queue (used directly by tests).
    static func ingest(_ touchpoints: [ImportedTouchpoint], in ctx: NSManagedObjectContext) -> Result {
        var result = Result()
        let resolver = PersonResolver(people: DataStore.fetchPeople(in: ctx, predicate: NSPredicate(format: "isArchived == NO")))
        let store = ConnectorStateStore.shared
        var seenThisBatch = Set<String>()

        for tp in touchpoints {
            let seenKey = "\(tp.source.rawValue):\(tp.externalID)"
            if !tp.upsert, store.hasSeen(seenKey) || seenThisBatch.contains(seenKey) { result.duplicates += 1; continue }
            seenThisBatch.insert(seenKey)
            let people = tp.personIDs.isEmpty ? resolver.resolve(handles: tp.handles, names: tp.names) : tp.personIDs.compactMap(resolver.person(id:))
            guard !people.isEmpty else { result.unmatched += 1; store.markSeen(seenKey); continue }

            for person in people where tp.upsert {
                if let existing = interaction(withExternalID: tp.externalID, in: ctx) {
                    let count = Int16(clamping: max(1, tp.count))
                    if existing.messageCount != count || existing.direction != tp.direction.rawValue || existing.date != tp.date {
                        existing.messageCount = count
                        existing.direction = tp.direction.rawValue
                        existing.date = tp.date
                        if let s = tp.summary { existing.summary = s }
                        result.merged += 1
                        result.people.insert(person.uuid)
                    } else {
                        result.duplicates += 1
                    }
                    bumpLastContacted(person, tp.date)
                } else {
                    let i = Interaction(context: ctx)
                    i.kind = tp.kind.rawValue
                    i.summary = tp.summary ?? ""
                    i.date = tp.date
                    i.source = tp.source.rawValue
                    i.externalID = tp.externalID
                    i.direction = tp.direction.rawValue
                    i.messageCount = Int16(clamping: max(1, tp.count))
                    i.person = person
                    bumpLastContacted(person, tp.date)
                    result.created += 1
                    result.people.insert(person.uuid)
                }
            }
            if tp.upsert { continue }
            for person in people {
                let collapses = tp.channel == .email || tp.channel == .message
                let key = collapses ? dayKey(tp, person: person) : "\(tp.source.rawValue):\(tp.externalID):\(person.uuid.uuidString)"
                if let existing = interaction(withExternalID: key, in: ctx) {
                    if collapses {
                        existing.messageCount = Int16(clamping: Int(existing.messageCount) + max(1, tp.count))
                        if let d = existing.direction, d != tp.direction.rawValue { existing.direction = ImportedTouchpoint.Direction.both.rawValue }
                        if tp.date > (existing.date ?? .distantPast) { existing.date = tp.date }
                        bumpLastContacted(person, tp.date)
                        result.merged += 1
                        result.people.insert(person.uuid)
                    } else {
                        result.duplicates += 1
                    }
                    continue
                }
                // Meetings logged earlier by the older calendar logger (no external ID): same person, day and title.
                if tp.channel == .meeting || tp.channel == .video,
                   person.interactionList.contains(where: { i in
                       (i.interactionKind == .meeting || i.interactionKind == .video)
                           && Calendar.current.isDate(i.date ?? .distantPast, inSameDayAs: tp.date)
                           && (tp.title.isEmpty || (i.summary ?? "").contains(tp.title))
                   }) {
                    result.duplicates += 1
                    continue
                }
                let generated: String = switch tp.channel {
                case .meeting: tp.title.isEmpty ? "Meeting" : "Meeting: \(tp.title)"
                case .video: tp.title.isEmpty ? "Video call" : "Video call: \(tp.title)"
                case .call: tp.durationSeconds > 0 ? "Call · \(Self.durationText(tp.durationSeconds))" : "Call"
                case .email, .message: ""
                }
                let summary = tp.summary ?? generated
                let i = Interaction(context: ctx)
                i.kind = tp.kind.rawValue
                i.summary = summary
                i.date = tp.date
                i.source = tp.source.rawValue
                i.externalID = key
                i.direction = tp.direction.rawValue
                i.messageCount = Int16(clamping: max(1, tp.count))
                i.durationSeconds = Int32(tp.durationSeconds)
                i.person = person
                // Only a fresh touchpoint clears a snooze; importing old history shouldn't.
                if tp.date > Date.now.addingTimeInterval(-2 * 86_400) { person.snoozedUntil = nil }
                bumpLastContacted(person, tp.date)
                result.created += 1
                result.people.insert(person.uuid)
            }
            store.markSeen(seenKey)
        }
        ctx.saveIfNeeded()
        store.persist()
        if result.total > 0 { dedupeImported(in: ctx) }
        return result
    }

    static func dayKey(_ tp: ImportedTouchpoint, person: Person) -> String {
        "\(tp.source.rawValue):\(tp.channel.rawValue):\(person.uuid.uuidString):\(dayString(tp.date))"
    }

    /// One formatter per time zone instead of one per touchpoint (a DateFormatter per row made large
    /// history imports measurably slower). Formatting is thread-safe; the lock guards the cache.
    private static let dayFormatterLock = NSLock()
    nonisolated(unsafe) private static var dayFormatter: DateFormatter?
    private static func dayString(_ date: Date) -> String {
        dayFormatterLock.withLock {
            if dayFormatter == nil || dayFormatter?.timeZone != TimeZone.current {
                let f = DateFormatter()
                f.calendar = Calendar(identifier: .gregorian)
                f.locale = Locale(identifier: "en_US_POSIX")
                f.timeZone = .current
                f.dateFormat = "yyyy-MM-dd"
                dayFormatter = f
            }
            return dayFormatter!.string(from: date)
        }
    }

    private static func interaction(withExternalID key: String, in ctx: NSManagedObjectContext) -> Interaction? {
        let req = NSFetchRequest<Interaction>(entityName: "Interaction")
        req.predicate = NSPredicate(format: "externalID == %@", key)
        req.fetchLimit = 1
        return try? ctx.fetch(req).first
    }

    private static func bumpLastContacted(_ p: Person, _ date: Date) {
        guard date <= .now else { return }
        p.lastContactedAt = max(p.lastContactedAt ?? .distantPast, date)
    }

    static func durationText(_ seconds: Int) -> String {
        let m = seconds / 60
        return m >= 60 ? "\(m / 60)h \(m % 60)m" : m > 0 ? "\(m) min" : "\(seconds)s"
    }

    /// Two devices can create the same keyed interaction before iCloud syncs; keep one (the highest count).
    static func dedupeImported(in ctx: NSManagedObjectContext) {
        let req = NSFetchRequest<Interaction>(entityName: "Interaction")
        req.predicate = NSPredicate(format: "externalID != nil AND externalID != ''")
        let all = (try? ctx.fetch(req)) ?? []
        var changed = false
        for (_, dupes) in Dictionary(grouping: all, by: { $0.externalID ?? "" }) where dupes.count > 1 {
            let keep = dupes.max { $0.messageCount < $1.messageCount }!
            for d in dupes where d != keep { ctx.delete(d); changed = true }
        }
        if changed { ctx.saveIfNeeded() }
    }

    // MARK: Disconnect

    /// Deletes everything a source imported and recomputes "last contacted" for the people it touched.
    @MainActor
    @discardableResult
    static func deleteImported(from source: ConnectorSource, in ctx: NSManagedObjectContext = PersistenceController.shared.viewContext) -> Int {
        let req = NSFetchRequest<Interaction>(entityName: "Interaction")
        req.predicate = NSPredicate(format: "source == %@", source.rawValue)
        let items = (try? ctx.fetch(req)) ?? []
        let people = Set(items.compactMap(\.person))
        items.forEach(ctx.delete)
        ctx.processPendingChanges()
        for p in people {
            p.lastContactedAt = p.interactionList
                .filter { $0.interactionKind != .note && $0.interactionKind != .lifeEvent }
                .compactMap(\.date).max()
        }
        ctx.saveIfNeeded()
        ConnectorStateStore.shared.reset(source)
        SyncCoordinator.shared.scheduleDerivedRefresh()
        return items.count
    }

    @MainActor
    static func importedCount(from source: ConnectorSource, in ctx: NSManagedObjectContext = PersistenceController.shared.viewContext) -> Int {
        let req = NSFetchRequest<Interaction>(entityName: "Interaction")
        req.predicate = NSPredicate(format: "source == %@", source.rawValue)
        return (try? ctx.count(for: req)) ?? 0
    }
}

/// Resolves raw handles (emails, phone numbers, names) to people.
final class PersonResolver {
    private var byEmail: [String: Person] = [:]
    private var byPhone: [String: Person] = [:]
    private var byName: [String: [Person]] = [:]
    private var byID: [UUID: Person] = [:]
    private var selfHandles = Set<String>()

    init(people: [Person]) {
        for p in people {
            if let id = p.id, !p.isMe { byID[id] = p }
            let emails = p.emailList.compactMap { $0.value?.lowercased() }.filter { $0.contains("@") }
            let phones = p.phoneList.compactMap(\.value).map(PhoneNormalizer.normalize).filter { $0.count >= 6 }
            if p.isMe {
                selfHandles.formUnion(emails)
                selfHandles.formUnion(phones)
                continue
            }
            for e in emails where byEmail[e] == nil { byEmail[e] = p }
            for ph in phones where byPhone[ph] == nil { byPhone[ph] = p }
            let key = ContactMatcher.nameKey(p.givenName ?? "", p.familyName ?? "")
            if key.contains(" ") { byName[key, default: []].append(p) }
        }
    }

    func person(id: UUID) -> Person? { byID[id] }

    func resolve(handles: [String], names: [String] = []) -> [Person] {
        var out: [Person] = []
        func add(_ p: Person?) { if let p, !out.contains(p) { out.append(p) } }
        for raw in handles {
            let h = Self.clean(raw)
            if h.contains("@") {
                guard !selfHandles.contains(h) else { continue }
                add(byEmail[h])
            } else {
                let digits = PhoneNormalizer.normalize(h)
                guard digits.count >= 6, !selfHandles.contains(digits) else { continue }
                add(byPhone[digits])
            }
        }
        if out.isEmpty {
            for n in names {
                let parts = n.split(separator: " ").map(String.init)
                let key = ContactMatcher.nameKey(parts.first ?? "", parts.dropFirst().joined(separator: " "))
                if key.contains(" "), let matches = byName[key], matches.count == 1 { add(matches[0]) }
            }
        }
        return out
    }

    /// Resolves the free-form sender string from a Shortcuts trigger: "Priya Shah <priya@x.com>", "+1 415…", or a name.
    func resolve(sender: String) -> Person? {
        let s = sender.trimmingCharacters(in: .whitespacesAndNewlines)
        if let lt = s.firstIndex(of: "<"), let gt = s.lastIndex(of: ">"), lt < gt {
            let address = String(s[s.index(after: lt)..<gt])
            let name = s[..<lt].trimmingCharacters(in: CharacterSet(charactersIn: " \""))
            return resolve(handles: [address], names: [name]).first
        }
        if s.contains("@") || s.filter(\.isNumber).count >= 6 { return resolve(handles: [s]).first }
        return resolve(handles: [], names: [s]).first
    }

    static func clean(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if s.hasPrefix("mailto:") { s.removeFirst(7) }
        if s.hasPrefix("tel:") { s.removeFirst(4) }
        return s
    }
}
