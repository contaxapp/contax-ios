import CoreData
import XCTest
@testable import Contax

final class IntelligencePlanTests: XCTestCase {
    func testStandardTaskPrefersOnDeviceThenCloudThenRules() {
        XCTAssertEqual(Intelligence.plan(for: .relationshipBrief, modelAvailable: true, cloudAvailable: true), [.onDeviceModel, .cloud, .rules])
        XCTAssertEqual(Intelligence.plan(for: .relationshipBrief, modelAvailable: false, cloudAvailable: true), [.cloud, .rules])
        XCTAssertEqual(Intelligence.plan(for: .relationshipBrief, modelAvailable: true, cloudAvailable: false), [.onDeviceModel, .rules])
        XCTAssertEqual(Intelligence.plan(for: .relationshipBrief, modelAvailable: false, cloudAvailable: false), [.rules])
    }

    func testAdvancedTaskWithLargeContextGoesToCloudFirst() {
        XCTAssertEqual(Intelligence.plan(for: .askContax, modelAvailable: true, cloudAvailable: true, contextChars: 20_000), [.cloud, .onDeviceModel, .rules])
        XCTAssertEqual(Intelligence.plan(for: .askContax, modelAvailable: true, cloudAvailable: true, contextChars: 500), [.onDeviceModel, .cloud, .rules])
        // Without cloud, large context still tries on-device before rules.
        XCTAssertEqual(Intelligence.plan(for: .askContax, modelAvailable: true, cloudAvailable: false, contextChars: 20_000), [.onDeviceModel, .rules])
    }

    @MainActor
    func testRunFallsBackToRulesWhenTiersFail() async {
        struct Boom: Error {}
        let r = await Intelligence.run(.drafting, onDevice: { throw Boom() }, cloud: { throw Boom() }, rules: { "template" })
        XCTAssertEqual(r.value, "template")
        XCTAssertEqual(r.source, .rules)
        XCTAssertTrue(r.source.isOnDevice)
    }
}

final class RedactionTests: XCTestCase {
    func testRedactsEmailsAndPhones() {
        let s = Redactor.redact("Call Priya on +1 (415) 555-0134 or +447946095812, email priya.shah@stripe.com. She loves climbing.")
        XCTAssertFalse(s.contains("555-0134"))
        XCTAssertFalse(s.contains("7946095812"))
        XCTAssertFalse(s.contains("priya.shah@stripe.com"))
        XCTAssertTrue(s.contains("[email]"))
        XCTAssertTrue(s.contains("[phone]"))
        XCTAssertTrue(s.contains("loves climbing"))
    }

    @MainActor
    func testAskContaxSummaryHasNoContactDetails() async throws {
        let pc = PersistenceController(inMemory: true)
        var snap = PersonSnapshot()
        snap.givenName = "Gabe"; snap.familyName = "Ruiz"; snap.organization = "Acme"
        snap.phones = [.init(label: "mobile", value: "+1 212 555 0199")]
        snap.emails = [.init(label: "work", value: "gabe@acme.com")]
        snap.notes = ["Text him at 212 555 0199 about the deal"]
        let p = DataStore.createPerson(from: snap, in: pc.viewContext)
        let summary = AskContax.summary(of: p)
        XCTAssertTrue(summary.contains("Gabe"))
        XCTAssertFalse(summary.contains("gabe@acme.com"))
        XCTAssertFalse(summary.contains("555 0199"))
    }
}

final class NaturalLanguageTests: XCTestCase {
    func testEntityRecognitionFindsPeopleOrgsPlaces() {
        let e = NLAnalyzer.entities(in: "Had coffee with Sarah Johnson from Microsoft in London yesterday.")
        XCTAssertTrue(e.people.contains { $0.contains("Sarah") }, "\(e)")
        XCTAssertTrue(e.places.contains("London") || e.organizations.contains("Microsoft"), "\(e)")
    }

    func testParserUsesEntitiesToFillGaps() {
        var base = ContactParser.Result()
        base.snapshot.givenName = "Sarah"
        let r = ContactParser.enrichWithEntities(base, text: "Met Sarah Johnson who works at Microsoft in London")
        XCTAssertEqual(r.snapshot.givenName, "Sarah")
        XCTAssertEqual(r.snapshot.familyName, "Johnson")
    }

    func testKeywordsAreLemmatised() {
        let k = NLAnalyzer.keywords(in: "She loves climbing mountains")
        XCTAssertTrue(k.contains { $0.hasPrefix("climb") }, "\(k)")
    }
}

