import CoreData
import Foundation

/// "When did you last talk?" — a one-tap estimate for people whose history Contax can't see
/// (iOS doesn't share Messages or call history). An answer becomes an estimated touchpoint
/// (`source == "estimate"`, kind `.catchUp`) so circle cadences have something real to measure from.
enum LastTalkedAnswer: String, CaseIterable, Identifiable {
    case thisWeek, thisMonth, fewMonths, thisYear, longer, notSure
    var id: String { rawValue }

    var title: String {
        switch self {
        case .thisWeek: "This week"
        case .thisMonth: "This month"
        case .fewMonths: "A few months"
        case .thisYear: "This year"
        case .longer: "Longer"
        case .notSure: "Not sure"
        }
    }

    /// Midpoint-ish estimate of how long ago, in days. Nil for "Not sure".
    var estimatedDaysAgo: Int? {
        switch self {
        case .thisWeek: 3
        case .thisMonth: 14
        case .fewMonths: 75
        case .thisYear: 200
        case .longer: 540
        case .notSure: nil
        }
    }

    var summary: String {
        switch self {
        case .thisWeek: "Talked this week (your estimate)"
        case .thisMonth: "Talked this month (your estimate)"
        case .fewMonths: "Talked a few months ago (your estimate)"
        case .thisYear: "Talked earlier this year (your estimate)"
        case .longer: "Talked over a year ago (your estimate)"
        case .notSure: ""
        }
    }
}

enum LastTalked {
    static let dailyLimit = 3
    private static let notSureKey = "lastTalked.notSure"
    private static let answeredKey = "lastTalked.answered"

    /// Records an answer. Replaces an earlier estimate for the same person.
    @MainActor
    static func record(_ answer: LastTalkedAnswer, for person: Person, now: Date = .now, defaults: UserDefaults = .standard) {
        guard let ctx = person.managedObjectContext else { return }
        bumpAnswered(defaults: defaults, now: now)
        guard let days = answer.estimatedDaysAgo else {
            var map = defaults.dictionary(forKey: notSureKey) as? [String: Date] ?? [:]
            map[person.uuid.uuidString] = now
            defaults.set(map, forKey: notSureKey)
            return
        }
        for old in person.interactionList where old.source == ConnectorSource.estimate.rawValue { ctx.delete(old) }
        let i = Interaction(context: ctx)
        i.kind = InteractionKind.catchUp.rawValue
        i.date = Calendar.current.date(byAdding: .day, value: -days, to: now)
        i.summary = answer.summary
        i.source = ConnectorSource.estimate.rawValue
        i.externalID = "estimate:\(person.uuid.uuidString)"
        i.direction = ""
        i.messageCount = 1
        i.person = person
        ctx.processPendingChanges()
        ctx.saveIfNeeded()
    }

    /// "Not sure" answers are re-asked after 60 days.
    static func saidNotSureRecently(_ person: Person, now: Date = .now, defaults: UserDefaults = .standard) -> Bool {
        guard let map = defaults.dictionary(forKey: notSureKey) as? [String: Date], let d = map[person.uuid.uuidString] else { return false }
        return now.timeIntervalSince(d) < 60 * 86_400
    }

    static func answeredToday(now: Date = .now, defaults: UserDefaults = .standard) -> Int {
        guard let parts = defaults.string(forKey: answeredKey)?.split(separator: "|"), parts.count == 2,
              parts[0] == dayKey(now) else { return 0 }
        return Int(parts[1]) ?? 0
    }

    private static func bumpAnswered(defaults: UserDefaults, now: Date) {
        defaults.set("\(dayKey(now))|\(answeredToday(now: now, defaults: defaults) + 1)", forKey: answeredKey)
    }

    private static func dayKey(_ d: Date) -> String {
        let c = Calendar.current.dateComponents([.year, .month, .day], from: d)
        return "\(c.year ?? 0)-\(c.month ?? 0)-\(c.day ?? 0)"
    }

    /// People worth asking about: no known history, not recently "not sure". Core first, then family,
    /// then Circle; `includeLikely` adds uncircled people the favourites heuristic rates highly.
    @MainActor
    static func uncertainPeople(_ people: [Person], includeLikely: Bool = false, userName: String = "", now: Date = .now, defaults: UserDefaults = .standard) -> [Person] {
        var scored: [(Person, Double)] = []
        let me = includeLikely ? people.first?.managedObjectContext.flatMap { DataStore.me(in: $0) } : nil
        for p in people where !p.isMe && !p.isArchived && p.needsLastTalkedAsk && !saidNotSureRecently(p, now: now, defaults: defaults) {
            let rank = Int(p.accessLevel?.accessRank ?? 9)
            var score: Double
            switch rank {
            case 1: score = 300
            case 2: score = 200
            case 3: score = 50
            default: score = 0
            }
            if p.isFamilyMember { score += 250 }
            if p.isFavorite { score += 40 }
            if includeLikely, rank > 2 {
                score += FavouriteScorer.score(FavouriteScorer.signals(for: p, me: me, userName: userName)) * 8
            }
            if score >= 40 { scored.append((p, score)) }
        }
        return scored.sorted { $0.1 == $1.1 ? $0.0.sortKey < $1.0.sortKey : $0.1 > $1.1 }.map(\.0)
    }
}

extension ReconnectEngine {
    /// Today's "When did you last talk?" asks: at most three a day, the most important uncertain people first.
    @MainActor
    static func lastTalkedAsks(from people: [Person], now: Date = .now, defaults: UserDefaults = .standard) -> [Person] {
        let left = LastTalked.dailyLimit - LastTalked.answeredToday(now: now, defaults: defaults)
        guard left > 0, !FocusFilterState.pauseNudges else { return [] }
        return Array(LastTalked.uncertainPeople(people, now: now, defaults: defaults).filter {
            ($0.accessLevel?.accessRank ?? 9) <= 2 || $0.isFamilyMember
        }.prefix(left))
    }
}
