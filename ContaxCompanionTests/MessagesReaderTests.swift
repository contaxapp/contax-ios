import XCTest

final class MessagesReaderTests: XCTestCase {
    /// A chat.db shaped like modern macOS: handle 1 = Alice (phone), 2 = Bob (email), 3 = Carol (phone).
    /// Chat 1 = Alice 1:1, chat 2 = Bob 1:1, chat 3 = group (Alice + Carol).
    func makeChatDB(includeOptionalColumns: Bool = true) -> FixtureDB {
        let f = FixtureDB(name: "chat")
        let optional = includeOptionalColumns ? ", associated_message_type INTEGER DEFAULT 0, item_type INTEGER DEFAULT 0, cache_roomnames TEXT" : ""
        f.exec("""
        CREATE TABLE handle (ROWID INTEGER PRIMARY KEY, id TEXT, service TEXT);
        CREATE TABLE message (ROWID INTEGER PRIMARY KEY, guid TEXT, text TEXT, attributedBody BLOB, handle_id INTEGER, date INTEGER, is_from_me INTEGER\(optional));
        CREATE TABLE chat (ROWID INTEGER PRIMARY KEY, guid TEXT, style INTEGER, room_name TEXT, chat_identifier TEXT);
        CREATE TABLE chat_handle_join (chat_id INTEGER, handle_id INTEGER);
        CREATE TABLE chat_message_join (chat_id INTEGER, message_id INTEGER, message_date INTEGER);
        INSERT INTO handle VALUES (1, '+1 (555) 123-4567', 'iMessage'), (2, 'Bob@Example.com', 'iMessage'), (3, '+15559876543', 'SMS');
        INSERT INTO chat VALUES (1, 'iMessage;-;+15551234567', 45, NULL, '+15551234567'),
                                (2, 'iMessage;-;bob@example.com', 45, NULL, 'bob@example.com'),
                                (3, 'iMessage;+;chat123456', 43, 'chat123456', 'chat123456');
        INSERT INTO chat_handle_join VALUES (1,1),(2,2),(3,1),(3,3);
        """)
        return f
    }

    func insert(_ f: FixtureDB, _ rowid: Int, chat: Int, handle: Int, date: Int64, fromMe: Bool, assoc: Int = 0, item: Int = 0) {
        f.exec("""
        INSERT INTO message (ROWID, guid, text, handle_id, date, is_from_me, associated_message_type, item_type)
        VALUES (\(rowid), 'g\(rowid)', 'SECRET TEXT', \(handle), \(date), \(fromMe ? 1 : 0), \(assoc), \(item));
        INSERT INTO chat_message_join VALUES (\(chat), \(rowid), \(date));
        """)
    }

    func reader(_ f: FixtureDB) -> MessagesReader {
        MessagesReader(path: f.path, timeZone: .utc, copyBeforeReading: false, now: fixtureNow)
    }

    func testNanosecondAndSecondDatesLandOnTheSameDay() throws {
        let f = makeChatDB()
        insert(f, 1, chat: 1, handle: 1, date: FixtureDB.appleNanos(2025, 3, 10, 9), fromMe: false)
        // An old-format row in seconds, same day.
        insert(f, 2, chat: 1, handle: 1, date: Int64(FixtureDB.appleSeconds(2025, 3, 10, 18)), fromMe: false)
        let r = try reader(f).read()
        XCTAssertEqual(r.touchpoints.count, 1)
        let tp = try XCTUnwrap(r.touchpoints.first)
        XCTAssertEqual(tp.count, 2)
        XCTAssertEqual(tp.day, "2025-03-10")
        XCTAssertEqual(tp.handles, ["+15551234567"])
        XCTAssertEqual(tp.date, Date(timeIntervalSinceReferenceDate: FixtureDB.appleSeconds(2025, 3, 10, 18)))
    }

    func testTapbacksAndSystemRowsAreSkipped() throws {
        let f = makeChatDB()
        let d = FixtureDB.appleNanos(2025, 3, 10)
        insert(f, 1, chat: 1, handle: 1, date: d, fromMe: false)
        insert(f, 2, chat: 1, handle: 1, date: d + 1, fromMe: true, assoc: 2000)   // "loved"
        insert(f, 3, chat: 1, handle: 1, date: d + 2, fromMe: false, item: 1)      // member/system event
        let r = try reader(f).read()
        XCTAssertEqual(r.touchpoints.map(\.count), [1])
        XCTAssertEqual(r.touchpoints.first?.direction, .incoming)
        XCTAssertEqual(r.cursor.lastRowID, 3, "cursor moves past skipped rows")
    }

