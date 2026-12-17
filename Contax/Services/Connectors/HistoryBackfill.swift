import CoreData
import EventKit
import Foundation
import Observation

// MARK: - Calendar title matching

/// Finds people named in event titles ("Lunch w/ Priya", "Call with Rahul S", "Mom bday").
/// Word boundaries only; a first name shared by several people is skipped unless the full name,
/// a last-name initial, a unique nickname or a relation word ("mom") pins it down.
struct CalendarTitleMatcher {
    struct Entry {
        var id: UUID
        var givenName: String
        var familyName: String = ""
        var nickname: String = ""
        /// Extra unique words for this person, e.g. "mom" for the parent on your card.
        var aliases: [String] = []
    }

    /// Real names that are also everyday words in titles.
    static let ambiguousWords: Set<String> = [
        "will", "may", "june", "april", "august", "mark", "bill", "grace", "hope", "joy", "faith", "summer", "sunny", "chase",
        "frank", "rich", "art", "guy", "ray", "dean", "drew", "sky", "star", "pat", "rose", "amber", "jade", "ruby", "rob",
        "max", "miles", "justice", "lane", "brook", "page", "paige", "dawn", "eve", "autumn", "holly", "ivy", "iris", "ash",
        "jack", "don", "gene", "jay", "kai", "lily", "olive", "taylor", "hunter", "bishop", "king", "prince", "young", "long",
    ]

    private var phrases: [[String]: Set<UUID>] = [:]
    private var maxLength = 1

    init(entries: [Entry], selfFirstName: String? = nil) {
        let me = selfFirstName.map(Self.tokens)?.first
        func add(_ words: [String], _ id: UUID) {
            guard !words.isEmpty else { return }
            phrases[words, default: []].insert(id)
            maxLength = max(maxLength, words.count)
        }
        for e in entries {
            let g = Self.tokens(e.givenName), f = Self.tokens(e.familyName), n = Self.tokens(e.nickname)
            if !g.isEmpty, !f.isEmpty {
                add(g + f, e.id)
                if let initial = f.first?.first { add(g + [String(initial)], e.id) }
            }
            if !n.isEmpty, n != g, !(n.count == 1 && Self.ambiguousWords.contains(n[0])) { add(n, e.id) }
            if !g.isEmpty {
                let single = g.count == 1 ? g[0] : nil
                let skip = single.map { $0.count < 2 || Self.ambiguousWords.contains($0) || $0 == me } ?? false
                if !skip { add(g, e.id) }
            }
            for a in e.aliases { add(Self.tokens(a), e.id) }
        }
    }

    /// Birthdays and anniversaries: about the person, not time spent with them.
    static let occasionWords: Set<String> = ["birthday", "bday", "bdy", "birthdays", "anniversary", "anniv", "anni", "jayanti", "barsi", "death", "puja"]
    /// Words that mean you were actually with them (or on a call).
    static let meetingWords: Set<String> = [
        "with", "w", "lunch", "dinner", "breakfast", "brunch", "coffee", "drinks", "drink", "tea", "chai", "meet", "meeting", "meetup",
        "call", "catch", "catchup", "visit", "visiting", "party", "celebration", "celebrate", "farewell", "movie", "movies",
        "trip", "hangout", "hang", "chat", "facetime", "zoom", "video", "sync", "1", "pick", "pickup", "drop", "dropoff",
    ]

    /// Lower-cased, diacritic-free words; possessives stripped ("Rahul's" → "rahul").
    static func tokens(_ text: String) -> [String] { taggedTokens(text).map(\.0) }

