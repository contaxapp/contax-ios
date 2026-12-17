import Contacts
import CoreData
import XCTest
@testable import Contax

/// In-memory stand-in for the Contacts database: underlying cards in accounts, linked cards that
/// unify into one contact (identifier = the primary card's), read-only accounts and failing saves.
final class FakeContactsStore: ContactsStore, @unchecked Sendable {
    static let iCloud = ContactContainerInfo(identifier: "icloud", name: "iCloud", type: .cardDAV)
    static let google = ContactContainerInfo(identifier: "google", name: "Gmail", type: .cardDAV)
    static let directory = ContactContainerInfo(identifier: "ldap", name: "Company Directory", type: .unassigned)

    var hasAccess = true
    private(set) var cards: [String: CNMutableContact] = [:]
    private var order: [String] = []
    /// Primary card → the cards linked into it.
    private var linked: [String: [String]] = [:]
    private var containerOf: [String: ContactContainerInfo] = [:]
    /// Saves touching cards in these containers fail (e.g. an account that rejects edits).
    var failingContainers = Set<String>()
    private(set) var token = 0
    private(set) var saveCount = 0
    private let lock = NSRecursiveLock()

    @discardableResult
    func addCard(_ given: String, _ family: String = "", phones: [String] = [], emails: [String] = [],
                 job: String = "", org: String = "", in container: ContactContainerInfo = iCloud) -> String {
        let m = CNMutableContact()
        m.givenName = given
        m.familyName = family
        m.jobTitle = job
        m.organizationName = org
        m.phoneNumbers = phones.map { CNLabeledValue(label: CNLabelPhoneNumberMobile, value: CNPhoneNumber(stringValue: $0)) }
        m.emailAddresses = emails.map { CNLabeledValue(label: CNLabelHome, value: $0 as NSString) }
        lock.withLock {
            cards[m.identifier] = m
            order.append(m.identifier)
            containerOf[m.identifier] = container
        }
        return m.identifier
    }

    func link(_ member: String, into primary: String) { lock.withLock { linked[primary, default: []].append(member) } }

    /// An edit made in the Contacts app.
    func editCard(_ id: String, _ change: (CNMutableContact) -> Void) {
        lock.withLock {
            change(cards[id]!)
            token += 1
        }
    }

    func card(_ id: String) -> CNContact? { lock.withLock { cards[id]?.copy() as? CNContact } }
    func phones(of id: String) -> [String] { card(id)?.phoneNumbers.map(\.value.stringValue) ?? [] }

    private func members(of primary: String) -> [String] { (linked[primary] ?? []).filter { cards[$0] != nil } }

    private func primary(of id: String) -> String? {
        guard cards[id] != nil else { return nil }
        for (p, m) in linked where m.contains(id) && cards[p] != nil { return p }
        return id
    }

    private func unified(_ primary: String) -> CNContact {
        let m = cards[primary]!.mutableCopy() as! CNMutableContact
        for id in members(of: primary) {
            let c = cards[id]!
            for p in c.phoneNumbers where !m.phoneNumbers.contains(where: { SyncMerge.phoneKey($0.value.stringValue) == SyncMerge.phoneKey(p.value.stringValue) }) {
                m.phoneNumbers.append(p)
            }
            for e in c.emailAddresses where !m.emailAddresses.contains(where: { ($0.value as String).lowercased() == (e.value as String).lowercased() }) {
                m.emailAddresses.append(e)
            }
            if m.jobTitle.isEmpty { m.jobTitle = c.jobTitle }
        }
        return m.copy() as! CNContact
    }

    func enumerateUnifiedContacts(keys: [CNKeyDescriptor], _ body: (CNContact) -> Void) throws {
        let all = lock.withLock { order.filter { cards[$0] != nil && primary(of: $0) == $0 }.map(unified) }
        all.forEach(body)
    }

    func unifiedContact(withIdentifier identifier: String, keys: [CNKeyDescriptor]) throws -> CNContact? {
        lock.withLock { primary(of: identifier).map(unified) }
    }

    func cards(matching query: ContactCardQuery, keys: [CNKeyDescriptor]) throws -> [CNContact] {
        lock.withLock {
            order.compactMap { cards[$0] }.filter { c in
                switch query {
                case .phone(let p): return c.phoneNumbers.contains { SyncMerge.phoneKey($0.value.stringValue) == SyncMerge.phoneKey(p) }
                case .email(let e): return c.emailAddresses.contains { ($0.value as String).lowercased() == e.lowercased() }
                case .name(let n):
                    let have = Set((c.givenName + " " + c.familyName + " " + c.nickname).lowercased().split(separator: " "))
                    return Set(n.lowercased().split(separator: " ")).isSubset(of: have)
                case .identifiers(let ids): return ids.contains(c.identifier)
                }
            }.map { $0.copy() as! CNContact }
        }
    }

