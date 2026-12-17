import FirebaseAI
import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Turns notes into structure: suggested "Things to remember" and tidier text.
@MainActor
enum NoteIntelligence {
    struct FactSuggestion: Hashable, Identifiable {
        var id: String { "\(category.rawValue)|\(label)|\(value)" }
        let category: FactCategory
        let label: String
        let value: String
    }

    /// Facts worth remembering in a note, minus ones the person already has.
    static func suggestFacts(from note: String, for person: Person?) async -> Intelligent<[FactSuggestion]> {
        let rules = patternFacts(from: note)
        var onDevice: (() async throws -> [FactSuggestion])?
        #if canImport(FoundationModels)
        onDevice = {
            if #available(iOS 26.0, macOS 26.0, *) { return try await modelFacts(from: note) }
            throw OnDeviceLLM.LLMError.unavailable
        }
        #endif
        let r = await Intelligence.run(.factSuggestions, onDevice: note.split(separator: " ").count >= 4 ? onDevice : nil,
                                       cloud: note.split(separator: " ").count >= 6 ? { try await cloudFacts(from: note) } : nil,
                                       accept: { !$0.isEmpty }, rules: { rules })
        var merged = r.value
        for f in rules where !merged.contains(where: { $0.label.folded == f.label.folded }) { merged.append(f) }
        let existing = Set((person?.factList ?? []).map { "\(($0.label ?? "").folded)|\(($0.value ?? "").folded)" })
        merged = merged.filter { !existing.contains("\($0.label.folded)|\($0.value.folded)") && !$0.value.isEmpty }
        return Intelligent(value: merged, source: r.source)
    }

    // MARK: Patterns (on-device, every OS)

