import CoreData
import CryptoKit
import Foundation

// Message insights: short facts and a "lately" line the Mac companion derives on device from your messages.
// Only these derived notes reach the main (contacts) store; message text never does.

enum FactStatus: String, Codable, Sendable {
    case accepted, suggested, dismissed, superseded
}

enum FactSource {
    static let manual = "manual"
    static let macMessages = "macMessages"
    static let macWhatsApp = "macWhatsApp"
    static let messageSources: Set<String> = [macMessages, macWhatsApp]
    static func isMessages(_ s: String?) -> Bool {
        guard let s, !s.isEmpty else { return false }
        return s.split(separator: ",").contains { messageSources.contains(String($0)) }
    }
}

/// What a message insight is about.
enum InsightKind: String, CaseIterable, Codable, Sendable {
    case job, location, family, health, education, interests, lifeEvent, upcomingDate, promiseMade, theyAsked, moneyOwed

    /// Only one current value makes sense: a newer one supersedes the older.
    var isSingleValued: Bool { self == .job || self == .location }
    /// Shown as a For You "open loop" card.
    var isOpenLoop: Bool { self == .promiseMade || self == .theyAsked }

    var factCategory: FactCategory {
        switch self {
        case .job, .education: .work
        case .family: .family
        case .health: .health
        case .interests: .likes
        case .location, .lifeEvent, .upcomingDate, .promiseMade, .theyAsked, .moneyOwed: .other
        }
    }

    var label: String {
        switch self {
        case .job: "Work"
        case .location: "Lives in"
        case .family: "Family"
        case .health: "Health"
        case .education: "Studies"
        case .interests: "Into"
        case .lifeEvent: "Life event"
        case .upcomingDate: "Coming up"
        case .promiseMade: "You said you'd"
        case .theyAsked: "They asked you"
        case .moneyOwed: "Money"
        }
    }

    var symbol: String {
        switch self {
        case .job: "briefcase.fill"
        case .location: "mappin.and.ellipse"
        case .family: "figure.2.and.child.holdinghands"
        case .health: "cross.case.fill"
        case .education: "graduationcap.fill"
        case .interests: "heart.fill"
        case .lifeEvent: "sparkle"
        case .upcomingDate: "calendar"
        case .promiseMade: "checklist"
        case .theyAsked: "questionmark.bubble.fill"
        case .moneyOwed: "indianrupeesign.circle.fill"
        }
    }

    /// Words the model may use for a category ("job/work", "location/move"…).
    static func parse(_ raw: String) -> InsightKind? {
        let s = raw.lowercased().filter { $0.isLetter }
        if let k = InsightKind.allCases.first(where: { $0.rawValue.lowercased() == s }) { return k }
        switch s {
        case "work", "jobwork", "career": return .job
        case "move", "locationmove", "city", "moved": return .location
        case "interestspreferences", "interest", "preferences", "hobby", "hobbies": return .interests
        case "lifeevents", "event": return .lifeEvent
        case "upcoming", "date", "upcomingdates": return .upcomingDate
        case "promise", "promiseyoumade", "openlooppromiseyoumade", "youpromised": return .promiseMade
        case "theyasked", "openlooptheyasked", "request", "ask": return .theyAsked
        case "money", "owed", "debt": return .moneyOwed
        case "school", "study", "studies": return .education
        default: return nil
        }
    }
}

enum InsightKeys {
    /// Lower-case, diacritic-free, punctuation-free, single-spaced.
    static func normalize(_ v: String) -> String {
        let folded = v.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        let cleaned = folded.map { $0.isLetter || $0.isNumber ? $0 : " " }
        return String(cleaned).split(separator: " ").joined(separator: " ")
    }

