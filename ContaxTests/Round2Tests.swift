import CoreData
import XCTest
@testable import Contax

@MainActor
final class FactAndRelationshipTests: StoreTestCase {
    func testLinkIsSymmetricWithInverseKinds() {
        let mum = makePerson("Asha")
        let kid = makePerson("Dev")
        DataStore.link(mum, to: kid, kind: .parent)
        XCTAssertEqual(mum.relationshipList.map(\.relationshipKind), [.parent])
        XCTAssertEqual(mum.relationshipList.first?.otherPersonID, kid.id)
        XCTAssertEqual(kid.relationshipList.map(\.relationshipKind), [.child], "inverse kind on the other side")
        XCTAssertEqual(kid.relationshipList.first?.otherPerson, mum)

        DataStore.link(mum, to: kid, kind: .parent)
        XCTAssertEqual(mum.relationshipList.count, 1, "linking twice doesn't duplicate")
        XCTAssertEqual(kid.relationshipList.count, 1)

        DataStore.link(mum, to: mum, kind: .friend)
        XCTAssertEqual(mum.relationshipList.count, 1, "can't link someone to themselves")
    }

    func testInverseKinds() {
        XCTAssertEqual(RelationshipKind.manager.inverse, .report)
        XCTAssertEqual(RelationshipKind.report.inverse, .manager)
        XCTAssertEqual(RelationshipKind.introducedBy.inverse, .introducedTo)
        XCTAssertEqual(RelationshipKind.friend.inverse, .friend)
        for k in RelationshipKind.allCases { XCTAssertEqual(k.inverse.inverse, k, "\(k) round-trips") }
    }

    func testAddFact() {
        let p = makePerson("Priya")
        DataStore.addFact(category: .food, label: "Coffee order", value: "Oat flat white", to: p)
        DataStore.addFact(category: .family, label: "Kids", value: "Mira", to: p)
        DataStore.addFact(category: .other, label: "Empty", value: "  ", to: p)
        XCTAssertEqual(p.factList.count, 2, "blank values are ignored")
        let coffee = p.factList.first { $0.label == "Coffee order" }
        XCTAssertEqual(coffee?.factCategory, .food)
        XCTAssertEqual(coffee?.value, "Oat flat white")
        XCTAssertEqual(Set(p.factList.map(\.sortIndex)), [0, 1])
    }

    func testRememberFactCategoryInference() {
        XCTAssertEqual(RememberFactIntent.inferCategory("coffee order"), .food)
        XCTAssertEqual(RememberFactIntent.inferCategory("Kids"), .family)
        XCTAssertEqual(RememberFactIntent.inferCategory("Gift idea"), .gifts)
        XCTAssertEqual(RememberFactIntent.inferCategory("zzz"), .other)
    }
}

@MainActor
final class ExpiringContactsTests: StoreTestCase {
    func testProcessArchivesOnlyExpired() {
        let expired = makePerson("Contractor"); expired.expiresAt = daysAgo(1)
        let later = makePerson("Host"); later.expiresAt = .now.addingTimeInterval(3 * 86_400)
        let forever = makePerson("Friend")
        ctx.saveIfNeeded()
        ExpiringContacts.process(in: ctx)
        XCTAssertTrue(expired.isArchived)
        XCTAssertEqual(expired.revisionList.first?.summary, "Archived (expired)")
        XCTAssertFalse(later.isArchived)
        XCTAssertFalse(forever.isArchived)
        XCTAssertFalse(DataStore.allPeople(in: ctx).contains(expired), "archived people leave the main list")
        XCTAssertEqual(ExpiringContacts.expiringSoon([expired, later, forever]), [later])

        let revisions = expired.revisionList.count
        ExpiringContacts.process(in: ctx)
        XCTAssertEqual(expired.revisionList.count, revisions, "already-archived people aren't processed again")
    }
}

@MainActor
final class ExtensionBridgeTests: XCTestCase {
    func testE164Digits() {
        XCTAssertEqual(ExtensionBridge.e164Digits("+1 (415) 555-0134"), 14155550134)
        XCTAssertEqual(ExtensionBridge.e164Digits("0044 20 7946 0958"), 442079460958)
        XCTAssertEqual(ExtensionBridge.e164Digits("+91 98200 12345"), 919820012345)
        XCTAssertNil(ExtensionBridge.e164Digits("12345"), "too short")
        XCTAssertNil(ExtensionBridge.e164Digits(""))
        if Locale.current.region?.identifier == "US" {
            XCTAssertEqual(ExtensionBridge.e164Digits("(415) 555-0134"), 14155550134, "local numbers get the device's country code")
        }
    }

