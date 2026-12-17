import CoreData
import XCTest
@testable import Contax

@MainActor
final class MatcherAndDuplicateTests: StoreTestCase {
    func testPhoneAndEmailMatching() {
        let a = makePerson("Priya", "Shah", phones: ["+1 (415) 555-0134"])
        let b = makePerson("Gabe", "Ruiz", emails: ["Gabe@BlueAshva.com"])
        let m = ContactMatcher(people: [a, b])
        var s = PersonSnapshot(); s.givenName = "P"; s.phones = [.init(label: "mobile", value: "415-555-0134")]
        XCTAssertEqual(m.bestMatch(for: s), a)
        var e = PersonSnapshot(); e.emails = [.init(label: "work", value: "gabe@blueashva.com")]
        XCTAssertEqual(m.bestMatch(for: e), b)
    }

    func testNameOnlyMatching() {
        let unique = makePerson("Waseem", "Ali")
        let sam1 = makePerson("Sam", "Lee")
        let sam2 = makePerson("Sam", "Lee")
        let m = ContactMatcher(people: [unique, sam1, sam2])
        var w = PersonSnapshot(); w.givenName = "Waseem"; w.familyName = "Ali"
        XCTAssertEqual(m.bestMatch(for: w), unique, "a unique name with no contact points matches")
        var s = PersonSnapshot(); s.givenName = "Sam"; s.familyName = "Lee"
        XCTAssertNil(m.bestMatch(for: s), "ambiguous names don't match")

        let withPhone = makePerson("Kai", "Chen", phones: ["+1 416 555 0123"])
        var k = PersonSnapshot(); k.givenName = "Kai"; k.familyName = "Chen"; k.phones = [.init(label: "mobile", value: "+1 212 555 9999")]
        XCTAssertNil(ContactMatcher(people: [withPhone]).bestMatch(for: k), "same name but different numbers is probably someone else")
    }

    func testDuplicateConfidence() {
        let a = makePerson("Sam", "Lee", phones: ["+1 415 555 0134"])
        let b = makePerson("Sam", "Lee", phones: ["4155550134"])
        let c = makePerson("Other", "Person", emails: ["x@y.com"])
        let d = makePerson("Different", "Name", emails: ["x@y.com"])
        _ = makePerson("Solo", "Person", phones: ["+1 999 555 0000"])
        let groups = DuplicateDetector.findDuplicates(in: [a, b, c, d])
        XCTAssertEqual(groups.count, 2)
        let exact = groups.first { Set($0.people) == Set([a, b]) }
        XCTAssertEqual(exact?.confidence, 0.98)
        let loose = groups.first { Set($0.people) == Set([c, d]) }
        XCTAssertEqual(loose?.confidence, 0.7)
        XCTAssertEqual(groups.first?.confidence, 0.98, "sorted by confidence")
    }

    func testMergeCombinesData() {
        let primary = makePerson("Sam", "Lee", phones: ["+1 415 555 0134"], company: "")
        let dup = makePerson("Sam", "Lee", phones: ["4155550134", "+1 212 555 0100"], emails: ["sam@x.com"], company: "Acme")
        DataStore.addNote("from dup", to: dup)
        let g = ContactGroup(context: ctx); g.name = "Friends"
        dup.addToGroups(g)
        DataStore.merge(dup, into: primary, in: ctx)
        ctx.saveIfNeeded()
        XCTAssertTrue(dup.isDeleted || dup.managedObjectContext == nil)
        XCTAssertEqual(primary.phoneList.count, 2, "same number in another format isn't duplicated")
        XCTAssertEqual(primary.emailList.first?.value, "sam@x.com")
        XCTAssertEqual(primary.organization, "Acme")
        XCTAssertEqual(primary.noteList.compactMap(\.body), ["from dup"])
        XCTAssertTrue(primary.groupList.contains(g))
        XCTAssertEqual(DataStore.allPeople(in: ctx).count, 1)
    }
}

