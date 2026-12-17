import Contacts
import CoreData
import Foundation

// MARK: - Likely favourites

/// iOS doesn't let apps read the Phone app's Favorites, so onboarding guesses who's closest from
/// signals already in the address book. Pure and testable: `score(_:)` takes plain values.
enum FavouriteScorer {
    struct Signals: Equatable {
        var givenName = ""
        var familyName = ""
        var nickname = ""
        var userFamilyName = ""
        var hasPhoto = false
        var hasBirthday = false
        var hasAddress = false
        var isFavorite = false
        /// A spouse/partner/parent/child/sibling link between this person and the user.
        var linkedAsFamily = false
        var recentInteractions = 0
        var isCompanyOnly = false
    }

    /// Words people use to save family and partners ("Mom", "Papa", "Wifey", "Nani"…).
    static let kinWords: Set<String> = [
        "mom", "mum", "mother", "mommy", "mummy", "mama", "mamma", "maa", "amma", "ammi", "mom❤️",
        "dad", "father", "daddy", "papa", "pappa", "pa", "baba", "appa", "abba", "pops",
        "wife", "wifey", "husband", "hubby", "babe", "baby", "love", "honey", "bae",
        "bro", "brother", "sis", "sister", "son", "daughter",
        "grandma", "grandpa", "granny", "nana", "nani", "dadi", "dada", "nanu", "grandmother", "grandfather",
    ]

    static func score(_ s: Signals) -> Double {
        if s.isCompanyOnly { return 0 }
        var score = 0.0
        let names = [s.givenName, s.nickname].flatMap { $0.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }) }.map(String.init)
        if names.contains(where: kinWords.contains) { score += 8 }
        if s.linkedAsFamily { score += 7 }
        let fam = s.familyName.trimmingCharacters(in: .whitespaces).lowercased()
        let mine = s.userFamilyName.trimmingCharacters(in: .whitespaces).lowercased()
        if fam.count >= 2, fam == mine { score += 4 }
        if s.isFavorite { score += 5 }
        if s.hasPhoto { score += 2 }
        if s.hasBirthday { score += 2 }
        if !s.nickname.isEmpty { score += 1 }
        if s.hasAddress { score += 1 }
        score += Double(min(s.recentInteractions, 4))
        return score
    }

    static let familyKinds: Set<String> = ["spouse", "partner", "parent", "child", "sibling"]

    @MainActor
    static func signals(for p: Person, me: Person?, userName: String) -> Signals {
        let userFamily = (me?.familyName?.isEmpty == false ? me?.familyName : nil)
            ?? userName.split(separator: " ").dropFirst().joined(separator: " ")
        let userFull = userName.lowercased()
        let pName = p.displayName.lowercased()
        var linked = false
        for r in p.relationshipList where familyKinds.contains(r.kind ?? "") {
            if (me != nil && r.otherPersonID == me?.id) || (!userFull.isEmpty && r.displayOtherName.lowercased() == userFull) { linked = true }
        }
        for r in me?.relationshipList ?? [] where familyKinds.contains(r.kind ?? "") {
            if r.otherPersonID == p.id || r.displayOtherName.lowercased() == pName { linked = true }
        }
        let since: Date = Calendar.current.date(byAdding: .day, value: -90, to: .now) ?? .distantPast
        var recent = 0
        for i in p.interactionList {
            let kind = i.interactionKind
            if (i.date ?? .distantPast) > since, kind != .lifeEvent, kind != .note { recent += 1 }
        }
        var s = Signals()
        s.givenName = p.givenName ?? ""
        s.familyName = p.familyName ?? ""
        s.nickname = p.nickname ?? ""
        s.userFamilyName = userFamily
        s.hasPhoto = p.photoData != nil || p.thumbnailData != nil
        s.hasBirthday = p.birthday != nil
        s.hasAddress = !p.addressList.isEmpty
        s.isFavorite = p.isFavorite
        s.linkedAsFamily = linked
        s.recentInteractions = recent
        s.isCompanyOnly = s.givenName.isEmpty && s.familyName.isEmpty && s.nickname.isEmpty
        return s
    }

    /// Best guesses, strongest first. People already in the given circle come first.
    @MainActor
    static func candidates(from people: [Person], excluding: Set<NSManagedObjectID> = [], alreadyIn level: ContactGroup?, limit: Int, minimumScore: Double = 3, userName: String, in ctx: NSManagedObjectContext) -> [Person] {
        let me = DataStore.me(in: ctx)
        var scored: [(person: Person, score: Double)] = []
        for p in people where !excluding.contains(p.objectID) {
            let inLevel = level != nil && p.accessLevel == level
            let value: Double = score(signals(for: p, me: me, userName: userName)) + (inLevel ? 100 : 0)
            if value >= minimumScore { scored.append((p, value)) }
        }
        scored.sort { a, b in a.score == b.score ? a.person.sortKey < b.person.sortKey : a.score > b.score }
        return scored.prefix(limit).map { $0.person }
    }
}

