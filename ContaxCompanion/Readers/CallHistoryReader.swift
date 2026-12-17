import Foundation

/// Reads `CallHistory.storedata` (phone, FaceTime audio/video; iPhone calls appear here when
/// "Calls from iPhone" / iCloud call history is on). One touchpoint per call record.
///
/// Only `ZCALLRECORD.Z_PK, ZADDRESS, ZDATE, ZDURATION, ZORIGINATED, ZANSWERED, ZCALLTYPE, ZUNIQUE_ID` are read.
struct CallHistoryReader {
    static var defaultPath: String { NSHomeDirectory() + "/Library/Application Support/CallHistoryDB/CallHistory.storedata" }

    /// `ZCALLTYPE` values.
    enum CallType: Int64 { case phone = 1, faceTimeVideo = 8, faceTimeAudio = 16 }

    var path: String = CallHistoryReader.defaultPath
    var copyBeforeReading = true
    var now: Date = .now

    func read(after cursor: ReaderCursor = .init(), since: Date? = nil) throws -> ReaderResult {
        let db = try SQLiteSnapshot(path: path, copy: copyBeforeReading)
        guard db.tableExists("ZCALLRECORD") else { throw CompanionReadError.unsupportedSchema("ZCALLRECORD missing") }
        let cols = db.columns(of: "ZCALLRECORD")
        try PlausibilityCheck.require(["Z_PK", "ZADDRESS", "ZDATE"], in: cols, table: "ZCALLRECORD")
        func col(_ name: String, _ fallback: String) -> String { cols.contains(name) ? name : fallback }

        var rawNew: Int64 = 0
        try db.query("SELECT COUNT(*) FROM ZCALLRECORD WHERE Z_PK > ?", [.int(cursor.lastRowID)]) { rawNew = $0.int(0) }

        let sql = """
            SELECT Z_PK, ZADDRESS, ZDATE, \(col("ZDURATION", "0")), \(col("ZORIGINATED", "0")),
                   \(col("ZANSWERED", "1")), \(col("ZCALLTYPE", "1")), \(col("ZUNIQUE_ID", "NULL"))
            FROM ZCALLRECORD WHERE Z_PK > ? AND ZDATE >= ? ORDER BY Z_PK
            """
        let cutoff = since?.timeIntervalSinceReferenceDate ?? -.greatestFiniteMagnitude
        var out: [CompanionTouchpoint] = []
        var maxRow = cursor.lastRowID
        var check = PlausibilityCheck(now: now)
        var rows = 0
        try db.query(sql, [.int(cursor.lastRowID), .double(cutoff)]) { r in
            maxRow = max(maxRow, r.int(0))
            let date = Date(timeIntervalSinceReferenceDate: r.double(2))
            guard check.accept(date) else { return }
            rows += 1
            guard let raw = r.string(1), let handle = CompanionIDs.normalizeHandle(raw) else { return }
            let originated = r.int(4) != 0
            let type = CallType(rawValue: r.int(6)) ?? .phone
            let duration = max(0, Int(r.double(3).rounded()))
            // ZANSWERED describes incoming calls only (it's 0 on every outgoing call); an outgoing call
            // connected when it has a duration.
            let answered = originated ? duration > 0 : (r.int(5) != 0 || duration > 0)
            let uid = r.string(7).flatMap { $0.isEmpty ? nil : $0 }
                // Fallback is still deterministic: same number, same second.
                ?? "h\(CompanionIDs.token(handle))-\(Int64(r.double(2)))"
            out.append(CompanionTouchpoint(
                handles: [handle], date: date,
                channel: type == .faceTimeVideo ? .video : .call,
                direction: originated ? .outgoing : .incoming,
                count: 1, durationSeconds: answered ? duration : 0,
                answered: answered, source: .calls,
                externalID: "mac.call:\(uid)"))
        }
        try check.validate("Calls")
        if cursor.lastRowID == 0 && since == nil {
            try PlausibilityCheck.requireRows(rows, rawRowCount: rawNew, isFirstRead: true, what: "Calls")
        }
        try db.query("SELECT MAX(Z_PK) FROM ZCALLRECORD") { r in if !r.isNull(0) { maxRow = max(maxRow, r.int(0)) } }
        return ReaderResult(touchpoints: out, cursor: ReaderCursor(lastRowID: maxRow), rowsRead: rows)
    }
}