@MainActor
final class SmartGroupTests: StoreTestCase {
    func testRuleMatching() {
        let p = makePerson("Ana", company: "Acme Corp", city: "Boston")
        p.birthday = .init(label: "birthday", day: 1, month: 2)
        XCTAssertTrue(SmartRule(field: .company, op: .contains, value: "acme").matches(p))
        XCTAssertFalse(SmartRule(field: .company, op: .equals, value: "acme").matches(p))
        XCTAssertTrue(SmartRule(field: .company, op: .equals, value: "ACME corp").matches(p))
        XCTAssertTrue(SmartRule(field: .city, op: .notContains, value: "york").matches(p))
        XCTAssertTrue(SmartRule(field: .addedWithinDays, op: .contains, value: "7").matches(p))
        XCTAssertTrue(SmartRule(field: .hasBirthday, op: .equals, value: "true").matches(p))
        XCTAssertFalse(SmartRule(field: .favorite, op: .equals, value: "true").matches(p))
    }

    func testMembersAllVsAny() {
        let a = makePerson("A", company: "Acme", city: "Boston")
        let b = makePerson("B", company: "Acme", city: "Paris")
        let c = makePerson("C", company: "Other", city: "Boston")
        var rules = SmartRuleSet(matchAll: true, rules: [.init(field: .company, op: .contains, value: "acme"), .init(field: .city, op: .contains, value: "boston")])
        XCTAssertEqual(SmartGroupEngine.members(for: rules, in: [a, b, c]), [a])
        rules.matchAll = false
        XCTAssertEqual(Set(SmartGroupEngine.members(for: rules, in: [a, b, c])), [a, b, c])
        XCTAssertEqual(SmartRuleSet.decode(rules.encoded), rules)
        XCTAssertTrue(SmartGroupEngine.members(for: SmartRuleSet(), in: [a]).isEmpty)
    }

    func testRefreshAllMaterialisesMembership() {
        let a = makePerson("A", company: "Acme")
        makePerson("B", company: "Other")
        let g = ContactGroup(context: ctx)
        g.name = "Acme people"; g.kind = .smart
        g.smartRules = SmartRuleSet(rules: [.init(field: .company, op: .contains, value: "acme")]).encoded
        ctx.saveIfNeeded()
        SmartGroupEngine.refreshAll(in: ctx)
        XCTAssertEqual(g.memberList, [a])
    }
}

@MainActor
final class ReconnectTests: StoreTestCase {
    func testOverdueOrdering() {
        DataStore.seedDefaults(in: ctx)
        let levels = DataStore.groups(in: ctx, kind: .accessLevel)
        let core = levels.first { $0.name == "Core" }!      // every 14 days
        let network = levels.first { $0.name == "Network" }! // every 90 days
        let close = makePerson("Close", createdDaysAgo: 400); close.lastContactedAt = daysAgo(30); DataStore.setAccessLevel(core, for: close)
        let pro = makePerson("Pro", createdDaysAgo: 400); pro.lastContactedAt = daysAgo(100); DataStore.setAccessLevel(network, for: pro)
        let fresh = makePerson("Fresh", createdDaysAgo: 400); fresh.lastContactedAt = daysAgo(2); DataStore.setAccessLevel(core, for: fresh)
        let snoozed = makePerson("Snoozed", createdDaysAgo: 400); snoozed.lastContactedAt = daysAgo(60); DataStore.setAccessLevel(core, for: snoozed)
        snoozed.snoozedUntil = .now.addingTimeInterval(86_400)
        let noLevel = makePerson("Loose", createdDaysAgo: 400); noLevel.lastContactedAt = daysAgo(500)

        let s = ReconnectEngine.suggestions(from: [close, pro, fresh, snoozed, noLevel])
        XCTAssertEqual(s.map(\.person), [close, pro], "most overdue relative to cadence first; snoozed, fresh and no-cadence people skipped")
    }

    func testInteractionResetsClock() {
        DataStore.seedDefaults(in: ctx)
        let core = DataStore.groups(in: ctx, kind: .accessLevel).first { $0.name == "Core" }!
        let p = makePerson("P", createdDaysAgo: 100); p.lastContactedAt = daysAgo(40); DataStore.setAccessLevel(core, for: p)
        XCTAssertTrue(p.isDueForReconnect)
        DataStore.logInteraction(.call, with: p)
        XCTAssertFalse(p.isDueForReconnect)
    }

