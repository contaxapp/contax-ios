import XCTest

/// Message text readers: typedstream decoding, filtering of media-only rows, and that attachment
/// paths and file names never come out of a reader.
final class MessageContentReaderTests: XCTestCase {

    // MARK: typedstream / attributedBody

    /// A typedstream NSAttributedString as Messages writes it (hand-assembled fixture bytes), text "Hello".
    static let helloBlob: Data = {
        var b: [UInt8] = [0x04, 0x0B] + Array("streamtyped".utf8) + [0x81, 0xE8, 0x03, 0x84, 0x01, 0x40, 0x84, 0x84, 0x84, 0x12]
        b += Array("NSAttributedString".utf8) + [0x00, 0x84, 0x84, 0x08] + Array("NSObject".utf8) + [0x00, 0x85, 0x92, 0x84, 0x84, 0x84, 0x08]
        b += Array("NSString".utf8) + [0x01, 0x94, 0x84, 0x01, 0x2B, 0x05] + Array("Hello".utf8)
        b += [0x86, 0x84, 0x02, 0x69, 0x49, 0x01, 0x05, 0x92, 0x84, 0x84, 0x84, 0x0C] + Array("NSDictionary".utf8) + [0x00, 0x86, 0x86]
        return Data(b)
    }()

    /// What Foundation's own archiver produces, with attachment-style attributes that must be ignored.
    func archived(_ text: String) -> Data {
        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key("__kIMFileTransferGUIDAttributeName"): "at_0_5F2E-SECRETGUID",
            NSAttributedString.Key("__kIMFilenameKey"): "IMG_4821.HEIC",
            NSAttributedString.Key("__kIMMessagePartAttributeName"): 0,
        ]
        return NSArchiver.archivedData(withRootObject: NSAttributedString(string: text, attributes: attrs))
    }

    func testHandAssembledTypedstream() {
        XCTAssertEqual(AttributedBodyDecoder.minimalExtract(Self.helloBlob), "Hello")
        XCTAssertEqual(AttributedBodyDecoder.text(from: Self.helloBlob), "Hello")
    }

    func testFoundationArchivedShortLongAndEmoji() {
        let long = String(repeating: "Planning the Goa trip for December, ", count: 8)   // > 255 bytes: 0x81 length
        for text in ["Hi", "See you at 6 🎉 नमस्ते", long] {
            let blob = archived(text)
            XCTAssertEqual(AttributedBodyDecoder.minimalExtract(blob), text)
            XCTAssertEqual(AttributedBodyDecoder.unarchive(blob), text)
            XCTAssertEqual(AttributedBodyDecoder.text(from: blob), text.trimmingCharacters(in: .whitespaces))
        }
    }

    func testAttachmentAttributesAreNeverExtracted() {
        let s = AttributedBodyDecoder.text(from: archived("\u{FFFC}look at this"))
        XCTAssertEqual(s, "look at this")
        XCTAssertFalse(s?.contains("IMG_4821") ?? true)
        XCTAssertFalse(s?.contains("SECRETGUID") ?? true)
        XCTAssertEqual(AttributedBodyDecoder.text(from: archived("\u{FFFC}")), "", "attachment-only body has no text")
    }

    func testGarbageIsRejectedNotCrashed() {
        XCTAssertNil(AttributedBodyDecoder.text(from: Data([0x00, 0x01, 0x02])))
        XCTAssertNil(AttributedBodyDecoder.minimalExtract(Data("streamtyped but nothing else here".utf8)))
    }

    // MARK: Messages chat.db

    func makeChatDB() -> FixtureDB {
        let f = FixtureDB(name: "chat")
        f.exec("""
        CREATE TABLE handle (ROWID INTEGER PRIMARY KEY, id TEXT, service TEXT);
        CREATE TABLE message (ROWID INTEGER PRIMARY KEY, guid TEXT, text TEXT, attributedBody BLOB, handle_id INTEGER, date INTEGER,
            is_from_me INTEGER, associated_message_type INTEGER DEFAULT 0, item_type INTEGER DEFAULT 0, cache_roomnames TEXT,
            cache_has_attachments INTEGER DEFAULT 0, date_edited INTEGER DEFAULT 0, date_retracted INTEGER DEFAULT 0);
        CREATE TABLE chat (ROWID INTEGER PRIMARY KEY, guid TEXT, style INTEGER, room_name TEXT);
        CREATE TABLE chat_handle_join (chat_id INTEGER, handle_id INTEGER);
        CREATE TABLE chat_message_join (chat_id INTEGER, message_id INTEGER);
        CREATE TABLE attachment (ROWID INTEGER PRIMARY KEY, filename TEXT, transfer_name TEXT, mime_type TEXT);
        CREATE TABLE message_attachment_join (message_id INTEGER, attachment_id INTEGER);
        INSERT INTO handle VALUES (1, '+15551234567', 'iMessage'), (2, '+15559876543', 'iMessage');
        INSERT INTO chat VALUES (1, 'iMessage;-;+15551234567', 45, NULL), (2, 'iMessage;+;chat99', 43, 'chat99');
        INSERT INTO chat_handle_join VALUES (1,1),(2,1),(2,2);
        INSERT INTO attachment VALUES (1, '~/Library/Messages/Attachments/ab/12/IMG_4821.HEIC', 'IMG_4821.HEIC', 'image/heic'),
                                      (2, '~/Library/Messages/Attachments/cd/34/Audio Message.caf', 'Audio Message.caf', 'audio/x-caf');
        """)
        return f
    }

    func row(_ f: FixtureDB, _ id: Int, chat: Int, handle: Int, fromMe: Bool = false, text: String?, blob: Data? = nil,
             day: Int = 10, assoc: Int = 0, attachment: Int? = nil, retracted: Bool = false, edited: Bool = false) {
        let t = text.map { "'\($0.replacingOccurrences(of: "'", with: "''"))'" } ?? "NULL"
        let b = blob.map { "X'" + $0.map { String(format: "%02X", $0) }.joined() + "'" } ?? "NULL"
        let date = FixtureDB.appleNanos(2025, 12, day)
        f.exec("""
        INSERT INTO message (ROWID, guid, text, attributedBody, handle_id, date, is_from_me, associated_message_type, cache_has_attachments, date_edited, date_retracted)
        VALUES (\(id), 'GUID-\(id)', \(t), \(b), \(handle), \(date), \(fromMe ? 1 : 0), \(assoc), \(attachment == nil ? 0 : 1), \(edited ? date + 5 : 0), \(retracted ? date + 9 : 0));
        INSERT INTO chat_message_join VALUES (\(chat), \(id));
        """)
        if let attachment { f.exec("INSERT INTO message_attachment_join VALUES (\(id), \(attachment));") }
    }

    func reader(_ f: FixtureDB) -> MessagesContentReader { MessagesContentReader(path: f.path, copyBeforeReading: false, now: fixtureNow) }
    let since = Date(timeIntervalSinceReferenceDate: FixtureDB.appleSeconds(2025, 11, 1))

    func testReadsTextAndAttributedBodyAndSkipsMediaTapbacksUnsent() throws {
        let f = makeChatDB()
        row(f, 1, chat: 1, handle: 1, text: "Started at Acme this week")
        row(f, 2, chat: 1, handle: 1, text: nil, blob: archived("Goa in December?"))               // text only in attributedBody
        row(f, 3, chat: 1, handle: 1, text: "\u{FFFC}", attachment: 1)                              // photo only
        row(f, 4, chat: 1, handle: 1, text: nil, blob: archived("\u{FFFC}"), attachment: 2)          // voice note only
        row(f, 5, chat: 1, handle: 1, text: "Loved “Started at Acme”", assoc: 2000)                // tapback
        row(f, 6, chat: 1, handle: 0, fromMe: true, text: "I'll send the deck", attachment: 1)      // caption with a photo: text kept
        row(f, 7, chat: 1, handle: 1, text: "oops", retracted: true)
        row(f, 8, chat: 1, handle: 1, text: "old", blob: archived("new version"), edited: true)
        let r = try reader(f).read(after: 0, since: since, includeGroups: false)
        XCTAssertEqual(r.messages.map(\.text), ["Started at Acme this week", "Goa in December?", "I'll send the deck", "new version"])
        XCTAssertEqual(r.messages.map(\.handles), Array(repeating: ["+15551234567"], count: 4))
        XCTAssertEqual(r.messages[2].fromMe, true)
        XCTAssertEqual(r.retractedKeys, ["imsg:" + CompanionIDs.token("GUID-7")])
        XCTAssertNotNil(r.messages[3].editedAt)
        XCTAssertEqual(r.maxRowID, 8)
    }

    func testAttachmentPathsAndFileNamesNeverComeOut() throws {
        let f = makeChatDB()
        row(f, 1, chat: 1, handle: 1, text: "\u{FFFC}", attachment: 1)
        row(f, 2, chat: 1, handle: 1, text: nil, blob: archived("\u{FFFC}"), attachment: 2)
        row(f, 3, chat: 1, handle: 1, text: "hello there friend")
        row(f, 4, chat: 2, handle: 2, text: nil, blob: archived("\u{FFFC}see pic"), attachment: 1)
        let r = try reader(f).read(after: 0, since: since, includeGroups: true)
        let dump = r.messages.map { "\($0.text)|\($0.externalKey)|\($0.chatKey)|\($0.handles)|\($0.senderHandle ?? "")" }.joined(separator: "\n")
        for forbidden in ["IMG_4821", "HEIC", "Attachments", "Audio Message", ".caf", "SECRETGUID", "~/Library"] {
            XCTAssertFalse(dump.contains(forbidden), "leaked \(forbidden)")
        }
        XCTAssertEqual(r.messages.map(\.text), ["hello there friend", "see pic"])
    }

    func testGroupsOnlyWhenAsked() throws {
        let f = makeChatDB()
        row(f, 1, chat: 2, handle: 2, text: "group hello")
        row(f, 2, chat: 1, handle: 1, text: "one to one")
        XCTAssertEqual(try reader(f).read(after: 0, since: since, includeGroups: false).messages.map(\.text), ["one to one"])
        let all = try reader(f).read(after: 0, since: since, includeGroups: true).messages
        let group = try XCTUnwrap(all.first { $0.isGroup })
        XCTAssertEqual(group.senderHandle, "+15559876543")
        XCTAssertEqual(group.handles, ["+15551234567", "+15559876543"])
    }

    func testIncrementalCursorAndDeterministicKeys() throws {
        let f = makeChatDB()
        row(f, 1, chat: 1, handle: 1, text: "first")
        let a = try reader(f).read(after: 0, since: since, includeGroups: false)
        row(f, 2, chat: 1, handle: 1, text: "second")
        let b = try reader(f).read(after: a.maxRowID, since: since, includeGroups: false)
        XCTAssertEqual(b.messages.map(\.text), ["second"])
        let again = try reader(f).read(after: 0, since: since, includeGroups: false)
        XCTAssertEqual(again.messages.first?.externalKey, a.messages.first?.externalKey)
        XCTAssertFalse(a.messages.first!.externalKey.contains("GUID"), "IDs are hashed")
    }

    // MARK: WhatsApp

    func testWhatsAppTextOnly() throws {
        let f = FixtureDB(name: "ChatStorage")
        f.exec("""
        CREATE TABLE ZWACHATSESSION (Z_PK INTEGER PRIMARY KEY, ZCONTACTJID VARCHAR, ZSESSIONTYPE INTEGER);
        CREATE TABLE ZWAMESSAGE (Z_PK INTEGER PRIMARY KEY, ZCHATSESSION INTEGER, ZGROUPMEMBER INTEGER, ZISFROMME INTEGER,
            ZMESSAGEDATE TIMESTAMP, ZMESSAGETYPE INTEGER, ZFROMJID VARCHAR, ZTEXT VARCHAR, ZSTANZAID VARCHAR, ZMEDIAITEM INTEGER);
        CREATE TABLE ZWAMEDIAITEM (Z_PK INTEGER PRIMARY KEY, ZMEDIALOCALPATH VARCHAR, ZTITLE VARCHAR);
        INSERT INTO ZWACHATSESSION VALUES (1, '15551234567@s.whatsapp.net', 0), (2, '1203630@g.us', 1);
        INSERT INTO ZWAMEDIAITEM VALUES (1, 'Media/15551234567@s.whatsapp.net/a/b/IMG-20251210-WA0001.jpg', 'beach');
        """)
        let d = FixtureDB.appleSeconds(2025, 12, 10)
        f.exec("""
        INSERT INTO ZWAMESSAGE VALUES (1, 1, NULL, 0, \(d), 0, NULL, 'Moving to Pune in March', 'STANZA1', NULL);
        INSERT INTO ZWAMESSAGE VALUES (2, 1, NULL, 0, \(d + 1), 1, NULL, NULL, 'STANZA2', 1);
        INSERT INTO ZWAMESSAGE VALUES (3, 1, NULL, 0, \(d + 2), 3, NULL, NULL, 'STANZA3', NULL);
        INSERT INTO ZWAMESSAGE VALUES (4, 1, NULL, 1, \(d + 3), 0, NULL, 'Congrats!', 'STANZA4', NULL);
        INSERT INTO ZWAMESSAGE VALUES (5, 2, NULL, 0, \(d + 4), 0, '447700900123@s.whatsapp.net', 'group text', 'STANZA5', NULL);
        """)
        let r = try WhatsAppContentReader(path: f.path, copyBeforeReading: false, now: fixtureNow).read(after: 0, since: since, includeGroups: false)
        XCTAssertEqual(r.messages.map(\.text), ["Moving to Pune in March", "Congrats!"])
        XCTAssertEqual(r.messages.map(\.fromMe), [false, true])
        let dump = r.messages.map { "\($0.text)\($0.externalKey)\($0.chatKey)" }.joined()
        XCTAssertFalse(dump.contains("IMG-") || dump.contains("Media/") || dump.contains("beach"))
        let withGroups = try WhatsAppContentReader(path: f.path, copyBeforeReading: false, now: fixtureNow).read(after: 0, since: since, includeGroups: true)
        XCTAssertEqual(withGroups.messages.last?.senderHandle, "+447700900123")
    }
}