// MARK: - Groups we found

struct FoundGroup: Identifiable {
    enum Source { case appleGroup, company, city, emailDomain }
    let id: String
    let source: Source
    let title: String
    let subtitle: String
    let symbol: String
    let colorName: String
    let people: [Person]
    let ruleValue: String
}

enum GroupFinder {
    /// Free/personal mail providers that don't indicate a shared workplace.
    static let personalDomains: Set<String> = [
        "gmail.com", "googlemail.com", "yahoo.com", "yahoo.co.in", "yahoo.co.uk", "ymail.com", "outlook.com", "hotmail.com", "live.com",
        "msn.com", "icloud.com", "me.com", "mac.com", "aol.com", "proton.me", "protonmail.com", "gmx.com", "gmx.de", "mail.com",
        "rediffmail.com", "zoho.com", "yandex.com", "qq.com", "163.com", "hey.com", "fastmail.com",
    ]

    /// Work domains shared by at least `minimum` people (pure; testable).
    static func workDomains(_ emailsByPerson: [[String]], minimum: Int = 2) -> [String: [Int]] {
        var out: [String: [Int]] = [:]
        for (i, emails) in emailsByPerson.enumerated() {
            let domains = Set(emails.compactMap { $0.lowercased().split(separator: "@").last.map(String.init) })
            for d in domains where !personalDomains.contains(d) && d.contains(".") { out[d, default: []].append(i) }
        }
        return out.filter { $0.value.count >= minimum }
    }

    @MainActor
    static func find(people: [Person], in ctx: NSManagedObjectContext) -> [FoundGroup] {
        var out: [FoundGroup] = []
        let existing = DataStore.groups(in: ctx)
        let existingNames = Set(existing.map { $0.displayName.folded })

        // 1. Groups already in Apple Contacts (e.g. "Family", "Work").
        if AppleContactsSync.hasAccess {
            let store = CNContactStore()
            let groups = (try? store.groups(matching: nil)) ?? []
            for g in groups where !existingNames.contains(g.name.folded) {
                let pred = CNContact.predicateForContactsInGroup(withIdentifier: g.identifier)
                let members = ((try? store.unifiedContacts(matching: pred, keysToFetch: [CNContactIdentifierKey as CNKeyDescriptor])) ?? [])
                    .compactMap { ContactLinkStore.shared.personID(forCN: $0.identifier) }
                    .compactMap { DataStore.person(id: $0, in: ctx) }
                guard members.count >= 2 else { continue }
                out.append(.init(id: "apple:\(g.identifier)", source: .appleGroup, title: g.name, subtitle: "From your Contacts app",
                                 symbol: "person.crop.rectangle.stack.fill", colorName: "blue", people: members, ruleValue: g.name))
            }
        }

        // 2. Companies and cities with several people.
        for s in GroupSuggester.suggestions(people: people, existing: existing, minimum: 3) {
            switch s.field {
            case .company:
                out.append(.init(id: s.id, source: .company, title: s.value, subtitle: "\(s.people.count) people work here",
                                 symbol: "building.2.fill", colorName: "indigo", people: s.people, ruleValue: s.value))
            case .city:
                out.append(.init(id: s.id, source: .city, title: "Friends in \(s.value)", subtitle: "\(s.people.count) people live here",
                                 symbol: "mappin.circle.fill", colorName: "orange", people: s.people, ruleValue: s.value))
            default: break
            }
        }

        // 3. Work email domains (catches teams even when the company field is empty).
        let companies = Set(out.filter { $0.source == .company }.map { $0.title.folded })
        let domains = workDomains(people.map { $0.emailList.compactMap(\.value) }, minimum: 3)
        for (domain, idx) in domains.sorted(by: { $0.value.count > $1.value.count }) {
            let name = domain.split(separator: ".").first.map { $0.prefix(1).uppercased() + $0.dropFirst() } ?? domain
            guard !companies.contains(name.folded), !existingNames.contains(name.folded) else { continue }
            out.append(.init(id: "domain:\(domain)", source: .emailDomain, title: name, subtitle: "Everyone @\(domain)",
                             symbol: "envelope.fill", colorName: "teal", people: idx.map { people[$0] }, ruleValue: domain))
        }
        return Array(out.sorted { $0.people.count > $1.people.count }.prefix(8))
    }

