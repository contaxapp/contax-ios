import CoreData
import XCTest
@testable import Contax

// MARK: - Grounding guard

final class GroundingTests: XCTestCase {
    /// What the on-device model actually wrote for the user's wife.
    static let hallucinated = "Hi, Princy—you're the consultant who helped streamline our supply chain last month, and you last talked to me on March 15. I've got one open thread from notes about inventory forecasting… How can I assist with your recent project timeline?"

    let thinContext = "Name: Princy\nDays since last contact: 180\nCircle: Core"

    func testRejectsTheHallucinatedBrief() {
        XCTAssertNotNil(Grounding.violation(Self.hallucinated, context: thinContext, names: ["Princy", "Bacchu"]))
        XCTAssertFalse(RelationshipBrief.accept(Self.hallucinated, context: thinContext, names: ["Princy", "Bacchu"]))
    }

    func testRejectsEachKindOfInvention() {
        let ctx = thinContext
        func why(_ s: String) -> String? { Grounding.violation(s, context: ctx, names: ["Princy"]) }
        XCTAssertEqual(why("Hello Princy, you are in Core."), "greeting")
        XCTAssertEqual(why("Hey, Princy is in your Core circle."), "greeting")
        XCTAssertTrue(why("Princy is the consultant you last saw on March 15.")?.hasPrefix("month") ?? false)
        XCTAssertTrue(why("Princy helped with 3 projects.")?.hasPrefix("number") ?? false)
        XCTAssertTrue(why("Princy works at Acme with you.")?.hasPrefix("unknown name") ?? false)
        XCTAssertTrue(why("Princy talked to me last week.")?.hasPrefix("first person") ?? false)
        XCTAssertTrue(why("Princy is in Core and I think she's great.")?.hasPrefix("first person") ?? false)
        XCTAssertTrue(why("Princy is in Core. How can I help?")?.hasPrefix("first person") ?? false)
        XCTAssertTrue(why("Princy is in Core and you can assist her.")?.hasPrefix("first person") ?? false)
        XCTAssertEqual(why("Is Princy in your Core circle?"), "question")
        XCTAssertTrue(why("Inventory forecasting is her project.")?.hasPrefix("unknown name") ?? false, "sentence-start words must be common or in the context")
    }

    func testAcceptsGroundedDescriptions() {
        let ctx = "Name: Princy\nWork: Designer · Figma\nLives in: Pune, India\nNote: loves hiking\nRelationship to the user: Wife\nCircle: Core"
        let ok = [
            "Princy is your wife and a Designer at Figma. She lives in Pune, India and loves hiking.",
            "Your wife Princy lives in Pune. She is in your Core circle.",
            "Princy (Bacchu) is a Designer at Figma.",
        ]
        for s in ok { XCTAssertNil(Grounding.violation(s, context: ctx, names: ["Princy", "Bacchu"]), s) }
        // Days that are in the context are fine; months and the word "may" as a verb don't trip it.
        XCTAssertNil(Grounding.violation("You last talked 12 days ago. She may visit soon.", context: "Name: Sam\nDays since last contact: 12", names: ["Sam"]))
    }

    func testAnswerModeAllowsFirstPersonButNotInventions() {
        let ctx = "Question: who knows Stripe?\n\nCandidates:\n1. Priya Shah | PM · Stripe"
        let opts = Grounding.Options(persona: false, noQuestions: false, strictSentenceStarts: false, allowed: ["1"])
        XCTAssertTrue(Grounding.isGrounded("I'd ask [1] — she's a PM at Stripe.", context: ctx, options: opts))
        XCTAssertFalse(Grounding.isGrounded("I'd ask [1], who used to work at Google.", context: ctx, options: opts))
    }
}

// MARK: - Family classification

final class FamilyClassificationTests: XCTestCase {
    typealias K = FamilySignals.Classification.Kind

    func cls(_ given: String, _ family: String = "", nickname: String = "", me: String = "Bansal") -> FamilySignals.Classification {
        FamilySignals.classify(given: given, family: family, nickname: nickname, meFamilyName: me)
    }

    func testOtherPeoplesRelativesAreNotYourFamily() {
        for name in ["Palit's Mom", "Palit’s Mom", "Palits Mom", "Bai Anita Husband", "Anita Husband", "Rahul Wife", "Priya Mom",
                     "Rahul Agrawal Rani bhabi's Brother", "Sonu ki mummy", "Rahul ka bhai", "Sonu ke papa", "Mom of Kabir"] {
            let c = cls(name)
            XCTAssertEqual(c.kind, .othersRelation, name)
            XCTAssertFalse(c.isFamily, name)
        }
        XCTAssertEqual(cls("Palit's Mom").owner, "palit")
    }

