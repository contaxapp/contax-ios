import Foundation

/// Contax search: free-text fuzzy search across every field, plus "query tokens" that narrow
/// results by field. Tokens can be typed (`#Boston`, `$Acme`, `!Family`, `@conference`,
/// `company:Acme`, `met:"Code Conf"`) or tapped as chips.
enum SearchField: String, CaseIterable, Identifiable, Codable, Hashable {
    case any, name, company, title, location, group, notes, met, email, phone
    var id: String { rawValue }

    var title: String {
        switch self {
        case .any: "Anything"
        case .name: "Name"
        case .company: "Company"
        case .title: "Job title"
        case .location: "Location"
        case .group: "Group"
        case .notes: "Notes"
        case .met: "Where we met"
        case .email: "Email"
        case .phone: "Phone"
        }
    }

    var symbol: String {
        switch self {
        case .any: "magnifyingglass"
        case .name: "person"
        case .company: "building.2"
        case .title: "briefcase"
        case .location: "mappin"
        case .group: "square.stack.3d.up"
        case .notes: "note.text"
        case .met: "sparkles"
        case .email: "envelope"
        case .phone: "phone"
        }
    }

    /// Single-character shortcut (kept from the original Contax design).
    var shortcut: Character? {
        switch self {
        case .location: "#"
        case .company: "$"
        case .group: "!"
        case .notes: "@"
        default: nil
        }
    }

    static let keywordMap: [String: SearchField] = [
        "name": .name, "company": .company, "cmpy": .company, "co": .company, "org": .company, "at": .company,
        "title": .title, "role": .title, "job": .title, "city": .location, "in": .location, "location": .location, "loc": .location,
        "group": .group, "list": .group, "circle": .group, "note": .notes, "notes": .notes, "met": .met, "event": .met,
        "email": .email, "mail": .email, "phone": .phone, "tel": .phone,
    ]
}

struct SearchToken: Identifiable, Hashable, Codable {
    var id = UUID()
    var field: SearchField
    var value: String
}

struct SearchQuery: Equatable {
    var tokens: [SearchToken] = []
    var freeText: [String] = []
    var isEmpty: Bool { tokens.isEmpty && freeText.isEmpty }

    /// Parses typed text into tokens + free words. Quoted values keep spaces: `met:"code conf"`.
    static func parse(_ text: String, extraTokens: [SearchToken] = []) -> SearchQuery {
        var q = SearchQuery(tokens: extraTokens)
        for part in tokenize(text) {
            if let first = part.first, let field = SearchField.allCases.first(where: { $0.shortcut == first }), part.count > 1 {
                q.tokens.append(.init(field: field, value: String(part.dropFirst()).trimmingCharacters(in: CharacterSet(charactersIn: "\""))))
            } else if let colon = part.firstIndex(of: ":"), colon != part.startIndex {
                let key = part[..<colon].lowercased()
                let value = String(part[part.index(after: colon)...]).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                if let field = SearchField.keywordMap[key], !value.isEmpty {
                    q.tokens.append(.init(field: field, value: value))
                } else {
                    q.freeText.append(part)
                }
            } else {
                q.freeText.append(part.trimmingCharacters(in: CharacterSet(charactersIn: "\"")))
            }
        }
        // Filler words ("designer in san francisco") would otherwise have to match a field and sink the search.
        let stopwords: Set<String> = ["in", "at", "the", "a", "an", "of", "from", "who", "with", "and", "for", "my", "to", "on", "is", "people", "person", "someone"]
        let words = q.freeText.map(\.folded).filter { !$0.isEmpty }
        let meaningful = words.filter { !stopwords.contains($0) }
        q.freeText = meaningful.isEmpty ? words : meaningful
        return q
    }

