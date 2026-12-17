import CoreData
import XCTest
@testable import ContaxCompanion

/// Mapping Mac touchpoints into the shared store (in memory), with the app's own matching and keys.
@MainActor
final class MacIntegrationTests: XCTestCase {
    var pc: PersistenceController!
    var ctx: NSManagedObjectContext { pc.viewContext }

    override func setUp() async throws {
        pc = PersistenceController(inMemory: true)
    }

    @discardableResult
    func person(_ given: String, phones: [String] = [], emails: [String] = []) -> Person {
        var s = PersonSnapshot()
        s.givenName = given
        s.familyName = "Test"
        s.phones = phones.map { .init(label: "mobile", value: $0) }
        s.emails = emails.map { .init(label: "home", value: $0) }
        let p = DataStore.createPerson(from: s, in: ctx)
        ctx.saveIfNeeded()
        return p
    }

    func msg(_ handles: [String], day: String, inCount: Int, outCount: Int, source: CompanionSource = .messages,
             group: String? = nil, date: Date = .now.addingTimeInterval(-86_400)) -> CompanionTouchpoint {
        let dir: CompanionTouchpoint.Direction = inCount > 0 && outCount > 0 ? .both : inCount > 0 ? .incoming : .outgoing
        return CompanionTouchpoint(handles: handles, date: date, channel: .message, direction: dir, count: inCount + outCount,
                                   incomingCount: inCount, outgoingCount: outCount, isGroup: group != nil, groupKey: group,
                                   source: source, externalID: "x:\(handles.joined()):\(day)", day: day)
    }

    func interactions(_ source: ConnectorSource) -> [Interaction] {
        let req = NSFetchRequest<Interaction>(entityName: "Interaction")
        req.predicate = NSPredicate(format: "source == %@", source.rawValue)
        return (try? ctx.fetch(req)) ?? []
    }

    func ingest(_ tps: [CompanionTouchpoint]) -> MacTouchpointMapper.Output {
        let people = DataStore.fetchPeople(in: ctx)
        let out = MacTouchpointMapper.map(tps, resolver: PersonResolver(people: people))
        InteractionImporter.ingest(out.touchpoints, in: ctx)
        return out
    }

    func testMessagesSumHandlesAndUpsertOnRescan() {
        let mom = person("Mom", phones: ["(555) 123-4567"], emails: ["mom@example.com"])
        let out = ingest([msg(["+15551234567"], day: "2025-11-12", inCount: 9, outCount: 0),
                          msg(["mom@example.com"], day: "2025-11-12", inCount: 0, outCount: 5),
                          msg(["+19990000000"], day: "2025-11-12", inCount: 3, outCount: 0)])
        XCTAssertEqual(out.unmatched, 1, "people not in Contax are skipped")
        var rows = interactions(.macMessages)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.messageCount, 14)
        XCTAssertEqual(rows.first?.direction, "both")
        XCTAssertEqual(rows.first?.externalID, "macmessages:\(mom.uuid.uuidString.lowercased()):2025-11-12")
        XCTAssertEqual(rows.first?.person, mom)