    func container(forContactWithIdentifier identifier: String) -> ContactContainerInfo? { lock.withLock { containerOf[identifier] } }

    func execute(_ operations: [ContactSaveOperation]) throws {
        try lock.withLock {
            for op in operations {
                switch op {
                case .update(let m), .delete(let m):
                    guard let info = containerOf[m.identifier], cards[m.identifier] != nil else {
                        throw NSError(domain: CNErrorDomain, code: CNError.Code.recordDoesNotExist.rawValue)
                    }
                    if !info.isWritable || failingContainers.contains(info.identifier) {
                        throw NSError(domain: CNErrorDomain, code: CNError.Code.policyViolation.rawValue)
                    }
                case .add: break
                }
            }
            for op in operations {
                switch op {
                case .add(let m, _):
                    cards[m.identifier] = m.mutableCopy() as? CNMutableContact
                    order.append(m.identifier)
                    containerOf[m.identifier] = Self.iCloud
                case .update(let m):
                    cards[m.identifier] = m.mutableCopy() as? CNMutableContact
                case .delete(let m):
                    // Deleting the primary leaves the linked cards behind (worst case for verification).
                    cards.removeValue(forKey: m.identifier)
                }
            }
            token += 1
            saveCount += 1
        }
    }

    var currentHistoryToken: Data? { lock.withLock { Data("\(token)".utf8) } }
}

@MainActor
final class AppleContactsSyncTests: StoreTestCase {
    var fake: FakeContactsStore!
    var links: ContactLinkStore!
    var defaults: UserDefaults!
    var suiteName = ""
    var engine: AppleContactsSync!
    let options = AppleContactsSync.Options(writeBack: true, includeNotes: false, propagateDeletes: true)