    /// Words plus whether each was possessive ("Princy's" → ("princy", true)).
    static func taggedTokens(_ text: String) -> [(String, Bool)] {
        text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current).lowercased()
            .replacingOccurrences(of: "’", with: "'")
            .split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == "'") })
            .map { tok -> (String, Bool) in
                var t = String(tok)
                var possessive = false
                if t.hasSuffix("'s") { t.removeLast(2); possessive = true }
                return (t.replacingOccurrences(of: "'", with: ""), possessive)
            }
            .filter { !$0.0.isEmpty }
    }

    /// People unambiguously named in the title. Longer phrases win ("Rahul Sharma" over "Rahul").
    ///
    /// Events *about* someone aren't time *with* them: "Princy's birthday", "Mom bday", "Princy's flight" are
    /// skipped unless the title also says you met ("Princy's birthday dinner", "Lunch with Mom").
    func match(_ title: String) -> [UUID] {
        let tagged = Self.taggedTokens(title)
        let words = tagged.map(\.0)
        guard !words.isEmpty else { return [] }
        let wordSet = Set(words)
        let together = !wordSet.isDisjoint(with: Self.meetingWords)
        if !together, !wordSet.isDisjoint(with: Self.occasionWords) { return [] }
        var used = [Bool](repeating: false, count: words.count)
        var out: [UUID] = []
        var possessiveOnly: [UUID: Bool] = [:]
        for len in stride(from: min(maxLength, words.count), through: 1, by: -1) {
            for start in 0...(words.count - len) {
                let range = start..<(start + len)
                guard !range.contains(where: { used[$0] }), let ids = phrases[Array(words[range])] else { continue }
                range.forEach { used[$0] = true }
                if ids.count == 1, let id = ids.first {
                    let poss = tagged[range.upperBound - 1].1
                    possessiveOnly[id] = (possessiveOnly[id] ?? true) && poss
                    if !out.contains(id) { out.append(id) }
                }
            }
        }
        // "Princy's dentist": named only as a possessive, nothing says you were together.
        if !together { out.removeAll { possessiveOnly[$0] == true } }
        return out
    }
}

// MARK: - Backfill results

/// What history import found, cumulatively, for the "Found 214 past touchpoints…" line.
struct HistoryBackfillSummary: Codable, Equatable {
    var touchpoints = 0
    var people: Set<String> = []
    var fromCalendar = false
    var whatsappChats = 0
    var fromMail = false
    var updatedAt = Date()
    /// The For You result card has been seen (or dismissed).
    var seen = false

    var text: String {
        var sources: [String] = []
        if fromCalendar { sources.append("your calendar") }
        if whatsappChats > 0 { sources.append(whatsappChats == 1 ? "1 WhatsApp chat" : "\(whatsappChats) WhatsApp chats") }
        if fromMail { sources.append("your mail") }
        let from = sources.isEmpty ? "" : " from " + ListFormatter.localizedString(byJoining: sources)
        guard touchpoints > 0 else { return "No past touchpoints found\(from) yet." }
        return "Found \(touchpoints) past touchpoint\(touchpoints == 1 ? "" : "s") with \(people.count) \(people.count == 1 ? "person" : "people")\(from)."
    }

    private static let key = "history.backfillSummary"

    static func load(_ defaults: UserDefaults = .standard) -> HistoryBackfillSummary? {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(HistoryBackfillSummary.self, from: $0) }
    }

    static func update(_ defaults: UserDefaults = .standard, _ change: (inout HistoryBackfillSummary) -> Void) {
        var s = load(defaults) ?? HistoryBackfillSummary()
        change(&s)
        s.updatedAt = .now
        if let d = try? JSONEncoder().encode(s) { defaults.set(d, forKey: key) }
    }

    /// After imported history is deleted the running total no longer holds.
    static func reset(_ defaults: UserDefaults = .standard) { defaults.removeObject(forKey: key) }

    static func record(_ r: InteractionImporter.Result, _ source: ConnectorSource, defaults: UserDefaults = .standard) {
        update(defaults) { s in
            s.touchpoints += r.created
            s.people.formUnion(r.people.map(\.uuidString))
            switch source {
            case .calendar: s.fromCalendar = true
            case .whatsapp: s.whatsappChats += 1
            case .imap, .gmail, .outlook: s.fromMail = true
            default: break
            }
            if r.created > 0 { s.seen = false }
        }
    }
}

// MARK: - Calendar backfill

/// One-time, two-year look back through the calendar, a month at a time. Logs meetings with
/// attendees who are in Contax and personal events that name someone ("Dinner with Mom").
/// Runs whenever calendar access is granted, independent of the forward "log meetings" toggle.
@MainActor
@Observable
final class HistoryBackfill {
    static let shared = HistoryBackfill()

    private(set) var isRunning = false
    private(set) var progress: Double = 0
    static let months = 24
    private static let doneKey = "backfill2y"

    static var calendarDone: Bool { ConnectorStateStore.shared.state(.calendar).cursors[doneKey] != nil }

