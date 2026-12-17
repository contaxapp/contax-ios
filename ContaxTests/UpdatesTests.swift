import CoreData
import XCTest
@testable import Contax

@MainActor
final class UpdateEngineTests: StoreTestCase {

    func testDiffDetectsReplacementsAndAdditions() {
        let p = makePerson("Priya", "Shah", phones: ["+1 415 555 0134"], emails: ["priya@acme.com"], company: "Acme", city: "Boston")
        p.jobTitle = "PM"
        var s = PersonSnapshot()
        s.organization = "Stripe"
        s.jobTitle = "PM"                // unchanged
        s.city = "boston"                // same, different case
        s.phones = [.init(label: "mobile", value: "(415) 555-0134"), .init(label: "work", value: "+44 20 7946 0958")]
        s.emails = [.init(label: "work", value: "PRIYA@acme.com"), .init(label: "work", value: "priya@stripe.com")]
        let changes = UpdateEngine.diff(p, s)
        XCTAssertTrue(changes.contains { $0.field == .organization && $0.oldValue == "Acme" && $0.newValue == "Stripe" })
        XCTAssertFalse(changes.contains { $0.field == .jobTitle })
        XCTAssertFalse(changes.contains { $0.field == .city })
        XCTAssertEqual(changes.filter { $0.field == .phone }.map(\.newValue), ["+44 20 7946 0958"])
        XCTAssertEqual(changes.filter { $0.field == .email }.map(\.newValue), ["priya@stripe.com"])
    }

    func testDiffNeverErasesWithEmptyValues() {
        let p = makePerson("Sam", company: "Acme", city: "Paris")
        XCTAssertTrue(UpdateEngine.diff(p, PersonSnapshot()).isEmpty)
    }

    func testProposeDedupesPendingAndDismissed() {
        let p = makePerson("Gabe", company: "Acme")
        let change = UpdateEngine.Change(field: .organization, oldValue: "Acme", newValue: "Stripe")
        XCTAssertEqual(UpdateEngine.propose([change, change], for: p, source: .exa).count, 1)
        XCTAssertEqual(UpdateEngine.propose([change], for: p, source: .calendar).count, 0, "already pending")
        UpdateEngine.dismiss(p.pendingUpdates[0])
        XCTAssertEqual(UpdateEngine.propose([change], for: p, source: .exa).count, 0, "dismissed suggestions don't come back")
        XCTAssertTrue(p.pendingUpdates.isEmpty)
    }

    func testAcceptAppliesAndRecordsHistory() throws {
        let p = makePerson("Gabe", "Ruiz", company: "Acme", city: "NYC")
        XCTAssertNil(p.lastVerifiedAt)
        let u = try XCTUnwrap(UpdateEngine.propose([.init(field: .organization, oldValue: "Acme", newValue: "Stripe")], for: p, source: .exa, detail: "https://linkedin.com/in/gabe").first)
        UpdateEngine.accept(u)
        XCTAssertEqual(p.organization, "Stripe")
        XCTAssertEqual(u.status, .accepted)
        XCTAssertNotNil(p.lastVerifiedAt)
        let life = p.interactionList.first { $0.interactionKind == .lifeEvent }
        XCTAssertEqual(life?.summary, "Moved from Acme to Stripe")
        XCTAssertTrue(p.revisionList.contains { ($0.summary ?? "").contains("Acme → Stripe") && ($0.summary ?? "").contains("Web (Exa)") })
        XCTAssertNil(p.lastContactedAt, "a life update isn't a touchpoint")

        let phone = try XCTUnwrap(UpdateEngine.propose([.init(field: .phone, label: "mobile", newValue: "+1 212 555 0199")], for: p, source: .them).first)
        UpdateEngine.accept(phone)
        XCTAssertTrue(p.phoneList.contains { $0.value == "+1 212 555 0199" })

        let city = try XCTUnwrap(UpdateEngine.propose([.init(field: .city, oldValue: "NYC", newValue: "London")], for: p, source: .notes).first)
        UpdateEngine.accept(city, newValue: "London, UK")
        XCTAssertEqual(p.city, "London, UK", "edited value wins")
    }

