import CoreData
import Foundation

// MARK: - Briefing values

enum ReplyChannel: String, Sendable, Equatable {
    case whatsapp, messages

    var title: String { self == .whatsapp ? "WhatsApp" : "Messages" }
}

/// One line of the briefing. Everything a row shows or does, as values (built off the main thread).
struct ForYouItem: Identifiable, Equatable, Sendable {
    enum Kind: String, CaseIterable, Sendable {
        // Section order = priority.
        case waiting, meeting, promise, celebration, lifeUpdate, drifting, travel, lookBack

        var sectionTitle: String {
            switch self {
            case .waiting: "Waiting on you"
            case .meeting: "Today"
            case .promise: "Promises"
            case .celebration: "Celebrations this week"
            case .lifeUpdate: "Life updates"
            case .drifting: "Drifting"
            case .travel: "Travel"
            case .lookBack: "Look back"
            }
        }

        /// Most items a section shows.
        var cap: Int {
            switch self {
            case .lifeUpdate: 2
            case .travel, .lookBack: 1
            default: 3
            }
        }

        /// Only these offer "Draft", and only on tap.
        var canDraft: Bool { self == .waiting || self == .celebration || self == .lifeUpdate }
    }

    /// Stable key: what Done and Snooze remember.
    var id: String
    var kind: Kind
    var personID: NSManagedObjectID
    var personUUID: UUID
    var firstName: String
    var name: String
    /// Main line ("Rahul Mehta", "You said you'd send Neha the deck").
    var title: String
    /// Why it's here: concrete and true ("Rahul messaged you on WhatsApp 2 days ago").
    var reason: String
    /// The date ranking uses: the message, the meeting, the celebration, the evidence.
    var date: Date
    var closeness: Closeness = .other
    var contactDaysLastYear = 0
    var phone: String?
    var channel: ReplyChannel?
    var symbol = "circle"
    /// Promises and life updates: the fact's object URI.
    var factURI: URL?
    /// Celebrations: "Birthday", "Anniversary"…
    var occasion: String?
    /// Today: the event, and a one-line brief filled in on the main actor.
    var eventID: String?
    var brief: String?
    /// Travel: the city it's about.
    var city: String?
    /// Items about a moment rather than a person: event mode, Year in People.
    var special: Special?

    enum Special: Equatable, Sendable {
        /// "At <event>? Turn on event mode", with the event's name.
        case eventMode(String)
        /// The Year in People recap for this year.
        case yearInPeople(Int)
    }

    /// Travel, event mode and Year in People aren't about one person, so they don't take anyone's slot.
    var isAboutAPerson: Bool { kind != .travel && special == nil }
}

struct ForYouSection: Identifiable, Equatable, Sendable {
    var kind: ForYouItem.Kind
    var items: [ForYouItem]
    var id: String { kind.rawValue }
    var title: String { kind.sectionTitle }
}

struct ForYouBriefing: Equatable, Sendable {
    var sections: [ForYouSection] = []
    /// For the calm empty state: the next thing coming ("Rahul's birthday · Tue 3 Dec").
    var nextUp: String?
    var computedAt: Date = .distantPast

    static let empty = ForYouBriefing()

    var items: [ForYouItem] { sections.flatMap(\.items) }
    var isEmpty: Bool { sections.isEmpty }
    func section(_ kind: ForYouItem.Kind) -> ForYouSection? { sections.first { $0.kind == kind } }
}

// MARK: - Assembly

enum ForYouEngine {
    /// A briefing, not a feed.
    static let maxItems = 8

