import CoreData
import XCTest
@testable import Contax

/// Briefs with message insights and touchpoint stats; grounding; and that no cloud path gets message text.
@MainActor
final class MessageInsightsBriefTests: StoreTestCase {

    func wife(_ name: String) -> Person {
        let p = makePerson(name)
        let r = Relationship(context: ctx)
        r.kind = "spouse"
        r.note = Relationship.toMeMarker + ":wife"
        r.person = p
        return p
    }

    func touch(_ p: Person, _ kind: InteractionKind, daysAgo: Int, source: String) {
        let i = Interaction(context: ctx)
        i.kind = kind.rawValue
        i.date = Calendar.current.date(byAdding: .day, value: -daysAgo, to: .now)!.addingTimeInterval(-60)
        i.source = source
        i.person = p
    }

    func suggest(_ p: Person, _ kind: InsightKind, _ value: String, confidence: Double = 0.9) -> Fact {
        let c = InsightMerger.Candidate(kind: kind, value: value, confidence: confidence, evidenceDate: .now.addingTimeInterval(-3600))
        InsightMerger.apply([.insert(key: InsightKeys.key(person: p.uuid, kind: kind, value: value), c)], to: p, source: FactSource.macWhatsApp)
        return p.messageSuggestions.first { $0.value == value }!
    }

    // MARK: Stats

    func testTouchpointStats() {
        let now = Date.now
        var touches: [TouchpointStats.Touch] = []
        for d in 0..<25 { touches.append(.init(date: now.addingTimeInterval(-Double(d) * 86_400 - 60), kind: .message, source: "macWhatsApp")) }
        for d in stride(from: 0, to: 28, by: 3) { touches.append(.init(date: now.addingTimeInterval(-Double(d) * 86_400 - 120), kind: .call, source: "macCalls")) }
        let s = TouchpointStats.summarize(touches, now: now)
        XCTAssertEqual(s.messageFrequency, "most days")
        XCTAssertEqual(s.channel, "WhatsApp")
        XCTAssertEqual(s.lastTalked, "today")
        XCTAssertEqual(s.callFrequency, "about twice a week")
        XCTAssertEqual(s.contextLine, "You message most days on WhatsApp; last talked today; you call about twice a week")
        XCTAssertEqual(s.sentence, "You message most days on WhatsApp and talked today. You call about twice a week.")
        XCTAssertTrue(TouchpointStats.summarize([], now: now).isEmpty)
    }

    func testTemplateBriefReadsNaturallyWithStatsAndLately() {
        let p = wife("Princy")
        for d in 0..<22 { touch(p, .message, daysAgo: d, source: "macWhatsApp") }
        for d in stride(from: 0, to: 28, by: 3) { touch(p, .call, daysAgo: d, source: "macCalls") }
        p.latelySummary = "Lately you've talked about her new job and planning a Goa trip in December."
        _ = suggest(p, .promiseMade, "Send the deck")
        ctx.saveIfNeeded()
        let brief = RelationshipBrief.template(for: p)
        XCTAssertTrue(brief.hasPrefix("Princy is your wife. You message most days on WhatsApp and talked today. You call about twice a week."), brief)
        // Unconfirmed insights and "Lately" stay out of the brief; they live in "From your messages".
        XCTAssertFalse(brief.contains("Lately"), brief)
        XCTAssertFalse(brief.contains("send the deck"), brief)
        XCTAssertFalse(brief.contains("No conversations logged yet"))
    }

    func testMessageInsightsUnlockTheModelBrief() {
        let p = makePerson("Ankit")
        XCTAssertLessThan(RelationshipBrief.factCount(for: p), RelationshipBrief.minimumFactsForModel)
        for d in 0..<6 { touch(p, .message, daysAgo: d, source: "macMessages") }
        p.latelySummary = "Lately you've talked about his move to Pune."
        _ = suggest(p, .job, "Joined Globex as a designer")
        ctx.saveIfNeeded()
        XCTAssertGreaterThanOrEqual(RelationshipBrief.factCount(for: p), RelationshipBrief.minimumFactsForModel)
    }

    // MARK: Grounding

