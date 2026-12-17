import CoreData
import XCTest
@testable import Contax

@MainActor
final class OnboardingTests: XCTestCase {

    // MARK: Favourite scoring

    func testKinWordsScoreHighest() {
        let mom = FavouriteScorer.score(.init(givenName: "Mom"))
        let nickname = FavouriteScorer.score(.init(givenName: "Priya", nickname: "Didi Nani"))
        let plain = FavouriteScorer.score(.init(givenName: "Gabe", familyName: "Ruiz"))
        XCTAssertGreaterThanOrEqual(mom, 8)
        XCTAssertGreaterThanOrEqual(nickname, 8)
        XCTAssertLessThan(plain, 3)
    }

    func testSameFamilyNameAndRichCardScore() {
        let s = FavouriteScorer.Signals(givenName: "Rohan", familyName: "Mehta", userFamilyName: "mehta",
                                        hasPhoto: true, hasBirthday: true)
        XCTAssertEqual(FavouriteScorer.score(s), 4 + 2 + 2)
    }

    func testWordBoundariesAvoidFalseKinMatches() {
        // "Mark" contains "ma" but is not a kin word; "Pablo" contains "pa".
        XCTAssertEqual(FavouriteScorer.score(.init(givenName: "Mark")), 0)
        XCTAssertEqual(FavouriteScorer.score(.init(givenName: "Pablo")), 0)
    }

    func testCompanyOnlyCardsAreNeverFavourites() {
        XCTAssertEqual(FavouriteScorer.score(.init(isFavorite: true, isCompanyOnly: true)), 0)
    }

    func testRecentInteractionsAreCapped() {
        XCTAssertEqual(FavouriteScorer.score(.init(givenName: "Sam", recentInteractions: 40)), 4)
    }

    // MARK: Group finder

    func testWorkDomainsIgnorePersonalProviders() {
        let emails = [["a@stripe.com", "a@gmail.com"], ["b@stripe.com"], ["c@icloud.com"], ["d@stripe.com"], ["e@gmail.com"]]
        let domains = GroupFinder.workDomains(emails, minimum: 2)
        XCTAssertEqual(Set(domains.keys), ["stripe.com"])
        XCTAssertEqual(domains["stripe.com"], [0, 1, 3])
    }

    // MARK: First moment

    func testBirthdaySoonIsTheFirstMoment() {
        let pc = PersistenceController(inMemory: true)
        let ctx = pc.viewContext
        DataStore.seedDefaults(in: ctx)
        let core = DataStore.groups(in: ctx, kind: .accessLevel).first { $0.accessRank == 1 }
        let soon = Calendar.current.date(byAdding: .day, value: 5, to: .now)!
        let a = Person(context: ctx); a.givenName = "Maya"
        a.birthday = .init(label: "birthday", day: Calendar.current.component(.day, from: soon), month: Calendar.current.component(.month, from: soon))
        let b = Person(context: ctx); b.givenName = "Sam"; DataStore.setAccessLevel(core, for: b)
        ctx.saveIfNeeded()
        guard case .birthday(let p, let days, _)? = FirstMoment.pick(from: DataStore.allPeople(in: ctx)) else { return XCTFail("expected birthday") }
        XCTAssertEqual(p.givenName, "Maya")
        XCTAssertEqual(days, 5)
    }

    func testCorePersonIsFirstMomentWithoutBirthdays() {
        let pc = PersistenceController(inMemory: true)
        let ctx = pc.viewContext
        DataStore.seedDefaults(in: ctx)
        let core = DataStore.groups(in: ctx, kind: .accessLevel).first { $0.accessRank == 1 }
        let b = Person(context: ctx); b.givenName = "Sam"; DataStore.setAccessLevel(core, for: b)
        ctx.saveIfNeeded()
        guard case .closest(let p)? = FirstMoment.pick(from: DataStore.allPeople(in: ctx)) else { return XCTFail("expected closest") }
        XCTAssertEqual(p.givenName, "Sam")
    }

    // MARK: Start fresh safety

    func testSafetySwitchBlocksContactsSync() async throws {
        ContaxSafety.blockExternalWrites = true
        defer { ContaxSafety.blockExternalWrites = false }
        let report = try await AppleContactsSync.shared.sync(using: PersistenceController(inMemory: true),
                                                             options: .init(writeBack: true, includeNotes: false, propagateDeletes: true))
        XCTAssertTrue(report.isEmpty)
    }

    func testResettingLinksForgetsMappingsOnly() {
        let store = ContactLinkStore(filename: "test-links-\(UUID().uuidString).json")
        let id = UUID()
        store.set(.init(cnIdentifier: "ABC", cnHash: "1", contaxHash: "2"), for: id)
        XCTAssertEqual(store.personID(forCN: "ABC"), id)
        store.reset()
        XCTAssertNil(store.link(for: id))
        XCTAssertTrue(store.all.isEmpty)
    }
}
