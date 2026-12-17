import Foundation

/// "Get back in touch" — the proactive part of Contax. Ranks people by how overdue a
/// check-in is relative to their circle's cadence, plus a daily "rediscover" pick of people
/// you may have forgotten about.
enum ReconnectEngine {
    struct Suggestion: Identifiable {
        var id: ObjectIdentifier { ObjectIdentifier(person) }
        let person: Person
        let reason: String
        let score: Double
        let kind: Kind
        enum Kind { case overdue, rediscover, incomplete, newContact }
    }

    static func suggestions(from people: [Person], limit: Int = 10, now: Date = .now) -> [Suggestion] {
        guard !FocusFilterState.pauseNudges else { return [] }
        var out: [Suggestion] = []
        for p in people where p.isDueForReconnect && FocusFilterState.allows(p) {
            let interval = Double(max(p.effectiveReconnectDays, 1))
            let ratio = Double(p.daysSinceTouch) / interval
            let reason = p.isFamilyMember ? "\(p.reachOutPhrase) · \(sinceLastContact(p, suffix: "since you talked"))" : sinceLastContact(p)
            // Family drifts matter more than acquaintances at the same ratio.
            out.append(.init(person: p, reason: reason, score: ratio * (p.isFamilyMember ? 1.5 : 1), kind: .overdue))
        }
        out.sort { $0.score > $1.score }
        return Array(out.prefix(limit))
    }

    /// Deterministic per-day picks of long-untouched people (like a "For You" feed).
    static func rediscover(from people: [Person], count: Int = 3, now: Date = .now) -> [Suggestion] {
        guard !FocusFilterState.pauseNudges else { return [] }
        let candidates = people.filter { p in
            FocusFilterState.allows(p) &&
            !p.isDueForReconnect && p.daysSinceTouch > 120 && (p.snoozedUntil ?? .distantPast) < now
                && !p.isPartner && !p.isConfirmedFamily && !p.lastTouchIsWeak
                // Close people with no history get "When did you last talk?" instead of a "remember them?" pick.
                && (p.hasLoggedContact || ((p.accessLevel?.accessRank ?? 9) > 2 && !p.isFamilyMember))
                && (!p.phoneList.isEmpty || !p.emailList.isEmpty)
        }
        guard !candidates.isEmpty else { return [] }
        let day = Calendar.current.ordinality(of: .day, in: .era, for: now) ?? 0
        var rng = SeededGenerator(seed: UInt64(day))
        let picks = candidates.shuffled(using: &rng).prefix(count)
        return picks.map { p in
            let context: String
            if let e = p.metEvent, !e.isEmpty { context = "You met at \(e)" }
            else if let o = p.organization, !o.isEmpty { context = p.jobTitle?.isEmpty == false ? "\(p.jobTitle!) at \(o)" : "Works at \(o)" }
            else { context = "Added \(p.createdAt?.formatted(.dateTime.month(.wide).year()) ?? "a while ago")" }
            return Suggestion(person: p, reason: context, score: 0, kind: .rediscover)
        }
    }

    /// The one phrase every screen uses for "how long since you talked". Never shows a number
    /// for people with nothing logged (e.g. imported before Contax).
    static func sinceLastContact(_ p: Person, suffix: String = "since you last connected") -> String {
        guard p.hasLoggedContact, !p.lastTouchIsWeak else { return "Not sure when you last talked" }
        let duration = humanDuration(days: p.daysSinceTouch)
        if p.lastTouchIsEstimate { return duration == "Today" ? "Talked recently (your estimate)" : "About \(duration.lowercased()) \(suffix) (your estimate)" }
        return "\(duration) \(suffix)"
    }

    static func humanDuration(days: Int) -> String {
        switch days {
        case 36_500...: "A long time"
        case ..<1: "Today"
        case 1: "1 day"
        case 2..<14: "\(days) days"
        case 14..<60: "\(days / 7) weeks"
        case 60..<365: "\(days / 30) months"
        default: days / 365 == 1 ? "Over a year" : "\(days / 365) years"
        }
    }
}

struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed &+ 0x9E3779B97F4A7C15 }
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}
