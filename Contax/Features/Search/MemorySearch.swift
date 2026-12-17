import FirebaseAI
import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

/// "Ask your network": turns a half-remembered description into structured search.
///   "the designer I met in SF last spring" → title:designer · #SF · added: last year
///   "who do I know at Stripe?"              → $Stripe
///   "people in London I haven't talked to in 6 months" → #London · not in touch ≥ 180 days
/// Uses Apple's on-device model on iOS 26+, with a heuristic parser everywhere else.
struct MemoryInterpretation: Equatable {
    var question: String = ""
    var tokens: [SearchToken] = []
    var keywords: [String] = []
    var added: AddedFilter?
    var notContactedForDays: Int?
    var usedModel = false
    var source: IntelligenceSource = .rules

    var isEmpty: Bool { tokens.isEmpty && keywords.isEmpty && added == nil && notContactedForDays == nil }

    static func == (a: Self, b: Self) -> Bool {
        a.question == b.question && a.tokens.map(\.value) == b.tokens.map(\.value) && a.keywords == b.keywords
            && a.added == b.added && a.notContactedForDays == b.notContactedForDays
    }
}

/// Values that exist in the user's data, used to recognise companies/cities/groups by name.
struct MemoryVocabulary {
    var companies: Set<String> = []
    var cities: Set<String> = []
    var groups: Set<String> = []
    var events: Set<String> = []

    init(people: [Person]) {
        for p in people {
            if let o = p.organization, !o.isEmpty { companies.insert(o) }
            if let c = p.city, !c.isEmpty { cities.insert(c) }
            p.addressList.compactMap(\.city).filter { !$0.isEmpty }.forEach { cities.insert($0) }
            p.groupList.forEach { groups.insert($0.displayName) }
            if let e = p.metEvent, !e.isEmpty { events.insert(e) }
        }
    }

    init() {}

    func lookup(_ phrase: String, in set: Set<String>) -> String? {
        let f = phrase.folded
        guard !f.isEmpty else { return nil }
        return set.first { $0.folded == f } ?? set.first { $0.folded.hasPrefix(f) && f.count >= 3 }
    }
}

enum MemoryInterpreter {
    static let examples = [
        "Who do I know at Stripe?",
        "The designer I met in SF last spring",
        "People in London I haven't talked to in 6 months",
        "Founders I met at a conference",
        "Who loves climbing?",
    ]

    /// On-device model (iOS 26) → Gemini (opt-in; sends the question + your company/city/group names) → heuristics.
    @MainActor
    static func interpret(_ question: String, vocabulary: MemoryVocabulary) async -> MemoryInterpretation {
        let heuristic = interpretHeuristically(question, vocabulary: vocabulary)
        var onDevice: (() async throws -> MemoryInterpretation)?
        #if canImport(FoundationModels)
        onDevice = {
            if #available(iOS 26.0, *) { return try await interpretWithModel(question, vocabulary: vocabulary) }
            throw OnDeviceLLM.LLMError.unavailable
        }
        #endif
        let r = await Intelligence.run(.memorySearch, onDevice: onDevice,
                                       cloud: { try await interpretWithCloud(question, vocabulary: vocabulary) },
                                       rules: { heuristic })
        var out = r.source == .rules ? heuristic : merge(model: r.value, heuristic: heuristic)
        out.question = question
        out.source = r.source
        return out
    }

    /// Builds an interpretation from extracted fields (shared by the on-device and cloud paths).
    static func build(company: String, title: String, location: String, group: String, metEvent: String, names: [String],
                      keywords: [String], addedWithinDays: Int, notContactedForDays: Int, vocabulary: MemoryVocabulary) -> MemoryInterpretation {
        var r = MemoryInterpretation()
        func add(_ field: SearchField, _ value: String, set: Set<String>) {
            let v = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !v.isEmpty else { return }
            r.tokens.append(.init(field: field, value: vocabulary.lookup(v, in: set) ?? v))
        }
        add(.company, company, set: vocabulary.companies)
        add(.title, title, set: [])
        add(.location, location, set: vocabulary.cities)
        add(.group, group, set: vocabulary.groups)
        add(.met, metEvent, set: vocabulary.events)
        for n in names where !n.isEmpty { r.tokens.append(.init(field: .name, value: n)) }
        r.keywords = keywords.map { $0.lowercased() }.filter { !$0.isEmpty && !stopwords.contains($0) }
        if addedWithinDays > 0 { r.added = .lastDays(addedWithinDays) }
        if notContactedForDays > 0 { r.notContactedForDays = notContactedForDays }
        return r
    }

