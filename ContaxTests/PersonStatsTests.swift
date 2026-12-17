import CoreData
import XCTest
@testable import Contax

// MARK: - Person.lastInteractionAt (denormalized)

final class LastInteractionDenormalizationTests: StoreTestCase {
    @discardableResult
    private func log(_ kind: InteractionKind, _ p: Person, daysAgo n: Int) -> Interaction {
        let i = Interaction(context: ctx)
        i.kind = kind.rawValue
        i.date = daysAgo(n)
        i.person = p
        return i
    }

    func testSetOnSaveAndMovesForwardWithNewerInteractions() {
        let p = makePerson("Asha")
        ctx.saveIfNeeded()
        XCTAssertNil(p.lastInteractionAt)

        log(.call, p, daysAgo: 10)
        ctx.saveIfNeeded()
        XCTAssertEqual(p.lastInteractionAt!.timeIntervalSince1970, daysAgo(10).timeIntervalSince1970, accuracy: 1)

        log(.message, p, daysAgo: 2)
        ctx.saveIfNeeded()
        XCTAssertEqual(p.lastInteractionAt!.timeIntervalSince1970, daysAgo(2).timeIntervalSince1970, accuracy: 1)

        // Older history arriving later doesn't move it back.
        log(.meeting, p, daysAgo: 40)
        ctx.saveIfNeeded()
        XCTAssertEqual(p.lastInteractionAt!.timeIntervalSince1970, daysAgo(2).timeIntervalSince1970, accuracy: 1)
    }

    func testNotesAndLifeEventsDontCount() {
        let p = makePerson("Ben")
        log(.note, p, daysAgo: 1)
        log(.lifeEvent, p, daysAgo: 0)
        ctx.saveIfNeeded()
        XCTAssertNil(p.lastInteractionAt)
    }

    func testDeletingNewestFallsBackAndDeletingAllClears() {
        let p = makePerson("Chen")
        let old = log(.call, p, daysAgo: 30)
        let new = log(.call, p, daysAgo: 3)
        ctx.saveIfNeeded()
        XCTAssertEqual(p.lastInteractionAt!.timeIntervalSince1970, daysAgo(3).timeIntervalSince1970, accuracy: 1)

        ctx.delete(new)
        ctx.saveIfNeeded()
        XCTAssertEqual(p.lastInteractionAt!.timeIntervalSince1970, daysAgo(30).timeIntervalSince1970, accuracy: 1)

        ctx.delete(old)
        ctx.saveIfNeeded()
        XCTAssertNil(p.lastInteractionAt)
    }

    func testEditingDateAndMovingToAnotherPerson() {
        let a = makePerson("Dev"), b = makePerson("Esha")
        let i = log(.message, a, daysAgo: 5)
        ctx.saveIfNeeded()

        i.date = daysAgo(1)
        ctx.saveIfNeeded()
        XCTAssertEqual(a.lastInteractionAt!.timeIntervalSince1970, daysAgo(1).timeIntervalSince1970, accuracy: 1)

        i.person = b
        ctx.saveIfNeeded()
        XCTAssertNil(a.lastInteractionAt, "the old owner is recomputed too")
        XCTAssertEqual(b.lastInteractionAt!.timeIntervalSince1970, daysAgo(1).timeIntervalSince1970, accuracy: 1)
    }

    func testBackgroundContextSavesAreDenormalized() async throws {
        let p = makePerson("Farah")
        ctx.saveIfNeeded()
        let id = p.objectID
        let bg = pc.newBackgroundContext()
        let date = daysAgo(4)
        await bg.perform {
            let bp = bg.object(with: id) as! Person
            let i = Interaction(context: bg)
            i.kind = InteractionKind.message.rawValue
            i.date = date
            i.person = bp
            bg.saveIfNeeded()
            XCTAssertEqual(bp.lastInteractionAt!.timeIntervalSince1970, date.timeIntervalSince1970, accuracy: 1)
        }
    }

    /// CloudKit's import context bypasses the will-save hook; the reconcile pass (run by PersonStatsStore after
    /// every relevant change, and once at launch as the backfill for existing data) fixes it.
    func testSyncedInteractionsAreReconciled() async throws {
        let p = makePerson("Gita")
        let q = makePerson("Hari")
        ctx.saveIfNeeded()
        let pid = p.objectID, qid = q.objectID
        let importer = pc.container.newBackgroundContext()
        importer.transactionAuthor = "NSCloudKitMirroringDelegate.import"
        let date = daysAgo(6)
        await importer.perform {
            let i = Interaction(context: importer)
            i.kind = InteractionKind.call.rawValue
            i.date = date
            i.person = importer.object(with: pid) as? Person
            // An existing (pre-migration) person whose field was never filled.
            let j = Interaction(context: importer)
            j.kind = InteractionKind.meeting.rawValue
            j.date = date.addingTimeInterval(-86_400)
            j.person = importer.object(with: qid) as? Person
            importer.saveIfNeeded()
            XCTAssertNil((importer.object(with: pid) as? Person)?.lastInteractionAt, "import contexts are skipped")
        }

        let bg = pc.newBackgroundContext()
        let fixed = await bg.perform { () -> Int in
            let n = PersonStatsIndex.reconcileLastInteraction(in: bg)
            bg.saveIfNeeded()
            return n
        }
        XCTAssertEqual(fixed, 2)
        let again = await bg.perform { PersonStatsIndex.reconcileLastInteraction(in: bg) }
        XCTAssertEqual(again, 0, "idempotent")

        try await Task.sleep(for: .milliseconds(150)) // let the view context merge
        ctx.refresh(p, mergeChanges: true)
        XCTAssertEqual(p.lastInteractionAt!.timeIntervalSince1970, date.timeIntervalSince1970, accuracy: 1)
    }
}

