import Foundation

/// One message's text, held only in memory while insights are extracted or it is sealed into the encrypted
/// message store. Never logged, never written to UserDefaults or the contacts store.
///
/// Text only: media-only messages (photos, videos, voice notes, stickers, documents, link previews) are
/// skipped, and nothing about attachments (paths, file names, transcriptions) is ever read.
struct ContentMessage: Sendable, Equatable {
    var source: CompanionSource
    /// The other participants' normalized handles (one for one-to-one chats).
    var handles: [String]
    /// The sender's handle for incoming group messages.
    var senderHandle: String?
    /// Stable, hashed chat identity.
    var chatKey: String
    var isGroup: Bool
    var date: Date
    var fromMe: Bool
    var text: String
    /// Deterministic across Macs (hash of the message's own global ID).
    var externalKey: String
    var rowID: Int64
    var editedAt: Date? = nil
}

struct ContentReadResult: Sendable {
    var messages: [ContentMessage]
    var maxRowID: Int64
    /// Keys of messages the sender unsent since they were stored (best effort).
    var retractedKeys: [String] = []
}

// MARK: - attributedBody (typedstream NSAttributedString)

/// Extracts the plain string from Messages' `attributedBody`, an `NSArchiver` typedstream of an
/// NSAttributedString. Only the string is read; attributes (which can name attachment GUIDs or files) are ignored.
enum AttributedBodyDecoder {
    static let header = Data("streamtyped".utf8)

    static func text(from data: Data) -> String? {
        if let s = minimalExtract(data) { return clean(s) }
        if let s = unarchive(data) { return clean(s) }
        return nil
    }

    /// Finds the first `NSString` class in the stream, then the "+" (C string / bytes) value that follows it:
    /// `… NSString … 0x01 0x2B <length> <UTF-8 bytes>`. Length: one byte, or 0x81 + Int16 LE, or 0x82 + Int32 LE.
    static func minimalExtract(_ data: Data) -> String? {
        let bytes = [UInt8](data)
        guard bytes.count > 16, let hdr = range(of: [UInt8](header), in: bytes, from: 0), hdr.lowerBound < 8 else { return nil }
        guard let cls = range(of: Array("NSString".utf8), in: bytes, from: hdr.upperBound) else { return nil }
        var i = cls.upperBound
        // The type marker for the string value.
        while i + 1 < bytes.count {
            if bytes[i] == 0x01 && bytes[i + 1] == 0x2B { break }
            i += 1
            if i - cls.upperBound > 64 { return nil }
        }
        i += 2
        guard i < bytes.count else { return nil }
        var length = 0
        switch bytes[i] {
        case 0x81:
            guard i + 2 < bytes.count else { return nil }
            length = Int(UInt16(bytes[i + 1]) | UInt16(bytes[i + 2]) << 8); i += 3
        case 0x82:
            guard i + 4 < bytes.count else { return nil }
            length = Int(UInt32(bytes[i + 1]) | UInt32(bytes[i + 2]) << 8 | UInt32(bytes[i + 3]) << 16 | UInt32(bytes[i + 4]) << 24); i += 5
        default:
            length = Int(bytes[i]); i += 1
        }
        guard length > 0, i + length <= bytes.count else { return nil }
        return String(bytes: bytes[i..<(i + length)], encoding: .utf8)
    }

    /// Foundation's own typedstream reader. Only tried on well-formed headers, as a fallback.
    static func unarchive(_ data: Data) -> String? {
        guard data.count > 16, data.prefix(16).range(of: header) != nil else { return nil }
        return (NSUnarchiver.unarchiveObject(with: data) as? NSAttributedString)?.string
    }