    func testHonorificsAreNotKinship() {
        for name in ["Anju Aunty", "Bunty Bhaiya", "Sharma Uncle", "Rekha Didi", "Raju Bhai", "Gupta Sir", "Uncle", "Didi", "Neha Bhabhi", "Rohit Jiju"] {
            let c = cls(name)
            XCTAssertEqual(c.kind, .honorific, name)
            XCTAssertFalse(c.isFamily, name)
        }
        // With your surname they count, weakly (or as a sibling for brother/sister terms).
        XCTAssertEqual(cls("Anju Aunty", "Bansal").kind, .extended)
        XCTAssertEqual(cls("Anju Aunty", "Bansal").confidence, .low)
        XCTAssertEqual(cls("Rohit Bhaiya", "Bansal").relation, "sibling")
        XCTAssertEqual(cls("Rohit Bhaiya", "Bansal").confidence, .high)
        XCTAssertEqual(cls("Neha Bhabhi", "Bansal").kind, .extended)
    }

    func testKinTitlesAreExtendedFamily() {
        for name in ["Dinesh Mama", "Pushpa Nani", "SN Mausaji", "Kamla Bua", "Ramesh Tauji", "Sunita Mami", "Mohan Chachu", "Mama Ji"] {
            let c = cls(name)
            XCTAssertEqual(c.kind, .extended, name)
            XCTAssertEqual(c.confidence, .medium, name)
        }
    }

    func testWholeNameParentsAndPartners() {
        for name in ["Mom", "Papa ❤️", "Mummy", "Maa", "Dad", "Pops", "My Mom", "Mummy Ji", "Papa Bansal"] {
            let c = cls(name)
            XCTAssertEqual(c.kind, .immediate, name)
            XCTAssertEqual(c.relation, "parent", name)
            XCTAssertEqual(c.confidence, .high, name)
        }
        XCTAssertEqual(cls("Wife").relation, "spouse")
        XCTAssertEqual(cls("Hubby ❤️").relation, "spouse")
        XCTAssertEqual(cls("Sunita", nickname: "Mom").relation, "parent", "a nickname that's the whole relation word")
    }

    func testHeartsAndPetNamesAreALikelyPartner() {
        let princy = cls("Princy ❤️", nickname: "Bacchu")
        XCTAssertEqual(princy.kind, .likelyPartner)
        XCTAssertFalse(princy.isFamily, "needs confirmation first")
        XCTAssertEqual(cls("Princy ❤️").kind, .likelyPartner)
        XCTAssertEqual(cls("Princy", nickname: "Bacchu").kind, .likelyPartner)
        for nick in ["Jaanu", "Babe", "Bae", "Sweetheart", "Honey", "My Love", "Darling", "Wifey"] {
            XCTAssertTrue([K.likelyPartner, .immediate].contains(cls("Princy", nickname: nick).kind), nick)
        }
        XCTAssertEqual(cls("Mom ❤️").kind, .immediate, "a heart on Mom is still Mom")
        XCTAssertEqual(cls("Riya", "Shah").kind, .none)
    }
}

// MARK: - Circle suggestions for the real address book

final class FamilySuggestionTests: XCTestCase {
    typealias C = CircleSuggester.Candidate

    func testSortEveryoneNames() {
        let names: [(String, String)] = [
            ("SN Mausaji", ""), ("Bai Anita Husband", ""), ("Dinesh Mama", ""), ("Palit's Mom", ""), ("Pushpa Nani", ""),
            ("Rahul Agrawal Rani bhabi's Brother", ""), ("Anju Aunty", ""), ("Bunty Bhaiya", ""), ("Mom", ""), ("Papa ❤️", ""),
            ("Princy ❤️", ""),
        ]
        var cands = names.map { C(id: UUID(), givenName: $0.0, familyName: $0.1) }
        cands[cands.count - 1].nickname = "Bacchu"
        let s = CircleSuggester.suggest(cands, meFamilyName: "Bansal")
        func sug(_ name: String) -> CircleSuggester.Suggestion? {
            let id = cands.first { $0.givenName == name }!.id
            return s.first { $0.id == id }
        }
        for name in ["Bai Anita Husband", "Palit's Mom", "Rahul Agrawal Rani bhabi's Brother", "Anju Aunty", "Bunty Bhaiya", "Princy ❤️"] {
            XCTAssertNil(sug(name), "\(name) isn't your family (and has no other signal)")
        }
        for name in ["Dinesh Mama", "Pushpa Nani", "SN Mausaji"] {
            let x = sug(name)
            XCTAssertEqual(x?.isFamily, true, name)
            XCTAssertNotEqual(x?.rank, 1, "\(name): extended family is never Core")
            XCTAssertLessThan(x?.confidence ?? .high, .high, "\(name): not preselected")
            XCTAssertTrue(x?.reason.contains("likely relative") ?? false, x?.reason ?? "")
        }
        for name in ["Mom", "Papa ❤️"] {
            let x = sug(name)
            XCTAssertEqual(x?.rank, 1, name)
            XCTAssertEqual(x?.confidence, .high, name)
            XCTAssertEqual(x?.cadenceDays, FamilySignals.parentCadence, name)
        }
        XCTAssertEqual(s.filter { $0.confidence == .high }.count, 2, "only Mom and Papa are preselected")
    }

