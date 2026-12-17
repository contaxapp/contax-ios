import XCTest

final class WhatsAppReaderTests: XCTestCase {
    /// Session 1 = Alice 1:1, 2 = a group (members Alice, Dan), 3 = a privacy-ID (@lid) contact, 4 = status broadcast.
    func makeStore(withCalls: Bool = false) -> FixtureDB {
        let f = FixtureDB(name: "ChatStorage")
        f.exec("""
        CREATE TABLE ZWACHATSESSION (Z_PK INTEGER PRIMARY KEY, ZCONTACTJID VARCHAR, ZPARTNERNAME VARCHAR, ZSESSIONTYPE INTEGER, ZLASTMESSAGETEXT VARCHAR);
        CREATE TABLE ZWAGROUPMEMBER (Z_PK INTEGER PRIMARY KEY, ZCHATSESSION INTEGER, ZMEMBERJID VARCHAR, ZCONTACTNAME VARCHAR);
        CREATE TABLE ZWAMESSAGE (Z_PK INTEGER PRIMARY KEY, ZCHATSESSION INTEGER, ZGROUPMEMBER INTEGER, ZISFROMME INTEGER,
            ZMESSAGEDATE TIMESTAMP, ZMESSAGETYPE INTEGER, ZFROMJID VARCHAR, ZTEXT VARCHAR);
        INSERT INTO ZWACHATSESSION VALUES (1, '15551234567@s.whatsapp.net', 'Alice', 0, 'secret'),
                                          (2, '120363000000000000@g.us', 'Book club', 1, 'secret'),
                                          (3, '987654321012345@lid', 'Erin Example', 0, 'secret'),
                                          (4, 'status@broadcast', NULL, 0, NULL),
                                          (5, '987654321012345@lid.status', 'Erin Example', 3, NULL),
                                          (6, '987654321012346@status', 'Gus', 3, NULL);
        INSERT INTO ZWAGROUPMEMBER VALUES (1, 2, '15551234567@s.whatsapp.net', 'Alice'), (2, 2, '447700900123@s.whatsapp.net', 'Dan'), (3, 2, '111222333444555@lid', 'Fay Example');
        """)
        if withCalls {
            f.exec("""
            CREATE TABLE ZWACDCALLEVENT (Z_PK INTEGER PRIMARY KEY, ZDATE TIMESTAMP, ZDURATION FLOAT, ZOUTGOING INTEGER, ZVIDEO INTEGER, ZCALLIDSTRING VARCHAR);
            CREATE TABLE ZWACDCALLEVENTPARTICIPANT (Z_PK INTEGER PRIMARY KEY, ZCALLEVENT INTEGER, ZJIDSTRING VARCHAR);
            """)
        }
        return f
    }

    func msg(_ f: FixtureDB, _ pk: Int, session: Int, member: Int? = nil, fromMe: Bool, date: Double, type: Int = 0) {
        f.exec("""
        INSERT INTO ZWAMESSAGE VALUES (\(pk), \(session), \(member.map(String.init) ?? "NULL"), \(fromMe ? 1 : 0), \(date), \(type), NULL, 'SECRET');
        """)
    }

    func reader(_ f: FixtureDB) -> WhatsAppReader {
        WhatsAppReader(path: f.path, timeZone: .utc, copyBeforeReading: false, now: fixtureNow)
    }

    func testJIDMapping() {
        XCTAssertEqual(WhatsAppReader.phoneHandle(fromJID: "15551234567@s.whatsapp.net"), "+15551234567")
        XCTAssertEqual(WhatsAppReader.phoneHandle(fromJID: "15551234567:12@s.whatsapp.net"), "+15551234567")
        XCTAssertNil(WhatsAppReader.phoneHandle(fromJID: "120363000000000000@g.us"))
        XCTAssertNil(WhatsAppReader.phoneHandle(fromJID: "987654321012345@lid"))
        XCTAssertNil(WhatsAppReader.phoneHandle(fromJID: "status@broadcast"))
        XCTAssertTrue(WhatsAppReader.isBroadcastJID("123@lid.status"))
        XCTAssertTrue(WhatsAppReader.isBroadcastJID("status@broadcast"))
        XCTAssertFalse(WhatsAppReader.isBroadcastJID("123@lid"))
        XCTAssertTrue(WhatsAppReader.isGroupJID("1203@g.us"))
    }

    func testOneToOneDaysAndDirection() throws {
        let f = makeStore()
        let d = FixtureDB.appleSeconds(2025, 5, 1, 9)
        msg(f, 1, session: 1, fromMe: false, date: d)
        msg(f, 2, session: 1, fromMe: true, date: d + 60)
        msg(f, 3, session: 1, fromMe: false, date: d + 120, type: 6)      // system event: skipped
        msg(f, 4, session: 1, fromMe: true, date: FixtureDB.appleSeconds(2025, 5, 2))
        msg(f, 5, session: 4, fromMe: false, date: d)                     // status update: skipped
        msg(f, 6, session: 5, fromMe: false, date: d)                     // status update (privacy ID): skipped
        msg(f, 7, session: 6, fromMe: false, date: d)                     // status update: skipped
        let r = try reader(f).read()
        XCTAssertEqual(r.touchpoints.count, 2)
        XCTAssertEqual(r.touchpoints[0].day, "2025-05-01")
        XCTAssertEqual(r.touchpoints[0].count, 2)
        XCTAssertEqual(r.touchpoints[0].direction, .both)
        XCTAssertEqual(r.touchpoints[0].handles, ["+15551234567"])
        XCTAssertEqual(r.touchpoints[1].direction, .outgoing)
        XCTAssertTrue(r.touchpoints.allSatisfy { $0.source == .whatsapp && $0.channel == .message })
    }