    @MainActor
    static func interpretWithCloud(_ question: String, vocabulary: MemoryVocabulary) async throws -> MemoryInterpretation {
        struct Q: Decodable {
            let names: [String]?, company: String?, title: String?, location: String?, group: String?, metEvent: String?
            let keywords: [String]?, addedWithinDays: Int?, notContactedForDays: Int?
        }
        let schema = Schema.object(properties: [
            "names": .array(items: .string()), "company": .string(), "title": .string(), "location": .string(),
            "group": .string(), "metEvent": .string(), "keywords": .array(items: .string()),
            "addedWithinDays": .integer(), "notContactedForDays": .integer(),
        ], optionalProperties: ["names", "company", "title", "location", "group", "metEvent", "keywords", "addedWithinDays", "notContactedForDays"])
        let known = "Known companies: \(vocabulary.companies.prefix(60).joined(separator: ", "))\nKnown cities: \(vocabulary.cities.prefix(40).joined(separator: ", "))\nKnown groups: \(vocabulary.groups.prefix(40).joined(separator: ", "))"
        let q = try await CloudAI.json(Q.self, system: """
        Turn a person's half-remembered question about someone in their contacts into search filters.
        Prefer values from the known lists when they match. Only use details present in the question; omit the rest.
        """, prompt: "\(known)\nQuestion: \(Redactor.redact(question))", schema: schema)
        return build(company: q.company ?? "", title: q.title ?? "", location: q.location ?? "", group: q.group ?? "",
                     metEvent: q.metEvent ?? "", names: q.names ?? [], keywords: q.keywords ?? [],
                     addedWithinDays: q.addedWithinDays ?? 0, notContactedForDays: q.notContactedForDays ?? 0, vocabulary: vocabulary)
    }

    // MARK: Heuristic

    static let titles = ["designer", "engineer", "developer", "founder", "cofounder", "co-founder", "investor", "vc", "partner",
                         "pm", "product manager", "manager", "ceo", "cto", "cfo", "coo", "recruiter", "marketer", "analyst",
                         "lawyer", "doctor", "consultant", "researcher", "scientist", "writer", "artist", "photographer",
                         "teacher", "professor", "student", "banker", "sales", "director", "vp", "architect"]

    static let stopwords: Set<String> = ["the", "a", "an", "i", "me", "my", "who", "whom", "do", "does", "did", "know", "knows",
        "people", "person", "someone", "somebody", "anyone", "guy", "girl", "woman", "man", "friend", "friends", "that", "this",
        "is", "was", "were", "are", "with", "of", "and", "or", "to", "for", "from", "at", "in", "on", "met", "meet", "show",
        "find", "list", "all", "any", "some", "what", "which", "whose", "there", "about", "contacts", "contact", "everyone",
        "haven't", "havent", "have", "not", "talked", "spoken", "since", "last", "ago", "recently", "lately", "named", "called", "works", "work", "working", "loves", "likes", "into"]

