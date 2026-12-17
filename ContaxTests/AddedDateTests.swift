import Contacts
import XCTest
@testable import Contax

@MainActor
final class AddedDateTests: StoreTestCase {
    func testSourceDefaultsAndKnownness() {
        let p = makePerson("Exact")
        XCTAssertEqual(p.addedSource, .exact, "people created in Contax have an exact date")
        XCTAssertTrue(p.isAddedDateKnown)
        for source in [AddedDateSource.detected, .manual] {
            p.addedSource = source
            XCTAssertEqual(p.addedSource, source)
            XCTAssertTrue(p.isAddedDateKnown)
        }
        p.addedSource = .estimated
        XCTAssertEqual(p.addedSource, .estimated)
        XCTAssertFalse(p.isAddedDateKnown)
    }

    func testSectionTitles() {
        let cal = Calendar.current
        let p = makePerson("Sections")
        func title(daysAgo n: Int, _ source: AddedDateSource = .exact) -> String {
            p.addedSource = source
            p.createdAt = cal.date(byAdding: .day, value: -n, to: .now)
            return p.addedSectionTitle
        }
        XCTAssertEqual(title(daysAgo: 0), "Today")
        XCTAssertEqual(title(daysAgo: 1), "Yesterday")
        XCTAssertEqual(title(daysAgo: 3), "This Week")
        if cal.component(.day, from: .now) >= 9 {
            XCTAssertEqual(title(daysAgo: 8), "This Month")
        }
        let old = cal.date(byAdding: .day, value: -70, to: .now)!
        XCTAssertEqual(title(daysAgo: 70), old.formatted(.dateTime.month(.wide).year()))
        XCTAssertEqual(title(daysAgo: 0, .estimated), "Before Contax", "estimated dates never claim a real month")
        XCTAssertEqual(title(daysAgo: 70, .detected), old.formatted(.dateTime.month(.wide).year()))
        p.addedSource = .exact
        p.createdAt = nil
        XCTAssertEqual(p.addedSectionTitle, "Before Contax")
    }

    func testEstimatedImportsAreNotOverdueUntilHistoryIsKnown() {
        DataStore.seedDefaults(in: ctx)
        let core = DataStore.groups(in: ctx, kind: .accessLevel).first { $0.name == "Core" }!

        // Imported on first sync: the synthetic createdAt is "now", but that's not evidence of contact.
        let imported = makePerson("Imported")
        imported.addedSource = .estimated
        imported.createdAt = .now
        DataStore.setAccessLevel(core, for: imported)

        // Genuinely just added in Contax: not due yet.
        let fresh = makePerson("Fresh")
        DataStore.setAccessLevel(core, for: fresh)

        XCTAssertEqual(imported.lastTouch, .distantPast, "estimated createdAt is ignored")
        XCTAssertEqual(fresh.lastTouch, fresh.createdAt)
        // Unknown history isn't overdue: they get a "When did you last talk?" ask instead.
        XCTAssertFalse(imported.isDueForReconnect)
        XCTAssertFalse(fresh.isDueForReconnect)
        XCTAssertTrue(ReconnectEngine.suggestions(from: [imported, fresh]).isEmpty)

        // An old logged interaction makes them due.
        DataStore.logInteraction(.call, with: imported, date: daysAgo(40))
        XCTAssertTrue(imported.isDueForReconnect)
        DataStore.logInteraction(.call, with: imported)
        XCTAssertFalse(imported.isDueForReconnect)
    }

    func testSmartRuleAddedWithinIgnoresEstimated() {
        let p = makePerson("Estimated")
        p.addedSource = .estimated
        p.createdAt = .now
        XCTAssertFalse(SmartRule(field: .addedWithinDays, op: .contains, value: "30").matches(p))
        p.addedSource = .detected
        XCTAssertTrue(SmartRule(field: .addedWithinDays, op: .contains, value: "30").matches(p))
    }
}

/// Integration check of the assumption behind estimating when pre-existing contacts were added:
/// an unsorted Contacts enumeration returns records in insertion order.
/// Requires Contacts access in the simulator:
///   xcrun simctl privacy booted grant contacts app.contax.ios
final class ContactsStorageOrderTests: XCTestCase {
    func testUnsortedEnumerationFollowsInsertionOrder() throws {
        guard CNContactStore.authorizationStatus(for: .contacts) == .authorized else {
            throw XCTSkip("Contacts access isn't authorized for the test host.")
        }
        let store = CNContactStore()
        let tag = "ContaxOrderTest\(UUID().uuidString.prefix(8))"
        var inserted: [String] = []

        addTeardownBlock {
            let keys = [CNContactIdentifierKey as CNKeyDescriptor]
            let req = CNSaveRequest()
            var any = false
            for id in inserted {
                if let c = try? store.unifiedContact(withIdentifier: id, keysToFetch: keys) {
                    req.delete(c.mutableCopy() as! CNMutableContact)
                    any = true
                }
            }
            if any { try? store.execute(req) }
        }

        for i in 0..<5 {
            let c = CNMutableContact()
            c.givenName = tag
            c.familyName = "N\(i)"
            let req = CNSaveRequest()
            req.add(c, toContainerWithIdentifier: nil)
            try store.execute(req)
            XCTAssertFalse(c.identifier.isEmpty)
            inserted.append(c.identifier)
        }

        let fetch = CNContactFetchRequest(keysToFetch: [CNContactIdentifierKey, CNContactGivenNameKey, CNContactFamilyNameKey] as [CNKeyDescriptor])
        fetch.unifyResults = true
        fetch.sortOrder = .none
        var seen: [String] = []
        try store.enumerateContacts(with: fetch) { c, _ in
            if c.givenName == tag { seen.append(c.identifier) }
        }
        XCTAssertEqual(seen, inserted, "unsorted enumeration should list contacts in the order they were added")
    }
}
