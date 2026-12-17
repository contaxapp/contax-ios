import Contacts
import CoreData
import UIKit
import XCTest
@testable import Contax

/// Your own Apple card ("My Card") becomes your Contax card: detection, merge, two-way sync, exclusions.
@MainActor
final class MeCardLinkTests: StoreTestCase {
    var fake: FakeContactsStore!
    var links: ContactLinkStore!
    var defaults: UserDefaults!
    var suiteName = ""
    var engine: AppleContactsSync!
    let options = AppleContactsSync.Options(writeBack: true, includeNotes: false, propagateDeletes: true)

    override func setUp() async throws {
        try await super.setUp()
        fake = FakeContactsStore()
        links = ContactLinkStore(filename: "test-me-links-\(UUID().uuidString).json")
        suiteName = "contax-me-tests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        engine = AppleContactsSync(contacts: fake, links: links, defaults: defaults)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: links.fileURL)
        defaults.removePersistentDomain(forName: suiteName)
        engine = nil; fake = nil; links = nil; defaults = nil
        try await super.tearDown()
    }

    // MARK: Helpers

    private func png(_ color: UIColor) -> Data {
        UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).pngData { ctx in
            color.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }
    }

    @discardableResult
    private func makeMe(_ given: String = "Arpit", _ family: String = "Bansal", phones: [String] = [], emails: [String] = []) -> Person {
        let me = makePerson(given, family, phones: phones, emails: emails)
        me.isMe = true
        ctx.saveIfNeeded()
        return me
    }

    private func sync() async throws -> AppleContactsSync.Report {
        let r = try await engine.sync(using: pc, options: options)
        ctx.refreshAllObjects()
        return r
    }

    private func people(named given: String) -> [Person] {
        ctx.refreshAllObjects()
        return DataStore.fetchPeople(in: ctx, predicate: NSPredicate(format: "givenName == %@", given))
    }

    private func me() throws -> Person {
        ctx.refreshAllObjects()
        return try XCTUnwrap(DataStore.me(in: ctx))
    }

    // MARK: Detection

    func testDetectorRules() {
        var me = MeIdentity()
        me.fullNames = ["arpit bansal"]
        me.phones = [SyncMerge.phoneKey("9876543210")]
        func card(_ given: String, _ family: String, phones: [String] = [], emails: [String] = []) -> MeCardDetector.Candidate {
            var s = PersonSnapshot(); s.givenName = given; s.familyName = family
            s.phones = phones.map { .init(label: "mobile", value: $0) }
            s.emails = emails.map { .init(label: "home", value: $0) }
            return .init(cnIdentifier: UUID().uuidString, snapshot: s, personID: nil)
        }
        let strong = card("Arpit", "Bansal", phones: ["+91 98765 43210"])
        XCTAssertEqual(MeCardDetector.decide([strong, card("Rahul", "Verma")], me: me).linkedID, strong.cnIdentifier)
        // Name alone: ask, never link.
        let nameOnly = card("Arpit", "Bansal", phones: ["9000000000"])
        XCTAssertEqual(MeCardDetector.decide([nameOnly], me: me).askedID, nameOnly.cnIdentifier)
        // Two strong matches: don't guess.
        XCTAssertNil(MeCardDetector.decide([strong, card("Arpit", "Bansal", phones: ["9876543210"])], me: me).linkedID)
        // A shared number alone (a family landline) isn't you.
        XCTAssertEqual(MeCardDetector.decide([card("Princy", "Sharma", phones: ["9876543210"])], me: me), .none)
        // Your exact Apple ID email is strong by itself.
        var apple = MeIdentity(); apple.appleIDEmail = "arpit@example.com"
        let byEmail = card("A", "B", emails: ["Arpit@Example.com"])
        XCTAssertEqual(MeCardDetector.decide([byEmail], me: apple).linkedID, byEmail.cnIdentifier)
    }

    func testUniqueFullNameLinksWhenYourCardHasNoNumber() {
        var me = MeIdentity(); me.fullNames = ["arpit bansal"]
        var s = PersonSnapshot(); s.givenName = "Arpit"; s.familyName = "Bansal"
        s.phones = [.init(label: "mobile", value: "+91 98765 43210")]
        let mine = MeCardDetector.Candidate(cnIdentifier: "mine", snapshot: s, personID: nil)
        var o = PersonSnapshot(); o.givenName = "Arpit"; o.familyName = "Gupta"
        let other = MeCardDetector.Candidate(cnIdentifier: "other", snapshot: o, personID: nil)
        XCTAssertEqual(MeCardDetector.decide([mine, other], me: me).linkedID, "mine")
        // Two cards with your full name: still ask.
        let twin = MeCardDetector.Candidate(cnIdentifier: "twin", snapshot: s, personID: nil)
        XCTAssertNil(MeCardDetector.decide([mine, twin], me: me).linkedID)
    }

    // MARK: Linking

    func testStrongMatchAutoLinksAndMergesWithoutDataLoss() async throws {
        let applePhoto = png(.red)
        let cn = fake.addCard("Arpit", "Bansal", phones: ["+91 98765 43210"], emails: ["arpit@example.com"], job: "Founder")
        fake.editCard(cn) { $0.imageData = applePhoto }
        let princyCN = fake.addCard("Princy", "Sharma", phones: ["9123456789"])
        _ = try await sync()
        // The bug: your own card imported as someone else.
        let dup = try XCTUnwrap(people(named: "Arpit").first)
        let dupID = dup.uuid
        DataStore.logInteraction(.call, with: dup, summary: "Called")
        DataStore.addFact(category: .likes, label: "Likes", value: "Chai", to: dup)
        DataStore.addNote("Remember the passport", to: dup)
        let trip = ContactGroup(context: ctx); trip.name = "Goa trip"; trip.kind = .custom
        dup.addToGroups(trip)
        let princy = try XCTUnwrap(people(named: "Princy").first)
        DataStore.link(princy, to: dup, kind: .spouse)
        ctx.saveIfNeeded()

        let me = makeMe(phones: ["9876543210"])
        me.photoData = png(.blue)
        ctx.saveIfNeeded()
        let meID = me.uuid
        let report = try await sync()

        XCTAssertTrue(report.linkedMeCard)
        let arpits = people(named: "Arpit")
        XCTAssertEqual(arpits.count, 1, "the duplicate is merged into your card")
        let mine = try self.me()
        XCTAssertEqual(mine.uuid, meID)
        XCTAssertNil(DataStore.person(id: dupID, in: ctx))
        XCTAssertEqual(mine.interactionList.count, 1)
        XCTAssertEqual((mine.facts as? Set<Fact>)?.compactMap(\.value), ["Chai"])
        XCTAssertTrue(mine.noteList.contains { $0.body == "Remember the passport" })
        XCTAssertTrue(mine.groupList.contains(trip))
        XCTAssertEqual(mine.jobTitle, "Founder")
        XCTAssertEqual(mine.emailList.compactMap(\.value), ["arpit@example.com"])
        XCTAssertEqual(mine.phoneList.compactMap(\.value), ["+91 98765 43210"], "same number unioned once, richer form kept")
        XCTAssertTrue(princy.relationshipList.contains { $0.otherPersonID == meID }, "links to the duplicate now point at you")
        // The Apple card is kept and linked to your card.
        XCTAssertNotNil(fake.card(cn))
        XCTAssertNotNil(fake.card(princyCN))
        XCTAssertEqual(links.link(for: meID)?.cnIdentifier, cn)
        XCTAssertNil(links.link(for: dupID))
        XCTAssertTrue(engine.meCard.isLinked)
        XCTAssertEqual(engine.meCard.cnIdentifier, cn)
        XCTAssertTrue(engine.meCard.mergedPeople.contains(dupID), "synced marker lets other devices re-link")
        // Apple's photo wins on first link.
        XCTAssertEqual(mine.photoData, applePhoto)
        XCTAssertNotNil(mine.thumbnailData)
    }

    func testWeakMatchAsksInsteadOfLinking() async throws {
        fake.addCard("Arpit", "Bansal", phones: ["9000000000"])
        let me = makeMe(phones: ["9876543210"])
        let report = try await sync()

        XCTAssertFalse(report.linkedMeCard)
        XCTAssertFalse(engine.meCard.isLinked)
        XCTAssertNil(links.link(for: me.uuid))
        let candidate = try XCTUnwrap(people(named: "Arpit").first { !$0.isMe })
        XCTAssertEqual(engine.meCard.suggestedPersonID, candidate.uuid, "\"Is this you?\" points at the imported card")
    }

    func testNotMeIsRemembered() async throws {
        let cn = fake.addCard("Arpit", "Bansal", phones: ["9000000000"])
        makeMe(phones: ["9876543210"])
        _ = try await sync()
        let candidate = try XCTUnwrap(engine.meCard.suggestedPersonID)

        engine.meCard.decline(personID: candidate, cn: cn)
        _ = try await sync()
        XCTAssertNil(engine.meCard.suggestedPersonID)

        // A new launch (fresh engine, same device state) doesn't ask again either.
        engine = AppleContactsSync(contacts: fake, links: links, defaults: defaults)
        _ = try await sync()
        XCTAssertNil(engine.meCard.suggestedPersonID)
        XCTAssertFalse(engine.meCard.isLinked)
        XCTAssertTrue(engine.meCard.declinedPeople.contains(candidate))
    }

    func testThisIsMeLinksTheChosenCard() async throws {
        let cn = fake.addCard("Arpit", "Bansal", phones: ["9000000000"])
        makeMe(phones: ["9876543210"])
        _ = try await sync()
        let candidate = try XCTUnwrap(people(named: "Arpit").first { !$0.isMe })

        MeCardLinker.confirm(candidate, in: ctx, links: links, store: engine.meCard)
        let report = try await sync()

        XCTAssertTrue(report.linkedMeCard)
        XCTAssertEqual(people(named: "Arpit").count, 1)
        XCTAssertEqual(links.link(for: try me().uuid)?.cnIdentifier, cn)
        XCTAssertEqual(Set(try me().phoneList.compactMap(\.value)), ["9876543210", "9000000000"], "Your own number and the card's are both kept")
        XCTAssertNotNil(fake.card(cn))
    }

    func testLinkedCardIsNeverImportedAsAPersonAgain() async throws {
        let cn = fake.addCard("Arpit", "Bansal", phones: ["9876543210"])
        makeMe(phones: ["9876543210"])
        _ = try await sync()
        fake.editCard(cn) { $0.phoneNumbers.append(CNLabeledValue(label: CNLabelWork, value: CNPhoneNumber(stringValue: "9111111111"))) }
        _ = try await sync()
        _ = try await sync()
        // A fresh engine on the same device (relaunch) too.
        engine = AppleContactsSync(contacts: fake, links: links, defaults: defaults)
        _ = try await sync()

        let arpits = people(named: "Arpit")
        XCTAssertEqual(arpits.count, 1)
        XCTAssertTrue(arpits[0].isMe)
        XCTAssertEqual(Set(arpits[0].phoneList.compactMap(\.value).map(SyncMerge.phoneKey)),
                       [SyncMerge.phoneKey("9876543210"), SyncMerge.phoneKey("9111111111")])
    }

    func testOldNameDropCardIsLeftAloneOnceTheRealCardIsLinked() async throws {
        // A card MyCardSync created earlier (same name and number as you).
        let legacy = fake.addCard("Arpit", "Bansal", phones: ["9876543210"], job: "Old copy")
        defaults.set(legacy, forKey: MeCardStore.cnKey)
        let real = fake.addCard("Arpit", "Bansal", phones: ["9876543210"], emails: ["arpit@example.com"])
        makeMe(phones: ["9876543210"])
        let report = try await sync()

        XCTAssertTrue(report.linkedMeCard)
        XCTAssertEqual(engine.meCard.linkedCNIdentifier, real)
        XCTAssertTrue(engine.meCard.legacyCNIdentifiers.contains(legacy))
        XCTAssertEqual(fake.card(legacy)?.jobTitle, "Old copy", "left untouched")
        XCTAssertEqual(people(named: "Arpit").count, 1, "neither card is imported as a person")
    }

    // MARK: Two-way sync

    func testEditsToYourCardSyncBothWays() async throws {
        let cn = fake.addCard("Arpit", "Bansal", phones: ["9876543210"])
        let meID = makeMe(phones: ["9876543210"]).uuid
        _ = try await sync()

        // Apple → Contax.
        fake.editCard(cn) { $0.jobTitle = "CEO" }
        _ = try await sync()
        XCTAssertEqual(try me().jobTitle, "CEO")

        // Contax → Apple (targeted push, verified).
        let mine = try me()
        let e = EmailAddress(context: ctx); e.label = "work"; e.value = "arpit@contax.app"; e.person = mine
        mine.organization = "Contax"
        ctx.saveIfNeeded()
        let report = await engine.push([meID], using: pc, options: options)
        XCTAssertEqual(report.verifiedWrites, 1)
        XCTAssertNil(engine.writeIssue(for: meID))
        let card = try XCTUnwrap(fake.card(cn))
        XCTAssertEqual(card.organizationName, "Contax")
        XCTAssertEqual(card.emailAddresses.map { $0.value as String }, ["arpit@contax.app"])
    }

    func testPhotoComesFromAppleCardThenSyncsBothWays() async throws {
        let red = png(.red), green = png(.green), yellow = png(.yellow)
        let cn = fake.addCard("Arpit", "Bansal", phones: ["9876543210"])
        fake.editCard(cn) { $0.imageData = red }
        let me = makeMe(phones: ["9876543210"])
        me.photoData = png(.blue)
        me.thumbnailData = ImageTools.thumbnail(from: me.photoData!)
        ctx.saveIfNeeded()
        let meID = me.uuid
        _ = try await sync()
        XCTAssertEqual(try self.me().photoData, red, "Apple's photo wins on first link")
        XCTAssertEqual(fake.card(cn)?.imageData, red)

        // Contax → Apple.
        let mine = try self.me()
        mine.photoData = green
        mine.thumbnailData = ImageTools.thumbnail(from: green)
        ctx.saveIfNeeded()
        await engine.push([meID], using: pc, options: options)
        XCTAssertEqual(fake.card(cn)?.imageData, green)

        // Apple → Contax.
        fake.editCard(cn) { $0.imageData = yellow }
        _ = try await sync()
        XCTAssertEqual(try self.me().photoData, yellow)
    }

    // MARK: Exclusions

    func testYourCardIsExcludedFromListsAndForYou() async throws {
        fake.addCard("Arpit", "Bansal", phones: ["9876543210"])
        fake.addCard("Rahul", "Verma", phones: ["9123456789"])
        let me = makeMe(phones: ["9876543210"])
        _ = try await sync()
        let cal = Calendar.current
        let soon = cal.date(byAdding: .day, value: 2, to: .now)!
        let mine = try self.me()
        mine.birthday = .init(label: "birthday", day: cal.component(.day, from: soon), month: cal.component(.month, from: soon), year: 1990)
        mine.alwaysRemindDates = true
        for d in 1...10 { DataStore.logInteraction(.call, with: mine, date: daysAgo(d * 40)) }
        let group = ContactGroup(context: ctx); group.name = "Friends"; group.kind = .custom
        mine.addToGroups(group)
        let rahul = try XCTUnwrap(people(named: "Rahul").first)
        rahul.addToGroups(group)
        ctx.saveIfNeeded()

        XCTAssertFalse(DataStore.allPeople(in: ctx).contains { $0.uuid == me.uuid })
        XCTAssertEqual(DataStore.fetchPeople(in: ctx, predicate: DataStore.activePeoplePredicate).map(\.givenName), ["Rahul"])
        XCTAssertFalse(CelebrationRule.upcoming(in: ctx, within: 7).contains { $0.firstName == "Arpit" })
        let out = ForYouBuilder.build(in: ctx, inputs: .init(stats: PersonStatsIndex.compute(in: ctx), useMessageStore: false))
        let all = out.candidates.values.flatMap { $0 } + out.upcomingCelebrations
        XCTAssertFalse(all.contains { $0.firstName == "Arpit" })
        XCTAssertEqual(group.memberList.map(\.givenName), ["Rahul"])
        XCTAssertFalse(CircleSuggester.candidates(people: DataStore.allPeople(in: ctx), in: ctx, userName: "Arpit Bansal").candidates
            .contains { $0.id == me.uuid })
    }
}

private extension MeCardDetector.Decision {
    var linkedID: String? { if case .link(let m) = self { return m.cnIdentifier }; return nil }
    var askedID: String? { if case .ask(let m) = self { return m.cnIdentifier }; return nil }
}