    func testHeuristicExtraction() {
        let p = makePerson("Priya", company: "Acme", city: "Boston")
        let changes = UpdateEngine.heuristicChanges(from: "She moved to London and joined Stripe as a product manager. Got married in June!", for: p)
        XCTAssertTrue(changes.contains { $0.field == .organization && $0.newValue == "Stripe" }, "\(changes)")
        XCTAssertTrue(changes.contains { $0.field == .city && $0.newValue == "London" }, "\(changes)")
        XCTAssertTrue(changes.contains { $0.field == .jobTitle && $0.newValue.lowercased() == "product manager" }, "\(changes)")
        XCTAssertTrue(changes.contains { $0.field == .lifeEvent && $0.newValue.contains("married") })

        let contact = UpdateEngine.heuristicChanges(from: "New number is +44 20 7946 0958, email priya@stripe.com", for: p)
        XCTAssertTrue(contact.contains { $0.field == .phone })
        XCTAssertTrue(contact.contains { $0.field == .email && $0.newValue == "priya@stripe.com" })

        let promoted = UpdateEngine.heuristicChanges(from: "Gabe was promoted to VP of Product", for: p)
        XCTAssertTrue(promoted.contains { $0.field == .jobTitle && $0.newValue.hasPrefix("VP") })

        XCTAssertTrue(UpdateEngine.heuristicChanges(from: "we grabbed coffee, all good", for: p).isEmpty)
    }

    func testFreshness() {
        let p = makePerson("Ana", company: "Acme", createdDaysAgo: 800)
        p.modifiedAt = daysAgo(500)
        XCTAssertTrue(p.needsVerification)
        UpdateEngine.markVerified(p)
        XCTAssertFalse(p.needsVerification)
        let noFacts = makePerson("Bo", createdDaysAgo: 800)
        noFacts.modifiedAt = daysAgo(500)
        XCTAssertFalse(noFacts.needsVerification, "nothing to verify without a company or city")
    }

    func testTypicalGapAndRhythm() {
        let cal = Calendar.current
        let dates = [0, 21, 42, 63, 63].map { cal.date(byAdding: .day, value: -$0, to: .now)! }
        XCTAssertEqual(Person.typicalGap(for: dates), 21, "same-day touches count once")
        XCTAssertNil(Person.typicalGap(for: Array(dates.prefix(2))))
        let p = makePerson("Rhy", createdDaysAgo: 200)
        for d in [100, 79, 58] { DataStore.logInteraction(.call, with: p, date: daysAgo(d)) }
        DataStore.logInteraction(.note, with: p, summary: "not a touchpoint", date: daysAgo(1))
        XCTAssertEqual(p.typicalGapDays, 21)
        XCTAssertEqual(p.rhythmDescription, "You usually talk every ~3 weeks")
        XCTAssertTrue(p.isOffRhythm, "58 days since, usual gap is 21")
        XCTAssertEqual(p.touchpoints(inLast: 365), 3)
        XCTAssertEqual(p.touchpointCounts()[.call], 3)
    }

    func testReplyCreatesProposalsForRequestedPerson() throws {
        let p = makePerson("Priya", "Shah", phones: ["+1 415 555 0134"], company: "Acme")
        let (url, message) = try XCTUnwrap(UpdateRequests.makeRequest(for: p))
        XCTAssertTrue(message.contains(url.absoluteString))
        guard case .request(let request)? = UpdateLinkCodec.decode(url) else { return XCTFail("request link") }
        var updated = request.snapshot
        updated.organization = "Stripe"
        let reply = UpdateLinkCodec.Reply(requestID: request.requestID, snapshot: updated, message: "Moved to Stripe!")
        let matched = UpdateRequests.handle(reply, in: ctx)
        XCTAssertEqual(matched, p)
        XCTAssertTrue(p.pendingUpdates.contains { $0.updateField == .organization && $0.suggestedValue == "Stripe" && $0.updateSource == .them })
        XCTAssertTrue(p.pendingUpdates.contains { $0.updateField == .lifeEvent })
    }

    func testCompanyFromDomain() {
        XCTAssertEqual(CalendarService.companyName(fromDomain: "stripe.com"), "Stripe")
        XCTAssertEqual(CalendarService.companyName(fromDomain: "mail.acme-labs.io"), "Acme Labs")
        XCTAssertEqual(CalendarService.companyName(fromDomain: "bbc.co.uk"), "Bbc")
    }
}

