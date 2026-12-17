import CoreData
import Foundation

// MARK: - Circle suggestions

/// Proposes circles for people who aren't in one yet. Never touches people the user already placed.
///  - Family (relations on your card, family words, same surname) → Core with the "Family" group.
///  - Frequent touchpoints in the last 90 days → Core or Circle.
///  - Any touchpoint in the last 12 months, or a rich card (birthday, photo, address) → Network.
enum CircleSuggester {
    static let parentCadence: Int16 = FamilySignals.parentCadence
    static let coreLimit = 15
    static let circleLimit = 60

    struct Candidate: Equatable {
        var id: UUID
        var givenName = ""
        var familyName = ""
        var nickname = ""
        /// Current circle rank (1 Core … 4 Orbit), nil when uncircled.
        var currentRank: Int?
        /// "parent", "spouse", "partner", "child", "sibling" from your own card's related names.
        var relationToMe: String?
        var hasPhoto = false
        var hasBirthday = false
        var hasAddress = false
        var isFavorite = false
        /// Weighted days with contact in the last 90 days / 12 months (group chats count less).
        var touches90: Double = 0
        var touches365: Double = 0
        /// FavouriteScorer score from onboarding.
        var favouriteScore: Double = 0
    }

    struct Suggestion: Identifiable, Equatable {
        var id: UUID
        var rank: Int16
        var isFamily: Bool
        var reason: String
        /// A per-person cadence override (parents: weekly; partners: never).
        var cadenceDays: Int16?
        /// Only high-confidence suggestions are preselected in "Sort everyone".
        var confidence: FamilySignals.Confidence = .high
    }

