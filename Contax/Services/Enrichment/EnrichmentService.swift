import CoreData
import FirebaseAI
import Foundation
import Observation
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Finds a person's public profile on the web (Exa people search) and turns what it says about their
/// current role into *proposed* updates. Identity is never assumed: ambiguous matches are shown to the
/// user as candidates, and nothing is applied without review.
@MainActor
@Observable
final class EnrichmentService {
    static let shared = EnrichmentService()

    var provider: EnrichmentProvider = ExaProvider()

    // Bulk refresh progress
    var isRunning = false
    var progress = 0
    var total = 0
    var lastError: EnrichmentError?
    private var bulkTask: Task<Void, Never>?

    static var hasConsent: Bool {
        get { UserDefaults.standard.bool(forKey: "enrichmentConsent") }
        set { UserDefaults.standard.set(newValue, forKey: "enrichmentConsent") }
    }

    struct ProfileFacts: Equatable {
        var title = ""
        var company = ""
        var city = ""
        var country = ""
    }

    enum Outcome {
        /// Proposals were created (count may be 0 when nothing changed).
        case proposed(Int, EnrichmentCandidate)
        /// Several plausible profiles — ask the user which one is them.
        case needsConfirmation([EnrichmentCandidate])
        case noMatch
    }

    // MARK: Query & matching

    static func query(for p: Person) -> String {
        [p.displayName, p.organization ?? "", p.jobTitle ?? "", p.city ?? ""]
            .filter { !$0.isEmpty }.joined(separator: " ") + " professional profile"
    }

    /// Higher is better. Requires the full name to appear for a confident match.
    static func score(_ c: EnrichmentCandidate, for p: Person) -> Int {
        let hay = (c.title + " " + c.text.prefix(1500) + " " + c.highlights.joined(separator: " ")).folded
        var s = 0
        let given = (p.givenName ?? "").folded, family = (p.familyName ?? "").folded
        if !given.isEmpty, hay.contains(given) { s += 2 }
        if !family.isEmpty, hay.contains(family) { s += 3 }
        if c.title.folded.contains("\(given) \(family)".trimmingCharacters(in: .whitespaces)) && !family.isEmpty { s += 2 }
        if let org = p.organization?.folded, org.count > 1, hay.contains(org) { s += 2 }
        if let city = p.city?.folded, city.count > 1, hay.contains(city) { s += 1 }
        if let title = p.jobTitle?.folded, title.count > 2, hay.contains(title) { s += 1 }
        if let known = p.socialList.compactMap(\.urlString).first(where: { UpdateEngine.normalizedURL($0) == UpdateEngine.normalizedURL(c.url) }), !known.isEmpty { s += 10 }
        return s
    }

    /// Picks a confident candidate, or returns the ambiguous shortlist.
    static func choose(_ candidates: [EnrichmentCandidate], for p: Person) -> Outcome {
        let ranked = candidates.map { ($0, score($0, for: p)) }.filter { $0.1 >= 4 }.sorted { $0.1 > $1.1 }
        guard let best = ranked.first else { return .noMatch }
        if ranked.count > 1, ranked[1].1 >= best.1 - 1 { return .needsConfirmation(ranked.prefix(4).map(\.0)) }
        if best.1 < 6 { return .needsConfirmation(ranked.prefix(4).map(\.0)) }
        return .proposed(0, best.0)
    }

    // MARK: Profile parsing