    /// Words that mark routine blocks; recurring events with them are skipped.
    nonisolated static let routineWords: Set<String> = ["focus", "gym", "workout", "yoga", "pilates", "run", "running", "commute", "block", "blocked",
                                            "busy", "hold", "ooo", "lunch break", "deep", "study", "meditation", "swim", "training"]

    /// Runs in the background (connector scheduler) when access exists and it hasn't run yet.
    func runCalendarIfNeeded() async {
        guard CalendarService.shared.hasAccess, !Self.calendarDone, !isRunning else { return }
        _ = await runCalendar()
    }

    /// Asks for access if needed, then scans. Returns nil when access was refused or a scan is already running.
    func runCalendar(requestAccess: Bool = false, now: Date = .now) async -> InteractionImporter.Result? {
        if !CalendarService.shared.hasAccess {
            guard requestAccess, await CalendarService.shared.requestAccess() else { return nil }
        }
        guard !isRunning else { return nil }
        isRunning = true
        progress = 0
        defer { isRunning = false; progress = 1 }

        let ctx = PersistenceController.shared.viewContext
        let people = DataStore.allPeople(in: ctx)
        let matcher = Self.matcher(people: people, in: ctx)
        let service = CalendarService.shared
        let calendars = service.store.calendars(for: .event).filter(Self.isPersonalCalendar)
        guard !calendars.isEmpty else { return InteractionImporter.Result() }

        var touchpoints: [ImportedTouchpoint] = []
        let cal = Calendar.current
        var monthEnd = now
        for i in 0..<Self.months {
            guard let monthStart = cal.date(byAdding: .month, value: -1, to: monthEnd) else { break }
            let pred = service.store.predicateForEvents(withStart: monthStart, end: monthEnd, calendars: calendars)
            for event in service.store.events(matching: pred) {
                touchpoints += Self.touchpoints(for: event, matcher: matcher, now: now)
            }
            monthEnd = monthStart
            progress = Double(i + 1) / Double(Self.months)
            await Task.yield()
            if Task.isCancelled { return nil }
        }
        let result = await InteractionImporter.ingest(touchpoints)
        ConnectorStateStore.shared.update(.calendar) { $0.cursors[Self.doneKey] = ISO8601DateFormatter().string(from: now) }
        HistoryBackfillSummary.record(result, .calendar)
        return result
    }

    static func isPersonalCalendar(_ c: EKCalendar) -> Bool {
        guard c.type != .birthday, c.type != .subscription else { return false }
        let t = c.title.lowercased()
        return !t.contains("holiday") && !t.contains("birthdays")
    }

    static func touchpoints(for event: EKEvent, matcher: CalendarTitleMatcher, now: Date) -> [ImportedTouchpoint] {
        guard !event.isAllDay, (event.endDate ?? event.startDate) <= now, CalendarConnector.attended(event) else { return [] }
        let title = event.title ?? ""
        if event.hasRecurrenceRules, isRoutine(title) { return [] }
        var out = CalendarConnector.touchpoints(for: event, now: now)
        let named = matcher.match(title)
        guard !named.isEmpty else { return out }
        let base = event.calendarItemExternalIdentifier ?? event.eventIdentifier ?? UUID().uuidString
        let id = "\(base)@\(Int(event.startDate.timeIntervalSince1970))"
        let channel = channel(title: title, texts: [event.location, event.notes, event.url?.absoluteString])
        for person in named {
            out.append(ImportedTouchpoint(handles: [], date: event.startDate, channel: channel, direction: .both, source: .calendar,
                                          externalID: "\(id)#title:\(person.uuidString)", title: title,
                                          durationSeconds: Int((event.endDate ?? event.startDate).timeIntervalSince(event.startDate)),
                                          personIDs: [person]))
        }
        return out
    }

    nonisolated static func isRoutine(_ title: String) -> Bool {
        let words = CalendarTitleMatcher.tokens(title)
        return words.contains(where: routineWords.contains)
    }

    nonisolated static func channel(title: String, texts: [String?]) -> ImportedTouchpoint.Channel {
        let words = Set(CalendarTitleMatcher.tokens(title))
        if !words.isDisjoint(with: ["facetime", "zoom", "video", "teams", "meet"]) || CalendarConnector.isVideoCall(texts: texts) { return .video }
        if !words.isDisjoint(with: ["call", "phone", "ring", "catchup"]) { return .call }
        return .meeting
    }