    static func patternFacts(from note: String) -> [FactSuggestion] {
        var out: [FactSuggestion] = []
        func add(_ c: FactCategory, _ label: String, _ value: Substring) {
            let v = String(value).trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
            guard !v.isEmpty, v.split(separator: " ").count <= 6, !out.contains(where: { $0.label == label && $0.value.folded == v.folded }) else { return }
            out.append(FactSuggestion(category: c, label: label, value: v.capitalizedFirst))
        }
        let name = #"([A-Z][a-z]+(?: [A-Z][a-z]+)?)"#
        let patterns: [(String, FactCategory, String)] = [
            (#"(?:daughter|son|kid|child)(?:'s name is| named| called|,)?\s+"# + name, .family, "Kids"),
            (#"(?:wife|husband|partner|girlfriend|boyfriend|fiancée?)(?:'s name is| named| called|,)?\s+"# + name, .family, "Partner"),
            (#"(?:dog|cat|puppy|pet)(?:'s name is| named| called|,)?\s+"# + name, .family, "Pets"),
            (#"(?i)allergic to ([\w ,]+?)(?:[.;!]|$)"#, .health, "Allergies"),
            (#"(?i)(?:coffee order is|drinks|orders) (?:an? )?([\w ]+?(?:latte|flat white|espresso|americano|cappuccino|tea|matcha|cortado|mocha))"#, .food, "Coffee order"),
            (#"(?i)\b(vegan|vegetarian|pescatarian|gluten[- ]free|keto|halal|kosher)\b"#, .food, "Diet"),
            (#"(?i)(?:loves|is into|really into|obsessed with|enjoys|passionate about) ([\w ]+?)(?:[.,;!]| and |$)"#, .likes, "Hobbies"),
            (#"(?i)(?:supports|fan of|roots for) (?:the )?([A-Z][\w ]+?)(?:[.,;!]|$)"#, .likes, "Sports team"),
            (#"(?i)(?:wants|would love|wishlist[: ]+|gift idea[: ]+)(?: a| an| to get)? ([\w ]+?)(?:[.,;!]|$)"#, .gifts, "Gift idea"),
            (#"(?i)(?:working on|building) ([\w ]+?)(?:[.,;!]|$)"#, .work, "Working on"),
            (#"(?i)speaks ([A-Z][a-z]+(?:(?:,| and) [A-Z][a-z]+)*)"#, .other, "Languages"),
            (#"(?i)pronouns? (?:are |is )?((?:she|he|they)/(?:her|him|them))"#, .other, "Pronouns"),
        ]
        for (pattern, cat, label) in patterns {
            guard let re = try? NSRegularExpression(pattern: pattern) else { continue }
            let ns = note as NSString
            for m in re.matches(in: note, range: NSRange(location: 0, length: ns.length)) where m.numberOfRanges > 1 {
                let r = m.range(at: 1)
                guard r.location != NSNotFound else { continue }
                add(cat, label, Substring(ns.substring(with: r)))
            }
        }
        return out
    }

    // MARK: Models

    #if canImport(FoundationModels)
    @available(iOS 26.0, macOS 26.0, *)
    @Generable
    struct ModelFact {
        @Guide(description: "One of: family, food, likes, gifts, work, health, other")
        var category: String
        @Guide(description: "Short label, e.g. Kids, Partner, Coffee order, Hobbies, Allergies, Gift idea")
        var label: String
        @Guide(description: "The value, a few words")
        var value: String
    }

    @available(iOS 26.0, macOS 26.0, *)
    @Generable
    struct ModelFacts {
        @Guide(description: "Personal facts worth remembering about the person, only if stated", .count(0...6))
        var facts: [ModelFact]
    }

    @available(iOS 26.0, macOS 26.0, *)
    static func modelFacts(from note: String) async throws -> [FactSuggestion] {
        let session = LanguageModelSession(instructions: """
        You pull durable personal facts about someone from a note (family members' names, food preferences, hobbies, allergies, gift ideas, work projects).
        Only use what the note states. Skip one-off events. Return no facts if there are none.
        """)
        let r = try await session.respond(to: "Note: \(note)", generating: ModelFacts.self).content
        return r.facts.map { FactSuggestion(category: FactCategory(rawValue: $0.category.lowercased()) ?? .other, label: $0.label, value: $0.value) }
    }
    #endif

    static func cloudFacts(from note: String) async throws -> [FactSuggestion] {
        struct F: Decodable { let category: String; let label: String; let value: String }
        struct Box: Decodable { let facts: [F] }
        let schema = Schema.object(properties: ["facts": .array(items: .object(properties: [
            "category": .enumeration(values: FactCategory.allCases.map(\.rawValue)), "label": .string(), "value": .string(),
        ]))])
        let r = try await CloudAI.json(Box.self, system: """
        Extract durable personal facts about a person from a note (family names, food, hobbies, allergies, gift ideas, work projects).
        Only use what the note states. Return an empty list if there are none.
        """, prompt: "Note: \(Redactor.redact(note))", schema: schema)
        return r.facts.map { FactSuggestion(category: FactCategory(rawValue: $0.category) ?? .other, label: $0.label, value: $0.value) }
    }

    // MARK: Clean up

    /// Fixes spelling/punctuation and tidies a quickly-typed note without changing its meaning.
    static func cleanUp(_ note: String) async -> Intelligent<String> {
        let instructions = "Rewrite the note with correct spelling, punctuation and capitalisation. Keep every fact and the author's voice. Don't add anything. Return only the note."
        return await Intelligence.run(.noteCleanup,
                                      onDevice: { try await OnDeviceLLM.text(instructions: instructions, prompt: note) },
                                      cloud: { try await CloudLLM.text(system: instructions, prompt: note) },
                                      accept: { !$0.isEmpty && $0.count < note.count * 3 },
                                      rules: { tidy(note) })
    }

    /// Rule-based tidy: whitespace, sentence capitalisation, trailing period.
    static func tidy(_ note: String) -> String {
        var s = note.replacing(/[ \t]+/, with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        s = s.replacingOccurrences(of: #" ([,.;!?])"#, with: "$1", options: .regularExpression)
        var out = ""
        var capitalizeNext = true
        for ch in s {
            if capitalizeNext, ch.isLetter { out.append(contentsOf: ch.uppercased()); capitalizeNext = false; continue }
            out.append(ch)
            if ".!?\n".contains(ch) { capitalizeNext = true }
        }
        out = out.replacingOccurrences(of: #"\bi\b"#, with: "I", options: .regularExpression)
        if let last = out.last, last.isLetter || last.isNumber { out.append(".") }
        return out
    }
}