    /// "Priya Shah - VP Product - Stripe | LinkedIn", "Priya Shah – Product Manager at Stripe", …
    static func heuristicFacts(from c: EnrichmentCandidate, name: String) -> ProfileFacts {
        var f = ProfileFacts()
        let separators = [" | ", " - ", " – ", " — ", " · "]
        var parts = [c.title]
        for sep in separators { parts = parts.flatMap { $0.components(separatedBy: sep) } }
        parts = parts.map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && $0.folded != name.folded && !["linkedin", "x", "twitter"].contains($0.folded) && !$0.folded.hasSuffix("linkedin") }
        let roleSource = parts.first { $0.range(of: " at ", options: .caseInsensitive) != nil }
            ?? c.highlights.first { $0.range(of: " at ", options: .caseInsensitive) != nil }
        if let roleSource, let r = roleSource.range(of: " at ", options: .caseInsensitive) {
            f.title = String(roleSource[..<r.lowerBound]).trimmingCharacters(in: .whitespaces)
            f.company = String(roleSource[r.upperBound...]).components(separatedBy: CharacterSet(charactersIn: ",.|")).first?
                .trimmingCharacters(in: .whitespaces) ?? ""
        } else if parts.count >= 2 {
            f.title = parts[0]
            f.company = parts[1]
        } else if parts.count == 1 {
            f.title = parts[0]
        }
        let text = c.text + "\n" + c.highlights.joined(separator: "\n")
        if let m = text.firstMatch(of: /(?i)(?:location|based in|located in|lives in)[:\s]+([A-Z][\w .'\-]{1,40}?)(?:,\s*([A-Z][\w .'\-]{1,40}?))?(?:,\s*([A-Z][\w .'\-]{1,40}))?(?:[\n.|·]|$)/) {
            f.city = String(m.output.1).trimmingCharacters(in: .whitespaces)
            if let last = m.output.3 ?? m.output.2 { f.country = String(last).trimmingCharacters(in: .whitespaces) }
        }
        // Guard against obviously wrong values (long sentences).
        if f.title.split(separator: " ").count > 8 { f.title = "" }
        if f.company.split(separator: " ").count > 6 { f.company = "" }
        return f
    }

    static func facts(from c: EnrichmentCandidate, for p: Person) async -> ProfileFacts {
        await facts(from: c, name: p.displayName).value
    }

    /// Patterns always run; on-device model (iOS 26) → Gemini (opt-in; sends the public profile text) refine them.
    static func facts(from c: EnrichmentCandidate, name: String) async -> Intelligent<ProfileFacts> {
        let heuristic = heuristicFacts(from: c, name: name)
        var onDevice: (() async throws -> ProfileFacts)?
        #if canImport(FoundationModels)
        onDevice = {
            if #available(iOS 26.0, macOS 26.0, *) { return try await modelFacts(from: c, name: name) }
            throw OnDeviceLLM.LLMError.unavailable
        }
        #endif
        let r = await Intelligence.run(.profileExtraction, contextChars: c.text.count, onDevice: onDevice,
                                       cloud: { try await cloudFacts(from: c, name: name) },
                                       accept: { !$0.title.isEmpty || !$0.company.isEmpty || !$0.city.isEmpty },
                                       rules: { heuristic })
        guard r.source != .rules else { return r }
        var f = heuristic
        if !r.value.title.isEmpty { f.title = r.value.title }
        if !r.value.company.isEmpty { f.company = r.value.company }
        if !r.value.city.isEmpty { f.city = r.value.city }
        if !r.value.country.isEmpty { f.country = r.value.country }
        return Intelligent(value: f, source: r.source)
    }

    static func cloudFacts(from c: EnrichmentCandidate, name: String) async throws -> ProfileFacts {
        struct F: Decodable { let currentTitle: String?, currentCompany: String?, city: String?, country: String? }
        let schema = Schema.object(properties: ["currentTitle": .string(), "currentCompany": .string(), "city": .string(), "country": .string()],
                                   optionalProperties: ["currentTitle", "currentCompany", "city", "country"])
        // Public profile text only — no data from the user's contacts.
        let prompt = "Person: \(name)\nPage title: \(c.title)\n\(c.highlights.joined(separator: "\n"))\n\(c.text.prefix(6000))"
        let r = try await CloudAI.json(F.self, system: """
        You read a public profile page and report the named person's CURRENT role and location.
        Only use what the text states about their present situation. Omit fields when unsure.
        """, prompt: prompt, schema: schema)
        return ProfileFacts(title: r.currentTitle ?? "", company: r.currentCompany ?? "", city: r.city ?? "", country: r.country ?? "")
    }

    #if canImport(FoundationModels)
    @available(iOS 26.0, macOS 26.0, *)
    @Generable
    struct ModelFacts {
        @Guide(description: "The person's CURRENT job title, empty if not stated")
        var currentTitle: String
        @Guide(description: "The person's CURRENT employer, empty if not stated")
        var currentCompany: String
        @Guide(description: "City where they are currently based, empty if not stated")
        var city: String
        @Guide(description: "Country where they are currently based, empty if not stated")
        var country: String
    }

    @available(iOS 26.0, macOS 26.0, *)
    static func modelFacts(from c: EnrichmentCandidate, name: String) async throws -> ProfileFacts {
        let session = LanguageModelSession(instructions: """
        You read a public profile page and report the named person's current role and location.
        Only use what the text states about their present situation. Leave fields empty when unsure.
        """)
        let prompt = "Person: \(name)\nPage title: \(c.title)\n\(c.highlights.joined(separator: "\n"))\n\(c.text.prefix(3000))"
        let r = try await session.respond(to: prompt, generating: ModelFacts.self).content
        return ProfileFacts(title: r.currentTitle, company: r.currentCompany, city: r.city, country: r.country)
    }
    #endif

    // MARK: Run

    /// Looks someone up and stores proposals. Throws `EnrichmentError` on service problems.
    func checkForUpdates(_ person: Person) async throws -> Outcome {
        let candidates = try await provider.searchPeople(query: Self.query(for: person), numResults: 5)
        switch Self.choose(candidates, for: person) {
        case .proposed(_, let best):
            let n = await apply(best, to: person)
            return .proposed(n, best)
        case let other:
            return other
        }
    }

    /// Creates proposals from a confirmed profile. Returns how many were created.
    @discardableResult
    func apply(_ c: EnrichmentCandidate, to person: Person) async -> Int {
        let f = await Self.facts(from: c, for: person)
        var snap = PersonSnapshot(id: person.uuid)
        snap.organization = f.company
        snap.jobTitle = f.title
        snap.city = f.city
        snap.country = f.country
        let profile = ContactParser.socialProfile(for: URL(string: c.url) ?? URL(string: "https://example.com")!)
        snap.socials = [profile]
        let changes = UpdateEngine.diff(person, snap).filter { [.organization, .jobTitle, .city, .country, .social].contains($0.field) }
        let created = UpdateEngine.propose(changes, for: person, source: .exa, detail: c.url)
        person.managedObjectContext?.saveIfNeeded()
        return created.count
    }

    /// People in the closest circles ("Core" and "Circle").
    static func bulkCandidates(in ctx: NSManagedObjectContext) -> [Person] {
        DataStore.allPeople(in: ctx).filter { ($0.accessLevel?.accessRank ?? 99) <= 2 && !$0.displayName.isEmpty && $0.familyName?.isEmpty == false }
    }

    /// Rate-limited (≤ 1 request/s), cancellable refresh. Ambiguous matches are skipped (reviewable per person).
    func refreshClosestCircles(in ctx: NSManagedObjectContext) {
        guard !isRunning else { return }
        let people = Self.bulkCandidates(in: ctx)
        total = people.count
        progress = 0
        lastError = nil
        isRunning = true
        bulkTask = Task {
            for p in people {
                if Task.isCancelled { break }
                do {
                    _ = try await checkForUpdates(p)
                } catch let e as EnrichmentError {
                    lastError = e
                    if [.quotaExceeded, .notPremium, .deviceCheckFailed, .notConfigured].contains(e) { break }
                } catch {}
                progress += 1
                try? await Task.sleep(for: .milliseconds(1100))
            }
            isRunning = false
            ctx.saveIfNeeded()
        }
    }

    func cancel() {
        bulkTask?.cancel()
        isRunning = false
    }
}
