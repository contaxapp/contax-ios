import Compression
import Foundation

/// The metadata of an exported WhatsApp chat: who sent how many messages on which day.
/// Message text is read only to tell real messages from system notices, and is never kept.
struct WhatsAppChat: Equatable {
    /// Messages per sender over the whole chat.
    var senderCounts: [String: Int] = [:]
    /// Start of day → sender → messages that day.
    var days: [Date: [String: Int]] = [:]
    /// The chat's name, from the export's file name ("WhatsApp Chat with Mom.txt" → "Mom").
    var chatName: String?
    var firstDate: Date?
    var lastDate: Date?

    var senders: [String] { senderCounts.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }.map(\.key) }
    var messageCount: Int { senderCounts.values.reduce(0, +) }
    var isGroup: Bool { senderCounts.count > 2 }
}

enum WhatsAppChatParser {
    private struct Raw {
        var a: Int, b: Int, c: Int
        var aDigits: Int
        var hour: Int, minute: Int, second: Int
        var meridiem: String?
        var sender: String
        var isSystem: Bool
    }

    // [15/11/26, 9:41:03 PM] Name: text   (iOS)
    private static let iosPattern = try! NSRegularExpression(pattern:
        #"^\[(\d{1,4})[./\-](\d{1,2})[./\-](\d{2,4}),?\s+(\d{1,2})[.:](\d{2})(?:[.:](\d{2}))?\s*([AaPp]\.?\s?[Mm]\.?)?\]\s*([^:]+?):\s?(.*)$"#)
    // 15/11/2026, 21:41 - Name: text   (Android)
    private static let androidPattern = try! NSRegularExpression(pattern:
        #"^(\d{1,4})[./\-](\d{1,2})[./\-](\d{2,4}),?\s+(\d{1,2})[.:](\d{2})(?:[.:](\d{2}))?\s*([AaPp]\.?\s?[Mm]\.?)?\s+[\-–]\s+([^:]+?):\s?(.*)$"#)

    /// Group/admin notices WhatsApp writes into exports (prefixed with an invisible mark on iOS).
    private static let systemPhrases = [
        "end-to-end encrypted", "security code changed", "security code with", "created group", "created this group",
        "changed the subject", "changed this group", "changed the group", "added ", " removed ", " left", "joined using",
        "changed their phone number", "changed to", "disappearing messages", "is a contact", "pinned a message", "turned on", "turned off",
    ]

    private static let invisibles: Set<Character> = ["\u{200E}", "\u{200F}", "\u{202A}", "\u{202B}", "\u{202C}", "\u{202D}", "\u{202E}",
                                                     "\u{2066}", "\u{2067}", "\u{2068}", "\u{2069}", "\u{FEFF}"]

    /// - Parameter dayFirst: what to assume when every date in the chat fits both d/m and m/d (defaults to the locale).
    static func parse(_ text: String, fileName: String? = nil, dayFirst: Bool? = nil, calendar: Calendar = .current) -> WhatsAppChat {
        var raws: [Raw] = []
        text.enumerateLines { line, _ in
            if let r = parseLine(line) { raws.append(r) }
        }
        var chat = WhatsAppChat()
        chat.chatName = fileName.flatMap(chatName(fromFileName:))
        guard !raws.isEmpty else { return chat }

        let yearFirst = raws.contains { $0.aDigits == 4 }
        let isDayFirst: Bool
        if raws.contains(where: { $0.a > 12 && $0.aDigits <= 2 }) { isDayFirst = true }
        else if raws.contains(where: { $0.b > 12 }) { isDayFirst = false }
        else { isDayFirst = dayFirst ?? localeIsDayFirst() }

        for r in raws where !r.isSystem {
            var comps = DateComponents()
            if yearFirst && r.aDigits == 4 {
                comps.year = r.a; comps.month = r.b; comps.day = r.c
            } else {
                comps.year = r.c < 100 ? 2000 + r.c : r.c
                comps.month = isDayFirst ? r.b : r.a
                comps.day = isDayFirst ? r.a : r.b
            }
            var hour = r.hour
            if let m = r.meridiem?.lowercased().first {
                if m == "p", hour < 12 { hour += 12 }
                if m == "a", hour == 12 { hour = 0 }
            }
            comps.hour = hour; comps.minute = r.minute; comps.second = r.second
            guard let month = comps.month, (1...12).contains(month), let date = calendar.date(from: comps) else { continue }
            let day = calendar.startOfDay(for: date)
            chat.senderCounts[r.sender, default: 0] += 1
            chat.days[day, default: [:]][r.sender, default: 0] += 1
            chat.firstDate = min(chat.firstDate ?? date, date)
            chat.lastDate = max(chat.lastDate ?? date, date)
        }
        return chat
    }

    private static func parseLine(_ line: String) -> Raw? {
        var cleaned = String(line.filter { !invisibles.contains($0) })
        cleaned = cleaned.replacingOccurrences(of: "\u{202F}", with: " ").replacingOccurrences(of: "\u{00A0}", with: " ")
        let ns = cleaned as NSString
        let range = NSRange(location: 0, length: ns.length)
        guard let m = iosPattern.firstMatch(in: cleaned, range: range) ?? androidPattern.firstMatch(in: cleaned, range: range) else { return nil }
        func g(_ i: Int) -> String? {
            let r = m.range(at: i)
            return r.location == NSNotFound ? nil : ns.substring(with: r)
        }
        guard let a = g(1), let b = g(2).flatMap(Int.init), let c = g(3).flatMap(Int.init),
              let h = g(4).flatMap(Int.init), let mi = g(5).flatMap(Int.init), let sender = g(8) else { return nil }
        let name = sender.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return nil }
        // System notices: iOS marks them with an invisible character before the text.
        let originalText = originalMessageText(line)
        let body = (g(9) ?? "").lowercased()
        let marked = originalText.first.map { invisibles.contains($0) } ?? false
        let system = body.contains("end-to-end encrypted") || (marked && systemPhrases.contains { body.contains($0) })
        return Raw(a: Int(a) ?? 0, b: b, c: c, aDigits: a.count, hour: h, minute: mi, second: g(6).flatMap(Int.init) ?? 0,
                   meridiem: g(7), sender: name, isSystem: system)
    }

    /// The message part of the raw line (after "Name: "), with invisible marks intact.
    private static func originalMessageText(_ line: String) -> Substring {
        guard let close = line.firstIndex(of: "]") ?? line.range(of: " - ")?.upperBound,
              let colon = line[close...].range(of: ": ") else { return "" }
        return line[colon.upperBound...]
    }

    static func localeIsDayFirst(_ locale: Locale = .current) -> Bool {
        let f = DateFormatter.dateFormat(fromTemplate: "dMy", options: 0, locale: locale) ?? "d/M/y"
        guard let d = f.firstIndex(of: "d"), let mo = f.firstIndex(of: "M") else { return true }
        return d < mo
    }

    /// "WhatsApp Chat with Mom.txt", "WhatsApp Chat - Mom.zip", "WhatsApp Chat - Mom (2).zip" → "Mom".
    static func chatName(fromFileName raw: String) -> String? {
        var name = (raw as NSString).deletingPathExtension
        name = name.replacingOccurrences(of: #"\s*\(\d+\)$"#, with: "", options: .regularExpression)
        for prefix in ["WhatsApp Chat with ", "WhatsApp Chat - ", "WhatsApp Chat – ", "WhatsApp-Chat mit ", "Chat de WhatsApp con ", "Conversa do WhatsApp com "] {
            if name.lowercased().hasPrefix(prefix.lowercased()) {
                let rest = String(name.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                return rest.isEmpty ? nil : rest
            }
        }
        return nil
    }

    /// Reads an export: a `.txt`, or a `.zip` containing `_chat.txt` (iOS "Export Chat").
    static func loadText(from url: URL) throws -> String {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        if MiniZip.isZip(data) {
            guard let txt = MiniZip.extractFirst(from: data, matching: { $0.hasSuffix("_chat.txt") || $0.lowercased().hasSuffix(".txt") }) else {
                throw ImportError.noChatInZip
            }
            return decode(txt)
        }
        return decode(data)
    }

    static func decode(_ data: Data) -> String {
        String(data: data, encoding: .utf8) ?? String(data: data, encoding: .utf16) ?? String(decoding: data, as: UTF8.self)
    }

    enum ImportError: LocalizedError {
        case noChatInZip
        var errorDescription: String? {
            "This zip doesn't contain a chat. In WhatsApp, choose Export Chat → Without Media and share the file to Contax."
        }
    }
}

// MARK: - ZIP

/// Just enough ZIP to read one file from a WhatsApp export: stored or deflated entries, via Apple's Compression.
enum MiniZip {
    static func isZip(_ data: Data) -> Bool { data.count >= 4 && data.prefix(4).elementsEqual([0x50, 0x4B, 0x03, 0x04]) }

    struct Entry { let name: String; let method: Int; let compressedSize: Int; let size: Int; let localOffset: Int }

    static func entries(_ data: Data) -> [Entry] {
        let bytes = [UInt8](data)
        func u16(_ o: Int) -> Int { o + 2 <= bytes.count ? Int(bytes[o]) | Int(bytes[o + 1]) << 8 : 0 }
        func u32(_ o: Int) -> Int { o + 4 <= bytes.count ? u16(o) | u16(o + 2) << 16 : 0 }
        // End of central directory: scan back over a possible comment (≤ 64 KB).
        var eocd = -1
        var i = bytes.count - 22
        while i >= max(0, bytes.count - 22 - 65_535) {
            if u32(i) == 0x06054B50 { eocd = i; break }
            i -= 1
        }
        guard eocd >= 0 else { return [] }
        let count = u16(eocd + 10)
        var p = u32(eocd + 16)
        var out: [Entry] = []
        for _ in 0..<count {
            guard p + 46 <= bytes.count, u32(p) == 0x02014B50 else { break }
            let nameLen = u16(p + 28), extraLen = u16(p + 30), commentLen = u16(p + 32)
            guard p + 46 + nameLen <= bytes.count else { break }
            let name = String(decoding: bytes[(p + 46)..<(p + 46 + nameLen)], as: UTF8.self)
            out.append(Entry(name: name, method: u16(p + 10), compressedSize: u32(p + 20), size: u32(p + 24), localOffset: u32(p + 42)))
            p += 46 + nameLen + extraLen + commentLen
        }
        return out
    }

    static func extract(_ entry: Entry, from data: Data) -> Data? {
        let bytes = [UInt8](data)
        let o = entry.localOffset
        guard o + 30 <= bytes.count, bytes[o] == 0x50, bytes[o + 1] == 0x4B, bytes[o + 2] == 0x03, bytes[o + 3] == 0x04 else { return nil }
        let nameLen = Int(bytes[o + 26]) | Int(bytes[o + 27]) << 8
        let extraLen = Int(bytes[o + 28]) | Int(bytes[o + 29]) << 8
        let start = o + 30 + nameLen + extraLen
        guard start + entry.compressedSize <= bytes.count, entry.size <= 200_000_000 else { return nil }
        let src = Array(bytes[start..<(start + entry.compressedSize)])
        switch entry.method {
        case 0:
            return Data(src)
        case 8:
            guard entry.size > 0 else { return Data() }
            var dst = [UInt8](repeating: 0, count: entry.size)
            let n = dst.withUnsafeMutableBufferPointer { d in
                src.withUnsafeBufferPointer { s in
                    compression_decode_buffer(d.baseAddress!, entry.size, s.baseAddress!, src.count, nil, COMPRESSION_ZLIB)
                }
            }
            return n == entry.size ? Data(dst) : nil
        default:
            return nil
        }
    }

    static func extractFirst(from data: Data, matching: (String) -> Bool) -> Data? {
        let all = entries(data).filter { !$0.name.hasPrefix("__MACOSX") && !$0.name.hasSuffix("/") }
        guard let e = all.first(where: { matching($0.name) }) else { return nil }
        return extract(e, from: data)
    }
}