    static func suggest(_ candidates: [Candidate], meFamilyName: String) -> [Suggestion] {
        let mine = meFamilyName.trimmingCharacters(in: .whitespaces).folded
        var surnameCounts: [String: Int] = [:]
        for c in candidates where !c.familyName.isEmpty { surnameCounts[c.familyName.folded, default: 0] += 1 }

        var core: [(Suggestion, Double)] = []
        var circle: [(Suggestion, Double)] = []
        var network: [(Suggestion, Double)] = []

        for c in candidates where c.currentRank == nil {
            if c.givenName.isEmpty && c.familyName.isEmpty && c.nickname.isEmpty { continue }
            let cls = FamilySignals.classify(given: c.givenName, family: c.familyName, nickname: c.nickname, meFamilyName: meFamilyName)
            let sameSurname = mine.count >= 2 && c.familyName.folded == mine
            let richness = [c.hasPhoto, c.hasBirthday, c.hasAddress].filter { $0 }.count
            let priority = c.touches90 * 2 + c.touches365 * 0.2 + c.favouriteScore + Double(richness)
            let saved = cls.word.map { "Saved as “\($0.capitalized)”" } ?? "Family"

            // 1. Immediate family you told us about, or that's on your card: Core.
            if let r = c.relationToMe, FamilySignals.familyKinds.contains(r) {
                let partner = FamilySignals.partnerKinds.contains(r)
                core.append((Suggestion(id: c.id, rank: 1, isFamily: true, reason: "Your \(relationTitle(r))",
                                        cadenceDays: r == "parent" ? parentCadence : partner ? FamilySignals.noCadence : nil), 2000 + priority))
                continue
            }
            // You said they're a friend or colleague: no family guesses.
            let toldOtherwise = c.relationToMe != nil
            let signal: (FamilySignals.Classification.Kind, FamilySignals.Confidence) = toldOtherwise ? (.none, .none) : (cls.kind, cls.confidence)
            switch signal {
            case (.immediate, .high):
                // An exact "Mom"/"Papa" contact, "Wife", or a sibling sharing your surname.
                let relation = cls.relation ?? "family"
                core.append((Suggestion(id: c.id, rank: 1, isFamily: true, reason: saved + " · \(relationTitle(relation))",
                                        cadenceDays: relation == "parent" ? parentCadence : FamilySignals.partnerKinds.contains(relation) ? FamilySignals.noCadence : nil),
                             1000 + priority))
                continue
            case (.immediate, _):
                circle.append((Suggestion(id: c.id, rank: 2, isFamily: true, reason: saved + " · likely family", cadenceDays: nil, confidence: .medium), 600 + priority))
                continue
            case (.extended, let conf):
                // "Dinesh Mama", "Pushpa Nani": likely relatives, extended family. Never Core.
                let rank: Int16 = conf >= .medium ? 2 : 3
                let s = Suggestion(id: c.id, rank: rank, isFamily: true, reason: saved + " · likely relative", cadenceDays: nil, confidence: conf >= .medium ? .medium : .low)
                if rank == 2 { circle.append((s, 400 + priority)) } else { network.append((s, 400 + priority)) }
                continue
            default:
                // Honorifics ("Anju Aunty"), someone else's relatives ("Palit's Mom") and hearts are not family signals here.
                break
            }
            if sameSurname, !toldOtherwise, (surnameCounts[c.familyName.folded] ?? 0) <= 6 {
                circle.append((Suggestion(id: c.id, rank: 2, isFamily: true, reason: "Shares your last name · maybe a relative", cadenceDays: nil, confidence: .medium), 500 + priority))
                continue
            }
            if c.touches90 >= 8 {
                core.append((Suggestion(id: c.id, rank: 1, isFamily: false, reason: "\(Int(c.touches90.rounded())) days in touch in the last 3 months", cadenceDays: nil), priority))
            } else if c.touches90 >= 2 {
                circle.append((Suggestion(id: c.id, rank: 2, isFamily: false, reason: "\(Int(c.touches90.rounded())) days in touch in the last 3 months", cadenceDays: nil), priority))
            } else if c.favouriteScore >= 7 && c.touches365 >= 1 {
                circle.append((Suggestion(id: c.id, rank: 2, isFamily: false, reason: "Looks close: \(richnessText(c))", cadenceDays: nil, confidence: .medium), priority))
            } else if c.touches365 >= 1 {
                network.append((Suggestion(id: c.id, rank: 3, isFamily: false, reason: "In touch in the last year", cadenceDays: nil, confidence: .medium), priority))
            } else if richness >= 2 || c.isFavorite {
                network.append((Suggestion(id: c.id, rank: 3, isFamily: false, reason: c.isFavorite ? "A favourite in Contacts" : "Saved with \(richnessText(c))", cadenceDays: nil, confidence: .low), priority))
            }
        }

        // Keep Core small; overflow drops one ring (parents and partners stay).
        core.sort { $0.1 > $1.1 }
        if core.count > coreLimit {
            func pinned(_ s: Suggestion) -> Bool { s.isFamily && s.cadenceDays != nil }
            let keep = Array(core.prefix(coreLimit)) + core[coreLimit...].filter { pinned($0.0) }
            for var (s, p) in core[coreLimit...] where !pinned(s) { s.rank = 2; circle.append((s, p)) }
            core = keep
        }
        circle.sort { $0.1 > $1.1 }
        if circle.count > circleLimit {
            for var (s, p) in circle[circleLimit...] { s.rank = 3; network.append((s, p)) }
            circle = Array(circle.prefix(circleLimit))
        }
        network.sort { $0.1 > $1.1 }
        return (core + circle + network).map(\.0)
    }

    static func relationTitle(_ kind: String) -> String {
        switch kind {
        case "parent": "parent"
        case "spouse": "spouse"
        case "partner": "partner"
        case "child": "child"
        case "sibling": "sibling"
        case "family": "family"
        default: kind
        }
    }

    private static func richnessText(_ c: Candidate) -> String {
        let parts = [c.hasBirthday ? "birthday" : nil, c.hasPhoto ? "photo" : nil, c.hasAddress ? "address" : nil].compactMap { $0 }
        return parts.isEmpty ? "lots of details" : ListFormatter.localizedString(byJoining: parts)
    }

    // MARK: Store glue