        // A later scan re-emits the day's complete total: updated, not added.
        ingest([msg(["+15551234567"], day: "2025-11-12", inCount: 10, outCount: 0),
                msg(["mom@example.com"], day: "2025-11-12", inCount: 0, outCount: 5)])
        rows = interactions(.macMessages)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.messageCount, 15)
        XCTAssertNotNil(mom.lastContactedAt)
    }

    func testGroupMessagesKeyedPerSenderAndChat() {
        let alice = person("Alice", phones: ["+15551234567"])
        ingest([msg(["+15551234567"], day: "2025-11-12", inCount: 3, outCount: 0, group: "abc")])
        let row = interactions(.macMessages).first
        XCTAssertEqual(row?.externalID, "macmessages:\(alice.uuid.uuidString.lowercased()):2025-11-12:in:gabc")
        XCTAssertEqual(row?.summary, "Group chat")
    }

    func testWhatsAppUsesTheExportKeyScheme() {
        let dan = person("Dan", phones: ["+44 7700 900123"])
        let pid = dan.uuid.uuidString.lowercased()
        ingest([msg(["+447700900123"], day: "2025-11-12", inCount: 4, outCount: 2, source: .whatsapp)])
        let rows = interactions(.macWhatsApp).sorted { ($0.externalID ?? "") < ($1.externalID ?? "") }
        XCTAssertEqual(rows.map(\.externalID), ["whatsapp:\(pid):2025-11-12:in", "whatsapp:\(pid):2025-11-12:out"])
        XCTAssertEqual(rows.map(\.messageCount), [4, 2])

        // An iPhone export of the same chat writes the same key: it updates the Mac's row, no duplicate.
        let day = Calendar.current.date(from: DateComponents(year: 2025, month: 11, day: 12))!
        let export = ImportedTouchpoint(handles: [], date: day.addingTimeInterval(12 * 3600), channel: .message, direction: .incoming,
                                        source: .whatsapp, externalID: WhatsAppKeys.key(person: dan.uuid.uuidString, day: day, direction: .incoming),
                                        personIDs: [dan.uuid], count: 5, upsert: true)
        InteractionImporter.ingest([export], in: ctx)
        let req = NSFetchRequest<Interaction>(entityName: "Interaction")
        req.predicate = NSPredicate(format: "externalID BEGINSWITH %@", "whatsapp:")
        let all = (try? ctx.fetch(req)) ?? []
        XCTAssertEqual(all.count, 2)
        XCTAssertEqual(all.first { $0.externalID?.hasSuffix(":in") == true }?.messageCount, 5)
    }

    func testCallsSkipMissedAndDedupeOnRescan() {
        person("Priya", phones: ["+15550001111"])
        let run = UUID().uuidString   // the importer's per-device "seen" list lives on disk
        func call(_ id: String, answered: Bool, video: Bool = false, secs: Int = 300) -> CompanionTouchpoint {
            CompanionTouchpoint(handles: ["+15550001111"], date: .now.addingTimeInterval(-3600), channel: video ? .video : .call,
                                direction: .outgoing, count: 1, durationSeconds: secs, answered: answered,
                                source: .calls, externalID: "mac.call:\(run)-\(id)")
        }
        ingest([call("1", answered: true), call("2", answered: false, secs: 0), call("3", answered: true, video: true)])
        ingest([call("1", answered: true)])
        let rows = interactions(.macCalls)
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(Set(rows.map(\.kind)), [InteractionKind.call.rawValue, InteractionKind.video.rawValue])
        XCTAssertTrue(rows.contains { ($0.summary ?? "").hasPrefix("FaceTime") })
    }

    func testDeleteMacHistoryLeavesOtherSources() {
        let p = person("Sam", phones: ["+15552223333"])
        ingest([msg(["+15552223333"], day: "2025-11-10", inCount: 1, outCount: 1)])
        let manual = Interaction(context: ctx)
        manual.kind = InteractionKind.meeting.rawValue
        manual.date = .now
        manual.person = p
        ctx.saveIfNeeded()
        let n = ConnectorSource.mac.reduce(0) { $0 + InteractionImporter.deleteImported(from: $1, in: ctx) }
        XCTAssertEqual(n, 1)
        XCTAssertEqual(p.interactionList.count, 1)
    }

    func testSourceTitles() {
        XCTAssertEqual(ConnectorSource.macMessages.title, "Messages (Mac)")
        XCTAssertEqual(ConnectorSource.macCalls.title, "Calls (Mac)")
        XCTAssertEqual(ConnectorSource.macWhatsApp.title, "WhatsApp (Mac)")
        XCTAssertFalse(ConnectorSource.automatic.contains(.macMessages))
    }
}