    func testGroundingAcceptsFactBackedBriefsAndRejectsInventedOnes() {
        let p = wife("Princy")
        for d in 0..<20 { touch(p, .message, daysAgo: d, source: "macWhatsApp") }
        p.latelySummary = "Lately you've talked about her new job at Zenith and planning a Goa trip in December."
        let job = suggest(p, .job, "Started at Zenith in 2026")
        job.factStatus = .accepted
        DataStore.addNote("Lately you've talked about her new job at Zenith and planning a Goa trip in December.", to: p)
        ctx.saveIfNeeded()
        let ctxText = RelationshipBrief.briefContext(for: p, includeMessages: false).onDevice
        let names = RelationshipBrief.nameWords(for: p)
        XCTAssertTrue(RelationshipBrief.accept("Princy is your wife. You message most days on WhatsApp. Lately you've talked about her new job at Zenith and a Goa trip in December.", context: ctxText, names: names))
        XCTAssertTrue(RelationshipBrief.accept("Princy started at Zenith in 2026, and you talk most days on WhatsApp.", context: ctxText, names: names))
        XCTAssertFalse(RelationshipBrief.accept("Princy is your wife and works at Google in London since March.", context: ctxText, names: names), "invented company, city and month")
        XCTAssertFalse(RelationshipBrief.accept("Princy is your wife. You talk 14 times a week on Telegram.", context: ctxText, names: names), "invented number and channel")

        // Facts that appear only in retrieved messages pass, and only with them.
        var bc = BriefContext(base: "Name: Princy", stats: nil)
        bc.messages = ["[2 Nov] Them: booked the Kasol trek for Diwali"]
        let brief = "Princy has booked the Kasol trek for Diwali."
        XCTAssertTrue(Grounding.isGrounded(brief, context: bc.onDevice, names: ["Princy"]))
        XCTAssertFalse(Grounding.isGrounded(brief, context: bc.cloud, names: ["Princy"]))
    }

    // MARK: Cloud never gets message text

    func testCloudContextNeverContainsMessageTextOrInsights() {
        let p = makePerson("Ankit")
        for d in 0..<6 { touch(p, .message, daysAgo: d, source: "macMessages") }
        p.latelySummary = "Lately you've talked about LATELY-CANARY plans."
        _ = suggest(p, .interests, "SUGGESTION-CANARY climbing", confidence: 0.95)
        ctx.saveIfNeeded()
        var bc = RelationshipBrief.briefContext(for: p, includeMessages: true)
        bc.messages = ["[1 Nov] Them: MESSAGE-CANARY see you at 7"]
        XCTAssertTrue(bc.onDevice.contains("MESSAGE-CANARY"))
        // Unconfirmed insights and "Lately" are no longer in any brief context.
        XCTAssertFalse(bc.onDevice.contains("LATELY-CANARY"))
        XCTAssertFalse(bc.onDevice.contains("SUGGESTION-CANARY"))
        for canary in ["MESSAGE-CANARY", "LATELY-CANARY", "SUGGESTION-CANARY", "Recent messages"] {
            XCTAssertFalse(bc.cloud.contains(canary), canary)
        }
        XCTAssertTrue(bc.cloud.contains("Touchpoints:"), "stats are fine")
        // Ask Contax's cloud summary never includes messages either.
        XCTAssertFalse(AskContax.summary(of: p).contains("CANARY"))
        // With no message store open, Ask Contax adds no message context at all.
        XCTAssertEqual(AskContax.messageContext(question: "who likes climbing?", candidates: [p]), "")
    }

    // MARK: Person helpers

    func testSuggestionsStayOutOfThingsToRememberUntilAccepted() {
        let p = makePerson("Asha", company: "Initech")
        DataStore.addFact(category: .likes, label: "Coffee", value: "Flat white", to: p)
        let f = suggest(p, .job, "Started a new job at Acme", confidence: 0.7)
        ctx.saveIfNeeded()
        XCTAssertEqual(p.factList.map(\.value), ["Flat white"])
        XCTAssertFalse(p.briefFacts.contains(f), "below 0.8 isn't used in briefs until accepted")
        f.factStatus = .accepted
        XCTAssertTrue(p.factList.contains(f))
        let change = MessageInsightsSection.contactChange(for: f, person: p)
        XCTAssertEqual(change?.field, .organization)
        XCTAssertEqual(change?.newValue, "Acme")
        XCTAssertEqual(MessageInsightsStore.deleteAll(in: ctx), 1)
        XCTAssertEqual(p.allFacts.map(\.value), ["Flat white"])
    }

    func testOpenLoopCardTitle() {
        let p = makePerson("Ankit")
        let f = suggest(p, .promiseMade, "Send the deck")
        XCTAssertEqual(OpenLoops.title(f, person: p), "You promised Ankit you'd send the deck")
        XCTAssertEqual(OpenLoops.next(in: [p])?.1, f)
        OpenLoops.markDone(f)
        XCTAssertNil(OpenLoops.next(in: [p]))
    }

    func testMainModelHasNoMessageEntity() {
        XCTAssertNil(PersistenceController.model.entitiesByName[MessageStore.entityName])
        XCTAssertNotNil(PersistenceController.model.entitiesByName["Fact"]?.attributesByName["externalKey"])
        XCTAssertNotNil(PersistenceController.model.entitiesByName["Person"]?.attributesByName["latelySummary"])
    }
}
