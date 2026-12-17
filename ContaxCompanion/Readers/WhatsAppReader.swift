import Foundation

/// Reads WhatsApp for Mac's local store (`ChatStorage.sqlite` in a `group.net.whatsapp…` container)
/// into per-person, per-day message counts, plus calls when a call-event table is present.
///
/// Read: `ZWAMESSAGE.Z_PK, ZMESSAGEDATE, ZISFROMME, ZCHATSESSION, ZMESSAGETYPE, ZGROUPMEMBER, ZFROMJID`,
/// `ZWACHATSESSION.Z_PK, ZCONTACTJID, ZSESSIONTYPE, ZPARTNERNAME` (name only for chats with no phone number),
/// `ZWAGROUPMEMBER.Z_PK, ZMEMBERJID, ZCONTACTNAME` (name only for members with no phone number), and call events' date, duration, direction, video flag and participant JIDs.
/// `ZTEXT`, media and every other column are never selected.
///
/// WhatsApp for Mac only holds messages from around the time it was linked to the phone onward.
struct WhatsAppReader {
    /// `ZMESSAGETYPE` values that are system events, not conversation (group changes, security notices).
    static let systemMessageTypes: Set<Int64> = [6, 10]

    /// Finds the store in any `group.net.whatsapp*` container.
    static func locateStore(home: String = NSHomeDirectory()) -> String? {
        let fm = FileManager.default
        let base = home + "/Library/Group Containers"
        let preferred = base + "/group.net.whatsapp.WhatsApp.shared/ChatStorage.sqlite"
        if fm.fileExists(atPath: preferred) { return preferred }
        guard let entries = try? fm.contentsOfDirectory(atPath: base) else { return nil }
        for e in entries.sorted() where e.hasPrefix("group.net.whatsapp") {
            for candidate in ["\(base)/\(e)/ChatStorage.sqlite", "\(base)/\(e)/Message/ChatStorage.sqlite"]
            where fm.fileExists(atPath: candidate) { return candidate }
        }
        return nil
    }

    /// `15551234567@s.whatsapp.net` → `+15551234567`. Groups, broadcasts and privacy IDs (`@lid`) → nil.
    static func phoneHandle(fromJID jid: String?) -> String? {
        guard let jid = jid?.lowercased(), let at = jid.firstIndex(of: "@") else { return nil }
        let domain = jid[jid.index(after: at)...]
        guard domain == "s.whatsapp.net" || domain == "c.us" else { return nil }
        let user = jid[..<at].split(separator: ":").first.map(String.init) ?? ""   // strip device suffix "123:4@"
        let digits = user.filter(\.isNumber)
        guard digits.count >= 6, digits.count == user.count else { return nil }
        return "+" + digits
    }

    static func isGroupJID(_ jid: String?) -> Bool { jid?.lowercased().hasSuffix("@g.us") ?? false }
    /// Status updates, broadcast lists and channels: not conversations.
    static func isBroadcastJID(_ jid: String?) -> Bool {
        guard let j = jid?.lowercased() else { return false }
        return j.hasSuffix("@broadcast") || j.hasSuffix("status") || j.hasSuffix("@newsletter")
    }
    /// `ZSESSIONTYPE` 3 is status updates.
    static let statusSessionType: Int64 = 3

    var path: String
    var timeZone: TimeZone = .current
    var copyBeforeReading = true
    var now: Date = .now