final class SemanticIndexTests: XCTestCase {
    /// Deterministic vectorizer: one dimension per topic word.
    struct StubVectorizer: SentenceVectorizer {
        let topics = ["climb", "boulder", "coffee", "espresso", "piano", "music"]
        func vector(for text: String) -> [Double]? {
            let t = text.lowercased()
            var v = topics.map { t.contains($0) ? 1.0 : 0.0 }
            // "climb" and "boulder" are related; so are coffee/espresso and piano/music.
            if v[0] == 1 || v[1] == 1 { v[0] = 1; v[1] = 1 }
            if v[2] == 1 || v[3] == 1 { v[2] = 1; v[3] = 1 }
            if v[4] == 1 || v[5] == 1 { v[4] = 1; v[5] = 1 }
            return v.allSatisfy { $0 == 0 } ? nil : v
        }
    }

    func testCosine() {
        XCTAssertEqual(SemanticIndex.cosine([1, 0], [1, 0]), 1, accuracy: 1e-9)
        XCTAssertEqual(SemanticIndex.cosine([1, 0], [0, 1]), 0, accuracy: 1e-9)
        XCTAssertEqual(SemanticIndex.cosine([], []), 0)
    }

    func testRankFindsRelatedMeaning() {
        let stub = StubVectorizer()
        let a = UUID(), b = UUID(), c = UUID()
        func entry(_ s: [String]) -> SemanticIndex.Entry {
            SemanticIndex.Entry(hash: 0, snippets: s, vectors: s.compactMap { stub.vector(for: $0) })
        }
        let entries: [UUID: SemanticIndex.Entry] = [
            a: entry(["Goes bouldering every weekend"]),
            b: entry(["Drinks espresso, no sugar"]),
            c: entry(["Plays piano in a band"]),
        ]
        let hits = SemanticIndex.rank(query: stub.vector(for: "who loves to climb")!, entries: entries, threshold: 0.5, limit: 5)
        XCTAssertEqual(hits.first?.personID, a)
        XCTAssertEqual(hits.count, 1)
        XCTAssertEqual(hits.first?.snippet, "Goes bouldering every weekend")
    }

    func testStableHashIsDeterministic() {
        XCTAssertEqual(SemanticIndex.stableHash("hello"), SemanticIndex.stableHash("hello"))
        XCTAssertNotEqual(SemanticIndex.stableHash("hello"), SemanticIndex.stableHash("hellp"))
    }
}

@MainActor
final class NoteIntelligenceTests: XCTestCase {
    func testPatternFacts() {
        let f = NoteIntelligence.patternFacts(from: "Her daughter Maya started college. She's allergic to peanuts and loves rock climbing. Coffee order is an oat flat white. Vegetarian.")
        XCTAssertTrue(f.contains { $0.category == .family && $0.label == "Kids" && $0.value == "Maya" }, "\(f)")
        XCTAssertTrue(f.contains { $0.category == .health && $0.value.lowercased().contains("peanuts") }, "\(f)")
        XCTAssertTrue(f.contains { $0.category == .likes && $0.value.lowercased().contains("rock climbing") }, "\(f)")
        XCTAssertTrue(f.contains { $0.category == .food && $0.label == "Coffee order" }, "\(f)")
        XCTAssertTrue(f.contains { $0.label == "Diet" && $0.value == "Vegetarian" }, "\(f)")
    }

    func testPatternFactsIgnoresPlainNotes() {
        XCTAssertTrue(NoteIntelligence.patternFacts(from: "Caught up about the quarterly plan.").isEmpty)
    }

    func testTidy() {
        XCTAssertEqual(NoteIntelligence.tidy("  met at the  conf , i think she was great"), "Met at the conf, I think she was great.")
    }
}

@MainActor
final class DraftingAndAskTests: StoreTestCase {
    func testTemplateDraftsMentionThePerson() {
        let p = makePerson("Priya", "Shah", company: "Stripe")
        XCTAssertTrue(Drafter.template(.birthday, for: p, myName: "Alex").contains("Priya"))
        XCTAssertTrue(Drafter.template(.reconnect, for: p, myName: "Alex").contains("Stripe"))
        XCTAssertTrue(Drafter.template(.introRequest(targetName: "Sam Lee"), for: p, myName: "").contains("Sam Lee"))
        let intro = Drafter.template(.introduction(other: .init(firstName: "Gabe", role: "Partner at Acme", context: "")), for: p, myName: "Alex")
        XCTAssertTrue(intro.contains("Gabe") && intro.contains("Priya") && intro.contains("Alex"))
    }

    func testBriefTemplateNeverShowsNonsenseDurations() {
        let p = makePerson("Kate", "Bell", company: "Creative Consulting")
        p.addedSource = .estimated
        let brief = RelationshipBrief.template(for: p)
        XCTAssertTrue(brief.contains("Creative Consulting"))
        XCTAssertTrue(brief.contains("No conversations logged yet"), brief)
        XCTAssertFalse(brief.contains("years"))
    }

    func testAskReferencesParsing() {
        XCTAssertEqual(AskContax.referencedIndices(in: "Try [2] and [1], maybe [9].", count: 3), [1, 0])
        let a = makePerson("Ann", "Lee"), b = makePerson("Bo", "Kim")
        XCTAssertEqual(AskContax.cleanReferences("Invite [2] and [1].", candidates: [a, b]), "Invite Bo Kim and Ann Lee.")
    }

