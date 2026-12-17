import Foundation

/// Minimal IMAP response parsing: enough to read `UID FETCH (UID ENVELOPE INTERNALDATE)` and `LIST` replies.
enum IMAPValue: Equatable {
    case atom(String)
    case string(String)
    case list([IMAPValue])
    case `nil`

    var text: String? {
        switch self {
        case .atom(let s), .string(let s): s
        default: nil
        }
    }

    var items: [IMAPValue] { if case .list(let l) = self { return l } else { return [] } }
}

struct IMAPEnvelope: Equatable {
    struct Address: Equatable { var name: String; var email: String }
    var uid: Int
    var date: Date?
    var from: [Address]
    var to: [Address]
    var cc: [Address]
    var messageID: String
}

enum IMAPParser {

    /// Tokenises one response (which may contain literals `{n}\r\n…`) into values.
    static func tokenize(_ input: String) -> [IMAPValue] {
        var i = input.startIndex
        return parseList(input, &i, closing: nil)
    }

    private static func parseList(_ s: String, _ i: inout String.Index, closing: Character?) -> [IMAPValue] {
        var out: [IMAPValue] = []
        while i < s.endIndex {
            let c = s[i]
            if let closing, c == closing { i = s.index(after: i); return out }
            switch c {
            case " ", "\r", "\n", "\r\n", "\t":
                i = s.index(after: i)
            case "(":
                i = s.index(after: i)
                out.append(.list(parseList(s, &i, closing: ")")))
            case "[":
                // Section brackets like BODY[HEADER] or [UIDVALIDITY 3]: keep as a list.
                i = s.index(after: i)
                out.append(.list(parseList(s, &i, closing: "]")))
            case "\"":
                out.append(.string(parseQuoted(s, &i)))
            case "{":
                if let lit = parseLiteral(s, &i) { out.append(.string(lit)) } else { i = s.index(after: i) }
            case ")", "]":
                i = s.index(after: i)
            default:
                let atom = parseAtom(s, &i)
                out.append(atom.uppercased() == "NIL" ? .nil : .atom(atom))
            }
        }
        return out
    }

    private static func parseQuoted(_ s: String, _ i: inout String.Index) -> String {
        i = s.index(after: i)
        var out = ""
        while i < s.endIndex {
            let c = s[i]
            if c == "\\" {
                i = s.index(after: i)
                if i < s.endIndex { out.append(s[i]); i = s.index(after: i) }
                continue
            }
            if c == "\"" { i = s.index(after: i); break }
            out.append(c)
            i = s.index(after: i)
        }
        return out
    }

    /// `{n}\r\n` followed by n bytes (UTF-8 aware).
    private static func parseLiteral(_ s: String, _ i: inout String.Index) -> String? {
        guard let close = s[i...].firstIndex(of: "}"), let n = Int(s[s.index(after: i)..<close].trimmingCharacters(in: CharacterSet(charactersIn: "+"))) else { return nil }
        var start = s.index(after: close)
        while start < s.endIndex, s[start].isNewline { start = s.index(after: start) }
        var bytes = 0
        var end = start
        while end < s.endIndex, bytes < n {
            bytes += String(s[end]).utf8.count
            end = s.index(after: end)
        }
        i = end
        return String(s[start..<end])
    }

    private static func parseAtom(_ s: String, _ i: inout String.Index) -> String {
        var out = ""
        while i < s.endIndex, !s[i].isNewline, !" ()[]\"{".contains(s[i]) {
            out.append(s[i])
            i = s.index(after: i)
        }
        if out.isEmpty { i = s.index(after: i) }
        return out
    }