    func testHumanDuration() {
        XCTAssertEqual(ReconnectEngine.humanDuration(days: 0), "Today")
        XCTAssertEqual(ReconnectEngine.humanDuration(days: 1), "1 day")
        XCTAssertEqual(ReconnectEngine.humanDuration(days: 10), "10 days")
        XCTAssertEqual(ReconnectEngine.humanDuration(days: 21), "3 weeks")
        XCTAssertEqual(ReconnectEngine.humanDuration(days: 90), "3 months")
        XCTAssertEqual(ReconnectEngine.humanDuration(days: 400), "Over a year")
        XCTAssertEqual(ReconnectEngine.humanDuration(days: 800), "2 years")
    }
}

@MainActor
final class PersonModelTests: StoreTestCase {
    func testSnapshotApplyRoundTrip() {
        var s = PersonSnapshot()
        s.givenName = "Priya"; s.middleName = "K"; s.familyName = "Shah"; s.nickname = "P"
        s.jobTitle = "PM"; s.department = "Payments"; s.organization = "Stripe"
        s.phones = [.init(label: "mobile", value: "+1 415 555 0134"), .init(label: "work", value: "+1 415 555 0000")]
        s.emails = [.init(label: "work", value: "priya@stripe.com")]
        s.addresses = [.init(label: "home", street: "1 Main", city: "SF", state: "CA", postalCode: "94110", country: "USA", isoCountryCode: "us")]
        s.socials = [.init(service: "linkedin", username: "priya", url: "https://linkedin.com/in/priya")]
        s.birthday = .init(label: "birthday", day: 3, month: 4, year: 1992)
        s.dates = [.init(label: "anniversary", day: 5, month: 6)]
        s.city = "San Francisco"; s.country = "USA"
        s.metAt = "Blue Bottle"; s.metEvent = "YC Demo Day"
        s.notes = ["Loves climbing"]
        let p = Person(context: ctx)
        p.id = s.id
        p.apply(s)
        XCTAssertEqual(p.snapshot(), s)
        XCTAssertEqual(p.displayName, "Priya K Shah")
        XCTAssertEqual(p.initials, "PS")
        XCTAssertEqual(p.sectionLetter, "S")

        // Re-applying doesn't duplicate labeled values or notes.
        p.apply(s)
        XCTAssertEqual(p.phoneList.count, 2)
        XCTAssertEqual(p.noteList.count, 1)
    }

    func testDisplayNameFallbacks() {
        let p = Person(context: ctx)
        XCTAssertEqual(p.displayName, "No Name")
        p.organization = "Acme"
        XCTAssertEqual(p.displayName, "Acme")
        XCTAssertEqual(p.sectionLetter, "A")
        let q = Person(context: ctx)
        q.givenName = "Émile"
        XCTAssertEqual(q.sectionLetter, "E", "diacritics folded for sectioning")
    }

    func testSyncHashStability() {
        var a = PersonSnapshot(); a.givenName = "Sam"
        a.phones = [.init(label: "mobile", value: "+1 415 555 0134"), .init(label: "work", value: "212-555-0100")]
        var b = a
        b.id = UUID()
        b.phones.reverse()
        b.groups = ["Core"]; b.metAt = "Cafe"; b.city = "Boston"
        XCTAssertEqual(a.syncHash(photo: nil, includeNotes: false), b.syncHash(photo: nil, includeNotes: false),
                       "order, id and Contax-only fields don't change the hash")
        var c = a; c.notes = ["n"]
        XCTAssertEqual(a.syncHash(photo: nil, includeNotes: false), c.syncHash(photo: nil, includeNotes: false))
        XCTAssertNotEqual(a.syncHash(photo: nil, includeNotes: false), c.syncHash(photo: nil, includeNotes: true))
        var d = a; d.givenName = "Samuel"
        XCTAssertNotEqual(a.syncHash(photo: nil, includeNotes: false), d.syncHash(photo: nil, includeNotes: false))
        XCTAssertNotEqual(a.syncHash(photo: nil, includeNotes: false), a.syncHash(photo: Data([1, 2, 3]), includeNotes: false))
    }

    func testCompleteness() {
        let bare = makePerson("Bare")
        XCTAssertTrue(bare.isIncomplete)
        let full = makePerson("Full", "Person", phones: ["1234567"], emails: ["a@b.com"], company: "Acme", city: "Boston")
        full.birthday = .init(label: "birthday", day: 1, month: 1)
        full.metEvent = "Conf"
        full.photoData = Data([0])
        DataStore.addNote("hi", to: full)
        let g = ContactGroup(context: ctx); g.name = "G"; full.addToGroups(g)
        XCTAssertEqual(full.completeness.score, 1, accuracy: 0.001)
        XCTAssertFalse(full.isIncomplete)
    }

