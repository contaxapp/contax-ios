import Foundation
import Observation

/// "Search people even if not in your contacts" — Exa people search through Contax's server,
/// with on-device query rewriting and profile reading, duplicate detection against your contacts,
/// and warm-intro paths through people you already know. Results live in memory only: strangers'
/// data is never stored unless the user explicitly adds them.
@MainActor
@Observable
final class WebPeopleSearch {
    static let shared = WebPeopleSearch()

    struct WebPerson: Identifiable, Hashable {
        var id: String { url }
        let url: String
        var name: String
        var headline: String
        var title: String
        var company: String
        var city: String
        var country: String
        var imageURL: URL?
        var source: IntelligenceSource = .rules
        var domain: String { URL(string: url)?.host?.replacingOccurrences(of: "www.", with: "") ?? "" }
    }

    struct IntroPath: Identifiable {
        enum Reason { case sameCompany, pastCompany, sameCity }
        var id: ObjectIdentifier { ObjectIdentifier(person) }
        let person: Person
        let reason: Reason
        var label: String {
            switch reason {
            case .sameCompany: "works there"
            case .pastCompany: "used to work there"
            case .sameCity: "lives nearby"
            }
        }
    }

    // In-memory state for the last search
    var query = ""
    var results: [WebPerson] = []
    var isSearching = false
    var errorMessage: String?
    var needsPremium = false
    var remainingToday: Int?

    static var hasConsent: Bool {
        get { UserDefaults.standard.bool(forKey: "webPeopleSearchConsent") }
        set { UserDefaults.standard.set(newValue, forKey: "webPeopleSearchConsent") }
    }

    // MARK: Query rewriting

    /// Natural description → concise profile query ("PM at Stripe in SF who worked on payments" → "Product Manager Stripe San Francisco payments").
    static func rewrite(_ text: String) async -> String {
        let heuristic = heuristicRewrite(text)
        let instructions = "Rewrite the user's description of a person into a concise web search query for finding their professional profile. Keep names, roles, companies, places and topics. Return only the query, under 12 words."
        let r = await Intelligence.run(.webQueryRewrite,
                                       onDevice: text.split(separator: " ").count >= 5 ? { try await OnDeviceLLM.text(instructions: instructions, prompt: text) } : nil,
                                       cloud: nil, // the query already goes to Exa; no need to involve a second provider
                                       accept: { !$0.isEmpty && $0.count < 160 },
                                       rules: { heuristic })
        return r.value.trimmingCharacters(in: CharacterSet(charactersIn: "\"' \n"))
    }

    static let abbreviations: [String: String] = [
        "pm": "Product Manager", "sf": "San Francisco", "nyc": "New York", "la": "Los Angeles", "vc": "venture capital",
        "swe": "Software Engineer", "eng": "Engineer", "ceo": "CEO", "cto": "CTO", "ml": "machine learning", "ai": "AI",
    ]

    static func heuristicRewrite(_ text: String) -> String {
        let drop: Set<String> = ["who", "that", "which", "the", "a", "an", "someone", "somebody", "person", "people", "at", "in", "from",
                                 "worked", "works", "working", "on", "with", "and", "is", "was", "find", "me", "i", "know", "looking", "for"]
        let words = text.replacingOccurrences(of: "?", with: " ").split(whereSeparator: { $0.isWhitespace || $0 == "," })
        let kept = words.compactMap { w -> String? in
            let lw = w.lowercased()
            if let full = abbreviations[lw] { return full }
            return drop.contains(lw) ? nil : String(w)
        }
        return kept.joined(separator: " ")
    }

    // MARK: Search