    /// Splits a full server reply into untagged responses ("* …"), keeping literals inside their response.
    static func untaggedResponses(_ reply: String) -> [String] {
        var responses: [String] = []
        var current = ""
        var i = reply.startIndex
        var literalRemaining = 0
        while i < reply.endIndex {
            let c = reply[i]
            if literalRemaining > 0 {
                current.append(c)
                literalRemaining -= String(c).utf8.count
                i = reply.index(after: i)
                continue
            }
            // Swift treats "\r\n" as one Character, so test for any newline.
            if c.isNewline {
                current.append(c)
                // Literal announced at end of this line?
                let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.hasSuffix("}"), let open = trimmed.lastIndex(of: "{"),
                   let n = Int(trimmed[trimmed.index(after: open)..<trimmed.index(before: trimmed.endIndex)].replacingOccurrences(of: "+", with: "")) {
                    literalRemaining = n
                } else {
                    if current.hasPrefix("* ") { responses.append(current) }
                    current = ""
                }
                i = reply.index(after: i)
                continue
            }
            current.append(c)
            i = reply.index(after: i)
        }
        if current.hasPrefix("* ") { responses.append(current) }
        return responses
    }

    /// Parses all `* n FETCH (…)` responses in a reply.
    static func parseFetch(_ reply: String) -> [IMAPEnvelope] {
        untaggedResponses(reply).compactMap { line in
            let tokens = tokenize(line)
            // * <seq> FETCH (<attrs>)
            guard tokens.count >= 4, tokens[2].text?.uppercased() == "FETCH", case .list(let attrs) = tokens[3] else { return nil }
            var uid = 0
            var envelope: [IMAPValue] = []
            var internalDate: Date?
            var k = 0
            while k + 1 < attrs.count {
                let key = attrs[k].text?.uppercased() ?? ""
                let value = attrs[k + 1]
                switch key {
                case "UID": uid = Int(value.text ?? "") ?? 0
                case "ENVELOPE": envelope = value.items
                case "INTERNALDATE": internalDate = parseInternalDate(value.text ?? "")
                default: break
                }
                k += 2
            }
            guard uid > 0, envelope.count >= 10 else { return nil }
            func addresses(_ v: IMAPValue) -> [IMAPEnvelope.Address] {
                v.items.compactMap { a in
                    let f = a.items
                    guard f.count >= 4, let mailbox = f[2].text, let host = f[3].text else { return nil }
                    return .init(name: f[0].text ?? "", email: "\(mailbox)@\(host)".lowercased())
                }
            }
            let date = parseRFC2822(envelope[0].text ?? "") ?? internalDate
            return IMAPEnvelope(uid: uid, date: date, from: addresses(envelope[2]), to: addresses(envelope[5]),
                                cc: addresses(envelope[6]), messageID: envelope[9].text ?? "")
        }
    }

    /// `* LIST (\HasNoChildren \Sent) "/" "Sent Messages"` → (attributes, name).
    static func parseList(_ reply: String) -> [(attributes: [String], name: String)] {
        untaggedResponses(reply).compactMap { line in
            let t = tokenize(line)
            guard t.count >= 5, t[1].text?.uppercased() == "LIST" else { return nil }
            return (t[2].items.compactMap(\.text), t[4].text ?? "")
        }
    }

    static func parseRFC2822(_ s: String) -> Date? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        let cleaned = s.replacingOccurrences(of: #"\s*\([^)]*\)\s*$"#, with: "", options: .regularExpression).trimmingCharacters(in: .whitespaces)
        for format in ["EEE, d MMM yyyy HH:mm:ss Z", "d MMM yyyy HH:mm:ss Z", "EEE, d MMM yyyy HH:mm Z", "EEE, d MMM yy HH:mm:ss Z"] {
            f.dateFormat = format
            if let d = f.date(from: cleaned) { return d }
        }
        return nil
    }

    static func parseInternalDate(_ s: String) -> Date? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "d-MMM-yyyy HH:mm:ss Z"
        return f.date(from: s.trimmingCharacters(in: .whitespaces))
    }

    /// IMAP SEARCH date: "14-Nov-2026".
    static func searchDate(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "d-MMM-yyyy"
        return f.string(from: d)
    }

    /// Quotes a string for LOGIN etc.
    static func quote(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
}