    func testConfirmedPartnerGoesToCoreWithoutNudges() {
        let princy = C(id: UUID(), givenName: "Princy ❤️", nickname: "Bacchu", relationToMe: "spouse")
        let s = CircleSuggester.suggest([princy], meFamilyName: "Bansal")
        XCTAssertEqual(s.first?.rank, 1)
        XCTAssertEqual(s.first?.cadenceDays, FamilySignals.noCadence)
        XCTAssertEqual(s.first?.confidence, .high)
    }

    func testToldFriendOverridesKinWords() {
        let friend = C(id: UUID(), givenName: "Dinesh Mama", relationToMe: "friend")
        XCTAssertTrue(CircleSuggester.suggest([friend], meFamilyName: "").isEmpty)
    }
}

// MARK: - Calendar titles about someone, not with them

final class CalendarOccasionTests: XCTestCase {
    let princy = UUID(), mom = UUID()
    var matcher: CalendarTitleMatcher {
        CalendarTitleMatcher(entries: [
            .init(id: princy, givenName: "Princy", nickname: "Bacchu"),
            .init(id: mom, givenName: "Sunita", familyName: "Bansal", aliases: ["mom"]),
        ], selfFirstName: "Arpit")
    }

    func testSkipsBirthdaysAndPossessives() {
        let m = matcher
        XCTAssertEqual(m.match("Princy's birthday"), [])
        XCTAssertEqual(m.match("Princy’s bday"), [])
        XCTAssertEqual(m.match("Princy birthday"), [])
        XCTAssertEqual(m.match("Anniversary - Princy"), [])
        XCTAssertEqual(m.match("Princy's flight to Delhi"), [], "named only as a possessive")
        XCTAssertEqual(m.match("Mom bday"), [])
        XCTAssertEqual(m.match("Princy's dentist"), [])
    }

    func testKeepsEventsWhereYouMet() {
        let m = matcher
        XCTAssertEqual(m.match("Princy's birthday dinner"), [princy])
        XCTAssertEqual(m.match("Dinner with Princy"), [princy])
        XCTAssertEqual(m.match("Bacchu lunch"), [princy])
        XCTAssertEqual(m.match("Call Mom"), [mom])
    }
}

// MARK: - Partner, weak history and the brief, end to end

final class PartnerAndHistoryStoreTests: StoreTestCase {
    override func setUp() async throws {
        try await super.setUp()
        DataStore.seedDefaults(in: ctx)
    }

    private func level(_ rank: Int16) -> ContactGroup { DataStore.groups(in: ctx, kind: .accessLevel).first { $0.accessRank == rank }! }

    private func princy() -> Person {
        let p = makePerson("Princy ❤️", createdDaysAgo: 400)
        p.nickname = "Bacchu"
        p.isFavorite = true
        p.addedSource = .estimated
        DataStore.setAccessLevel(level(1), for: p)
        return p
    }

    /// A single calendar event that merely named them, months ago (what the 2-year backfill logs).
    @discardableResult
    private func calendarTitleMatch(_ p: Person, daysAgo n: Int) -> Interaction {
        let i = Interaction(context: ctx)
        i.kind = InteractionKind.meeting.rawValue
        i.source = ConnectorSource.calendar.rawValue
        i.externalID = "evt-\(UUID().uuidString)@1#title:\(p.uuid.uuidString)"
        i.date = daysAgo(n)
        i.person = p
        p.lastContactedAt = max(p.lastContactedAt ?? .distantPast, i.date!)
        ctx.processPendingChanges()
        return i
    }

    func testOldCalendarMatchIsWeakSoContaxAsks() {
        let p = princy()
        calendarTitleMatch(p, daysAgo: 180)
        XCTAssertTrue(p.hasLoggedContact)
        XCTAssertTrue(p.lastTouchIsWeak, "only a 6-month-old title match for a 2-week cadence")
        XCTAssertFalse(p.isDueForReconnect, "no “Time to reconnect” from weak evidence")
        XCTAssertTrue(p.needsLastTalkedAsk)
        XCTAssertEqual(ReconnectEngine.sinceLastContact(p), "Not sure when you last talked")
        XCTAssertEqual(p.warmthLabel, "Not sure yet")
        XCTAssertNotEqual(p.warmthLabel, "Cold")
        XCTAssertTrue(ReconnectEngine.suggestions(from: [p]).isEmpty)

        // A recent WhatsApp day (Mac companion) is reliable: no longer weak, and not due.
        let w = Interaction(context: ctx)
        w.kind = InteractionKind.message.rawValue; w.source = ConnectorSource.macWhatsApp.rawValue; w.date = daysAgo(1); w.person = p
        p.lastContactedAt = w.date
        ctx.processPendingChanges()
        XCTAssertFalse(p.lastTouchIsWeak)
        XCTAssertFalse(p.isDueForReconnect)
        XCTAssertEqual(p.warmthLabel, "Warm")
    }

