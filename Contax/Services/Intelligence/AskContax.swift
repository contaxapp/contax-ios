import FirebaseAI
import Foundation

/// "Ask Contax": free-form questions about your network ("Who should I invite to a fintech dinner in NYC?").
/// Candidates are always retrieved locally (semantic index + structured search); only names and short
/// summaries of the top candidates are given to a model — on-device when it fits, Gemini (opt-in) when it doesn't.
@MainActor
enum AskContax {
    struct Answer: Equatable {
        var text: String
        var personIDs: [UUID]
    }

    /// Short, contact-detail-free description used as model context.
    static func summary(of p: Person) -> String {
        var parts = [p.displayName]
        if !p.subtitle.isEmpty { parts.append(p.subtitle) }
        if !p.locationLine.isEmpty { parts.append(p.locationLine) }
        if let l = p.accessLevel?.displayName { parts.append("circle: \(l)") }
        if let e = p.metEvent, !e.isEmpty { parts.append("met at \(e)") }
        parts.append(p.hasLoggedContact ? "last talked \(p.daysSinceTouch)d ago" : "never logged contact")
        let facts = p.factList.prefix(3).map { "\($0.label ?? ""): \($0.value ?? "")" }
        if !facts.isEmpty { parts.append(facts.joined(separator: "; ")) }
        if let n = p.noteList.first?.body { parts.append("note: \(n.prefix(120))") }
        let intros = p.interactionList.filter { $0.interactionKind == .introduction }.count
        if intros > 0 { parts.append("\(intros) intros") }
        return Redactor.redact(parts.joined(separator: " | "))
    }

    /// Retrieved message lines per candidate ("[2] …"), empty without Full content or an on-device model.
    static func messageContext(question: String, candidates: [Person]) -> String {
        guard MessageContext.isAvailable, Intelligence.onDeviceModelAvailable else { return "" }
        var out: [String] = []
        for (i, p) in candidates.enumerated() {
            let lines = MessageContext.promptLines(MessageContext.search(personID: p.uuid, query: question, limit: 3), maxChars: 400)
            if !lines.isEmpty { out.append("Messages with \(i + 1):\n" + lines.joined(separator: "\n")) }
        }
        return out.isEmpty ? "" : "\n\nRecent messages (private):\n" + out.joined(separator: "\n")
    }

    /// Local retrieval: semantic hits + structured interpretation + keyword search, deduped.
    static func candidates(for question: String, people: [Person], limit: Int = 25) -> [Person] {
        var scored: [ObjectIdentifier: (Person, Double)] = [:]
        func bump(_ p: Person, _ s: Double) {
            let k = ObjectIdentifier(p)
            scored[k] = (p, (scored[k]?.1 ?? 0) + s)
        }
        let byID = Dictionary(people.compactMap { p in p.id.map { ($0, p) } }, uniquingKeysWith: { a, _ in a })
        for hit in SemanticIndex.shared.search(question, limit: limit) { if let p = byID[hit.personID] { bump(p, hit.score * 10) } }
        let interp = MemoryInterpreter.interpretHeuristically(question, vocabulary: MemoryVocabulary(people: people))
        let docs = people.map(SearchDocument.init)
        if !interp.tokens.isEmpty {
            for r in SearchEngine.search(SearchQuery(tokens: interp.tokens, freeText: []), in: docs) { bump(r.person, r.score) }
        }
        for k in interp.keywords {
            for r in SearchEngine.search(SearchQuery(tokens: [], freeText: [k]), in: docs) { bump(r.person, r.score * 0.5) }
        }
        if scored.isEmpty {
            // Broad questions ("who haven't I thanked?") — fall back to people with the richest context.
            for p in people.sorted(by: { $0.interactionList.count + $0.noteList.count > $1.interactionList.count + $1.noteList.count }).prefix(limit) { bump(p, 1) }
        }
        return Array(scored.values.sorted { $0.1 > $1.1 }.prefix(limit).map(\.0))
    }