    override func setUp() async throws {
        try await super.setUp()
        fake = FakeContactsStore()
        links = ContactLinkStore(filename: "test-links-\(UUID().uuidString).json")
        suiteName = "contax-sync-tests-\(UUID().uuidString)"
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

    /// Imports Apple Contacts into Contax and returns the person created for `name`.
    private func importAll(_ name: String) async throws -> UUID {
        _ = try await engine.sync(using: pc, options: options)
        ctx.refreshAllObjects()
        let p = try XCTUnwrap(DataStore.fetchPeople(in: ctx, predicate: NSPredicate(format: "givenName == %@", name)).first)
        return p.uuid
    }

    private func person(_ id: UUID) -> Person {
        ctx.refreshAllObjects()
        return DataStore.person(id: id, in: ctx)!
    }

    private func contaxPhones(_ id: UUID) -> Set<String> {
        Set(person(id).phoneList.compactMap(\.value).map(SyncMerge.phoneKey))
    }

    private func applePhones(_ cnID: String) throws -> Set<String> {
        let c = try XCTUnwrap(try fake.unifiedContact(withIdentifier: cnID, keys: []))
        return Set(c.phoneNumbers.map { SyncMerge.phoneKey($0.value.stringValue) })
    }

    private func deletePhone(_ value: String, from id: UUID) {
        let p = person(id)
        let phone = p.phoneList.first { SyncMerge.phoneKey($0.value ?? "") == SyncMerge.phoneKey(value) }!
        ctx.delete(phone)
        ctx.saveIfNeeded()
    }

    // MARK: Tests

    func testDeletingPhoneRemovesItFromAppleAndIsNotResurrected() async throws {
        let cn = fake.addCard("Princy", "Sharma", phones: ["+91 98765 43210", "+91 91234 56789"])
        let id = try await importAll("Princy")
        XCTAssertEqual(contaxPhones(id).count, 2)

        deletePhone("+91 91234 56789", from: id)
        let report = await engine.push([id], using: pc, options: options)

        XCTAssertEqual(report.verifiedWrites, 1)
        XCTAssertEqual(try applePhones(cn), [SyncMerge.phoneKey("+91 98765 43210")])
        XCTAssertNil(engine.writeIssue(for: id))
        // CNContactStoreDidChange / launch / CloudKit reconciles must not bring it back.
        _ = try await engine.sync(using: pc, options: options)
        _ = try await engine.sync(using: pc, options: options)
        XCTAssertEqual(contaxPhones(id), [SyncMerge.phoneKey("+91 98765 43210")])
        XCTAssertEqual(try applePhones(cn), [SyncMerge.phoneKey("+91 98765 43210")])
    }

    func testNoResurrectAfterVerificationEvenWithReadOnlyPass() async throws {
        let cn = fake.addCard("Princy", phones: ["9876543210", "9123456789"])
        let id = try await importAll("Princy")
        deletePhone("9123456789", from: id)
        await engine.push([id], using: pc, options: options)

        // The link holds the re-read Apple hash, so the old "re-hash" style pass sees nothing to copy.
        XCTAssertTrue(engine.isOwnChange(), "our own save is recognised as an echo")
        let report = try await engine.sync(using: pc, options: .init(writeBack: false, includeNotes: false, propagateDeletes: false))
        XCTAssertEqual(report.updatedFromContacts, 0)
        XCTAssertEqual(contaxPhones(id), [SyncMerge.phoneKey("9876543210")])
        XCTAssertEqual(try applePhones(cn), [SyncMerge.phoneKey("9876543210")])

        fake.editCard(cn) { $0.jobTitle = "Designer" }
        XCTAssertFalse(engine.isOwnChange(), "an edit in the Contacts app is not an echo")
    }

    func testNumberOnLinkedCardIsRemovedFromThatCard() async throws {
        let primary = fake.addCard("Princy", "Sharma", phones: ["9876543210"])
        let gmail = fake.addCard("Princy", "Sharma", phones: ["9123456789"], in: FakeContactsStore.google)
        fake.link(gmail, into: primary)
        // A different person who happens to share the number: never touched.
        let other = fake.addCard("Rahul", "Verma", phones: ["9123456789"])
        let id = try await importAll("Princy")
        XCTAssertEqual(contaxPhones(id).count, 2, "unified contact shows both cards' numbers")

        deletePhone("9123456789", from: id)
        let report = await engine.push([id], using: pc, options: options)

        XCTAssertEqual(report.verifiedWrites, 1)
        XCTAssertNil(engine.writeIssue(for: id))
        XCTAssertTrue(fake.phones(of: gmail).isEmpty, "removed from the linked Gmail card")
        XCTAssertEqual(try applePhones(primary), [SyncMerge.phoneKey("9876543210")])
        XCTAssertEqual(fake.phones(of: other), ["9123456789"], "card with a different name left alone")

        _ = try await engine.sync(using: pc, options: options)
        XCTAssertEqual(contaxPhones(id), [SyncMerge.phoneKey("9876543210")])
    }

    func testEditedValueLingeringOnLinkedCardIsReplaced() async throws {
        let primary = fake.addCard("Princy", phones: ["9876543210"])
        let gmail = fake.addCard("Princy", phones: ["9123456789"], in: FakeContactsStore.google)
        fake.link(gmail, into: primary)
        let id = try await importAll("Princy")

        let p = person(id)
        p.phoneList.first { SyncMerge.phoneKey($0.value ?? "") == "9123456789" }!.value = "9000000001"
        ctx.saveIfNeeded()
        await engine.push([id], using: pc, options: options)

        XCTAssertEqual(try applePhones(primary), ["9876543210", "9000000001"])
        XCTAssertFalse(fake.phones(of: gmail).contains("9123456789"))
        XCTAssertNil(engine.writeIssue(for: id))
    }

    func testReadOnlyLinkedAccountKeepsContaxAndReportsIssue() async throws {
        let primary = fake.addCard("Princy", phones: ["9876543210"])
        let gmail = fake.addCard("Princy", phones: ["9123456789"], in: FakeContactsStore.google)
        fake.link(gmail, into: primary)
        fake.failingContainers = ["google"]
        let id = try await importAll("Princy")

        deletePhone("9123456789", from: id)
        let report = await engine.push([id], using: pc, options: options)

        XCTAssertEqual(report.failedWrites, 1)
        let issue = try XCTUnwrap(engine.writeIssue(for: id))
        XCTAssertTrue(issue.contains("9123456789"), issue)
        XCTAssertTrue(issue.contains("Google account"), issue)
        XCTAssertEqual(links.link(for: id)?.pendingContax, true)

        // Full reconciles (Apple still shows the number) never revert Contax.
        _ = try await engine.sync(using: pc, options: options)
        _ = try await engine.sync(using: pc, options: options)
        XCTAssertEqual(contaxPhones(id), [SyncMerge.phoneKey("9876543210")])
        XCTAssertNotNil(engine.writeIssue(for: id))

        // Retries back off and stop after the limit; then nothing more is attempted until Retry.
        var clock = Date()
        engine.now = { clock }
        for _ in 0..<6 {
            clock = clock.addingTimeInterval(60)
            await engine.push([id], using: pc, options: options)
        }
        XCTAssertEqual(links.link(for: id)?.failedAttempts, AppleContactsSync.maxAttempts)
        let saves = fake.saveCount
        clock = clock.addingTimeInterval(600)
        await engine.push([id], using: pc, options: options)
        XCTAssertEqual(fake.saveCount, saves, "gave up: no more automatic attempts")

        // The account starts accepting edits: Retry goes through.
        fake.failingContainers = []
        await engine.retryWrite(for: id, using: pc, options: options)
        XCTAssertNil(engine.writeIssue(for: id), "once the account accepts edits, Retry clears the issue")
        XCTAssertTrue(fake.phones(of: gmail).isEmpty)
    }

    func testUnassignedContainerIsNeverEdited() async throws {
        let primary = fake.addCard("Princy", phones: ["9876543210"])
        let dir = fake.addCard("Princy", phones: ["9123456789"], in: FakeContactsStore.directory)
        fake.link(dir, into: primary)
        let id = try await importAll("Princy")
        deletePhone("9123456789", from: id)
        await engine.push([id], using: pc, options: options)
        XCTAssertEqual(fake.phones(of: dir), ["9123456789"])
        XCTAssertTrue(engine.writeIssue(for: id)?.contains("Company Directory") ?? false)
        XCTAssertEqual(contaxPhones(id), [SyncMerge.phoneKey("9876543210")])
    }

    func testEditDuringRunningSyncIsNotDropped() async throws {
        let cn = fake.addCard("Princy", phones: ["9876543210"], job: "Engineer")
        let id = try await importAll("Princy")

        let pc = self.pc!
        let engine = self.engine!
        let fired = LockedFlag()
        engine.passDidFinish = { @Sendable in
            guard fired.setOnce() else { return }
            // The user saves an edit while the sync is still running.
            let bg = pc.newBackgroundContext()
            bg.performAndWait {
                let p = DataStore.person(id: id, in: bg)!
                p.jobTitle = "Lead Engineer"
                bg.saveIfNeeded()
            }
            XCTAssertTrue(engine.enqueue([id]), "queued for the running sync")
        }
        _ = try await engine.sync(using: pc, options: options)
        engine.passDidFinish = nil

        XCTAssertEqual(fake.card(cn)?.jobTitle, "Lead Engineer")
        XCTAssertFalse(engine.isRunning)
    }

    func testAppleSideEditFlowsIntoContax() async throws {
        let cn = fake.addCard("Princy", phones: ["9876543210"], job: "Engineer")
        let id = try await importAll("Princy")

        fake.editCard(cn) {
            $0.jobTitle = "Founder"
            $0.phoneNumbers.append(CNLabeledValue(label: CNLabelWork, value: CNPhoneNumber(stringValue: "9000000002")))
        }
        XCTAssertFalse(engine.isOwnChange())
        let report = try await engine.sync(using: pc, options: options)

        XCTAssertEqual(report.updatedFromContacts, 1)
        XCTAssertEqual(person(id).jobTitle, "Founder")
        XCTAssertEqual(contaxPhones(id), ["9876543210", "9000000002"])
        XCTAssertEqual(report.updatedInContacts, 0, "nothing to write back")
    }

    func testBothSidesChangedMergesPerField() async throws {
        let cn = fake.addCard("Princy", phones: ["9876543210", "9123456789"], job: "Engineer", org: "Acme")
        let id = try await importAll("Princy")

        // Contax: new title, removes a number, sets a nickname.
        let p = person(id)
        p.jobTitle = "Lead"
        p.nickname = "P"
        ctx.delete(p.phoneList.first { SyncMerge.phoneKey($0.value ?? "") == "9123456789" }!)
        ctx.saveIfNeeded()
        // Apple: new company, adds a number, a different nickname.
        fake.editCard(cn) {
            $0.organizationName = "Globex"
            $0.nickname = "Pri"
            $0.phoneNumbers.append(CNLabeledValue(label: CNLabelWork, value: CNPhoneNumber(stringValue: "9000000003")))
        }

        _ = try await engine.sync(using: pc, options: options)

        let merged = person(id)
        XCTAssertEqual(merged.jobTitle, "Lead", "Contax-changed field goes out")
        XCTAssertEqual(merged.organization, "Globex", "Apple-only change comes in")
        XCTAssertEqual(merged.nickname, "P", "both changed: Contax wins")
        XCTAssertEqual(contaxPhones(id), ["9876543210", "9000000003"])
        let apple = try XCTUnwrap(fake.card(cn))
        XCTAssertEqual(apple.jobTitle, "Lead")
        XCTAssertEqual(apple.organizationName, "Globex")
        XCTAssertEqual(apple.nickname, "P")
        XCTAssertEqual(try applePhones(cn), ["9876543210", "9000000003"])

        // Stable afterwards: nothing else to do.
        let again = try await engine.sync(using: pc, options: options)
        XCTAssertTrue(again.isEmpty, again.description)
    }

    func testDeletingPersonDeletesLinkedCards() async throws {
        let primary = fake.addCard("Princy", phones: ["9876543210"])
        let gmail = fake.addCard("Princy", phones: ["9123456789", "9876543210"], in: FakeContactsStore.google)
        fake.link(gmail, into: primary)
        let id = try await importAll("Princy")

        engine.deleteLinked([id])

        XCTAssertNil(fake.card(primary))
        XCTAssertNil(fake.card(gmail), "the leftover linked card of the same person is removed too")
        XCTAssertNil(links.link(for: id))
    }

    func testSaveNotificationResolvesEditedPerson() throws {
        let p = makePerson("Princy", phones: ["9876543210", "9123456789"])
        ctx.saveIfNeeded()
        var changes: (edited: Set<UUID>, deletedPerson: Bool)?
        let token = NotificationCenter.default.addObserver(forName: .NSManagedObjectContextWillSave, object: ctx, queue: nil) {
            changes = SyncCoordinator.contactChanges(in: $0.object as! NSManagedObjectContext)
        }
        defer { NotificationCenter.default.removeObserver(token) }
        ctx.delete(p.phoneList.last!)
        ctx.saveIfNeeded()
        XCTAssertEqual(changes?.edited, [p.uuid])
        XCTAssertEqual(changes?.deletedPerson, false)
    }

    func testLinkDecodingIsBackwardCompatible() throws {
        struct LegacyLink: Codable { var cnIdentifier: String; var cnHash: String; var contaxHash: String }
        let id = UUID()
        let old = try JSONEncoder().encode([id: LegacyLink(cnIdentifier: "ABC:ABPerson", cnHash: "h1", contaxHash: "h2")])
        let decoded = try JSONDecoder().decode([UUID: ContactLinkStore.Link].self, from: old)
        let link = try XCTUnwrap(decoded[id])
        XCTAssertEqual(link.cnIdentifier, "ABC:ABPerson")
        XCTAssertEqual(link.cnHash, "h1")
        XCTAssertEqual(link.contaxHash, "h2")
        XCTAssertNil(link.agreed)
        XCTAssertFalse(link.pendingContax)
        XCTAssertEqual(link.failedAttempts, 0)
        XCTAssertNil(link.lastError)

        // An old file on disk loads into the store.
        let name = "test-links-legacy-\(UUID().uuidString).json"
        let probe = ContactLinkStore(filename: name)
        try old.write(to: probe.fileURL)
        let store = ContactLinkStore(filename: name)
        defer { try? FileManager.default.removeItem(at: store.fileURL) }
        XCTAssertEqual(store.link(for: id)?.cnIdentifier, "ABC:ABPerson")

        // New fields round-trip.
        var s = PersonSnapshot(); s.givenName = "Princy"
        let full = ContactLinkStore.Link(cnIdentifier: "X", cnHash: "a", contaxHash: "b", agreed: s, pendingContax: true,
                                         failedAttempts: 2, lastError: "nope")
        let back = try JSONDecoder().decode(ContactLinkStore.Link.self, from: JSONEncoder().encode(full))
        XCTAssertEqual(back, full)
    }

    func testMergeKeepsContaxRemovalAndTakesAppleAddition() {
        var base = PersonSnapshot(); base.phones = [.init(label: "mobile", value: "111111"), .init(label: "mobile", value: "222222")]
        var contax = base; contax.phones.removeLast()
        var apple = base; apple.phones.append(.init(label: "work", value: "333333"))
        let m = SyncMerge.merge(base: base, contax: contax, apple: apple)
        XCTAssertEqual(m.phones.map(\.value), ["111111", "333333"])
    }
}

final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    /// True the first time only.
    func setOnce() -> Bool { lock.withLock { defer { value = true }; return !value } }
}