    func testDirectionInOutBoth() throws {
        let f = makeChatDB()
        insert(f, 1, chat: 1, handle: 1, date: FixtureDB.appleNanos(2025, 3, 10), fromMe: false)
        insert(f, 2, chat: 2, handle: 0, date: FixtureDB.appleNanos(2025, 3, 10), fromMe: true)   // outgoing 1:1 has handle_id 0
        insert(f, 3, chat: 1, handle: 1, date: FixtureDB.appleNanos(2025, 3, 11), fromMe: false)
        insert(f, 4, chat: 1, handle: 0, date: FixtureDB.appleNanos(2025, 3, 11, 13), fromMe: true)
        let r = try reader(f).read()
        let byKey = Dictionary(uniqueKeysWithValues: r.touchpoints.map { ("\($0.handles.joined()) \($0.day!)", $0) })
        XCTAssertEqual(byKey["+15551234567 2025-03-10"]?.direction, .incoming)
        XCTAssertEqual(byKey["bob@example.com 2025-03-10"]?.direction, .outgoing)
        XCTAssertEqual(byKey["+15551234567 2025-03-11"]?.direction, .both)
        XCTAssertEqual(byKey["+15551234567 2025-03-11"]?.count, 2)
    }

    func testGroupChatsAttributeToSendersOfTheDay() throws {
        let f = makeChatDB()
        insert(f, 1, chat: 3, handle: 1, date: FixtureDB.appleNanos(2025, 3, 10), fromMe: false)
        insert(f, 2, chat: 3, handle: 1, date: FixtureDB.appleNanos(2025, 3, 10, 12, 30), fromMe: false)
        insert(f, 3, chat: 3, handle: 3, date: FixtureDB.appleNanos(2025, 3, 10, 13), fromMe: false)
        insert(f, 4, chat: 3, handle: 0, date: FixtureDB.appleNanos(2025, 3, 10, 14), fromMe: true)
        // Next day only Carol writes; I don't.
        insert(f, 5, chat: 3, handle: 3, date: FixtureDB.appleNanos(2025, 3, 11), fromMe: false)
        // A day where only I post: nobody to attribute it to.
        insert(f, 6, chat: 3, handle: 0, date: FixtureDB.appleNanos(2025, 3, 12), fromMe: true)
        let r = try reader(f).read()
        XCTAssertEqual(r.touchpoints.count, 3)
        XCTAssertTrue(r.touchpoints.allSatisfy { $0.isGroup && $0.handles.count == 1 && $0.externalID.hasPrefix("mac.msg:g:") })
        XCTAssertEqual(Set(r.touchpoints.compactMap(\.groupKey)).count, 1, "one chat key for all senders")
        let alice = try XCTUnwrap(r.touchpoints.first { $0.handles == ["+15551234567"] })
        XCTAssertEqual(alice.count, 2)
        XCTAssertEqual(alice.incomingCount, 2)
        XCTAssertEqual(alice.direction, .both)
        let carol = r.touchpoints.filter { $0.handles == ["+15559876543"] }.sorted { $0.day! < $1.day! }
        XCTAssertEqual(carol.map(\.direction), [.both, .incoming])
    }

    func testSplitCounts() throws {
        let f = makeChatDB()
        insert(f, 1, chat: 1, handle: 1, date: FixtureDB.appleNanos(2025, 3, 10, 9), fromMe: false)
        insert(f, 2, chat: 1, handle: 0, date: FixtureDB.appleNanos(2025, 3, 10, 10), fromMe: true)
        insert(f, 3, chat: 1, handle: 0, date: FixtureDB.appleNanos(2025, 3, 10, 11), fromMe: true)
        let tp = try XCTUnwrap(reader(f).read().touchpoints.first)
        XCTAssertEqual([tp.count, tp.incomingCount, tp.outgoingCount], [3, 1, 2])
        XCTAssertFalse(tp.isGroup)
    }

    func testIncrementalCursorReturnsCompleteDayTotals() throws {
        let f = makeChatDB()
        insert(f, 1, chat: 1, handle: 1, date: FixtureDB.appleNanos(2025, 3, 9), fromMe: false)
        insert(f, 2, chat: 1, handle: 1, date: FixtureDB.appleNanos(2025, 3, 10, 8), fromMe: false)
        let first = try reader(f).read()
        XCTAssertEqual(first.touchpoints.count, 2)
        XCTAssertEqual(first.cursor.lastRowID, 2)

        // Nothing new.
        let idle = try reader(f).read(after: first.cursor)
        XCTAssertTrue(idle.touchpoints.isEmpty)
        XCTAssertEqual(idle.cursor, first.cursor)

        // A new message on the 10th: the 10th is re-emitted with its full total, the 9th is not.
        insert(f, 3, chat: 1, handle: 0, date: FixtureDB.appleNanos(2025, 3, 10, 20), fromMe: true)
        let second = try reader(f).read(after: first.cursor)
        XCTAssertEqual(second.touchpoints.count, 1)
        let tp = try XCTUnwrap(second.touchpoints.first)
        XCTAssertEqual(tp.day, "2025-03-10")
        XCTAssertEqual(tp.count, 2)
        XCTAssertEqual(tp.direction, .both)
        XCTAssertEqual(tp.externalID, first.touchpoints.first { $0.day == "2025-03-10" }?.externalID)
        XCTAssertEqual(second.cursor.lastRowID, 3)
    }