    /// Deterministic per person + kind + normalized value, so every Mac produces the same key.
    static func key(person: UUID, kind: InsightKind, value: String) -> String {
        let raw = "\(person.uuidString.lowercased())|\(kind.rawValue)|\(normalize(value))"
        let d = SHA256.hash(data: Data(raw.utf8))
        return "msgfact:" + d.prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    /// Same thing said differently: equal, one contains the other, or most words shared.
    static func isSimilar(_ a: String, _ b: String) -> Bool {
        let na = normalize(a), nb = normalize(b)
        guard !na.isEmpty, !nb.isEmpty else { return false }
        if na == nb || na.contains(nb) || nb.contains(na) { return true }
        let stop: Set<String> = ["a", "an", "the", "at", "in", "to", "of", "for", "and", "her", "his", "their", "new", "is", "on"]
        let ta = Set(na.split(separator: " ").map(String.init)).subtracting(stop)
        let tb = Set(nb.split(separator: " ").map(String.init)).subtracting(stop)
        guard !ta.isEmpty, !tb.isEmpty else { return false }
        return Double(ta.intersection(tb).count) / Double(ta.union(tb).count) >= 0.6
    }
}

/// Plans how new insight facts change a person's existing facts. Pure, so it's tested without Core Data.
enum InsightMerger {
    struct Candidate: Equatable, Sendable {
        var kind: InsightKind
        var value: String
        var confidence: Double
        var evidenceDate: Date
    }

    struct Existing: Equatable, Sendable {
        var key: String
        var kind: InsightKind?
        var value: String
        var confidence: Double
        var evidenceDate: Date?
        var status: FactStatus
        var isManual: Bool
    }

    enum Action: Equatable, Sendable {
        case insert(key: String, Candidate)
        /// Same fact seen again: newer evidence date / higher confidence.
        case refresh(key: String, confidence: Double, evidenceDate: Date)
        /// An older value of a single-valued kind (job, city) that the new one replaces.
        case supersede(key: String)
    }

    static func plan(person: UUID, candidates: [Candidate], existing: [Existing]) -> [Action] {
        var actions: [Action] = []
        var state = existing
        // Oldest first, so the newest single-valued fact wins.
        for c in candidates.sorted(by: { $0.evidenceDate < $1.evidenceDate }) {
            let sameKind = state.indices.filter { state[$0].kind == c.kind }
            // Manual facts with the same meaning: never touched, and nothing is added next to them.
            if state.contains(where: { $0.isManual && InsightKeys.isSimilar($0.value, c.value) }) { continue }
            if let i = sameKind.first(where: { !state[$0].isManual && InsightKeys.isSimilar(state[$0].value, c.value) }) {
                let e = state[i]
                // Dismissed stays dismissed; superseded stays superseded unless this is newer evidence for it.
                if e.status == .dismissed { continue }
                let date = max(e.evidenceDate ?? .distantPast, c.evidenceDate)
                let conf = max(e.confidence, c.confidence)
                if date != e.evidenceDate || conf != e.confidence {
                    actions.append(.refresh(key: e.key, confidence: conf, evidenceDate: date))
                    state[i].evidenceDate = date
                    state[i].confidence = conf
                }
                continue
            }
            if c.kind.isSingleValued {
                let live = sameKind.filter { !state[$0].isManual && [.suggested, .accepted].contains(state[$0].status) }
                // A newer value is already known: this one is stale.
                if live.contains(where: { (state[$0].evidenceDate ?? .distantPast) > c.evidenceDate }) { continue }
                for i in live {
                    actions.append(.supersede(key: state[i].key))
                    state[i].status = .superseded
                }
            }
            let key = InsightKeys.key(person: person, kind: c.kind, value: c.value)
            if state.contains(where: { $0.key == key }) { continue }
            actions.append(.insert(key: key, c))
            state.append(Existing(key: key, kind: c.kind, value: c.value, confidence: c.confidence, evidenceDate: c.evidenceDate,
                                  status: .suggested, isManual: false))
        }
        return actions
    }