    func testGroupUsesSendersOfTheDay() throws {
        let f = makeStore()
        let d = FixtureDB.appleSeconds(2025, 5, 1, 9)
        msg(f, 1, session: 2, member: 2, fromMe: false, date: d)
        msg(f, 2, session: 2, fromMe: true, date: d + 10)
        // A day where only I posted: no one else to attribute it to.
        msg(f, 3, session: 2, fromMe: true, date: FixtureDB.appleSeconds(2025, 5, 3))
        let r = try reader(f).read()
        XCTAssertEqual(r.touchpoints.count, 1)
        XCTAssertTrue(r.touchpoints[0].isGroup)
        XCTAssertEqual(r.touchpoints[0].handles, ["+447700900123"])
        XCTAssertEqual(r.touchpoints[0].direction, .both)
    }

    func testGroupPrivacyIDMemberFallsBackToName() throws {
        let f = makeStore()
        msg(f, 1, session: 2, member: 3, fromMe: false, date: FixtureDB.appleSeconds(2025, 5, 1))
        let tp = try XCTUnwrap(reader(f).read().touchpoints.first)
        XCTAssertTrue(tp.isGroup)
        XCTAssertEqual(tp.handles, [])
        XCTAssertEqual(tp.names, ["Fay Example"])
    }

    func testPrivacyIDChatFallsBackToName() throws {
        let f = makeStore()
        msg(f, 1, session: 3, fromMe: false, date: FixtureDB.appleSeconds(2025, 5, 1))
        let tp = try XCTUnwrap(reader(f).read().touchpoints.first)
        XCTAssertEqual(tp.handles, [])
        XCTAssertEqual(tp.names, ["Erin Example"])
    }

    func testIncrementalAndDeterministic() throws {
        let f = makeStore()
        msg(f, 1, session: 1, fromMe: false, date: FixtureDB.appleSeconds(2025, 5, 1, 9))
        let first = try reader(f).read()
        msg(f, 2, session: 1, fromMe: true, date: FixtureDB.appleSeconds(2025, 5, 1, 21))
        let second = try reader(f).read(after: first.cursor)
        XCTAssertEqual(second.touchpoints.count, 1)
        XCTAssertEqual(second.touchpoints[0].count, 2)
        XCTAssertEqual(second.touchpoints[0].externalID, first.touchpoints[0].externalID)
        XCTAssertTrue(try reader(f).read(after: second.cursor).touchpoints.isEmpty)
    }

    func testCallsWhenTablePresent() throws {
        let f = makeStore(withCalls: true)
        f.exec("""
        INSERT INTO ZWACDCALLEVENT VALUES (1, \(FixtureDB.appleSeconds(2025, 5, 1)), 125, 1, 0, 'CALL-1'), (2, \(FixtureDB.appleSeconds(2025, 5, 2)), 0, 0, 1, 'CALL-2');
        INSERT INTO ZWACDCALLEVENTPARTICIPANT VALUES (1, 1, '15551234567@s.whatsapp.net'), (2, 2, '447700900123@s.whatsapp.net');
        """)
        let r = try reader(f).read()
        let calls = r.touchpoints.filter { $0.channel != .message }
        XCTAssertEqual(calls.count, 2)
        XCTAssertEqual(calls[0].direction, .outgoing)
        XCTAssertEqual(calls[0].durationSeconds, 125)
        XCTAssertEqual(calls[0].externalID, "mac.wacall:CALL-1")
        XCTAssertEqual(calls[1].channel, .video)
        XCTAssertFalse(calls[1].answered)
        XCTAssertEqual(r.cursor.lastSecondaryRowID, 2)
        XCTAssertTrue(try reader(f).read(after: r.cursor).touchpoints.isEmpty)
    }

    func testNoCallTableIsFine() throws {
        let f = makeStore()
        msg(f, 1, session: 1, fromMe: false, date: FixtureDB.appleSeconds(2025, 5, 1))
        XCTAssertEqual(try reader(f).read().touchpoints.count, 1)
    }

    func testMissingColumnStopsImport() {
        let f = FixtureDB(name: "ChatStorage")
        f.exec("""
        CREATE TABLE ZWACHATSESSION (Z_PK INTEGER PRIMARY KEY, ZCONTACTJID VARCHAR);
        CREATE TABLE ZWAMESSAGE (Z_PK INTEGER PRIMARY KEY, ZCHATSESSION INTEGER, ZISFROMME INTEGER, ZSENTDATE TIMESTAMP);
        """)
        XCTAssertThrowsError(try reader(f).read()) { e in
            guard case CompanionReadError.unsupportedSchema(let detail) = e else { return XCTFail("\(e)") }
            XCTAssertTrue(detail.contains("ZMESSAGEDATE"))
        }
    }

    func testImplausibleDatesStopImport() {
        let f = makeStore()
        // Unix-epoch values stored where Apple-epoch was expected → 31 years in the future.
        for i in 1...4 { msg(f, i, session: 1, fromMe: false, date: Date().timeIntervalSince1970 + Double(i)) }
        XCTAssertThrowsError(try reader(f).read()) { e in
            guard case CompanionReadError.unsupportedSchema = e else { return XCTFail("\(e)") }
        }
    }

    func testManyRowsButNoneReadableStopsImport() {
        let f = makeStore()
        for i in 1...60 { msg(f, i, session: 1, fromMe: false, date: FixtureDB.appleSeconds(2025, 5, 1), type: 6) }
        XCTAssertThrowsError(try reader(f).read()) { e in
            guard case CompanionReadError.unsupportedSchema = e else { return XCTFail("\(e)") }
        }
    }
}