    func testPendingActionQueueRoundTrip() {
        _ = PendingActionQueue.drain()
        let id = UUID()
        PendingActionQueue.enqueue(PendingAction(kind: .markContacted, personID: id))
        PendingActionQueue.enqueue(PendingAction(kind: .snooze, personID: id, days: 7))
        let drained = PendingActionQueue.drain()
        XCTAssertEqual(drained.map(\.kind), [.markContacted, .snooze])
        XCTAssertEqual(drained.last?.days, 7)
        XCTAssertEqual(drained.first?.personID, id)
        XCTAssertTrue(PendingActionQueue.drain().isEmpty, "drain clears the queue")
    }
}

@MainActor
final class ApplyPendingActionsTests: StoreTestCase {
    func testWidgetActionsApplyToPeople() {
        let a = makePerson("A", createdDaysAgo: 100)
        let b = makePerson("B", createdDaysAgo: 100)
        ctx.saveIfNeeded()
        _ = PendingActionQueue.drain()
        PendingActionQueue.enqueue(PendingAction(kind: .markContacted, personID: a.uuid))
        PendingActionQueue.enqueue(PendingAction(kind: .snooze, personID: b.uuid, days: 10))
        ExtensionBridge.applyPendingActions(in: ctx)
        XCTAssertNotNil(a.lastContactedAt)
        XCTAssertEqual(a.interactionList.first?.interactionKind, .message)
        XCTAssertGreaterThan(b.snoozedUntil ?? .distantPast, .now.addingTimeInterval(9 * 86_400))
        XCTAssertTrue(PendingActionQueue.drain().isEmpty)
    }
}

@MainActor
final class WarmthTests: StoreTestCase {
    func testWarmthRanges() {
        DataStore.seedDefaults(in: ctx)
        let core = DataStore.groups(in: ctx, kind: .accessLevel).first { $0.name == "Core" }! // 14 days

        let recent = makePerson("Recent", createdDaysAgo: 200); recent.lastContactedAt = daysAgo(7)
        DataStore.setAccessLevel(core, for: recent)
        XCTAssertEqual(recent.warmth, 0.75, accuracy: 0.01)
        XCTAssertEqual(recent.warmthLabel, "Warm")

        let cold = makePerson("Cold", createdDaysAgo: 200); cold.lastContactedAt = daysAgo(40)
        DataStore.setAccessLevel(core, for: cold)
        XCTAssertEqual(cold.warmth, 0)
        XCTAssertEqual(cold.warmthLabel, "Cold")

        let noCadence = makePerson("Yearly", createdDaysAgo: 400); noCadence.lastContactedAt = daysAgo(365)
        XCTAssertEqual(noCadence.warmth, 0.5, accuracy: 0.01)
        XCTAssertEqual(noCadence.warmthLabel, "Steady")

        let unknown = makePerson("Imported")
        unknown.addedSource = .estimated
        XCTAssertEqual(unknown.warmth, 0.5, "never contacted: neutral, not cold (unknown isn't drifting)")

        for p in [recent, cold, noCadence, unknown] { XCTAssertTrue((0...1).contains(p.warmth)) }
    }
}

@MainActor
final class ConversationStarterTests: StoreTestCase {
    func testTemplateStartersUseWhatYouKnow() {
        let cal = Calendar.current
        let p = makePerson("Priya", company: "Stripe", createdDaysAgo: 200)
        p.lastContactedAt = daysAgo(90)
        let in3 = cal.date(byAdding: .day, value: 3, to: cal.startOfDay(for: .now))!
        let c = cal.dateComponents([.day, .month], from: in3)
        p.birthday = .init(label: "birthday", day: c.day!, month: c.month!)
        DataStore.addFact(category: .likes, label: "Hobbies", value: "Rock climbing", to: p)
        DataStore.addNote("Was moving to Lisbon", to: p)

        let s = ConversationStarters.templateStarters(for: p)
        XCTAssertTrue(s[0].contains("birthday is in 3 days"), s[0])
        XCTAssertTrue(s.contains("Ask about rock climbing"))
        XCTAssertTrue(s.contains { $0.contains("Was moving to Lisbon") })
        XCTAssertTrue(s.contains("Ask what's new at Stripe"))
        XCTAssertTrue(s.contains { $0.contains("3 months") }, "long gaps get a gentle 'just say hi'")
    }

    func testFallbackStarter() {
        let p = makePerson("Sam")
        XCTAssertEqual(ConversationStarters.templateStarters(for: p), ["Ask Sam how their week's going"])
    }

    func testBirthdayTodayStarter() {
        let p = makePerson("Kai")
        let c = Calendar.current.dateComponents([.day, .month], from: .now)
        p.birthday = .init(label: "birthday", day: c.day!, month: c.month!)
        XCTAssertEqual(ConversationStarters.templateStarters(for: p).first, "Wish Kai a happy birthday 🎉")
    }
}