    /// Turns a found group into a real Contax group (Apple groups become regular groups; the rest stay up to date as smart groups).
    @MainActor
    static func create(_ f: FoundGroup, in ctx: NSManagedObjectContext) {
        let g = ContactGroup(context: ctx)
        g.symbolName = f.symbol
        g.colorName = f.colorName
        switch f.source {
        case .appleGroup:
            g.name = f.title
            g.kind = .custom
            f.people.forEach { g.addToMembers($0) }
        case .company, .city, .emailDomain:
            g.name = f.title
            g.kind = .smart
            let field: SmartRule.Field = f.source == .company ? .company : f.source == .city ? .city : .emailDomain
            g.smartRules = SmartRuleSet(matchAll: true, rules: [SmartRule(field: field, op: f.source == .emailDomain ? .equals : .contains, value: f.ruleValue)]).encoded
        }
    }
}

// MARK: - The first moment (the "aha")

enum FirstMoment {
    case birthday(Person, daysAway: Int, label: String)
    case reconnect(Person, days: Int)
    case closest(Person)
    case rediscover(Person, reason: String)

    var person: Person {
        switch self {
        case .birthday(let p, _, _), .reconnect(let p, _), .closest(let p), .rediscover(let p, _): p
        }
    }

    var headline: String {
        switch self {
        case .birthday(let p, let d, let label):
            let when = d == 0 ? "is today" : d == 1 ? "is tomorrow" : "is in \(d) days"
            return "\(p.firstName)'s \(label.lowercased()) \(when)"
        case .reconnect(let p, let days):
            return "It's been \(ReconnectEngine.humanDuration(days: days).lowercased()) since you talked to \(p.firstName)"
        case .closest(let p):
            return "Start with \(p.firstName), one of your closest people"
        case .rediscover(let p, _):
            return "Remember \(p.firstName)?"
        }
    }

    var subline: String {
        switch self {
        case .birthday: "Contax will remind you every year. Send a note now?"
        case .reconnect: "A quick hello keeps the relationship warm."
        case .closest: "Contax nudges you when it's been a while."
        case .rediscover(_, let reason): reason
        }
    }

    var isBirthday: Bool { if case .birthday = self { return true } else { return false } }

    /// Birthday within 30 days (closest circles first) › overdue Core/Circle › a Core person › a rediscovery.
    @MainActor
    static func pick(from people: [Person]) -> FirstMoment? {
        let rank: (Person) -> Int = { Int($0.accessLevel?.accessRank ?? 9) }
        let dates = people.flatMap { $0.upcomingDates(within: 30) }
            .sorted { rank($0.person) == rank($1.person) ? $0.date < $1.date : rank($0.person) < rank($1.person) }
        if let d = dates.first { return .birthday(d.person, daysAway: d.daysAway, label: d.label) }
        let close = people.filter { rank($0) <= 2 }
        if let p = close.filter({ $0.hasLoggedContact && $0.isDueForReconnect }).max(by: { $0.daysSinceTouch < $1.daysSinceTouch }) {
            return .reconnect(p, days: p.daysSinceTouch)
        }
        if let p = close.sorted(by: { rank($0) < rank($1) }).first { return .closest(p) }
        if let s = ReconnectEngine.rediscover(from: people, count: 1).first { return .rediscover(s.person, reason: s.reason) }
        if let p = people.first(where: { !$0.phoneList.isEmpty }) { return .closest(p) }
        return nil
    }
}