    static func tokenize(_ text: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var inQuotes = false
        for ch in text {
            if ch == "\"" { inQuotes.toggle(); current.append(ch); continue }
            if ch.isWhitespace && !inQuotes {
                if !current.isEmpty { parts.append(current); current = "" }
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty { parts.append(current) }
        return parts
    }
}

/// Pre-folded text for one person, so repeated searches are fast.
struct SearchDocument {
    let person: Person
    let fields: [SearchField: [String]]

    init(_ p: Person) {
        person = p
        var f: [SearchField: [String]] = [:]
        f[.name] = [p.displayName, p.nickname ?? "", p.givenName ?? "", p.familyName ?? ""].map(\.folded).filter { !$0.isEmpty }
        f[.company] = [p.organization ?? "", p.department ?? ""].map(\.folded).filter { !$0.isEmpty }
        f[.title] = [p.jobTitle ?? ""].map(\.folded).filter { !$0.isEmpty }
        f[.location] = ([p.city ?? "", p.region ?? "", p.country ?? "", p.createdPlace ?? ""] + p.addressList.map(\.singleLine)).map(\.folded).filter { !$0.isEmpty }
        f[.group] = p.groupList.map(\.displayName.folded)
        f[.notes] = (p.noteList.compactMap(\.body) + [p.importedNote ?? ""] + p.interactionList.compactMap(\.summary)
            + p.factList.map { "\($0.label ?? "") \($0.value ?? "")" }
            + p.relationshipList.map { "\($0.relationshipKind.title) \($0.displayOtherName)" }).map(\.folded).filter { !$0.isEmpty }
        f[.met] = [p.metAt ?? "", p.metEvent ?? "", p.createdPlace ?? ""].map(\.folded).filter { !$0.isEmpty }
        f[.email] = p.emailList.compactMap { $0.value?.lowercased() }
        f[.phone] = p.phoneList.compactMap(\.value).map { $0.filter(\.isNumber) }
        fields = f
    }
}

struct SearchResult: Identifiable {
    var id: ObjectIdentifier { ObjectIdentifier(person) }
    let person: Person
    let score: Double
    let matchedFields: [SearchField]
}

enum SearchEngine {
    static let weights: [SearchField: Double] = [.name: 3, .company: 2, .title: 1.5, .location: 1.2, .group: 1.2, .met: 1.2, .email: 1, .phone: 1, .notes: 0.8]

    static func search(_ query: SearchQuery, in docs: [SearchDocument]) -> [SearchResult] {
        guard !query.isEmpty else { return [] }
        var results: [SearchResult] = []
        for doc in docs {
            var score = 0.0
            var matched: [SearchField] = []
            var ok = true
            for token in query.tokens {
                let needle = token.field == .phone ? token.value.filter(\.isNumber) : token.value.folded
                let fieldsToCheck: [SearchField] = token.field == .any ? Array(weights.keys) : [token.field]
                var best = 0.0
                for f in fieldsToCheck {
                    let s = matchScore(needle, in: doc.fields[f] ?? [])
                    if s > best { best = s; if !matched.contains(f) { matched.append(f) } }
                }
                if best == 0 { ok = false; break }
                score += best * 2
            }
            guard ok else { continue }
            for word in query.freeText {
                var best = 0.0
                var bestField: SearchField?
                for (f, w) in weights {
                    let needle = f == .phone ? word.filter(\.isNumber) : word
                    guard !needle.isEmpty else { continue }
                    let s = matchScore(needle, in: doc.fields[f] ?? []) * w
                    if s > best { best = s; bestField = f }
                }
                if best == 0 { ok = false; break }
                score += best
                if let bestField, !matched.contains(bestField) { matched.append(bestField) }
            }
            guard ok else { continue }
            if doc.person.isFavorite { score += 0.5 }
            results.append(.init(person: doc.person, score: score, matchedFields: matched))
        }
        return results.sorted { $0.score == $1.score ? $0.person.sortKey < $1.person.sortKey : $0.score > $1.score }
    }

    /// 10 exact word / 8 word-prefix / 6 substring / 3 fuzzy / 0 none.
    static func matchScore(_ needle: String, in haystacks: [String]) -> Double {
        guard !needle.isEmpty else { return 0 }
        var best = 0.0
        for hay in haystacks where !hay.isEmpty {
            let words = hay.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
            if words.contains(needle) { return 10 }
            if words.contains(where: { $0.hasPrefix(needle) }) { best = max(best, 8); continue }
            if hay.contains(needle) { best = max(best, 6); continue }
            if needle.count >= 4 {
                let maxDist = needle.count >= 7 ? 2 : 1
                if words.contains(where: { abs($0.count - needle.count) <= maxDist && levenshtein($0, needle) <= maxDist }) {
                    best = max(best, 3)
                } else if needle.count >= 5, words.contains(where: { $0.count > needle.count && levenshtein(String($0.prefix(needle.count)), needle) <= 1 }) {
                    best = max(best, 2.5)
                }
            }
        }
        return best
    }

    static func levenshtein(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var prev = Array(0...b.count)
        var cur = Array(repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            cur[0] = i
            for j in 1...b.count {
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }
            swap(&prev, &cur)
        }
        return prev[b.count]
    }

    /// Autocomplete values for a token field (e.g. all companies starting with "ac").
    static func suggestions(for field: SearchField, prefix: String, in docs: [SearchDocument], limit: Int = 8) -> [String] {
        let needle = prefix.folded
        var counts: [String: Int] = [:]
        for doc in docs {
            let raw: [String]
            switch field {
            case .company: raw = [doc.person.organization ?? ""]
            case .location: raw = [doc.person.city ?? ""] + doc.person.addressList.compactMap(\.city)
            case .group: raw = doc.person.groupList.map(\.displayName)
            case .met: raw = [doc.person.metEvent ?? "", doc.person.metAt ?? ""]
            case .title: raw = [doc.person.jobTitle ?? ""]
            default: raw = []
            }
            for v in raw where !v.isEmpty && (needle.isEmpty || v.folded.hasPrefix(needle) || v.folded.contains(needle)) {
                counts[v, default: 0] += 1
            }
        }
        return counts.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }.prefix(limit).map(\.key)
    }
}
