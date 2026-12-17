import Foundation
import SQLite3
import XCTest

/// Builds small SQLite fixtures in a temp folder.
final class FixtureDB {
    let path: String
    private var db: OpaquePointer?

    init(name: String = "fixture") {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("companion-tests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        path = dir.appendingPathComponent("\(name).db").path
        precondition(sqlite3_open(path, &db) == SQLITE_OK)
    }

    deinit {
        sqlite3_close(db)
        try? FileManager.default.removeItem(atPath: (path as NSString).deletingLastPathComponent)
    }

    func exec(_ sql: String) {
        var err: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &err) != SQLITE_OK {
            let msg = err.map { String(cString: $0) } ?? "?"
            sqlite3_free(err)
            XCTFail("SQL failed: \(msg)\n\(sql)")
        }
    }

    /// Apple-epoch seconds for a UTC date.
    static func appleSeconds(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 12, _ min: Int = 0) -> Double {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min))!.timeIntervalSinceReferenceDate
    }

    static func appleNanos(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 12, _ min: Int = 0) -> Int64 {
        Int64(appleSeconds(y, m, d, h, min)) * 1_000_000_000
    }
}

extension TimeZone {
    static let utc = TimeZone(identifier: "UTC")!
}

/// A fixed "now" well after all fixture dates.
let fixtureNow = Date(timeIntervalSinceReferenceDate: FixtureDB.appleSeconds(2026, 1, 1))