    /// Your own card: the Me person, plus the imported contact that is you (iOS doesn't expose the Me card).
    @MainActor
    static func selfCards(in ctx: NSManagedObjectContext, people: [Person], userName: String) -> [Person] {
        var out: [Person] = []
        let me = DataStore.me(in: ctx)
        if let me { out.append(me) }
        let fromMe = me.map { ContactMatcher.nameKey($0.givenName ?? "", $0.familyName ?? "") } ?? ""
        let key = fromMe.contains(" ") ? fromMe : ContactMatcher.nameKey(userName, "")
        if key.contains(" ") {
            out += people.filter { !$0.isMe && ContactMatcher.nameKey($0.givenName ?? "", $0.familyName ?? "") == key }
        }
        return out
    }

    /// Maps people to the relation your own card gives them ("parent", "spouse"…), matched by name or link.
    @MainActor
    static func relationsToMe(people: [Person], selfCards: [Person]) -> [UUID: String] {
        var out: [UUID: String] = [:]
        // What you told Contax ("Princy is my wife") wins over everything else.
        for p in people { if let k = p.confirmedRelationToMe { out[p.uuid] = k } }
        let confirmed = Set(out.keys)
        let index = NameIndex(people: people)
        let selfIDs = Set(selfCards.compactMap(\.id))
        for card in selfCards {
            for r in card.relationshipList where FavouriteScorer.familyKinds.contains(r.kind ?? "") && !r.isToMe {
                let kind = r.kind ?? ""
                if let id = r.otherPersonID, !selfIDs.contains(id), !confirmed.contains(id) { out[id] = kind; continue }
                if let id = index.uniqueMatch(r.otherName ?? ""), !selfIDs.contains(id), !confirmed.contains(id) { out[id] = kind }
            }
        }
        // Their card links back to you as family.
        for p in people {
            for r in p.relationshipList where FavouriteScorer.familyKinds.contains(r.kind ?? "") && !r.isToMe {
                if let id = r.otherPersonID, selfIDs.contains(id), let pid = p.id, out[pid] == nil {
                    out[pid] = RelationshipKind(rawValue: r.kind ?? "")?.inverse.rawValue ?? r.kind
                }
            }
        }
        return out
    }

    @MainActor
    static func candidates(people: [Person], in ctx: NSManagedObjectContext, userName: String, now: Date = .now) -> (candidates: [Candidate], meFamilyName: String) {
        let selfs = selfCards(in: ctx, people: people, userName: userName)
        let selfIDs = Set(selfs.map(\.objectID))
        let relations = relationsToMe(people: people, selfCards: selfs)
        let me = DataStore.me(in: ctx)
        let meFamily = (me?.familyName?.isEmpty == false ? me?.familyName : nil) ?? userName.split(separator: " ").dropFirst().joined(separator: " ")
        let d90 = now.addingTimeInterval(-90 * 86_400)
        let d365 = now.addingTimeInterval(-365 * 86_400)
        let out: [Candidate] = people.filter { !$0.isMe && !selfIDs.contains($0.objectID) && !$0.isArchived }.map { p in
            var c = Candidate(id: p.uuid)
            c.givenName = p.givenName ?? ""
            c.familyName = p.familyName ?? ""
            c.nickname = p.nickname ?? ""
            c.currentRank = p.accessLevel.map { Int($0.accessRank) }
            c.relationToMe = relations[p.uuid]
            c.hasPhoto = p.photoData != nil || p.thumbnailData != nil
            c.hasBirthday = p.birthday != nil
            c.hasAddress = !p.addressList.isEmpty
            c.isFavorite = p.isFavorite
            var days90 = [String: Double](), days365 = [String: Double]()
            for i in p.interactionList {
                guard let d = i.date, d >= d365, d <= now, i.interactionKind != .note, i.interactionKind != .lifeEvent else { continue }
                var w = i.summary == WhatsAppImport.groupSummary ? 0.3 : 1
                if i.source == ConnectorSource.estimate.rawValue { w = d >= now.addingTimeInterval(-45 * 86_400) ? 3 : 1 }
                let key = String(Int(d.timeIntervalSince1970 / 86_400))
                days365[key] = max(days365[key] ?? 0, w)
                if d >= d90 { days90[key] = max(days90[key] ?? 0, w) }
            }
            c.touches90 = days90.values.reduce(0, +)
            c.touches365 = days365.values.reduce(0, +)
            c.favouriteScore = FavouriteScorer.score(FavouriteScorer.signals(for: p, me: me, userName: userName))
            return c
        }
        return (out, meFamily)
    }