// MARK: - Memoized relationship lists

final class PersonMemoTests: StoreTestCase {
    func testUnsavedChangesAreVisibleImmediately() {
        let p = makePerson("Ira")
        ctx.saveIfNeeded()
        XCTAssertTrue(p.interactionList.isEmpty)
        XCTAssertEqual(p.lastTouch, p.createdAt)

        DataStore.logInteraction(.call, with: p, date: daysAgo(1))
        XCTAssertEqual(p.interactionList.count, 1, "no stale memo while the context has changes")
        ctx.saveIfNeeded()
        XCTAssertEqual(p.interactionList.count, 1)
        XCTAssertEqual(p.contactInteractions.count, 1)
    }

    func testMemoIsUsedWhenSavedAndInvalidatedOnChange() {
        let p = makePerson("Jai")
        DataStore.logInteraction(.call, with: p, date: daysAgo(3))
        ctx.saveIfNeeded()
        _ = p.interactionList
        XCTAssertGreaterThan(ctx.personMemo.count, 0)

        DataStore.logInteraction(.message, with: p, date: daysAgo(1))
        ctx.saveIfNeeded()
        XCTAssertEqual(p.interactionList.count, 2)
        XCTAssertEqual(p.interactionList.first?.interactionKind, .message)

        let first = p.interactionList.first!
        ctx.delete(first)
        ctx.saveIfNeeded()
        XCTAssertEqual(p.interactionList.count, 1)
        XCTAssertEqual(p.interactionList.first?.interactionKind, .call)
    }

    func testChangesFromAnotherContextReachTheMemo() async throws {
        let p = makePerson("Kavya")
        ctx.saveIfNeeded()
        XCTAssertTrue(p.interactionList.isEmpty)
        let id = p.objectID
        let bg = pc.newBackgroundContext()
        await bg.perform {
            let i = Interaction(context: bg)
            i.kind = InteractionKind.message.rawValue
            i.date = .now
            i.person = bg.object(with: id) as? Person
            bg.saveIfNeeded()
        }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(p.interactionList.count, 1)
    }

    func testFactsAndGroupsInvalidate() {
        let p = makePerson("Leela")
        ctx.saveIfNeeded()
        XCTAssertTrue(p.allFacts.isEmpty)
        let f = Fact(context: ctx)
        f.label = "Likes"
        f.value = "Chess"
        f.person = p
        ctx.saveIfNeeded()
        XCTAssertEqual(p.allFacts.count, 1)

        XCTAssertTrue(p.groupList.isEmpty)
        let g = ContactGroup(context: ctx); g.name = "Chess club"
        g.addToMembers(p)
        ctx.saveIfNeeded()
        XCTAssertEqual(p.groupList.map(\.displayName), ["Chess club"])
    }
}

// MARK: - Stats index

final class PersonStatsIndexTests: StoreTestCase {
    private func add(_ kind: InteractionKind, _ p: Person, daysAgo n: Int, direction: String = "", count: Int16 = 1, source: String = "") {
        let i = Interaction(context: ctx)
        i.kind = kind.rawValue
        i.date = daysAgo(n)
        i.direction = direction
        i.messageCount = count
        i.source = source
        i.person = p
    }