    /// Builds the matcher from everyone in Contax, with relation words from your own card.
    static func matcher(people: [Person], in ctx: NSManagedObjectContext) -> CalendarTitleMatcher {
        let userName = Preferences.shared.userName
        let selfs = CircleSuggester.selfCards(in: ctx, people: people, userName: userName)
        let relations = CircleSuggester.relationsToMe(people: people, selfCards: selfs)
        let selfIDs = Set(selfs.compactMap(\.id))
        let relatedNames: [UUID: [String]] = selfs.reduce(into: [:]) { acc, card in
            for r in card.relationshipList { if let id = r.otherPersonID { acc[id, default: []].append(r.otherName ?? "") } }
        }
        let entries = people.filter { !$0.isMe && !selfIDs.contains($0.uuid) }.map { p -> CalendarTitleMatcher.Entry in
            var aliases: [String] = []
            let nameWords = Set(FamilySignals.words(p.givenName ?? "") + FamilySignals.words(p.nickname ?? "")
                                + (relatedNames[p.uuid] ?? []).flatMap(FamilySignals.words))
            switch relations[p.uuid] {
            case "spouse", "partner": aliases += ["wife", "wifey", "husband", "hubby"]
            case "parent":
                if !nameWords.isDisjoint(with: FamilySignals.momWords) { aliases += FamilySignals.momWords }
                if !nameWords.isDisjoint(with: FamilySignals.dadWords) { aliases += FamilySignals.dadWords }
            default: break
            }
            return .init(id: p.uuid, givenName: p.givenName ?? "", familyName: p.familyName ?? "", nickname: p.nickname ?? "", aliases: aliases)
        }
        let first = (DataStore.me(in: ctx)?.givenName).flatMap { $0.isEmpty ? nil : $0 } ?? userName.split(separator: " ").first.map(String.init)
        return CalendarTitleMatcher(entries: entries, selfFirstName: first)
    }
}

// MARK: - WhatsApp import

/// Turns a parsed WhatsApp export into touchpoints: one per day for a 1:1 chat (with direction and
/// message count), and one per matched participant per day for group chats (marked "Group chat",
/// which counts for less when suggesting circles).
enum WhatsAppImport {
    static let groupSummary = "Group chat"

    struct Plan {
        var chat: WhatsAppChat
        /// The sender name that is you, if known.
        var me: String?
        /// Sender → person.
        var matches: [String: UUID]
        var isGroup: Bool { chat.isGroup }
        /// 1:1 chats: the other sender.
        var partner: String? { chat.isGroup ? nil : chat.senders.first { $0 != me } }
    }

    /// Guesses who is who: you by name, the other person by the file name or their sender name.
    @MainActor
    static func plan(for chat: WhatsAppChat, people: [Person], in ctx: NSManagedObjectContext, userName: String) -> Plan {
        let index = NameIndex(people: people)
        let resolver = PersonResolver(people: people)
        let meNames: Set<String> = {
            var s = Set<String>()
            if !userName.isEmpty { s.insert(userName.folded); if let f = userName.split(separator: " ").first { s.insert(String(f).folded) } }
            if let me = DataStore.me(in: ctx) {
                s.insert(me.displayName.folded)
                if let g = me.givenName, !g.isEmpty { s.insert(g.folded) }
            }
            s.insert("you")
            return s
        }()
        var me = chat.senders.first { meNames.contains($0.folded) }
        var matches: [String: UUID] = [:]
        for sender in chat.senders where sender != me {
            if let id = index.uniqueMatch(sender) { matches[sender] = id; continue }
            if sender.filter(\.isNumber).count >= 6, let p = resolver.resolve(handles: [sender]).first { matches[sender] = p.uuid }
        }
        if !chat.isGroup {
            // The chat is named after the other person.
            if let name = chat.chatName {
                let partner = chat.senders.first { $0.folded == name.folded } ?? (chat.senders.count == 2 ? chat.senders.first { $0 != me && matches[$0] != nil } : nil)
                if let partner {
                    if me == nil { me = chat.senders.first { $0 != partner } }
                    if matches[partner] == nil, let id = index.uniqueMatch(name) { matches[partner] = id }
                } else if chat.senders.count == 1, let id = index.uniqueMatch(name) {
                    // Only one side wrote: if it's you, attribute to the chat partner.
                    if me != nil { matches["__partner__"] = id }
                }
            }
            if me == nil, chat.senders.count == 2 {
                let unmatched = chat.senders.filter { matches[$0] == nil }
                if unmatched.count == 1 { me = unmatched[0] }
            }
            if let me { matches[me] = nil }
        }
        return Plan(chat: chat, me: me, matches: matches)
    }