    func testLookbackLimitsRows() throws {
        let f = makeChatDB()
        insert(f, 1, chat: 1, handle: 1, date: FixtureDB.appleNanos(2020, 1, 1), fromMe: false)
        insert(f, 2, chat: 1, handle: 1, date: Int64(FixtureDB.appleSeconds(2020, 1, 2)), fromMe: false)
        insert(f, 3, chat: 1, handle: 1, date: FixtureDB.appleNanos(2025, 6, 1), fromMe: false)
        let since = Date(timeIntervalSinceReferenceDate: FixtureDB.appleSeconds(2025, 1, 1))
        let r = try reader(f).read(since: since)
        XCTAssertEqual(r.touchpoints.map(\.day), ["2025-06-01"])
    }

    func testDeterministicIDsAcrossRunsAndCopies() throws {
        func build() -> FixtureDB {
            let f = makeChatDB()
            insert(f, 1, chat: 1, handle: 1, date: FixtureDB.appleNanos(2025, 3, 10), fromMe: false)
            insert(f, 2, chat: 3, handle: 3, date: FixtureDB.appleNanos(2025, 3, 10), fromMe: false)
            return f
        }
        let a = build(), b = build()
        let ra = try reader(a).read(), ra2 = try reader(a).read(), rb = try reader(b).read()
        XCTAssertEqual(ra.touchpoints.map(\.externalID), ra2.touchpoints.map(\.externalID))
        XCTAssertEqual(Set(ra.touchpoints.map(\.externalID)), Set(rb.touchpoints.map(\.externalID)))
        // Raw handles never appear inside IDs.
        XCTAssertFalse(ra.touchpoints.contains { $0.externalID.contains("555") })
    }

    func testOlderSchemaWithoutOptionalColumns() throws {
        let f = makeChatDB(includeOptionalColumns: false)
        f.exec("INSERT INTO message (ROWID, handle_id, date, is_from_me) VALUES (1, 1, \(Int64(FixtureDB.appleSeconds(2015, 5, 5))), 0);")
        f.exec("INSERT INTO chat_message_join VALUES (1, 1, 0);")
        let r = try reader(f).read()
        XCTAssertEqual(r.touchpoints.first?.day, "2015-05-05")
    }

    func testMissingRequiredColumnStopsImport() throws {
        let f = FixtureDB(name: "chat")
        f.exec("""
        CREATE TABLE handle (ROWID INTEGER PRIMARY KEY, id TEXT);
        CREATE TABLE message (ROWID INTEGER PRIMARY KEY, handle_id INTEGER, sent_at INTEGER, is_from_me INTEGER);
        """)
        XCTAssertThrowsError(try reader(f).read()) { e in
            guard case CompanionReadError.unsupportedSchema = e else { return XCTFail("\(e)") }
        }
    }

    func testImplausibleDatesStopImport() throws {
        let f = makeChatDB()
        // Dates in the wrong unit (milliseconds) read as far-future nonsense.
        for i in 1...5 { insert(f, i, chat: 1, handle: 1, date: Int64(FixtureDB.appleSeconds(2025, 1, i)) * 1000, fromMe: false) }
        XCTAssertThrowsError(try reader(f).read()) { e in
            guard case CompanionReadError.unsupportedSchema = e else { return XCTFail("\(e)") }
        }
    }

    func testMissingFileIsNotFound() {
        let r = MessagesReader(path: "/nonexistent/chat.db", copyBeforeReading: false)
        XCTAssertThrowsError(try r.read()) { e in
            guard case CompanionReadError.notFound = e else { return XCTFail("\(e)") }
        }
    }

    func testSnapshotCopyReadsWALAndLeavesSourceUntouched() throws {
        let f = makeChatDB()
        f.exec("PRAGMA journal_mode=WAL;")
        insert(f, 1, chat: 1, handle: 1, date: FixtureDB.appleNanos(2025, 3, 10), fromMe: false)
        let before = try FileManager.default.attributesOfItem(atPath: f.path)[.modificationDate] as? Date
        var r = reader(f)
        r.copyBeforeReading = true
        XCTAssertEqual(try r.read().touchpoints.count, 1)
        let after = try FileManager.default.attributesOfItem(atPath: f.path)[.modificationDate] as? Date
        XCTAssertEqual(before, after)
    }
}