    func read(after cursor: ReaderCursor = .init(), since: Date? = nil) throws -> ReaderResult {
        let db = try SQLiteSnapshot(path: path, copy: copyBeforeReading)
        guard db.tableExists("ZWAMESSAGE"), db.tableExists("ZWACHATSESSION") else {
            throw CompanionReadError.unsupportedSchema("ZWAMESSAGE/ZWACHATSESSION missing")
        }
        let mcols = db.columns(of: "ZWAMESSAGE")
        try PlausibilityCheck.require(["Z_PK", "ZMESSAGEDATE", "ZISFROMME", "ZCHATSESSION"], in: mcols, table: "ZWAMESSAGE")
        let scols = db.columns(of: "ZWACHATSESSION")
        try PlausibilityCheck.require(["Z_PK", "ZCONTACTJID"], in: scols, table: "ZWACHATSESSION")

        // Chats.
        struct Session { var jid: String; var handle: String?; var isGroup: Bool; var name: String? }
        var sessions: [Int64: Session] = [:]
        let partner = scols.contains("ZPARTNERNAME") ? "ZPARTNERNAME" : "NULL"
        let sessionType = scols.contains("ZSESSIONTYPE") ? "ZSESSIONTYPE" : "NULL"
        try db.query("SELECT Z_PK, ZCONTACTJID, \(sessionType), \(partner) FROM ZWACHATSESSION") { r in
            guard let jid = r.string(1), !Self.isBroadcastJID(jid),
                  r.isNull(2) || r.int(2) != Self.statusSessionType else { return }
            let isGroup = Self.isGroupJID(jid) || (!r.isNull(2) && r.int(2) == 1)
            let handle = Self.phoneHandle(fromJID: jid)
            // A name is only kept for 1:1 chats with no phone number (privacy "@lid" IDs) as a matching fallback.
            let name = (!isGroup && handle == nil) ? r.string(3) : nil
            sessions[r.int(0)] = Session(jid: jid, handle: handle, isGroup: isGroup, name: name)
        }

        // Group members (incoming group messages point at one).
        var memberHandle: [Int64: String] = [:]
        /// Members WhatsApp only knows by a privacy ID: their display name, used solely to match them.
        var memberName: [Int64: String] = [:]
        let gcols = db.tableExists("ZWAGROUPMEMBER") ? db.columns(of: "ZWAGROUPMEMBER") : []
        if gcols.isSuperset(of: ["Z_PK", "ZMEMBERJID"]) {
            let nameCol = gcols.contains("ZCONTACTNAME") ? "ZCONTACTNAME" : "NULL"
            try db.query("SELECT Z_PK, ZMEMBERJID, \(nameCol) FROM ZWAGROUPMEMBER") { r in
                if let h = Self.phoneHandle(fromJID: r.string(1)) { memberHandle[r.int(0)] = h }
                else if let n = r.string(2), !n.isEmpty { memberName[r.int(0)] = n }
            }
        }

        let type = mcols.contains("ZMESSAGETYPE") ? "COALESCE(ZMESSAGETYPE, 0)" : "0"
        let member = mcols.contains("ZGROUPMEMBER") ? "ZGROUPMEMBER" : "NULL"
        let fromJID = mcols.contains("ZFROMJID") ? "ZFROMJID" : "NULL"
        let systemList = Self.systemMessageTypes.map(String.init).joined(separator: ",")
        let filter = "\(type) NOT IN (\(systemList))"
        let cutoff = since.map { Calendar.gregorian(timeZone).startOfDay(for: $0) }?.timeIntervalSinceReferenceDate ?? -.greatestFiniteMagnitude

        // 1. New rows since the cursor.
        var rawNew: Int64 = 0
        try db.query("SELECT COUNT(*) FROM ZWAMESSAGE WHERE Z_PK > ?", [.int(cursor.lastRowID)]) { rawNew = $0.int(0) }
        var minNew: Double?
        var newCheck = PlausibilityCheck(now: now)
        var maxRow = cursor.lastRowID
        try db.query("SELECT Z_PK, ZMESSAGEDATE FROM ZWAMESSAGE WHERE Z_PK > ? AND \(filter) AND ZMESSAGEDATE >= ?",
                     [.int(cursor.lastRowID), .double(cutoff)]) { r in
            maxRow = max(maxRow, r.int(0))
            let d = r.double(1)
            if newCheck.accept(Date(timeIntervalSinceReferenceDate: d)) { minNew = min(minNew ?? d, d) }
        }
        try newCheck.validate("WhatsApp")
        try db.query("SELECT MAX(Z_PK) FROM ZWAMESSAGE") { r in if !r.isNull(0) { maxRow = max(maxRow, r.int(0)) } }

        var touchpoints: [CompanionTouchpoint] = []
        var rows = 0
        if let minNew {
            // 2. Re-aggregate from the start of the earliest touched day so per-day totals are complete.
            let from = max(Calendar.gregorian(timeZone).startOfDay(for: Date(timeIntervalSinceReferenceDate: minNew)).timeIntervalSinceReferenceDate, cutoff)
            var bucketer = DayBucketer(timeZone: timeZone)
            var check = PlausibilityCheck(now: now)
            try db.query("""
                SELECT Z_PK, ZMESSAGEDATE, ZISFROMME, ZCHATSESSION, \(member), \(fromJID)
                FROM ZWAMESSAGE WHERE \(filter) AND ZMESSAGEDATE >= ? AND Z_PK <= ?
                """, [.double(from), .int(maxRow)]) { r in
                let date = Date(timeIntervalSinceReferenceDate: r.double(1))
                guard check.accept(date), let s = sessions[r.int(3)] else { return }
                let fromMe = r.int(2) != 0
                rows += 1
                if s.isGroup {
                    let groupKey = CompanionIDs.token(s.jid)
                    if fromMe {
                        bucketer.markMine(groupKey: groupKey, date: date)
                    } else if let h = (!r.isNull(4) ? memberHandle[r.int(4)] : nil) ?? Self.phoneHandle(fromJID: r.string(5)) {
                        bucketer.add(key: "g:\(groupKey):\(CompanionIDs.token(h))", handles: [h], isGroup: true, groupKey: groupKey, date: date, fromMe: false)
                    } else if !r.isNull(4), let name = memberName[r.int(4)] {
                        bucketer.add(key: "g:\(groupKey):m\(r.int(4))", handles: [], names: [name], isGroup: true, groupKey: groupKey, date: date, fromMe: false)
                    }
                } else if let h = s.handle {
                    bucketer.add(key: CompanionIDs.token(h), handles: [h], date: date, fromMe: fromMe)
                } else if let name = s.name, !name.isEmpty {
                    bucketer.add(key: "lid:" + CompanionIDs.token(s.jid), handles: [], names: [name], date: date, fromMe: fromMe)
                }
            }
            try check.validate("WhatsApp")
            touchpoints = bucketer.touchpoints(source: .whatsapp, idPrefix: "mac.wa")
        } else if cursor.lastRowID == 0 && since == nil {
            try PlausibilityCheck.requireRows(0, rawRowCount: rawNew, isFirstRead: true, what: "WhatsApp")
        }

        // Calls, when this version of WhatsApp keeps them locally.
        var callCursor = cursor.lastSecondaryRowID ?? 0
        if let calls = try readCalls(db, after: callCursor, cutoff: cutoff) {
            touchpoints += calls.touchpoints
            callCursor = calls.maxRow
            rows += calls.touchpoints.count
        }
        return ReaderResult(touchpoints: touchpoints, cursor: ReaderCursor(lastRowID: maxRow, lastSecondaryRowID: callCursor), rowsRead: rows)
    }