    /// Applies a plan to a person's facts in their context. Facts you added by hand are never changed.
    static func apply(_ actions: [Action], to person: Person, source: String) {
        guard let ctx = person.managedObjectContext else { return }
        func fact(_ key: String) -> Fact? { person.allFacts.first { $0.externalKey == key && $0.isFromMessages } }
        for a in actions {
            switch a {
            case .insert(let key, let c):
                let f = Fact(context: ctx)
                f.category = c.kind.factCategory.rawValue
                f.label = c.kind.label
                f.value = c.value
                f.insightKind = c.kind.rawValue
                f.confidence = c.confidence
                f.evidenceDate = c.evidenceDate
                f.source = source
                f.status = FactStatus.suggested.rawValue
                f.externalKey = key
                f.sortIndex = Int16(clamping: person.allFacts.count)
                f.person = person
            case .refresh(let key, let conf, let date):
                guard let f = fact(key) else { continue }
                f.confidence = conf
                f.evidenceDate = date
            case .supersede(let key):
                guard let f = fact(key) else { continue }
                f.status = FactStatus.superseded.rawValue
            }
        }
    }

    /// Two Macs may add the same fact before they see each other's: keep one per key.
    static func removeDuplicates(for person: Person) {
        guard let ctx = person.managedObjectContext else { return }
        var seen: [String: Fact] = [:]
        for f in person.allFacts where f.isFromMessages {
            guard let k = f.externalKey else { continue }
            if let kept = seen[k] {
                // Prefer the one the user acted on.
                if kept.factStatus == .suggested && f.factStatus != .suggested { ctx.delete(kept); seen[k] = f } else { ctx.delete(f) }
            } else {
                seen[k] = f
            }
        }
    }
}

extension Person {
    /// Message insights waiting for accept / dismiss, newest evidence first.
    var messageSuggestions: [Fact] {
        allFacts.filter { $0.isFromMessages && $0.factStatus == .suggested }
            .sorted { ($0.evidenceDate ?? .distantPast) > ($1.evidenceDate ?? .distantPast) }
    }

    /// Facts briefs may use: everything accepted, plus suggestions the model was very sure about.
    var briefFacts: [Fact] {
        // Unconfirmed suggestions about health are never surfaced in briefs; only ones you accepted.
        factList + messageSuggestions.filter { $0.confidence >= 0.8 && $0.kind != .health }
    }

    var hasMessageInsights: Bool {
        !(latelySummary ?? "").isEmpty || allFacts.contains { $0.isFromMessages && [.suggested, .accepted].contains($0.factStatus) }
    }

    /// Removes everything derived from messages for this person (accepted insights too). Your own facts stay.
    func deleteMessageInsights() {
        guard let ctx = managedObjectContext else { return }
        for f in allFacts where f.isFromMessages { ctx.delete(f) }
        latelySummary = nil
        latelyUpdatedAt = nil
        latelySource = nil
    }
}

enum MessageInsightsStore {
    /// Deletes every message insight and "lately" line in the store. Returns how many people were affected.
    @discardableResult
    static func deleteAll(in ctx: NSManagedObjectContext) -> Int {
        let req = NSFetchRequest<Fact>(entityName: "Fact")
        req.predicate = NSPredicate(format: "source IN %@", Array(FactSource.messageSources))
        var people = Set<NSManagedObjectID>()
        for f in (try? ctx.fetch(req)) ?? [] {
            if let p = f.person { people.insert(p.objectID) }
            ctx.delete(f)
        }
        let preq = NSFetchRequest<Person>(entityName: "Person")
        preq.predicate = NSPredicate(format: "latelySummary != nil")
        for p in (try? ctx.fetch(preq)) ?? [] {
            people.insert(p.objectID)
            p.latelySummary = nil; p.latelyUpdatedAt = nil; p.latelySource = nil
        }
        ctx.saveIfNeeded()
        return people.count
    }
}