    func search(_ text: String) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 3 else { return }
        query = trimmed
        isSearching = true
        errorMessage = nil
        needsPremium = false
        defer { isSearching = false }
        let q = await Self.rewrite(trimmed)
        do {
            let response = try await ContaxCloud.peopleSearch(query: q, numResults: 10)
            remainingToday = response.remainingToday
            var people: [WebPerson] = []
            for r in response.results {
                guard let url = r.url else { continue }
                let candidate = EnrichmentCandidate(title: r.title ?? "", url: url, text: r.text ?? "", highlights: r.highlights ?? [], image: r.image)
                people.append(await Self.webPerson(from: candidate))
            }
            results = people
        } catch let e as ContaxCloud.CloudError {
            if case .notPremium = e { needsPremium = true }
            errorMessage = e.errorDescription
            results = []
        } catch {
            errorMessage = "Couldn't search the web right now."
            results = []
        }
    }

    func clear() {
        query = ""
        results = []
        errorMessage = nil
        needsPremium = false
    }

    /// Reads a result on-device (patterns → on-device model → Gemini if opted in).
    static func webPerson(from c: EnrichmentCandidate) async -> WebPerson {
        let name = displayName(fromTitle: c.title)
        let facts = await EnrichmentService.facts(from: c, name: name)
        return WebPerson(url: c.url, name: name, headline: headline(fromTitle: c.title, name: name),
                         title: facts.value.title, company: facts.value.company, city: facts.value.city, country: facts.value.country,
                         imageURL: c.image.flatMap(URL.init(string:)), source: facts.source)
    }

    static let titleSeparators = [" | ", " - ", " – ", " — ", " · "]

    static func displayName(fromTitle title: String) -> String {
        var first = title
        for sep in titleSeparators { first = first.components(separatedBy: sep).first ?? first }
        let cleaned = first.trimmingCharacters(in: .whitespaces)
        return cleaned.split(separator: " ").count <= 5 ? cleaned : String(cleaned.split(separator: " ").prefix(3).joined(separator: " "))
    }

    static func headline(fromTitle title: String, name: String) -> String {
        var parts = [title]
        for sep in titleSeparators { parts = parts.flatMap { $0.components(separatedBy: sep) } }
        return parts.map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && $0.folded != name.folded && !$0.folded.contains("linkedin") }
            .joined(separator: " · ")
    }

    // MARK: Dedupe & intro paths

    /// The existing contact this web result is, if any (same name, and same company when both are known).
    static func existingMatch(for w: WebPerson, in people: [Person]) -> Person? {
        let parts = w.name.split(separator: " ").map(String.init)
        guard parts.count >= 2 else { return nil }
        let webKey = ContactMatcher.nameKey(parts[0], parts.dropFirst().joined(separator: " "))
        let named = people.filter { ContactMatcher.nameKey($0.givenName ?? "", $0.familyName ?? "") == webKey }
        if named.count == 1, w.company.isEmpty || (named[0].organization ?? "").isEmpty { return named[0] }
        return named.first { p in
            let org = (p.organization ?? "").folded
            return !org.isEmpty && !w.company.isEmpty && (org.contains(w.company.folded) || w.company.folded.contains(org))
        } ?? (named.count == 1 ? named[0] : nil)
    }

    /// People you know who could introduce you: same company, past company, or same city.
    static func introPaths(for w: WebPerson, in people: [Person], limit: Int = 4) -> [IntroPath] {
        let company = w.company.folded
        let city = w.city.folded
        var out: [IntroPath] = []
        for p in people where existingMatch(for: w, in: [p]) == nil {
            let org = (p.organization ?? "").folded
            if !company.isEmpty, !org.isEmpty, org == company || org.contains(company) || company.contains(org) {
                out.append(IntroPath(person: p, reason: .sameCompany)); continue
            }
            if !company.isEmpty, pastCompanies(of: p).contains(where: { $0 == company || $0.contains(company) }) {
                out.append(IntroPath(person: p, reason: .pastCompany)); continue
            }
            if !city.isEmpty, (p.city ?? "").folded == city {
                out.append(IntroPath(person: p, reason: .sameCity))
            }
        }
        let rank: [IntroPath.Reason: Int] = [.sameCompany: 0, .pastCompany: 1, .sameCity: 2]
        return Array(out.sorted { (rank[$0.reason]!, -$0.person.warmth) < (rank[$1.reason]!, -$1.person.warmth) }.prefix(limit))
    }

    /// Companies someone used to work at, from life events ("Moved from Acme to Stripe") and edit history.
    static func pastCompanies(of p: Person) -> [String] {
        var out: [String] = []
        for i in p.interactionList where i.interactionKind == .lifeEvent {
            if let s = i.summary, let v = firstCapture(#"(?i)from ([^,.]+?) to "#, in: s) { out.append(v.folded) }
        }
        for r in p.revisionList.prefix(10) {
            if let s = r.summary, let v = firstCapture(#"(?i)(?:job|company)[^:]*: ([^→]+?) →"#, in: s) { out.append(v.trimmingCharacters(in: .whitespaces).folded) }
        }
        return out
    }

    static func firstCapture(_ pattern: String, in s: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)), m.numberOfRanges > 1,
              let r = Range(m.range(at: 1), in: s) else { return nil }
        return String(s[r])
    }

    /// Prefill for "Add to Contax".
    static func snapshot(for w: WebPerson) -> PersonSnapshot {
        var s = PersonSnapshot()
        let parts = w.name.split(separator: " ").map(String.init)
        s.givenName = parts.first ?? w.name
        s.familyName = parts.dropFirst().joined(separator: " ")
        s.jobTitle = w.title
        s.organization = w.company
        s.city = w.city
        s.country = w.country
        s.socials = [ContactParser.socialProfile(for: URL(string: w.url) ?? URL(string: "https://example.com")!)]
        s.notes = ["Found via web search"]
        return s
    }
}