    /// Pure: touchpoints for a plan. `partnerID` overrides the 1:1 match (confirmed in the UI).
    ///
    /// Keys are deterministic so re-imports are incremental and other sources converge:
    ///
    ///     whatsapp:<personUUID>:<yyyy-MM-dd>:<in|out>
    ///
    /// one interaction per person, local calendar day and direction ("in" = they wrote, "out" = you wrote),
    /// whose `messageCount` is that day's count. A later export (or the Mac companion reading WhatsApp for
    /// Mac, which uses the same scheme) upserts the same keys: existing days get fresh counts, new days are
    /// added, nothing is duplicated. Group chats add a chat suffix so they never overwrite 1:1 counts:
    ///
    ///     whatsapp:<personUUID>:<yyyy-MM-dd>:in:g<chatKey>
    static func touchpoints(for plan: Plan, partnerID: UUID? = nil, now: Date = .now, calendar: Calendar = .current) -> [ImportedTouchpoint] {
        let chat = plan.chat
        var out: [ImportedTouchpoint] = []
        func when(_ day: Date) -> Date { min(day.addingTimeInterval(12 * 3600), now) }
        func tp(_ pid: UUID, _ day: Date, _ dir: ImportedTouchpoint.Direction, _ n: Int, suffix: String = "", summary: String? = nil) -> ImportedTouchpoint {
            ImportedTouchpoint(handles: [], date: when(day), channel: .message, direction: dir, source: .whatsapp,
                               externalID: key(person: pid.uuidString, day: day, direction: dir, calendar: calendar) + suffix,
                               personIDs: [pid], count: n, summary: summary, upsert: true)
        }

        if !chat.isGroup {
            guard let pid = partnerID ?? plan.partner.flatMap({ plan.matches[$0] }) ?? plan.matches["__partner__"] else { return [] }
            for (day, counts) in chat.days {
                let mine = plan.me.map { counts[$0] ?? 0 } ?? 0
                let theirs = counts.values.reduce(0, +) - mine
                if theirs > 0 { out.append(tp(pid, day, .incoming, theirs)) }
                if mine > 0 { out.append(tp(pid, day, .outgoing, mine)) }
            }
        } else {
            let suffix = ":g" + chatKey(chat)
            for (day, counts) in chat.days {
                for (sender, n) in counts where sender != plan.me && n > 0 {
                    guard let pid = plan.matches[sender] else { continue }
                    out.append(tp(pid, day, .incoming, n, suffix: suffix, summary: groupSummary))
                }
            }
        }
        return out.sorted { ($0.date, $0.externalID) < ($1.date, $1.externalID) }
    }

    /// `whatsapp:<personUUID or normalized phone>:<yyyy-MM-dd>:<in|out>`, the day in the given (local) calendar.
    static func key(person: String, day: Date, direction: ImportedTouchpoint.Direction, calendar: Calendar = .current) -> String {
        WhatsAppKeys.key(person: person, day: day, direction: direction, calendar: calendar)
    }

    /// Stable across re-exports of the same chat (FNV-1a over the chat name and participants).
    static func chatKey(_ chat: WhatsAppChat) -> String {
        let seed = (chat.chatName ?? "") + "|" + chat.senderCounts.keys.sorted().joined(separator: ",")
        var h: UInt64 = 0xcbf29ce484222325
        for b in seed.folded.utf8 { h ^= UInt64(b); h = h &* 0x100000001b3 }
        return String(h, radix: 16)
    }