    @MainActor
    static func suggestions(in ctx: NSManagedObjectContext, userName: String) -> [Suggestion] {
        let (c, fam) = candidates(people: DataStore.allPeople(in: ctx), in: ctx, userName: userName)
        return suggest(c, meFamilyName: fam)
    }

    /// Applies accepted suggestions. People placed in a circle since the suggestion was made are left alone.
    @MainActor
    static func apply(_ accepted: [Suggestion], in ctx: NSManagedObjectContext) -> Int {
        DataStore.seedDefaults(in: ctx)
        let levels = DataStore.groups(in: ctx, kind: .accessLevel)
        var family: ContactGroup?
        var applied = 0
        for s in accepted {
            guard let p = DataStore.person(id: s.id, in: ctx), p.accessLevel == nil,
                  let level = levels.first(where: { $0.accessRank == s.rank }) else { continue }
            DataStore.setAccessLevel(level, for: p)
            if s.isFamily {
                if family == nil { family = familyGroup(in: ctx) }
                if let family, !p.groupList.contains(family) { p.addToGroups(family) }
            }
            if let days = s.cadenceDays, p.reconnectDays == 0 { p.reconnectDays = days }
            applied += 1
        }
        ctx.saveIfNeeded()
        UserDefaults.standard.set(Date.now, forKey: sortedKey)
        return applied
    }

    @MainActor
    static func familyGroup(in ctx: NSManagedObjectContext) -> ContactGroup {
        if let g = DataStore.groups(in: ctx, kind: .custom).first(where: { $0.displayName.folded == "family" }) { return g }
        let g = ContactGroup(context: ctx)
        g.name = "Family"
        g.details = "The people you call family."
        g.symbolName = "house.fill"
        g.colorName = "pink"
        g.kind = .custom
        return g
    }

    // MARK: When to offer "Sort everyone"

    static let sortedKey = "circles.sortedAt"

    /// More than 40% of people aren't in a circle, and the user hasn't sorted in the last 30 days.
    static func shouldOffer(people: [Person]) -> Bool {
        guard people.count >= 8 else { return false }
        if let d = UserDefaults.standard.object(forKey: sortedKey) as? Date, Date.now.timeIntervalSince(d) < 30 * 86_400 { return false }
        let uncircled = people.filter { $0.accessLevel == nil }.count
        return Double(uncircled) / Double(people.count) > 0.4
    }
}

// MARK: - Name index

/// Folded name lookups that refuse ambiguous answers.
struct NameIndex {
    private var full: [String: [UUID]] = [:]
    private var given: [String: [UUID]] = [:]
    private var nick: [String: [UUID]] = [:]

    init(people: [Person]) {
        self.init(entries: people.filter { !$0.isMe }.map { ($0.uuid, $0.givenName ?? "", $0.familyName ?? "", $0.nickname ?? "") })
    }

    init(entries: [(UUID, String, String, String)]) {
        for (id, g, f, n) in entries {
            let gk = g.folded.trimmingCharacters(in: .whitespaces), fk = f.folded.trimmingCharacters(in: .whitespaces)
            if !gk.isEmpty, !fk.isEmpty { full["\(gk) \(fk)", default: []].append(id) }
            if !gk.isEmpty { given[gk, default: []].append(id) }
            if !gk.isEmpty, fk.isEmpty { full[gk, default: []].append(id) }
            let nk = n.folded.trimmingCharacters(in: .whitespaces)
            if !nk.isEmpty { nick[nk, default: []].append(id) }
        }
    }

    /// Full name › nickname › unique first name. Nil when nothing or more than one person fits.
    func uniqueMatch(_ raw: String) -> UUID? {
        let key = raw.folded.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !key.isEmpty else { return nil }
        for table in [full, nick, given] {
            if let ids = table[key] { return Set(ids).count == 1 ? ids[0] : nil }
        }
        return nil
    }
}
