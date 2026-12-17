import CoreData
import Foundation

/// A rule-based group ("everyone at Acme in Boston"). Rules are stored as JSON on the group and
/// membership is materialised so it syncs, shows in search and works in Apple Contacts exports.
struct SmartRuleSet: Codable, Equatable {
    var matchAll: Bool = true
    var rules: [SmartRule] = []

    static func decode(_ s: String?) -> SmartRuleSet {
        guard let data = s?.data(using: .utf8), let v = try? JSONDecoder().decode(SmartRuleSet.self, from: data) else { return SmartRuleSet() }
        return v
    }

    var encoded: String {
        (try? JSONEncoder().encode(self)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
    }
}

struct SmartRule: Codable, Equatable, Identifiable {
    enum Field: String, Codable, CaseIterable, Identifiable {
        case company, jobTitle, city, country, metEvent, metAt, group, circle, notes, emailDomain, addedWithinDays, hasBirthday, incomplete, favorite
        var id: String { rawValue }
        var title: String {
            switch self {
            case .company: "Company"
            case .jobTitle: "Job title"
            case .city: "City"
            case .country: "Country"
            case .metEvent: "Met at event"
            case .metAt: "Met at place"
            case .group: "In group"
            case .circle: "Circle"
            case .notes: "Notes"
            case .emailDomain: "Email domain"
            case .addedWithinDays: "Added in last (days)"
            case .hasBirthday: "Has birthday"
            case .incomplete: "Is incomplete"
            case .favorite: "Is favorite"
            }
        }
        var isBoolean: Bool { [.hasBirthday, .incomplete, .favorite].contains(self) }
        var isNumeric: Bool { self == .addedWithinDays }
    }

    enum Op: String, Codable, CaseIterable, Identifiable {
        case contains, equals, notContains
        var id: String { rawValue }
        var title: String {
            switch self {
            case .contains: "contains"
            case .equals: "is"
            case .notContains: "doesn't contain"
            }
        }
    }

    var id = UUID()
    var field: Field = .company
    var op: Op = .contains
    var value: String = ""

    func matches(_ p: Person) -> Bool {
        func text(_ s: String?) -> Bool {
            let hay = (s ?? "").folded
            let needle = value.folded
            switch op {
            case .contains: return !needle.isEmpty && hay.contains(needle)
            case .equals: return hay == needle
            case .notContains: return needle.isEmpty || !hay.contains(needle)
            }
        }
        func any(_ list: [String]) -> Bool {
            switch op {
            case .notContains: return list.allSatisfy { !($0.folded.contains(value.folded)) }
            default: return list.contains { text($0) }
            }
        }
        switch field {
        case .company: return text(p.organization)
        case .jobTitle: return text(p.jobTitle)
        case .city: return any([p.city ?? ""] + p.addressList.compactMap(\.city))
        case .country: return any([p.country ?? ""] + p.addressList.compactMap(\.country))
        case .metEvent: return text(p.metEvent)
        case .metAt: return text(p.metAt)
        case .group: return any(p.groupList.filter { $0.kind != .smart }.map(\.displayName))
        case .circle: return text(p.accessLevel?.displayName)
        case .notes: return any(p.noteList.compactMap(\.body) + [p.importedNote ?? ""])
        case .emailDomain: return any(p.emailList.compactMap { $0.value?.split(separator: "@").last.map(String.init) })
        case .addedWithinDays:
            guard let days = Int(value), p.isAddedDateKnown, let created = p.createdAt else { return false }
            return created > Calendar.current.date(byAdding: .day, value: -days, to: .now)!
        case .hasBirthday: return (p.birthday != nil) == (value != "false")
        case .incomplete: return p.isIncomplete == (value != "false")
        case .favorite: return p.isFavorite == (value != "false")
        }
    }
}

enum SmartGroupEngine {
    static func members(for rules: SmartRuleSet, in people: [Person]) -> [Person] {
        guard !rules.rules.isEmpty else { return [] }
        return people.filter { p in
            rules.matchAll ? rules.rules.allSatisfy { $0.matches(p) } : rules.rules.contains { $0.matches(p) }
        }
    }

    /// Re-materialises every smart group. Without `force` (the derived-refresh path) it's skipped when no
    /// data changed since the last run; it used to walk every rule × 2,000+ people after each save.
    /// Call on `ctx`'s queue (the view context from the main actor, or inside `perform`).
    static func refreshAll(in ctx: NSManagedObjectContext, force: Bool = false) {
        guard force || DataGeneration.shared.claim("smartGroups") else { return }
        let smart = DataStore.groups(in: ctx, kind: .smart)
        guard !smart.isEmpty else { return }
        let interval = Perf.begin("Derived.smartGroups")
        defer { Perf.end(interval) }
        let people = DataStore.allPeople(in: ctx)
        var changed = false
        for g in smart {
            let target = Set(members(for: SmartRuleSet.decode(g.smartRules), in: people).map(\.objectID))
            let current = Set(g.memberList.map(\.objectID))
            guard target != current else { continue }
            for p in g.memberList where !target.contains(p.objectID) { g.removeFromMembers(p) }
            for p in people where target.contains(p.objectID) && !current.contains(p.objectID) { g.addToMembers(p) }
            changed = true
        }
        if changed { ctx.saveIfNeeded() }
    }
}

/// Suggests groups from patterns in the data (same company, city or event).
enum GroupSuggester {
    struct Suggestion: Identifiable {
        var id: String { "\(field.rawValue):\(value)" }
        let field: SmartRule.Field
        let value: String
        let people: [Person]
        var title: String {
            switch field {
            case .company: "People at \(value)"
            case .city: "Friends in \(value)"
            case .metEvent: "Met at \(value)"
            default: value
            }
        }
        var symbol: String {
            switch field {
            case .company: "building.2.fill"
            case .city: "mappin.circle.fill"
            case .metEvent: "ticket.fill"
            default: "sparkles"
            }
        }
    }

    static func suggestions(people: [Person], existing: [ContactGroup], minimum: Int = 3) -> [Suggestion] {
        let existingNames = Set(existing.map { $0.displayName.folded })
        var out: [Suggestion] = []
        func bucket(_ field: SmartRule.Field, _ key: (Person) -> String?) {
            let grouped = Dictionary(grouping: people.compactMap { p -> (String, Person)? in
                guard let k = key(p)?.trimmingCharacters(in: .whitespaces), !k.isEmpty else { return nil }
                return (k, p)
            }, by: { $0.0.folded })
            for (_, pairs) in grouped where pairs.count >= minimum {
                let name = pairs[0].0
                guard !existingNames.contains(name.folded),
                      !existing.contains(where: { SmartRuleSet.decode($0.smartRules).rules.contains { $0.field == field && $0.value.folded == name.folded } }) else { continue }
                let members = pairs.map(\.1)
                // Skip if an existing group already contains nearly all of these people.
                if existing.contains(where: { g in Set(g.memberList.map(\.objectID)).isSuperset(of: members.map(\.objectID)) }) { continue }
                out.append(Suggestion(field: field, value: name, people: members))
            }
        }
        bucket(.company) { $0.organization }
        bucket(.city) { p in (p.city?.isEmpty == false ? p.city : p.addressList.first?.city) }
        bucket(.metEvent) { $0.metEvent }
        return out.sorted { $0.people.count > $1.people.count }
    }
}

extension String {
    /// Case- and diacritic-insensitive form for matching.
    var folded: String {
        folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