    @MainActor
    static func run(_ plan: Plan, partnerID: UUID? = nil) async -> InteractionImporter.Result {
        let tps = touchpoints(for: plan, partnerID: partnerID)
        let r = await InteractionImporter.ingest(tps)
        WhatsAppRefresh.recordImport(people: Set(tps.flatMap(\.personIDs)), through: plan.chat.lastDate ?? .now)
        ConnectorStateStore.shared.update(.whatsapp) { $0.enabled = true; $0.lastSync = .now }
        HistoryBackfillSummary.record(r, .whatsapp)
        return r
    }
}

// MARK: - WhatsApp refresh

/// WhatsApp has no live connection on iPhone: history only moves forward when the user re-exports,
/// or when the Mac companion (reading WhatsApp for Mac, same key scheme) logs it automatically.
/// Tracks, per person, when this iPhone last imported an export and how far it reached.
enum WhatsAppRefresh {
    static let refreshAfterDays = 30
    private static let importedKey = "whatsapp.importedAt"
    private static let throughKey = "whatsapp.importedThrough"
    private static let offeredKey = "whatsapp.refreshOfferedAt"

    static func recordImport(people: Set<UUID>, through: Date, now: Date = .now, defaults: UserDefaults = .standard) {
        var at = defaults.dictionary(forKey: importedKey) as? [String: Date] ?? [:]
        var th = defaults.dictionary(forKey: throughKey) as? [String: Date] ?? [:]
        for id in people {
            at[id.uuidString] = now
            th[id.uuidString] = max(th[id.uuidString] ?? .distantPast, through)
        }
        defaults.set(at, forKey: importedKey)
        defaults.set(th, forKey: throughKey)
    }

    static func lastImport(_ p: Person, defaults: UserDefaults = .standard) -> Date? {
        (defaults.dictionary(forKey: importedKey) as? [String: Date])?[p.uuid.uuidString]
    }

    /// The Mac companion is keeping WhatsApp current: a WhatsApp touchpoint from the last 14 days that's
    /// newer than anything an export on this iPhone covered.
    static func companionActive(_ people: [Person], now: Date = .now, defaults: UserDefaults = .standard) -> Bool {
        let through = defaults.dictionary(forKey: throughKey) as? [String: Date] ?? [:]
        let recent = now.addingTimeInterval(-14 * 86_400)
        for p in people {
            let covered = through[p.uuid.uuidString] ?? .distantPast
            if p.interactionList.contains(where: { i in
                (i.source == ConnectorSource.whatsapp.rawValue || i.source == ConnectorSource.macWhatsApp.rawValue)
                    && (i.date ?? .distantPast) > max(covered, recent)
            }) { return true }
        }
        return false
    }

    /// Core/Circle people whose chat was imported here more than ~30 days ago.
    static func stale(_ people: [Person], now: Date = .now, defaults: UserDefaults = .standard) -> [Person] {
        people.filter { p in
            guard (p.accessLevel?.accessRank ?? 9) <= 2, let last = lastImport(p, defaults: defaults) else { return false }
            return now.timeIntervalSince(last) > Double(refreshAfterDays) * 86_400
        }
    }

    static func shouldNudge(_ p: Person, all: [Person], now: Date = .now, defaults: UserDefaults = .standard) -> Bool {
        !stale([p], now: now, defaults: defaults).isEmpty && !companionActive([p], now: now, defaults: defaults)
    }

    /// For You: at most once every ~30 days (it stays for the day it was first offered).
    static func shouldOfferCard(_ people: [Person], now: Date = .now, defaults: UserDefaults = .standard) -> Bool {
        if let offered = defaults.object(forKey: offeredKey) as? Date {
            if Calendar.current.isDate(offered, inSameDayAs: now) { return true }
            if now.timeIntervalSince(offered) < Double(refreshAfterDays) * 86_400 { return false }
        }
        return !stale(people, now: now, defaults: defaults).isEmpty && !companionActive(people, now: now, defaults: defaults)
    }

    static func markOffered(now: Date = .now, defaults: UserDefaults = .standard) {
        if let offered = defaults.object(forKey: offeredKey) as? Date, Calendar.current.isDate(offered, inSameDayAs: now) { return }
        defaults.set(now, forKey: offeredKey)
    }

    static let explainer = "WhatsApp doesn't have a live connection on iPhone, so Contax only knows what you've exported. Export the chat again (Without Media) to bring it up to date, or use the Contax Mac companion with WhatsApp for Mac to keep it updated automatically."
}