    /// Returns nil (calls skipped, messages still imported) when no call table with the expected shape exists.
    private func readCalls(_ db: SQLiteSnapshot, after cursor: Int64, cutoff: Double) throws -> (touchpoints: [CompanionTouchpoint], maxRow: Int64)? {
        guard let table = db.tableNames().first(where: { $0.uppercased() == "ZWACDCALLEVENT" }),
              let ptable = db.tableNames().first(where: { $0.uppercased() == "ZWACDCALLEVENTPARTICIPANT" }) else { return nil }
        let cols = db.columns(of: table)
        let pcols = db.columns(of: ptable)
        guard cols.isSuperset(of: ["Z_PK", "ZDATE"]), pcols.isSuperset(of: ["ZJIDSTRING"]),
              let link = ["ZCALLEVENT", "Z1PARTICIPANTS", "ZEVENT"].first(where: pcols.contains) else { return nil }
        func pick(_ names: [String]) -> String? { names.first(where: cols.contains) }
        let duration = pick(["ZDURATION"]) ?? "0"
        let outgoing = pick(["ZOUTGOING", "ZISOUTGOING", "ZISFROMME"])
        let video = pick(["ZVIDEO", "ZISVIDEO"]) ?? "0"
        let callID = pick(["ZCALLIDSTRING", "ZCALLID"]) ?? "NULL"

        var participants: [Int64: [String]] = [:]
        try db.query("SELECT \(link), ZJIDSTRING FROM \(ptable)") { r in
            if let h = Self.phoneHandle(fromJID: r.string(1)) { participants[r.int(0), default: []].append(h) }
        }
        var out: [CompanionTouchpoint] = []
        var maxRow = cursor
        var check = PlausibilityCheck(now: now)
        try db.query("""
            SELECT Z_PK, ZDATE, \(duration), \(outgoing ?? "NULL"), \(video), \(callID)
            FROM \(table) WHERE Z_PK > ? AND ZDATE >= ? ORDER BY Z_PK
            """, [.int(cursor), .double(cutoff)]) { r in
            maxRow = max(maxRow, r.int(0))
            let date = Date(timeIntervalSinceReferenceDate: r.double(1))
            guard check.accept(date), let handles = participants[r.int(0)], !handles.isEmpty else { return }
            let secs = max(0, Int(r.double(2).rounded()))
            let dir: CompanionTouchpoint.Direction = r.isNull(3) ? .both : r.int(3) != 0 ? .outgoing : .incoming
            let uid = r.string(5).flatMap { $0.isEmpty ? nil : $0 } ?? "\(CompanionIDs.token(handles.sorted().joined()))-\(Int64(r.double(1)))"
            out.append(CompanionTouchpoint(handles: handles.sorted(), date: date, channel: r.int(4) != 0 ? .video : .call,
                                           direction: dir, count: 1, durationSeconds: secs, isGroup: handles.count > 1,
                                           answered: secs > 0, source: .whatsapp, externalID: "mac.wacall:\(uid)"))
        }
        try check.validate("WhatsApp calls")
        return (out, maxRow)
    }
}