    static func interpretHeuristically(_ question: String, vocabulary: MemoryVocabulary) -> MemoryInterpretation {
        var r = MemoryInterpretation(question: question)
        var text = " " + question.replacingOccurrences(of: "?", with: " ").replacingOccurrences(of: ",", with: " ") + " "
        func cut(_ range: Range<String.Index>) { text.replaceSubrange(range, with: " ") }

        // "haven't talked to in 6 months", "not spoken since a year", "lost touch for 3 weeks"
        let stale = /(?i)(?:haven'?t|have not|not|lost touch|no contact)[^0-9]{0,30}?(\d+|a|an|one|two|three|four|five|six|twelve)\s+(day|week|month|year)s?/
        if let m = text.firstMatch(of: stale) {
            let n = number(String(m.output.1))
            let unit = String(m.output.2).lowercased()
            r.notContactedForDays = n * (unit == "day" ? 1 : unit == "week" ? 7 : unit == "month" ? 30 : 365)
            cut(m.range)
        } else if let m = text.firstMatch(of: /(?i)(?:haven'?t|have not)\s+(?:talked|spoken|caught up)(?:\s+to)?(?:\s+(?:them|in a while|lately))?/) {
            r.notContactedForDays = 90
            cut(m.range)
        }

        // "last spring", "this year", "recently"
        if let m = text.firstMatch(of: /(?i)\b(last|this)\s+(spring|summer|fall|autumn|winter|year|month|week)\b/) {
            let unit = String(m.output.2).lowercased()
            let isThis = m.output.1.lowercased() == "this"
            switch unit {
            case "week": r.added = .lastDays(isThis ? 7 : 14)
            case "month": r.added = .lastDays(isThis ? 31 : 62)
            case "year": r.added = isThis ? .year(Calendar.current.component(.year, from: .now)) : .lastDays(365)
            default: r.added = .lastDays(isThis ? 200 : 400)
            }
            cut(m.range)
        } else if let m = text.firstMatch(of: /(?i)\b(recently|lately|the other day)\b/) {
            r.added = .lastDays(30)
            cut(m.range)
        } else if let m = text.firstMatch(of: /(?i)\b(\d+)\s+(day|week|month|year)s?\s+ago\b/) {
            let n = Int(m.output.1) ?? 1
            let unit = String(m.output.2).lowercased()
            r.added = .lastDays((n + 1) * (unit == "day" ? 1 : unit == "week" ? 7 : unit == "month" ? 30 : 365))
            cut(m.range)
        }

        // "met at / during X"
        if let m = text.firstMatch(of: /(?i)\bmet\s+(?:them\s+|him\s+|her\s+)?(?:at|during)\s+(?:the\s+|a\s+)?([^\s].*?)(?=\s+(?:in|last|this|who|that|and)\b|\s*$)/) {
            let v = String(m.output.1).trimmingCharacters(in: .whitespaces)
            if let known = vocabulary.lookup(v, in: vocabulary.events) {
                r.tokens.append(.init(field: .met, value: known))
            } else if !["a conference", "conference", "an event", "event", "party", "a party"].contains(v.lowercased()) {
                r.tokens.append(.init(field: .met, value: v))
            } else {
                r.keywords.append(v.replacingOccurrences(of: "a ", with: ""))
            }
            cut(m.range)
        }

        // "at Stripe", "from Acme", "works at X"
        if let m = text.firstMatch(of: /\b(?:[Ww]orks?\s+at|[Ww]orking\s+at|at|from)\s+([A-Z][\w&.\-]*(?:\s+[A-Z][\w&.\-]*)*)/) {
            let v = String(m.output.1)
            if let city = vocabulary.lookup(v, in: vocabulary.cities) {
                r.tokens.append(.init(field: .location, value: city))
            } else {
                r.tokens.append(.init(field: .company, value: vocabulary.lookup(v, in: vocabulary.companies) ?? v))
            }
            cut(m.range)
        }

        // "in London", "based in SF", "lives in New York"
        if let m = text.firstMatch(of: /\b(?:in|based in|lives in|living in|near)\s+([A-Z][\w.\-]*(?:\s+[A-Z][\w.\-]*)*)/) {
            r.tokens.append(.init(field: .location, value: vocabulary.lookup(String(m.output.1), in: vocabulary.cities) ?? String(m.output.1)))
            cut(m.range)
        }

        // Job titles
        let lower = text.lowercased()
        for t in titles.sorted(by: { $0.count > $1.count }) {
            if let range = lower.range(of: "\\b\(NSRegularExpression.escapedPattern(for: t))s?\\b", options: .regularExpression) {
                r.tokens.append(.init(field: .title, value: t == "pm" ? "product" : t))
                let start = text.index(text.startIndex, offsetBy: lower.distance(from: lower.startIndex, to: range.lowerBound))
                let end = text.index(start, offsetBy: lower.distance(from: range.lowerBound, to: range.upperBound))
                cut(start..<end)
                break
            }
        }

        // Group names & known companies mentioned anywhere
        for g in vocabulary.groups where g.count >= 3 && text.folded.contains(g.folded) && !r.tokens.contains(where: { $0.field == .group }) {
            r.tokens.append(.init(field: .group, value: g))
            if let range = text.range(of: g, options: [.caseInsensitive, .diacriticInsensitive]) { cut(range) }
        }
        for c in vocabulary.cities where c.count >= 2 && !r.tokens.contains(where: { $0.field == .location }) {
            if let range = text.range(of: "\\b\(NSRegularExpression.escapedPattern(for: c))\\b", options: [.regularExpression, .caseInsensitive]) {
                r.tokens.append(.init(field: .location, value: c))
                cut(range)
            }
        }
        for c in vocabulary.companies where c.count >= 3 && !r.tokens.contains(where: { $0.field == .company }) {
            if let range = text.range(of: "\\b\(NSRegularExpression.escapedPattern(for: c))\\b", options: [.regularExpression, .caseInsensitive]) {
                r.tokens.append(.init(field: .company, value: c))
                cut(range)
            }
        }

        // Whatever remains becomes fuzzy keywords (names, interests…)
        let words = text.split(whereSeparator: { $0.isWhitespace }).map { $0.trimmingCharacters(in: .punctuationCharacters) }
        r.keywords += words.filter { $0.count >= 2 && !stopwords.contains($0.lowercased()) && Int($0) == nil }
        r.keywords = r.keywords.map { $0.lowercased() }
        r.tokens = r.tokens.map { t in
            guard t.field == .location, let full = cityAliases[t.value.lowercased()] else { return t }
            return SearchToken(field: .location, value: vocabulary.lookup(full, in: vocabulary.cities) ?? full)
        }
        return r
    }

    static let cityAliases: [String: String] = [
        "sf": "San Francisco", "nyc": "New York", "ny": "New York", "la": "Los Angeles", "dc": "Washington",
        "blr": "Bengaluru", "bangalore": "Bengaluru", "bombay": "Mumbai", "ldn": "London", "the bay": "San Francisco",
    ]

    static func number(_ s: String) -> Int {
        if let n = Int(s) { return n }
        return ["a": 1, "an": 1, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "twelve": 12][s.lowercased()] ?? 1
    }

    static func merge(model ai: MemoryInterpretation, heuristic: MemoryInterpretation) -> MemoryInterpretation {
        var out = ai
        out.usedModel = true
        // The heuristic is better at exact numbers/time windows.
        if heuristic.notContactedForDays != nil { out.notContactedForDays = heuristic.notContactedForDays }
        if heuristic.added != nil { out.added = heuristic.added }
        for t in heuristic.tokens where !out.tokens.contains(where: { $0.field == t.field }) { out.tokens.append(t) }
        if out.tokens.isEmpty && out.keywords.isEmpty { out.keywords = heuristic.keywords }
        return out
    }

    // MARK: On-device model (iOS 26+)

    #if canImport(FoundationModels)
    @available(iOS 26.0, *)
    @Generable
    struct ModelQuery {
        @Guide(description: "Names of people mentioned, if any")
        var names: [String]
        @Guide(description: "Company or organization the person works at, empty if not mentioned")
        var company: String
        @Guide(description: "Job title or role (e.g. designer, founder), empty if not mentioned")
        var title: String
        @Guide(description: "City or place where the person lives or works, empty if not mentioned")
        var location: String
        @Guide(description: "A named group or circle of people, empty if not mentioned")
        var group: String
        @Guide(description: "Event or occasion where they met (e.g. 'YC dinner'), empty if not mentioned")
        var metEvent: String
        @Guide(description: "Other distinctive keywords about the person such as interests or topics, lowercase")
        var keywords: [String]
        @Guide(description: "If the question says when they were met or added (e.g. 'last spring'), roughly how many days back to search; 0 if not mentioned")
        var addedWithinDays: Int
        @Guide(description: "If the question asks for people not contacted in a while, the minimum number of days; 0 if not mentioned")
        var notContactedForDays: Int
    }

    @available(iOS 26.0, *)
    static func interpretWithModel(_ question: String, vocabulary: MemoryVocabulary) async throws -> MemoryInterpretation {
        let session = LanguageModelSession(instructions: """
        You turn a person's half-remembered question about someone in their contacts into search filters.
        Only use details present in the question. Leave fields empty or 0 when not mentioned. Never invent details.
        """)
        let response = try await session.respond(to: "Question: \(question)", generating: ModelQuery.self)
        let q = response.content
        return build(company: q.company, title: q.title, location: q.location, group: q.group, metEvent: q.metEvent, names: q.names,
                     keywords: q.keywords, addedWithinDays: q.addedWithinDays, notContactedForDays: q.notContactedForDays, vocabulary: vocabulary)
    }
    #endif

    // MARK: Summary

    /// One-line answer, e.g. "4 people at Stripe in San Francisco you haven't talked to in 6 months".
    static func summary(count: Int, tokens: [SearchToken], added: AddedFilter?, notContactedForDays: Int?) -> String {
        var parts: [String] = []
        if let t = tokens.first(where: { $0.field == .title }) { parts.append(t.value.lowercased() + (count == 1 ? "" : "s")) }
        let noun = parts.isEmpty ? (count == 1 ? "person" : "people") : parts.removeFirst()
        var line = count == 0 ? "No \(noun)" : "\(count) \(noun)"
        for t in tokens {
            switch t.field {
            case .company: line += " at \(t.value)"
            case .location: line += " in \(t.value)"
            case .group: line += " in \(t.value)"
            case .met: line += " you met at \(t.value)"
            case .name: line += " named \(t.value)"
            default: break
            }
        }
        if let added { line += " · \(added.label.lowercased())" }
        if let d = notContactedForDays { line += " · not in touch for \(ReconnectEngine.humanDuration(days: d).lowercased())" }
        return line
    }
}