    func testAskCandidatesUseStructuredSearch() {
        makePerson("Priya", "Shah", company: "Stripe", city: "San Francisco")
        makePerson("Gabe", "Ruiz", company: "Acme", city: "New York")
        let people = DataStore.allPeople(in: ctx)
        let c = AskContax.candidates(for: "who do I know at Stripe?", people: people)
        XCTAssertEqual(c.first?.givenName, "Priya")
    }

    func testCircleSuggestionsFromFrequency() {
        let busy = makePerson("Busy", "Friend")
        for i in 0..<9 { DataStore.logInteraction(.call, with: busy, date: daysAgo(i * 5)) }
        let quiet = makePerson("Quiet", "Contact")
        let s = SmartOrganizer.circleSuggestions(people: [busy, quiet])
        XCTAssertEqual(s.first { $0.person == busy }?.circleName, "Core")
        XCTAssertEqual(s.first { $0.person == quiet }?.circleName, "Orbit")
    }

    func testSmartRulesFromSentenceHeuristics() {
        makePerson("Priya", "Shah", company: "Stripe", city: "San Francisco")
        let vocab = MemoryVocabulary(people: DataStore.allPeople(in: ctx))
        let set = SmartOrganizer.heuristicRules(from: "everyone at Stripe in San Francisco", vocabulary: vocab)
        XCTAssertTrue(set.rules.contains { $0.field == .company && $0.value == "Stripe" }, "\(set)")
        XCTAssertTrue(set.rules.contains { $0.field == .city && $0.value == "San Francisco" }, "\(set)")
    }
}

@MainActor
final class WebPeopleSearchTests: StoreTestCase {
    func testDedupeMatchesExistingContactByNameAndCompany() {
        let priya = makePerson("Priya", "Shah", company: "Stripe")
        makePerson("Priya", "Shah", company: "Acme")
        let people = DataStore.allPeople(in: ctx)
        let web = WebPeopleSearch.WebPerson(url: "https://linkedin.com/in/priya", name: "Priya Shah", headline: "", title: "PM",
                                            company: "Stripe", city: "", country: "", imageURL: nil)
        XCTAssertEqual(WebPeopleSearch.existingMatch(for: web, in: people), priya)
        let stranger = WebPeopleSearch.WebPerson(url: "https://x.com/sam", name: "Sam Lee", headline: "", title: "", company: "Stripe",
                                                 city: "", country: "", imageURL: nil)
        XCTAssertNil(WebPeopleSearch.existingMatch(for: stranger, in: people))
    }

    func testIntroPathsPreferSameCompanyThenPastCompanyThenCity() {
        let current = makePerson("Priya", "Shah", company: "Stripe")
        let alum = makePerson("Gabe", "Ruiz", company: "Acme")
        DataStore.logInteraction(.lifeEvent, with: alum, summary: "Moved from Stripe to Acme")
        let local = makePerson("Maya", "Iyer", company: "Figma", city: "San Francisco")
        makePerson("Rohan", "Mehta", company: "Zerodha", city: "Bengaluru")
        let web = WebPeopleSearch.WebPerson(url: "https://example.com/sam", name: "Sam Lee", headline: "", title: "Engineer",
                                            company: "Stripe", city: "San Francisco", country: "", imageURL: nil)
        let paths = WebPeopleSearch.introPaths(for: web, in: DataStore.allPeople(in: ctx))
        XCTAssertEqual(paths.map(\.person), [current, alum, local])
        XCTAssertEqual(paths.map(\.reason), [.sameCompany, .pastCompany, .sameCity])
    }

    func testHeuristicRewriteAndNameParsing() {
        XCTAssertEqual(WebPeopleSearch.heuristicRewrite("PM at Stripe in SF who worked on payments"), "Product Manager Stripe San Francisco payments")
        XCTAssertEqual(WebPeopleSearch.displayName(fromTitle: "Sam Lee - Staff Engineer - Stripe | LinkedIn"), "Sam Lee")
        XCTAssertEqual(WebPeopleSearch.headline(fromTitle: "Sam Lee - Staff Engineer - Stripe | LinkedIn", name: "Sam Lee"), "Staff Engineer · Stripe")
    }

    func testAddPrefillCarriesProfileURLAndNote() {
        let web = WebPeopleSearch.WebPerson(url: "https://www.linkedin.com/in/samlee", name: "Sam Lee", headline: "", title: "Engineer",
                                            company: "Stripe", city: "San Francisco", country: "", imageURL: nil)
        let s = WebPeopleSearch.snapshot(for: web)
        XCTAssertEqual(s.givenName, "Sam")
        XCTAssertEqual(s.familyName, "Lee")
        XCTAssertEqual(s.socials.first?.service, "linkedin")
        XCTAssertEqual(s.notes, ["Found via web search"])
        XCTAssertTrue(s.metAt.isEmpty)
    }
}