final class UpdateLinkCodecTests: XCTestCase {
    func testRequestAndReplyRoundTrip() throws {
        var s = PersonSnapshot()
        s.givenName = "Priya"; s.organization = "Acme"; s.notes = ["private note"]
        let req = UpdateLinkCodec.Request(requesterName: "Alex", snapshot: UpdateLinkCodec.slim(s))
        let url = try XCTUnwrap(UpdateLinkCodec.requestURL(req))
        XCTAssertEqual(url.path, "/u")
        XCTAssertTrue(UpdateLinkCodec.isUpdateLink(url))
        guard case .request(let decoded)? = UpdateLinkCodec.decode(url) else { return XCTFail() }
        XCTAssertEqual(decoded, req)
        XCTAssertTrue(decoded.snapshot.notes.isEmpty, "notes never travel in a request")

        let reply = UpdateLinkCodec.Reply(requestID: req.requestID, snapshot: decoded.snapshot, message: "hi")
        let rurl = try XCTUnwrap(UpdateLinkCodec.replyURL(reply))
        XCTAssertEqual(rurl.path, "/r")
        guard case .reply(let r)? = UpdateLinkCodec.decode(rurl) else { return XCTFail() }
        XCTAssertEqual(r, reply)
        XCTAssertNil(UpdateLinkCodec.decode(URL(string: "https://contax.app/c#abc")!))
    }
}

@MainActor
final class EnrichmentTests: StoreTestCase {
    static let successFixture = """
    {"requestId":"x","results":[
      {"title":"Priya Shah - VP Product - Stripe | LinkedIn","url":"https://www.linkedin.com/in/priyashah","text":"Priya Shah\\nVP Product at Stripe\\nLocation: San Francisco, California, United States\\nPreviously Acme","highlights":["VP Product at Stripe"]},
      {"title":"Priya Shah (@priya) / X","url":"https://x.com/priya","text":"Dog person.","highlights":[]}
    ]}
    """

    func testParsesSuccessAndPicksConfidentMatch() throws {
        let candidates = try ExaResponseParser.parse(data: Data(Self.successFixture.utf8), status: 200)
        XCTAssertEqual(candidates.count, 2)
        let p = makePerson("Priya", "Shah", company: "Acme", city: "San Francisco")
        guard case .proposed(_, let best) = EnrichmentService.choose(candidates, for: p) else { return XCTFail("expected a confident match") }
        XCTAssertEqual(best.url, "https://www.linkedin.com/in/priyashah")
        let facts = EnrichmentService.heuristicFacts(from: best, name: p.displayName)
        XCTAssertEqual(facts.title, "VP Product")
        XCTAssertEqual(facts.company, "Stripe")
        XCTAssertEqual(facts.city, "San Francisco")
        XCTAssertEqual(facts.country, "United States")
    }

    func testAmbiguousOrMissingNamesAreNotAssumed() throws {
        let candidates = try ExaResponseParser.parse(data: Data(Self.successFixture.utf8), status: 200)
        let stranger = makePerson("Kim", "Lee")
        if case .proposed = EnrichmentService.choose(candidates, for: stranger) { XCTFail("never assume identity") }
    }

    func testErrorShapes() {
        func code(_ json: String, _ status: Int) -> EnrichmentError? {
            do { _ = try ExaResponseParser.parse(data: Data(json.utf8), status: status); return nil } catch { return error as? EnrichmentError }
        }
        XCTAssertEqual(code(#"{"error":"Daily limit reached","code":"quota_exceeded"}"#, 429), .quotaExceeded)
        XCTAssertEqual(code(#"{"error":"Premium required","code":"not_premium"}"#, 402), .notPremium)
        XCTAssertEqual(code(#"{"error":"bad token","code":"device_check_failed"}"#, 403), .deviceCheckFailed)
        XCTAssertEqual(code(#"{"error":"exa down","code":"upstream"}"#, 502), .upstream)
        XCTAssertEqual(code("not json", 500), .upstream)
        XCTAssertEqual(EnrichmentError.quotaExceeded.friendlyMessage, "You've used today's web lookups. More tomorrow.")
    }
}
