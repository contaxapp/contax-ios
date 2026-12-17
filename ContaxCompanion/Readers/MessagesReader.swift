import Foundation

/// Reads `~/Library/Messages/chat.db` (iMessage, SMS, RCS) into per-person, per-day message counts.
///
/// Only these columns are ever read: `message.ROWID, date, is_from_me, handle_id, associated_message_type,
/// item_type, cache_roomnames`, `handle.ROWID, id`, `chat.ROWID, guid, style, room_name` and the two join
/// tables. `text` and `attributedBody` are never selected.
struct MessagesReader {
    static var defaultPath: String { NSHomeDirectory() + "/Library/Messages/chat.db" }

    var path: String = MessagesReader.defaultPath
    var timeZone: TimeZone = .current
    /// Clone the DB to a temp folder before reading (tests open fixtures directly).
    var copyBeforeReading = true
    var now: Date = .now

    /// - Parameters:
    ///   - cursor: last position; rows with a higher ROWID are new.
    ///   - since: lookback limit (nil = everything).
    /// - Returns: complete per-day totals for every day that has a new message since `cursor`.
    func read(after cursor: ReaderCursor = .init(), since: Date? = nil) throws -> ReaderResult {
        let db = try SQLiteSnapshot(path: path, copy: copyBeforeReading)
        guard db.tableExists("message"), db.tableExists("handle") else {
            throw CompanionReadError.unsupportedSchema("message/handle tables missing")
        }
        let mcols = db.columns(of: "message")
        try PlausibilityCheck.require(["ROWID", "DATE", "IS_FROM_ME", "HANDLE_ID"], in: mcols, table: "message")
        try PlausibilityCheck.require(["ROWID", "ID"], in: db.columns(of: "handle"), table: "handle")
        let hasChats = db.tableExists("chat") && db.tableExists("chat_message_join") && db.tableExists("chat_handle_join")

        // Optional columns differ across macOS versions; substitute neutral values when absent.
        let assoc = mcols.contains("ASSOCIATED_MESSAGE_TYPE") ? "COALESCE(m.associated_message_type, 0)" : "0"
        let itemType = mcols.contains("ITEM_TYPE") ? "COALESCE(m.item_type, 0)" : "0"
        let roomNames = mcols.contains("CACHE_ROOMNAMES") ? "m.cache_roomnames" : "NULL"
        let filter = "\(assoc) = 0 AND \(itemType) = 0"

        // Handles.
        var handleByRow: [Int64: String] = [:]
        try db.query("SELECT ROWID, id FROM handle") { r in
            if let id = r.string(1), let h = CompanionIDs.normalizeHandle(id) { handleByRow[r.int(0)] = h }
        }

        // Chats and their participants.
        struct Chat { var guid: String?; var isGroupStyle: Bool; var participants: [String] }
        var chats: [Int64: Chat] = [:]
        if hasChats {
            let ccols = db.columns(of: "chat")
            let style = ccols.contains("STYLE") ? "style" : "NULL"
            let room = ccols.contains("ROOM_NAME") ? "room_name" : "NULL"
            let guid = ccols.contains("GUID") ? "guid" : "NULL"
            try db.query("SELECT ROWID, \(guid), \(style), \(room) FROM chat") { r in
                let isGroup = (!r.isNull(2) && r.int(2) == 43) || !(r.string(3) ?? "").isEmpty
                chats[r.int(0)] = Chat(guid: r.string(1), isGroupStyle: isGroup, participants: [])
            }
            try db.query("SELECT chat_id, handle_id FROM chat_handle_join") { r in
                guard let h = handleByRow[r.int(1)] else { return }
                if !(chats[r.int(0)]?.participants.contains(h) ?? true) { chats[r.int(0)]?.participants.append(h) }
            }
        }

        // 1. What's new since the cursor?
        let windowSQL = "(m.date >= ? OR (m.date < 100000000000 AND m.date >= ?))"
        let cutoff = since.map { Calendar.gregorian(timeZone).startOfDay(for: $0) } ?? .distantPast
        let windowBinds: [SQLiteSnapshot.Bind] = [
            .double(max(0, AppleEpoch.messagesValue(for: cutoff, nanoseconds: true))),
            .double(since == nil ? -.greatestFiniteMagnitude : AppleEpoch.messagesValue(for: cutoff, nanoseconds: false)),
        ]
        var minNewDate: Date?
        var newCheck = PlausibilityCheck(now: now)
        var maxRow = cursor.lastRowID
        var rawNew: Int64 = 0
        try db.query("SELECT COUNT(*) FROM message m WHERE m.ROWID > ?", [.int(cursor.lastRowID)]) { rawNew = $0.int(0) }
        try db.query("SELECT m.ROWID, m.date FROM message m WHERE m.ROWID > ? AND \(filter) AND \(windowSQL)",
                     [.int(cursor.lastRowID)] + windowBinds) { r in
            maxRow = max(maxRow, r.int(0))
            let d = AppleEpoch.date(fromMessagesValue: r.double(1))
            if newCheck.accept(d) { minNewDate = min(minNewDate ?? d, d) }
        }
        try newCheck.validate("Messages")
        // Advance past tapbacks/system rows too, so they aren't re-examined.
        try db.query("SELECT MAX(ROWID) FROM message") { r in if !r.isNull(0) { maxRow = max(maxRow, r.int(0)) } }
        guard let minNewDate else {
            if cursor.lastRowID == 0 && since == nil {
                try PlausibilityCheck.requireRows(0, rawRowCount: rawNew, isFirstRead: true, what: "Messages")
            }
            return ReaderResult(touchpoints: [], cursor: ReaderCursor(lastRowID: maxRow), rowsRead: 0)
        }

        // 2. Re-aggregate every day from the earliest touched day, so per-day totals are complete.
        let from = max(Calendar.gregorian(timeZone).startOfDay(for: minNewDate), cutoff)
        let fromBinds: [SQLiteSnapshot.Bind] = [
            .double(AppleEpoch.messagesValue(for: from, nanoseconds: true)),
            .double(AppleEpoch.messagesValue(for: from, nanoseconds: false)),
        ]
        let chatCol = hasChats ? "(SELECT cmj.chat_id FROM chat_message_join cmj WHERE cmj.message_id = m.ROWID LIMIT 1)" : "NULL"
        var bucketer = DayBucketer(timeZone: timeZone)
        var check = PlausibilityCheck(now: now)
        var rows = 0
        try db.query("""
            SELECT m.ROWID, m.date, m.is_from_me, m.handle_id, \(chatCol), \(roomNames)
            FROM message m WHERE \(filter) AND \(windowSQL) AND m.ROWID <= ?
            """, fromBinds + [.int(maxRow)]) { r in
            let date = AppleEpoch.date(fromMessagesValue: r.double(1))
            guard check.accept(date) else { return }
            let fromMe = r.int(2) != 0
            let chat = r.isNull(4) ? nil : chats[r.int(4)]
            var participants = chat?.participants ?? []
            if participants.isEmpty, let h = handleByRow[r.int(3)] { participants = [h] }
            guard !participants.isEmpty else { return }
            let isGroup = (chat?.isGroupStyle ?? false) || !(r.string(5) ?? "").isEmpty || participants.count > 1
            if isGroup {
                let groupKey = CompanionIDs.token(chat?.guid ?? participants.sorted().joined(separator: ","))
                if fromMe {
                    bucketer.markMine(groupKey: groupKey, date: date)
                } else if let sender = handleByRow[r.int(3)] {
                    bucketer.add(key: "g:\(groupKey):\(CompanionIDs.token(sender))", handles: [sender],
                                 isGroup: true, groupKey: groupKey, date: date, fromMe: false)
                }
            } else {
                bucketer.add(key: CompanionIDs.token(participants[0]), handles: [participants[0]], date: date, fromMe: fromMe)
            }
            rows += 1
        }
        try check.validate("Messages")
        return ReaderResult(touchpoints: bucketer.touchpoints(source: .messages, idPrefix: "mac.msg"),
                            cursor: ReaderCursor(lastRowID: maxRow), rowsRead: rows)
    }
}

extension Calendar {
    static func gregorian(_ tz: TimeZone) -> Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = tz
        return c
    }
}