    func testRecentCalendarMatchStillCounts() {
        let p = makePerson("Kabir", createdDaysAgo: 400)
        p.addedSource = .estimated
        DataStore.setAccessLevel(level(1), for: p)
        calendarTitleMatch(p, daysAgo: 20)
        XCTAssertFalse(p.lastTouchIsWeak, "under 3× the cadence")
        XCTAssertTrue(p.isDueForReconnect)
    }

    func testConfirmingPartner() {
        let p = princy()
        XCTAssertTrue(p.isLikelyPartnerUnconfirmed)
        XCTAssertFalse(p.isFamilyMember, "a heart alone isn't proof")
        XCTAssertNotNil(ForYouContext.likelyPartner(in: [p]))
        calendarTitleMatch(p, daysAgo: 180)

        RelationshipToMe.set(RelationshipToMe.partnerChoices[0], for: p, in: ctx)
        XCTAssertTrue(p.isPartner)
        XCTAssertEqual(p.relationToMeTitle, "Wife")
        XCTAssertFalse(p.isLikelyPartnerUnconfirmed)
        XCTAssertNil(ForYouContext.likelyPartner(in: [p]))
        XCTAssertEqual(p.accessLevel?.accessRank, 1)
        XCTAssertEqual(p.reconnectDays, FamilySignals.noCadence)
        XCTAssertEqual(p.effectiveReconnectDays, 0)
        XCTAssertTrue(p.isFamilyMember)
        XCTAssertFalse(p.isDueForReconnect, "partners never get reconnect nudges")
        XCTAssertEqual(p.warmthLabel, "Family · Wife")
        XCTAssertGreaterThanOrEqual(p.warmth, 0.75)
        XCTAssertTrue(p.customGroups.contains { $0.displayName == "Family" })
        // Not synced to her Apple card; not shown as a connection.
        XCTAssertFalse(p.snapshot().relations.contains { $0.label == "spouse" })
        XCTAssertEqual(CircleSuggester.relationsToMe(people: [p], selfCards: [])[p.uuid], "spouse")

        // Clearing it restores the circle default.
        RelationshipToMe.set(nil, for: p, in: ctx)
        XCTAssertFalse(p.isPartner)
        XCTAssertEqual(p.reconnectDays, 0)
    }

    func testRelationshipRowFeedsFamilySignals() {
        let anju = makePerson("Anju", "Aunty")
        XCTAssertFalse(anju.isFamilyMember)
        RelationshipToMe.set(.init(kind: "family", label: nil, title: "Family"), for: anju, in: ctx)
        XCTAssertTrue(anju.isFamilyMember)
        XCTAssertTrue(anju.isConfirmedFamily)
        XCTAssertEqual(anju.warmthLabel, "Family")

        let mama = makePerson("Dinesh", "Mama")
        XCTAssertTrue(mama.isFamilyMember, "a kin title is a likely relative")
        RelationshipToMe.set(.init(kind: "friend", label: nil, title: "Friend"), for: mama, in: ctx)
        XCTAssertFalse(mama.isFamilyMember, "you said friend")
        XCTAssertEqual(mama.relationToMeTitle, "Friend")

        let palitsMom = makePerson("Palit's", "Mom")
        XCTAssertFalse(palitsMom.isFamilyMember)
        XCTAssertFalse(makePerson("Verma", "Ji").isFamilyMember)
    }

    func testBriefNeverInventsAndHidesWhenEmpty() async {
        let p = princy()
        XCTAssertLessThan(RelationshipBrief.factCount(for: p), RelationshipBrief.minimumFactsForModel)
        XCTAssertEqual(RelationshipBrief.template(for: p), "", "nothing real to say: the card offers “Add a note” instead")
        let b = await RelationshipBrief.brief(for: p)
        XCTAssertEqual(b.source, .rules, "thin context never reaches the model")
        XCTAssertEqual(b.value, "")

        RelationshipToMe.set(RelationshipToMe.partnerChoices[0], for: p, in: ctx)
        XCTAssertEqual(RelationshipBrief.template(for: p), "Princy ❤️ is your wife.")
    }
}