    func testCountsLastByChannelAndDirection() {
        let p = makePerson("Mira")
        add(.message, p, daysAgo: 1, direction: "in", count: 12)
        add(.message, p, daysAgo: 3, direction: "out", count: 4)
        add(.message, p, daysAgo: 120, direction: "both", count: 50) // outside the window
        add(.call, p, daysAgo: 5, direction: "out")
        add(.video, p, daysAgo: 20, direction: "in")
        add(.meeting, p, daysAgo: 8)
        add(.note, p, daysAgo: 0) // not contact
        ctx.saveIfNeeded()

        let index = PersonStatsIndex.compute(in: ctx)
        let s = try! XCTUnwrap(index[p.objectID])
        XCTAssertEqual(s.messagesInWindow, 16)
        XCTAssertEqual(s.callsInWindow, 2)
        XCTAssertEqual(s.meetingsInWindow, 1)
        XCTAssertEqual(s.touchpointsInWindow, 5)
        XCTAssertEqual(s.lastIncomingAt[.message]!.timeIntervalSince1970, daysAgo(1).timeIntervalSince1970, accuracy: 1)
        XCTAssertEqual(s.lastOutgoingAt[.message]!.timeIntervalSince1970, daysAgo(3).timeIntervalSince1970, accuracy: 1)
        XCTAssertEqual(s.lastOutgoingAt[.call]!.timeIntervalSince1970, daysAgo(5).timeIntervalSince1970, accuracy: 1)
        XCTAssertEqual(s.lastIncomingAt[.call]!.timeIntervalSince1970, daysAgo(20).timeIntervalSince1970, accuracy: 1)
        XCTAssertEqual(s.lastInteractionAt!.timeIntervalSince1970, daysAgo(1).timeIntervalSince1970, accuracy: 1)
        XCTAssertEqual(s.lastContactAt!.timeIntervalSince1970, daysAgo(1).timeIntervalSince1970, accuracy: 1)
        XCTAssertEqual(index[p.uuid]?.personID, p.objectID)
    }

    func testTypicalGapIgnoresEstimatesAndNeedsThreeDays() {
        let p = makePerson("Nia")
        for n in [2, 9, 16, 23] { add(.call, p, daysAgo: n) }
        add(.catchUp, p, daysAgo: 60, source: "estimate")
        let q = makePerson("Om")
        add(.call, q, daysAgo: 1)
        add(.call, q, daysAgo: 5)
        ctx.saveIfNeeded()

        let index = PersonStatsIndex.compute(in: ctx)
        XCTAssertEqual(index[p.objectID]?.typicalGapDays ?? -1, 7, accuracy: 0.01)
        XCTAssertNil(index[q.objectID]?.typicalGapDays)
        XCTAssertEqual(PersonStatsIndex.typicalGap(days: [1, 2, 10, 11]), 1)
    }

    func testMostContactedAndLastContactedFallback() {
        let a = makePerson("Pia"), b = makePerson("Raj"), c = makePerson("Sam")
        for n in 1...4 { add(.message, a, daysAgo: n) }
        for n in 1...2 { add(.message, b, daysAgo: n) }
        c.lastContactedAt = daysAgo(9) // logged by hand before interactions existed
        ctx.saveIfNeeded()

        let index = PersonStatsIndex.compute(in: ctx)
        XCTAssertEqual(index.mostContacted(limit: 5).map(\.personID), [a.objectID, b.objectID])
        XCTAssertEqual(index[c.objectID]?.lastContactAt!.timeIntervalSince1970 ?? 0, daysAgo(9).timeIntervalSince1970, accuracy: 1)
        XCTAssertEqual(index[c.objectID]?.daysSinceLastContact(), 9)
    }

    func testStoreRefreshComputesOffMainAndBackfills() async {
        let p = makePerson("Tara")
        add(.call, p, daysAgo: 2)
        ctx.saveIfNeeded()
        let store = PersonStatsStore()
        store.start(persistence: pc)
        await store.refreshNow()
        XCTAssertEqual(store[p]?.callsInWindow, 1)
        XCTAssertGreaterThan(store.revision, 0)
    }
}

// MARK: - Change generation

final class DataGenerationTests: StoreTestCase {
    func testClaimIsPerGenerationAndPerDay() {
        let gen = DataGeneration()
        XCTAssertTrue(gen.claim("job"))
        XCTAssertFalse(gen.claim("job"), "nothing changed")
        XCTAssertTrue(gen.claim("other"), "jobs are independent")
        gen.bump()
        XCTAssertTrue(gen.claim("job"))
        XCTAssertFalse(gen.claim("job"))
        XCTAssertTrue(gen.claim("job", now: Calendar.current.date(byAdding: .day, value: 1, to: .now)!), "a new day re-runs")
        gen.release("job")
        XCTAssertTrue(gen.claim("job", now: Calendar.current.date(byAdding: .day, value: 1, to: .now)!))
    }

    func testViewingIsntRelevantButEditsAndInteractionsAre() {
        let p = makePerson("Uma")
        ctx.saveIfNeeded()
        p.lastViewedAt = .now
        XCTAssertFalse(DataGeneration.isRelevant(ctx), "opening a person isn't a data change")
        ctx.saveIfNeeded()

        p.organization = "Acme"
        XCTAssertTrue(DataGeneration.isRelevant(ctx))
        ctx.saveIfNeeded()

        DataStore.logInteraction(.call, with: p)
        XCTAssertTrue(DataGeneration.isRelevant(ctx))
    }

    func testRelevantSaveMovesTheSharedGeneration() {
        let p = makePerson("Vik")
        ctx.saveIfNeeded()
        let before = DataGeneration.shared.current
        p.jobTitle = "Chef"
        ctx.saveIfNeeded()
        XCTAssertGreaterThan(DataGeneration.shared.current, before)
    }
}