    static func answer(_ question: String, people: [Person]) async -> Intelligent<Answer> {
        let cands = candidates(for: question, people: people)
        guard !cands.isEmpty else { return Intelligent(value: Answer(text: "I couldn't find anyone who fits yet. Try adding notes or groups.", personIDs: []), source: .rules) }
        let numbered = cands.enumerated().map { "\($0.offset + 1). \(summary(of: $0.element))" }.joined(separator: "\n")
        let context = "Question: \(Redactor.redact(question))\n\nCandidates:\n\(numbered)"
        let instructions = """
        You help someone think about their own network. Answer the question using ONLY the candidates listed.
        Recommend the best few people with a short reason each, referencing them by their number like [3].
        Be concise (under 120 words). If nobody fits, say so. Never invent facts, names, companies, dates or numbers.
        """
        // Full content: the most relevant messages of the top candidates, for the on-device model only.
        let deviceContext = context + messageContext(question: question, candidates: Array(cands.prefix(5)))
        let r = await Intelligence.run(.askContax, contextChars: context.count,
                                       onDevice: { try await OnDeviceLLM.text(instructions: instructions, prompt: deviceContext) },
                                       // Never message text: the cloud only sees the candidate summaries.
                                       cloud: { try await CloudLLM.text(system: instructions, prompt: context, redact: false) },
                                       accept: { answer in
                                           // References like [3] are fine; invented names, dates and numbers aren't.
                                           let refs = Set((1...max(1, cands.count)).map(String.init))
                                           return !answer.isEmpty && Grounding.isGrounded(answer, context: deviceContext,
                                                                                          options: .init(persona: false, noQuestions: false, strictSentenceStarts: false, allowed: refs))
                                       },
                                       rules: { "" })
        guard r.source != .rules else {
            let top = Array(cands.prefix(5))
            let text = "These people look most relevant: " + top.map { p in
                p.subtitle.isEmpty ? p.displayName : "\(p.displayName) (\(p.subtitle))"
            }.joined(separator: ", ") + "."
            return Intelligent(value: Answer(text: text, personIDs: top.compactMap(\.id)), source: .rules)
        }
        let ids = referencedIndices(in: r.value, count: cands.count).compactMap { cands[$0].id }
        return Intelligent(value: Answer(text: cleanReferences(r.value, candidates: cands), personIDs: ids.isEmpty ? cands.prefix(5).compactMap(\.id) : ids), source: r.source)
    }

    /// Finds [n] references (1-based) in the model's answer.
    static func referencedIndices(in text: String, count: Int) -> [Int] {
        var out: [Int] = []
        for m in text.matches(of: /\[(\d{1,3})\]/) {
            if let n = Int(m.output.1), n >= 1, n <= count, !out.contains(n - 1) { out.append(n - 1) }
        }
        return out
    }

    /// Replaces [n] markers with names so the answer reads naturally.
    static func cleanReferences(_ text: String, candidates: [Person]) -> String {
        text.replacing(/\[(\d{1,3})\]/) { m in
            guard let n = Int(m.output.1), n >= 1, n <= candidates.count else { return "" }
            return candidates[n - 1].displayName
        }
    }
}

// MARK: - Narratives

/// Year in People / Insights stories: on-device model → Gemini → template.
@MainActor
enum Narratives {
    struct Stats: Equatable {
        var year: Int
        var peopleMet: Int
        var events: [String]
        var topPeople: [String]
        var introductions: Int
        var cities: [String]
        var touchpoints: Int
        var warmestCircle: String?
    }

