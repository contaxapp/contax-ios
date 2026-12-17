import CryptoKit
import XCTest

/// Every reader is strictly read-only toward the source databases: files (and their -wal/-shm siblings) keep
/// their bytes and modification dates, nothing new appears next to them, and private copies are always removed.
final class ReadOnlyTests: XCTestCase {
    struct FolderState: Equatable {
        var files: [String: String]   // name → SHA-256
        var mtimes: [String: Date]
    }

    func state(of dir: String) throws -> FolderState {
        let fm = FileManager.default
        var s = FolderState(files: [:], mtimes: [:])
        for name in try fm.contentsOfDirectory(atPath: dir) {
            let path = dir + "/" + name
            let data = try Data(contentsOf: URL(fileURLWithPath: path))
            s.files[name] = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            s.mtimes[name] = try fm.attributesOfItem(atPath: path)[.modificationDate] as? Date
        }
        return s
    }

    func tempCopies() -> Set<String> {
        let tmp = FileManager.default.temporaryDirectory.path
        return Set(((try? FileManager.default.contentsOfDirectory(atPath: tmp)) ?? []).filter { $0.hasPrefix(SQLiteSnapshot.tempPrefix) })
    }

    /// Fixture databases in WAL mode, connection left open (like Messages / WhatsApp running), so -wal/-shm exist.
    func makeSources() -> (chat: FixtureDB, whatsapp: FixtureDB, calls: FixtureDB) {
        let chat = MessageContentReaderTests().makeChatDB()
        chat.exec("PRAGMA journal_mode=WAL;")
        chat.exec("""
        INSERT INTO message (ROWID, guid, text, handle_id, date, is_from_me) VALUES (1, 'G1', 'hello there friend', 1, \(FixtureDB.appleNanos(2025, 12, 10)), 0);
        INSERT INTO chat_message_join VALUES (1, 1);
        """)
        let wa = WhatsAppReaderTests().makeStore(withCalls: true)
        wa.exec("PRAGMA journal_mode=WAL;")
        wa.exec("INSERT INTO ZWAMESSAGE VALUES (1, 1, NULL, 0, \(FixtureDB.appleSeconds(2025, 12, 10)), 0, NULL, 'hi from whatsapp');")
        let calls = CallHistoryReaderTests().makeCallDB()
        calls.exec("PRAGMA journal_mode=WAL;")
        calls.exec("INSERT INTO ZCALLRECORD VALUES (1, 2, '+15551234567', \(FixtureDB.appleSeconds(2025, 12, 10)), 60, 1, 1, 1, 'U1', 'Someone', 'x');")
        return (chat, wa, calls)
    }

    func testEveryReaderLeavesSourcesUntouchedAndCleansUp() throws {
        let src = makeSources()
        let dirs = [src.chat, src.whatsapp, src.calls].map { ($0.path as NSString).deletingLastPathComponent }
        for d in dirs { XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: d).contains { $0.hasSuffix("-wal") }, "fixture has a WAL") }
        let before = try dirs.map(state(of:))
        let copiesBefore = tempCopies()
        let since = Date(timeIntervalSinceReferenceDate: FixtureDB.appleSeconds(2025, 1, 1))

        for copy in [true, false] {
            _ = try MessagesReader(path: src.chat.path, timeZone: .utc, copyBeforeReading: copy, now: fixtureNow).read()
            _ = try MessagesContentReader(path: src.chat.path, copyBeforeReading: copy, now: fixtureNow).read(after: 0, since: since, includeGroups: true)
            _ = try MessagesContentReader(path: src.chat.path, copyBeforeReading: copy, now: fixtureNow).estimate(since: since)
            _ = try WhatsAppReader(path: src.whatsapp.path, timeZone: .utc, copyBeforeReading: copy, now: fixtureNow).read()
            _ = try WhatsAppContentReader(path: src.whatsapp.path, copyBeforeReading: copy, now: fixtureNow).read(after: 0, since: since, includeGroups: true)
            _ = try WhatsAppContentReader(path: src.whatsapp.path, copyBeforeReading: copy, now: fixtureNow).estimate(since: since)
            _ = try CallHistoryReader(path: src.calls.path, copyBeforeReading: copy, now: fixtureNow).read()
            // A reader that throws (wrong schema) still removes its private copy.
            XCTAssertThrowsError(try CallHistoryReader(path: src.chat.path, copyBeforeReading: copy, now: fixtureNow).read())
            XCTAssertThrowsError(try MessagesContentReader(path: src.calls.path, copyBeforeReading: copy, now: fixtureNow).read(after: 0, since: since, includeGroups: false))
        }

        XCTAssertEqual(try dirs.map(state(of:)), before, "bytes, dates and file lists of the sources are unchanged")
        XCTAssertEqual(tempCopies(), copiesBefore, "no private copies left behind")
    }

    func testOriginalIsOpenedImmutableReadOnly() throws {
        let src = makeSources()
        let db = try SQLiteSnapshot(path: src.chat.path, copy: false)
        // A read-only, immutable connection refuses writes.
        XCTAssertThrowsError(try db.query("CREATE TABLE contax_probe (x INTEGER)") { _ in })
        XCTAssertThrowsError(try db.query("UPDATE message SET text = 'x'") { _ in })
    }
}
