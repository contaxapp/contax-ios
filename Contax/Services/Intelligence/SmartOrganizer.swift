import FirebaseAI
import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Suggests circles for people without one, and builds smart-group rules from a sentence.
@MainActor
enum SmartOrganizer {
    struct CircleSuggestion: Identifiable {
        var id: ObjectIdentifier { ObjectIdentifier(person) }
        let person: Person
        let circleName: String
        let reason: String
    }

    /// Frequency-based circle suggestions (fully on-device).
    static func circleSuggestions(people: [Person], now: Date = .now, limit: Int = 30) -> [CircleSuggestion] {
        let since = Calendar.current.date(byAdding: .day, value: -90, to: now)!
        var out: [CircleSuggestion] = []
        for p in people where p.accessLevel == nil && !p.isMe {
            let recent = p.interactionList.filter { ($0.date ?? .distantPast) >= since && $0.interactionKind != .note && $0.interactionKind != .lifeEvent }.count
            let level: String
            let reason: String
            if p.isFavorite || recent >= 8 { level = "Core"; reason = p.isFavorite ? "A favourite" : "\(recent) touchpoints in 3 months" }
            else if recent >= 3 { level = "Circle"; reason = "\(recent) touchpoints in 3 months" }
            else if recent >= 1 || !(p.organization ?? "").isEmpty { level = "Network"; reason = recent >= 1 ? "Talked recently" : "Work contact" }
            else { level = "Orbit"; reason = "Not much contact yet" }
            out.append(CircleSuggestion(person: p, circleName: level, reason: reason))
        }
        let rank = ["Core": 0, "Circle": 1, "Network": 2, "Orbit": 3]
        return Array(out.sorted { (rank[$0.circleName] ?? 9) < (rank[$1.circleName] ?? 9) }.prefix(limit))
    }

    /// "everyone I met at conferences this year" → SmartRuleSet.
    static func smartRules(from sentence: String, vocabulary: MemoryVocabulary) async -> Intelligent<SmartRuleSet> {
        let rules = heuristicRules(from: sentence, vocabulary: vocabulary)
        var onDevice: (() async throws -> SmartRuleSet)?
        #if canImport(FoundationModels)
        onDevice = {
            if #available(iOS 26.0, macOS 26.0, *) {
                let i = try await MemoryInterpreter.interpretWithModel(sentence, vocabulary: vocabulary)
                return ruleSet(from: i)
            }
            throw OnDeviceLLM.LLMError.unavailable
        }
        #endif
        return await Intelligence.run(.smartGroups, onDevice: onDevice,
                                      cloud: { ruleSet(from: try await MemoryInterpreter.interpretWithCloud(sentence, vocabulary: vocabulary)) },
                                      accept: { !$0.rules.isEmpty }, rules: { rules })
    }

    static func heuristicRules(from sentence: String, vocabulary: MemoryVocabulary) -> SmartRuleSet {
        ruleSet(from: MemoryInterpreter.interpretHeuristically(sentence, vocabulary: vocabulary))
    }

    static func ruleSet(from i: MemoryInterpretation) -> SmartRuleSet {
        var set = SmartRuleSet(matchAll: true, rules: [])
        for t in i.tokens {
            switch t.field {
            case .company: set.rules.append(SmartRule(field: .company, op: .contains, value: t.value))
            case .title: set.rules.append(SmartRule(field: .jobTitle, op: .contains, value: t.value))
            case .location: set.rules.append(SmartRule(field: .city, op: .contains, value: t.value))
            case .group: set.rules.append(SmartRule(field: .group, op: .contains, value: t.value))
            case .met: set.rules.append(SmartRule(field: .metEvent, op: .contains, value: t.value))
            case .notes: set.rules.append(SmartRule(field: .notes, op: .contains, value: t.value))
            default: break
            }
        }
        if case .lastDays(let d)? = i.added { set.rules.append(SmartRule(field: .addedWithinDays, op: .equals, value: String(d))) }
        for k in i.keywords.prefix(2) {
            let word = k.hasSuffix("s") && k.count > 4 ? String(k.dropLast()) : k
            set.rules.append(SmartRule(field: ["conference", "event", "meetup", "dinner"].contains(word) ? .metEvent : .notes, op: .contains, value: word))
        }
        return set
    }
}