    func testUpcomingDates() {
        let cal = Calendar.current
        let p = makePerson("Bday")
        let in3 = cal.date(byAdding: .day, value: 3, to: cal.startOfDay(for: .now))!
        let c = cal.dateComponents([.day, .month, .year], from: in3)
        p.birthday = .init(label: "birthday", day: c.day!, month: c.month!, year: c.year! - 30)
        let upcoming = p.upcomingDates(within: 7)
        XCTAssertEqual(upcoming.count, 1)
        XCTAssertEqual(upcoming.first?.daysAway, 3)
        XCTAssertEqual(upcoming.first?.turning, 30)
        XCTAssertTrue(p.upcomingDates(within: 2).isEmpty)

        let today = cal.startOfDay(for: .now)
        let tc = cal.dateComponents([.day, .month], from: today)
        XCTAssertEqual(Person.nextOccurrence(day: tc.day!, month: tc.month!, after: today), today, "today counts as the next occurrence")
    }

    func testTimeZoneFromPhone() {
        XCTAssertEqual(TimeZoneResolver.countryCode(forPhone: "+44 20 7946 0958"), "GB")
        XCTAssertEqual(TimeZoneResolver.countryCode(forPhone: "0044 20 7946 0958"), "GB")
        XCTAssertEqual(TimeZoneResolver.countryCode(forPhone: "+91 98200 12345"), "IN")
        XCTAssertEqual(TimeZoneResolver.countryCode(forPhone: "+1 415 555 0134"), "US")
        XCTAssertNil(TimeZoneResolver.countryCode(forPhone: "9876543210"))
        let p = makePerson("Londoner", phones: ["+44 20 7946 0958"])
        XCTAssertEqual(TimeZoneResolver.timeZoneID(for: p), "Europe/London")
    }
}

@MainActor
final class SeedingTests: StoreTestCase {
    func testSeedIsIdempotent() {
        DataStore.seedDefaults(in: ctx)
        DataStore.seedDefaults(in: ctx)
        XCTAssertEqual(DataStore.groups(in: ctx, kind: .accessLevel).count, 4)
        XCTAssertEqual((try? ctx.count(for: NSFetchRequest<IntroTemplate>(entityName: "IntroTemplate"))), 1)
        XCTAssertEqual((try? ctx.count(for: NSFetchRequest<MeProfile>(entityName: "MeProfile"))), 2)
    }

    func testDedupeMergesObjectsSeededOnTwoDevices() {
        DataStore.seedDefaults(in: ctx)
        // Simulate a second device's seed arriving via CloudKit: same fixed UUID, separate object.
        let seed = DataStore.accessLevels[0]
        let copy = ContactGroup(context: ctx)
        copy.id = seed.id; copy.name = seed.name; copy.kind = .accessLevel
        copy.createdAt = .now.addingTimeInterval(60)
        let member = makePerson("Member")
        copy.addToMembers(member)
        let me1 = Person(context: ctx); me1.isMe = true; me1.givenName = "Me"
        let me2 = Person(context: ctx); me2.isMe = true; me2.givenName = "Me"; me2.createdAt = .now.addingTimeInterval(60)
        ctx.saveIfNeeded()

        DataStore.dedupeSeededObjects(in: ctx)
        let cores = DataStore.groups(in: ctx).filter { $0.id == seed.id }
        XCTAssertEqual(cores.count, 1)
        XCTAssertTrue(cores[0].memberList.contains(member), "members move to the surviving copy")
        XCTAssertEqual(DataStore.fetchPeople(in: ctx, predicate: NSPredicate(format: "isMe == YES")).count, 1)
    }

    func testRevisionsRecordChanges() {
        let p = makePerson("Rev")
        let before = p.snapshot()
        p.organization = "Acme"
        DataStore.recordRevision(for: p, previous: before)
        DataStore.recordRevision(for: p, previous: p.snapshot())
        XCTAssertEqual(p.revisionList.count, 2, "created + one real change; no-op change skipped")
        XCTAssertEqual(p.revisionList.first?.summary, "Changed work")
        XCTAssertEqual(p.revisionList.first?.decodedSnapshot?.organization, "Acme")
    }
}
