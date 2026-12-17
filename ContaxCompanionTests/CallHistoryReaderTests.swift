import XCTest

final class CallHistoryReaderTests: XCTestCase {
    func makeCallDB() -> FixtureDB {
        let f = FixtureDB(name: "CallHistory")
        f.exec("""
        CREATE TABLE ZCALLRECORD (Z_PK INTEGER PRIMARY KEY, Z_ENT INTEGER, ZADDRESS TEXT, ZDATE TIMESTAMP, ZDURATION FLOAT,
            ZORIGINATED INTEGER, ZANSWERED INTEGER, ZCALLTYPE INTEGER, ZUNIQUE_ID VARCHAR, ZNAME VARCHAR, ZSERVICE_PROVIDER VARCHAR);
        """)
        return f
    }

    func add(_ f: FixtureDB, _ pk: Int, address: String, date: Double, duration: Double, originated: Bool, answered: Bool, type: Int, uid: String?) {
        f.exec("""
        INSERT INTO ZCALLRECORD VALUES (\(pk), 2, '\(address)', \(date), \(duration), \(originated ? 1 : 0), \(answered ? 1 : 0), \(type),
            \(uid.map { "'\($0)'" } ?? "NULL"), 'Someone', 'com.apple.Telephony');
        """)
    }

    func reader(_ f: FixtureDB) -> CallHistoryReader { CallHistoryReader(path: f.path, copyBeforeReading: false, now: fixtureNow) }

    func testMissedOutgoingAndFaceTimeVideo() throws {
        let f = makeCallDB()
        let d = FixtureDB.appleSeconds(2025, 4, 1)
        add(f, 1, address: "+15551234567", date: d, duration: 0, originated: false, answered: false, type: 1, uid: "A-1")   // missed
        // Real call history stores ZANSWERED = 0 on outgoing calls; a duration means it connected.
        add(f, 2, address: "+15551234567", date: d + 60, duration: 312.4, originated: true, answered: false, type: 1, uid: "A-2")
        add(f, 3, address: "friend@example.com", date: d + 120, duration: 90, originated: false, answered: true, type: 8, uid: "A-3")
        add(f, 4, address: "friend@example.com", date: d + 180, duration: 45, originated: true, answered: true, type: 16, uid: "A-4")
        let r = try reader(f).read()
        XCTAssertEqual(r.touchpoints.count, 4)
        let missed = r.touchpoints[0]
        XCTAssertFalse(missed.answered)
        XCTAssertEqual(missed.direction, .incoming)
        XCTAssertEqual(missed.durationSeconds, 0)
        XCTAssertEqual(missed.channel, .call)

        let outgoing = r.touchpoints[1]
        XCTAssertEqual(outgoing.direction, .outgoing)
        XCTAssertEqual(outgoing.durationSeconds, 312)
        XCTAssertTrue(outgoing.answered)

        XCTAssertEqual(r.touchpoints[2].channel, .video)
        XCTAssertEqual(r.touchpoints[2].handles, ["friend@example.com"])
        XCTAssertEqual(r.touchpoints[3].channel, .call, "FaceTime audio is a call")
        XCTAssertEqual(r.touchpoints.map(\.externalID), ["mac.call:A-1", "mac.call:A-2", "mac.call:A-3", "mac.call:A-4"])
        XCTAssertTrue(r.touchpoints.allSatisfy { $0.source == .calls && $0.count == 1 })
    }

    func testOutgoingWithoutDurationIsUnanswered() throws {
        let f = makeCallDB()
        add(f, 1, address: "+15551234567", date: FixtureDB.appleSeconds(2025, 4, 1), duration: 0, originated: true, answered: false, type: 1, uid: "N1")
        XCTAssertEqual(try reader(f).read().touchpoints.first?.answered, false)
    }

    func testIncrementalCursor() throws {
        let f = makeCallDB()
        add(f, 1, address: "+15551234567", date: FixtureDB.appleSeconds(2025, 4, 1), duration: 10, originated: true, answered: true, type: 1, uid: "U1")
        let first = try reader(f).read()
        XCTAssertEqual(first.cursor.lastRowID, 1)
        XCTAssertTrue(try reader(f).read(after: first.cursor).touchpoints.isEmpty)
        add(f, 2, address: "+15551234567", date: FixtureDB.appleSeconds(2025, 4, 2), duration: 10, originated: true, answered: true, type: 1, uid: "U2")
        let second = try reader(f).read(after: first.cursor)
        XCTAssertEqual(second.touchpoints.map(\.externalID), ["mac.call:U2"])
        XCTAssertEqual(second.cursor.lastRowID, 2)
    }

    func testDeterministicFallbackIDWithoutUniqueID() throws {
        let a = makeCallDB(), b = makeCallDB()
        for f in [a, b] {
            add(f, 1, address: "+1 555 123 4567", date: FixtureDB.appleSeconds(2025, 4, 1), duration: 10, originated: true, answered: true, type: 1, uid: nil)
        }
        let ida = try reader(a).read().touchpoints.first?.externalID
        XCTAssertNotNil(ida)
        XCTAssertEqual(ida, try reader(b).read().touchpoints.first?.externalID)
        XCTAssertFalse(ida!.contains("555"))
    }

    func testLookback() throws {
        let f = makeCallDB()
        add(f, 1, address: "+15551234567", date: FixtureDB.appleSeconds(2019, 4, 1), duration: 10, originated: true, answered: true, type: 1, uid: "old")
        add(f, 2, address: "+15551234567", date: FixtureDB.appleSeconds(2025, 4, 1), duration: 10, originated: true, answered: true, type: 1, uid: "new")
        let r = try reader(f).read(since: Date(timeIntervalSinceReferenceDate: FixtureDB.appleSeconds(2024, 1, 1)))
        XCTAssertEqual(r.touchpoints.map(\.externalID), ["mac.call:new"])
    }

    func testMissingColumnStopsImport() {
        let f = FixtureDB(name: "CallHistory")
        f.exec("CREATE TABLE ZCALLRECORD (Z_PK INTEGER PRIMARY KEY, ZDATE TIMESTAMP, ZDURATION FLOAT);")
        XCTAssertThrowsError(try reader(f).read()) { e in
            guard case CompanionReadError.unsupportedSchema = e else { return XCTFail("\(e)") }
        }
    }

    func testImplausibleDatesStopImport() {
        let f = makeCallDB()
        // Unix-epoch seconds stored where Apple-epoch was expected → dates in 2057.
        for i in 1...3 {
            add(f, i, address: "+15551234567", date: Date().timeIntervalSince1970 + 1e9, duration: 1, originated: true, answered: true, type: 1, uid: "X\(i)")
        }
        XCTAssertThrowsError(try reader(f).read()) { e in
            guard case CompanionReadError.unsupportedSchema = e else { return XCTFail("\(e)") }
        }
    }
}
