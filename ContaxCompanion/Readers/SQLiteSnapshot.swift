import Foundation
import SQLite3

/// Errors from opening or querying a local database.
enum CompanionReadError: Error, Equatable, LocalizedError {
    /// The file isn't there (app not installed / never used on this Mac).
    case notFound(String)
    /// The file exists but macOS refused to open it: Full Disk Access hasn't been granted.
    case permissionDenied(String)
    /// The file opened but didn't look like the schema we know.
    case unsupportedSchema(String)
    case sqlite(String)

    var errorDescription: String? {
        switch self {
        case .notFound: "Not found on this Mac"
        case .permissionDenied: "Needs Full Disk Access"
        case .unsupportedSchema(let s): "Unsupported database format (\(s))"
        case .sqlite(let s): "Couldn't read the database (\(s))"
        }
    }
}

/// A read-only view of someone else's SQLite database.
///
/// Strictly read-only toward the source: the original file (and its `-wal`/`-shm`) is only ever copied, or opened
/// with `SQLITE_OPEN_READONLY` and `mode=ro&immutable=1` (no locks, no journal, no WAL replay into it).
/// Only the private copy in our temporary folder is opened writable, and that folder is always removed.
///
/// The original file is never opened for writing. By default the database and its `-wal`/`-shm` files are
/// cloned into a private temporary folder (an APFS clone, so it's instant and takes no extra space) and the
/// copy is opened, so recent messages still in the write-ahead log are visible and nothing in the source
/// folder is touched. If cloning fails, the original is opened with `mode=ro&immutable=1`.
final class SQLiteSnapshot {
    private(set) var db: OpaquePointer?
    private var tempDir: URL?

    init(path: String, copy: Bool = true) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: path) else { throw CompanionReadError.notFound(path) }
        guard fm.isReadableFile(atPath: path), let probe = FileHandle(forReadingAtPath: path) else {
            throw CompanionReadError.permissionDenied(path)
        }
        try? probe.close()

        if copy, let snapshot = Self.clone(path) {
            tempDir = snapshot.deletingLastPathComponent()
            // Our private copy: open read-write so SQLite can replay the copied WAL.
            if sqlite3_open_v2(snapshot.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK { return }
            sqlite3_close(db); db = nil
        }
        var uri = URLComponents()
        uri.scheme = "file"
        uri.path = path
        uri.queryItems = [URLQueryItem(name: "mode", value: "ro"), URLQueryItem(name: "immutable", value: "1")]
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX
        guard let s = uri.string, sqlite3_open_v2(s, &db, flags, nil) == SQLITE_OK else {
            let msg = db.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            sqlite3_close(db); db = nil
            // Never leave a private copy behind, even when throwing.
            if let tempDir { try? FileManager.default.removeItem(at: tempDir); self.tempDir = nil }
            if msg.contains("authorization") || msg.contains("permission") { throw CompanionReadError.permissionDenied(path) }
            throw CompanionReadError.sqlite(msg)
        }
    }

    deinit {
        sqlite3_close(db)
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
    }

    static let tempPrefix = "contax-companion-"

    private static func clone(_ path: String) -> URL? {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("\(tempPrefix)\(UUID().uuidString)", isDirectory: true)
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let src = URL(fileURLWithPath: path)
            let dst = dir.appendingPathComponent(src.lastPathComponent)
            try fm.copyItem(at: src, to: dst)
            for suffix in ["-wal", "-shm"] where fm.fileExists(atPath: path + suffix) {
                try? fm.copyItem(atPath: path + suffix, toPath: dst.path + suffix)
            }
            return dst
        } catch {
            try? fm.removeItem(at: dir)
            return nil
        }
    }

    // MARK: Schema

    func tableExists(_ name: String) -> Bool {
        var found = false
        try? query("SELECT 1 FROM sqlite_master WHERE type='table' AND name = ?", [.text(name)]) { _ in found = true }
        return found
    }

    func tableNames() -> [String] {
        var out: [String] = []
        try? query("SELECT name FROM sqlite_master WHERE type='table'") { out.append($0.string(0) ?? "") }
        return out
    }

    /// Uppercased column names, from `PRAGMA table_info`.
    func columns(of table: String) -> Set<String> {
        var out = Set<String>()
        let safe = table.filter { $0.isLetter || $0.isNumber || $0 == "_" }
        try? query("PRAGMA table_info(\(safe))") { if let n = $0.string(1) { out.insert(n.uppercased()) } }
        return out
    }

    // MARK: Query

    enum Bind { case int(Int64), double(Double), text(String) }

    struct Row {
        let stmt: OpaquePointer
        func isNull(_ i: Int32) -> Bool { sqlite3_column_type(stmt, i) == SQLITE_NULL }
        func int(_ i: Int32) -> Int64 { sqlite3_column_int64(stmt, i) }
        func double(_ i: Int32) -> Double { sqlite3_column_double(stmt, i) }
        func string(_ i: Int32) -> String? {
            guard !isNull(i), let c = sqlite3_column_text(stmt, i) else { return nil }
            return String(cString: c)
        }
        func data(_ i: Int32) -> Data? {
            guard !isNull(i), let p = sqlite3_column_blob(stmt, i) else { return nil }
            return Data(bytes: p, count: Int(sqlite3_column_bytes(stmt, i)))
        }
    }

    func query(_ sql: String, _ binds: [Bind] = [], _ each: (Row) throws -> Void) throws {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw CompanionReadError.sqlite(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        for (i, b) in binds.enumerated() {
            let idx = Int32(i + 1)
            switch b {
            case .int(let v): sqlite3_bind_int64(stmt, idx, v)
            case .double(let v): sqlite3_bind_double(stmt, idx, v)
            case .text(let v): sqlite3_bind_text(stmt, idx, v, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            }
        }
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW { try each(Row(stmt: stmt)); continue }
            if rc == SQLITE_DONE { break }
            throw CompanionReadError.sqlite(String(cString: sqlite3_errmsg(db)))
        }
    }
}

/// Apple's reference date (2001-01-01 UTC) helpers.
enum AppleEpoch {
    /// `message.date` is seconds on old macOS and nanoseconds since High Sierra. Anything above 1e11
    /// can't be seconds (that would be the year 5170), so it's nanoseconds.
    static func date(fromMessagesValue v: Double) -> Date {
        let seconds = abs(v) > 1e11 ? v / 1_000_000_000 : v
        return Date(timeIntervalSinceReferenceDate: seconds)
    }

    /// Converts a cutoff date into the raw `message.date` scale the database uses.
    static func messagesValue(for date: Date, nanoseconds: Bool) -> Double {
        let s = date.timeIntervalSinceReferenceDate
        return nanoseconds ? s * 1_000_000_000 : s
    }
}