    /// Drops the attachment placeholder (U+FFFC) and surrounding whitespace.
    static func clean(_ s: String) -> String {
        s.replacingOccurrences(of: "\u{FFFC}", with: "").replacingOccurrences(of: "\u{FFFD}", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func range(of needle: [UInt8], in hay: [UInt8], from: Int) -> Range<Int>? {
        guard needle.count <= hay.count else { return nil }
        var i = from
        while i + needle.count <= hay.count {
            if hay[i] == needle[0] && Array(hay[i..<(i + needle.count)]) == needle { return i..<(i + needle.count) }
            i += 1
        }
        return nil
    }
}

// MARK: - Messages (chat.db)

/// Reads message text from `~/Library/Messages/chat.db`: `message.text`, falling back to `attributedBody`.
/// Skips tapbacks, system rows, unsent and media-only messages. Never touches the `attachment` table.
struct MessagesContentReader {
    var path: String = MessagesReader.defaultPath
    var copyBeforeReading = true
    var now: Date = .now

    func read(after cursor: Int64, since: Date, includeGroups: Bool) throws -> ContentReadResult {
        let db = try SQLiteSnapshot(path: path, copy: copyBeforeReading)
        guard db.tableExists("message"), db.tableExists("handle") else { throw CompanionReadError.unsupportedSchema("message/handle tables missing") }
        let mcols = db.columns(of: "message")
        try PlausibilityCheck.require(["ROWID", "DATE", "IS_FROM_ME", "HANDLE_ID", "TEXT"], in: mcols, table: "message")
        func col(_ c: String, _ fallback: String = "NULL") -> String { mcols.contains(c.uppercased()) ? "m.\(c)" : fallback }

        var handleByRow: [Int64: String] = [:]
        try db.query("SELECT ROWID, id FROM handle") { r in
            if let id = r.string(1), let h = CompanionIDs.normalizeHandle(id) { handleByRow[r.int(0)] = h }
        }
        struct Chat { var guid: String?; var isGroup: Bool; var participants: [String] }
        var chats: [Int64: Chat] = [:]
        let hasChats = db.tableExists("chat") && db.tableExists("chat_message_join") && db.tableExists("chat_handle_join")
        if hasChats {
            let ccols = db.columns(of: "chat")
            let style = ccols.contains("STYLE") ? "style" : "NULL"
            let room = ccols.contains("ROOM_NAME") ? "room_name" : "NULL"
            let guid = ccols.contains("GUID") ? "guid" : "NULL"
            try db.query("SELECT ROWID, \(guid), \(style), \(room) FROM chat") { r in
                chats[r.int(0)] = Chat(guid: r.string(1), isGroup: (!r.isNull(2) && r.int(2) == 43) || !(r.string(3) ?? "").isEmpty, participants: [])
            }
            try db.query("SELECT chat_id, handle_id FROM chat_handle_join") { r in
                guard let h = handleByRow[r.int(1)] else { return }
                if !(chats[r.int(0)]?.participants.contains(h) ?? true) { chats[r.int(0)]?.participants.append(h) }
            }
        }

        let cutoffNs = AppleEpoch.messagesValue(for: since, nanoseconds: true)
        let cutoffS = AppleEpoch.messagesValue(for: since, nanoseconds: false)
        let chatCol = hasChats ? "(SELECT cmj.chat_id FROM chat_message_join cmj WHERE cmj.message_id = m.ROWID LIMIT 1)" : "NULL"
        let sql = """
            SELECT m.ROWID, \(col("guid")), m.date, m.is_from_me, m.handle_id, m.text, \(col("attributedBody")), \(chatCol),
                   \(col("date_edited", "0")), \(col("date_retracted", "0")), \(col("cache_roomnames"))
            FROM message m
            WHERE m.ROWID > ? AND COALESCE(\(col("associated_message_type", "0")), 0) = 0 AND COALESCE(\(col("item_type", "0")), 0) = 0
              AND (m.date >= ? OR (m.date < 100000000000 AND m.date >= ?))
            ORDER BY m.ROWID
            """
        var out = ContentReadResult(messages: [], maxRowID: cursor)
        var check = PlausibilityCheck(now: now)
        try db.query(sql, [.int(cursor), .double(cutoffNs), .double(cutoffS)]) { r in
            out.maxRowID = max(out.maxRowID, r.int(0))
            let date = AppleEpoch.date(fromMessagesValue: r.double(2))
            guard check.accept(date) else { return }
            let guid = r.string(1) ?? "row\(r.int(0))"
            let key = "imsg:" + CompanionIDs.token(guid)
            if !r.isNull(9), r.double(9) > 0 { out.retractedKeys.append(key); return }
            let edited = !r.isNull(8) && r.double(8) > 0
            // Edited messages: the body holds the latest version.
            var text: String?
            if edited, !r.isNull(6), let blob = r.data(6) { text = AttributedBodyDecoder.text(from: blob) }
            if text?.isEmpty ?? true { text = r.string(5).map(AttributedBodyDecoder.clean) }
            if text?.isEmpty ?? true, !r.isNull(6), let blob = r.data(6) { text = AttributedBodyDecoder.text(from: blob) }
            guard let text, !text.isEmpty else { return }   // media-only or empty

            let chat = r.isNull(7) ? nil : chats[r.int(7)]
            var participants = chat?.participants ?? []
            if participants.isEmpty, let h = handleByRow[r.int(4)] { participants = [h] }
            guard !participants.isEmpty else { return }
            let isGroup = (chat?.isGroup ?? false) || !(r.string(10) ?? "").isEmpty || participants.count > 1
            if isGroup && !includeGroups { return }
            let fromMe = r.int(3) != 0
            let chatKey = CompanionIDs.token(chat?.guid ?? participants.sorted().joined(separator: ","))
            out.messages.append(ContentMessage(
                source: .messages, handles: participants.sorted(), senderHandle: fromMe ? nil : handleByRow[r.int(4)],
                chatKey: chatKey, isGroup: isGroup, date: date, fromMe: fromMe, text: text, externalKey: key, rowID: r.int(0),
                editedAt: edited ? AppleEpoch.date(fromMessagesValue: r.double(8)) : nil))
        }
        try check.validate("Messages")
        return out
    }

    /// Message count and total text bytes in the window (for the iCloud size estimate). Reads no text.
    func estimate(since: Date) throws -> (count: Int, bytes: Int64) {
        let db = try SQLiteSnapshot(path: path, copy: copyBeforeReading)
        let mcols = db.columns(of: "message")
        let body = mcols.contains("ATTRIBUTEDBODY") ? "COALESCE(LENGTH(text), LENGTH(attributedBody) / 3, 0)" : "COALESCE(LENGTH(text), 0)"
        var out = (0, Int64(0))
        try db.query("""
            SELECT COUNT(*), SUM(\(body)) FROM message
            WHERE (date >= ? OR (date < 100000000000 AND date >= ?)) AND (text IS NOT NULL\(mcols.contains("ATTRIBUTEDBODY") ? " OR attributedBody IS NOT NULL" : ""))
            """, [.double(AppleEpoch.messagesValue(for: since, nanoseconds: true)), .double(AppleEpoch.messagesValue(for: since, nanoseconds: false))]) { r in
            out = (Int(r.int(0)), r.int(1))
        }
        return out
    }
}

// MARK: - WhatsApp for Mac (ChatStorage.sqlite)

/// Reads `ZWAMESSAGE.ZTEXT` for plain text messages (`ZMESSAGETYPE` 0). Media, stickers, documents, voice notes,
/// link previews and system rows are skipped; the media tables are never read.
struct WhatsAppContentReader {
    static let textMessageType: Int64 = 0
    var path: String
    var copyBeforeReading = true
    var now: Date = .now

    func read(after cursor: Int64, since: Date, includeGroups: Bool) throws -> ContentReadResult {
        let db = try SQLiteSnapshot(path: path, copy: copyBeforeReading)
        guard db.tableExists("ZWAMESSAGE"), db.tableExists("ZWACHATSESSION") else { throw CompanionReadError.unsupportedSchema("ZWAMESSAGE/ZWACHATSESSION missing") }
        let mcols = db.columns(of: "ZWAMESSAGE")
        try PlausibilityCheck.require(["Z_PK", "ZMESSAGEDATE", "ZISFROMME", "ZCHATSESSION", "ZTEXT"], in: mcols, table: "ZWAMESSAGE")
        let scols = db.columns(of: "ZWACHATSESSION")
        struct Session { var jid: String; var handle: String?; var isGroup: Bool }
        var sessions: [Int64: Session] = [:]
        let sessionType = scols.contains("ZSESSIONTYPE") ? "ZSESSIONTYPE" : "NULL"
        try db.query("SELECT Z_PK, ZCONTACTJID, \(sessionType) FROM ZWACHATSESSION") { r in
            guard let jid = r.string(1), !WhatsAppReader.isBroadcastJID(jid), r.isNull(2) || r.int(2) != WhatsAppReader.statusSessionType else { return }
            sessions[r.int(0)] = Session(jid: jid, handle: WhatsAppReader.phoneHandle(fromJID: jid),
                                         isGroup: WhatsAppReader.isGroupJID(jid) || (!r.isNull(2) && r.int(2) == 1))
        }
        var memberHandle: [Int64: String] = [:]
        if db.tableExists("ZWAGROUPMEMBER"), db.columns(of: "ZWAGROUPMEMBER").isSuperset(of: ["Z_PK", "ZMEMBERJID"]) {
            try db.query("SELECT Z_PK, ZMEMBERJID FROM ZWAGROUPMEMBER") { r in
                if let h = WhatsAppReader.phoneHandle(fromJID: r.string(1)) { memberHandle[r.int(0)] = h }
            }
        }
        let type = mcols.contains("ZMESSAGETYPE") ? "COALESCE(ZMESSAGETYPE, 0)" : "0"
        let member = mcols.contains("ZGROUPMEMBER") ? "ZGROUPMEMBER" : "NULL"
        let fromJID = mcols.contains("ZFROMJID") ? "ZFROMJID" : "NULL"
        let stanza = mcols.contains("ZSTANZAID") ? "ZSTANZAID" : "NULL"
        var out = ContentReadResult(messages: [], maxRowID: cursor)
        var check = PlausibilityCheck(now: now)
        try db.query("""
            SELECT Z_PK, ZMESSAGEDATE, ZISFROMME, ZCHATSESSION, ZTEXT, \(member), \(fromJID), \(stanza)
            FROM ZWAMESSAGE WHERE Z_PK > ? AND \(type) = \(Self.textMessageType) AND ZMESSAGEDATE >= ? ORDER BY Z_PK
            """, [.int(cursor), .double(since.timeIntervalSinceReferenceDate)]) { r in
            out.maxRowID = max(out.maxRowID, r.int(0))
            let date = Date(timeIntervalSinceReferenceDate: r.double(1))
            guard check.accept(date), let s = sessions[r.int(3)] else { return }
            guard let text = r.string(4)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return }
            if s.isGroup && !includeGroups { return }
            let fromMe = r.int(2) != 0
            var handles: [String] = []
            var sender: String?
            if s.isGroup {
                if !fromMe { sender = (!r.isNull(5) ? memberHandle[r.int(5)] : nil) ?? WhatsAppReader.phoneHandle(fromJID: r.string(6)) }
                handles = sender.map { [$0] } ?? []
            } else {
                guard let h = s.handle else { return }
                handles = [h]
            }
            let id = r.string(7).flatMap { $0.isEmpty ? nil : $0 } ?? "\(s.jid)#\(r.int(0))"
            out.messages.append(ContentMessage(
                source: .whatsapp, handles: handles, senderHandle: sender, chatKey: CompanionIDs.token(s.jid), isGroup: s.isGroup,
                date: date, fromMe: fromMe, text: text, externalKey: "wa:" + CompanionIDs.token(id), rowID: r.int(0)))
        }
        try check.validate("WhatsApp")
        return out
    }

    func estimate(since: Date) throws -> (count: Int, bytes: Int64) {
        let db = try SQLiteSnapshot(path: path, copy: copyBeforeReading)
        let type = db.columns(of: "ZWAMESSAGE").contains("ZMESSAGETYPE") ? "COALESCE(ZMESSAGETYPE, 0)" : "0"
        var out = (0, Int64(0))
        try db.query("SELECT COUNT(*), SUM(LENGTH(ZTEXT)) FROM ZWAMESSAGE WHERE \(type) = 0 AND ZTEXT IS NOT NULL AND ZMESSAGEDATE >= ?",
                     [.double(since.timeIntervalSinceReferenceDate)]) { out = (Int($0.int(0)), $0.int(1)) }
        return out
    }
}