    static func story(for s: Stats) async -> Intelligent<String> {
        // Only counts and first names — never contact details.
        let context = """
        Year: \(s.year)
        People met: \(s.peopleMet)
        Events: \(s.events.prefix(5).joined(separator: ", "))
        Most connected with (first names): \(s.topPeople.prefix(5).map { $0.components(separatedBy: " ").first ?? $0 }.joined(separator: ", "))
        Introductions made: \(s.introductions)
        New cities: \(s.cities.prefix(5).joined(separator: ", "))
        Touchpoints logged: \(s.touchpoints)
        Warmest circle: \(s.warmestCircle ?? "none")
        """
        let instructions = "Write a warm 3–4 sentence recap of the user's year in relationships, second person, celebratory but not cheesy. Use only the numbers and names given. Never write \"I\", never invent names, places, dates or numbers."
        return await Intelligence.run(.narrative, contextChars: context.count,
                                      onDevice: { try await OnDeviceLLM.text(instructions: instructions, prompt: context) },
                                      cloud: { try await CloudLLM.text(system: instructions, prompt: context, redact: false) },
                                      accept: { $0.count > 30 && Grounding.isGrounded($0, context: context, options: .recap) },
                                      rules: { template(s) })
    }

    static func template(_ s: Stats) -> String {
        var parts: [String] = []
        parts.append(s.peopleMet == 0 ? "In \(s.year) you kept your circle close." : "In \(s.year) you met \(s.peopleMet) new \(s.peopleMet == 1 ? "person" : "people")\(s.events.isEmpty ? "" : ", many at \(s.events.prefix(2).joined(separator: " and "))").")
        if let top = s.topPeople.first { parts.append("You stayed closest to \(top.components(separatedBy: " ").first ?? top)\(s.topPeople.count > 1 ? " and \(s.topPeople[1].components(separatedBy: " ").first ?? "")" : "").") }
        if s.introductions > 0 { parts.append("You made \(s.introductions) introduction\(s.introductions == 1 ? "" : "s") — that's how networks grow.") }
        if s.touchpoints > 0 { parts.append("\(s.touchpoints) moments of staying in touch, logged.") }
        return parts.joined(separator: " ")
    }

    /// Computes stats for a year from the store.
    static func stats(year: Int, people: [Person], groups: [ContactGroup]) -> Stats {
        let cal = Calendar.current
        let met = people.filter { $0.isAddedDateKnown && cal.component(.year, from: $0.createdAt ?? .distantPast) == year }
        let events = groups.filter { $0.kind == .event && cal.component(.year, from: $0.eventDate ?? $0.createdAt ?? .distantPast) == year }.map(\.displayName)
        var counts: [(String, Int, Double)] = []   // name, touchpoints this year, warmth (tie-break)
        var intros = 0, touches = 0
        for p in people {
            let n = p.interactionList.filter { cal.component(.year, from: $0.date ?? .distantPast) == year && $0.interactionKind != .note && $0.interactionKind != .lifeEvent }
            if !n.isEmpty { counts.append((p.displayName, n.count, p.warmth)) }
            touches += n.count
            intros += n.filter { $0.interactionKind == .introduction }.count
        }
        let cities = Array(Set(met.compactMap { $0.city }.filter { !$0.isEmpty })).sorted()
        let warmest = groups.filter { $0.kind == .accessLevel && $0.memberCount > 0 }
            .max { a, b in avgWarmth(a) < avgWarmth(b) }?.displayName
        return Stats(year: year, peopleMet: met.count, events: events, topPeople: counts
                        // "Closest" needs real evidence: at least 2 touchpoints. Ties go to the warmer relationship.
                        .filter { $0.1 >= 2 }
                        .sorted { $0.1 == $1.1 ? $0.2 > $1.2 : $0.1 > $1.1 }.prefix(5).map(\.0),
                     introductions: intros, cities: cities, touchpoints: touches, warmestCircle: warmest)
    }

    private static func avgWarmth(_ g: ContactGroup) -> Double {
        let m = g.memberList
        return m.isEmpty ? 0 : m.map(\.warmth).reduce(0, +) / Double(m.count)
    }
}