    /// Ranks each section, drops hidden items, items without a reason and repeats of a person, then fills
    /// sections in priority order up to `maxItems`. Empty sections are left out.
    static func assemble(_ candidates: [ForYouItem.Kind: [ForYouItem]], hidden: Set<String> = [], nextUp: String? = nil,
                         now: Date = .now) -> ForYouBriefing {
        var seen = Set<UUID>()
        var total = 0
        var sections: [ForYouSection] = []
        for kind in ForYouItem.Kind.allCases {
            guard total < maxItems else { break }
            var picked: [ForYouItem] = []
            for item in rank(candidates[kind] ?? [], kind: kind) {
                guard picked.count < kind.cap, total + picked.count < maxItems else { break }
                // Travel, event mode and Year in People aren't about a person, so they don't take anyone's one slot.
                guard !hidden.contains(item.id), !item.reason.trimmingCharacters(in: .whitespaces).isEmpty,
                      !item.isAboutAPerson || !seen.contains(item.personUUID) else { continue }
                if item.isAboutAPerson { seen.insert(item.personUUID) }
                picked.append(item)
            }
            if !picked.isEmpty {
                sections.append(ForYouSection(kind: kind, items: picked))
                total += picked.count
            }
        }
        return ForYouBriefing(sections: sections, nextUp: sections.isEmpty ? nextUp : nil, computedAt: now)
    }

    static func rank(_ items: [ForYouItem], kind: ForYouItem.Kind) -> [ForYouItem] {
        items.sorted { a, b in
            switch kind {
            case .waiting:
                // Closest first; outside your circles, who you talk to most; then the newest message.
                if a.closeness != b.closeness { return a.closeness < b.closeness }
                if a.closeness == .other, a.contactDaysLastYear != b.contactDaysLastYear { return a.contactDaysLastYear > b.contactDaysLastYear }
                return a.date > b.date
            case .meeting, .travel, .lookBack:
                return a.date < b.date
            case .promise, .lifeUpdate:
                return a.date > b.date
            case .celebration:
                if a.date != b.date { return a.date < b.date }
                return a.closeness < b.closeness
            case .drifting:
                if a.closeness != b.closeness { return a.closeness < b.closeness }
                return a.contactDaysLastYear > b.contactDaysLastYear
            }
        }
    }
}

// MARK: - Done & snooze

/// What the user finished or snoozed, per item key. Synced through iCloud key-value storage (one small
/// dictionary; expired entries are pruned).
@MainActor
final class ForYouActions {
    static let shared = ForYouActions()
    private static let key = "forYou.hidden.v1"
    private var until: [String: Date] = [:]
    private let kvs = NSUbiquitousKeyValueStore.default
    private var observer: NSObjectProtocol?
    /// Called after any change (local or from another device).
    var onChange: (() -> Void)?

    private init() {
        load()
        observer = NotificationCenter.default.addObserver(forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification, object: kvs, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.load()
                self?.onChange?()
            }
        }
    }

    func hiddenKeys(now: Date = .now) -> Set<String> { Set(until.filter { $0.value > now }.keys) }

    func done(_ id: String, keepFor days: Int = 45) { hide(id, until: Calendar.current.date(byAdding: .day, value: days, to: .now) ?? .now) }
    func snooze(_ id: String, days: Int) { hide(id, until: Calendar.current.date(byAdding: .day, value: days, to: .now) ?? .now) }

    func hide(_ id: String, until date: Date) {
        until[id] = date
        prune()
        save()
        onChange?()
    }

    private func prune(now: Date = .now) {
        until = until.filter { $0.value > now }
        // Stay far below the key-value store's limits.
        if until.count > 400 { until = Dictionary(uniqueKeysWithValues: until.sorted { $0.value > $1.value }.prefix(400).map { ($0.key, $0.value) }) }
    }

    private func load() {
        let raw = (kvs.dictionary(forKey: Self.key) ?? UserDefaults.standard.dictionary(forKey: Self.key)) as? [String: Double] ?? [:]
        until = raw.mapValues { Date(timeIntervalSince1970: $0) }
        prune()
    }

    private func save() {
        let raw = until.mapValues(\.timeIntervalSince1970)
        kvs.set(raw, forKey: Self.key)
        UserDefaults.standard.set(raw, forKey: Self.key)
    }
}
