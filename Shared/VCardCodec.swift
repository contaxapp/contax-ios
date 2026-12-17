import Foundation

/// Minimal vCard 3.0 writer/reader for PersonSnapshot. Portable (no Contacts framework),
/// so it works in the App Clip, widget and unit tests.
public enum VCardCodec {

    public static func encode(_ p: PersonSnapshot, photoJPEG: Data? = nil) -> String {
        var lines = ["BEGIN:VCARD", "VERSION:3.0"]
        lines.append("N:\(esc(p.familyName));\(esc(p.givenName));\(esc(p.middleName));;")
        lines.append("FN:\(esc(p.displayName))")
        if !p.nickname.isEmpty { lines.append("NICKNAME:\(esc(p.nickname))") }
        if !p.organization.isEmpty || !p.department.isEmpty {
            lines.append("ORG:\(esc(p.organization));\(esc(p.department))")
        }
        if !p.jobTitle.isEmpty { lines.append("TITLE:\(esc(p.jobTitle))") }
        for phone in p.phones { lines.append("TEL;TYPE=\(typeParam(phone.label)):\(esc(phone.value))") }
        for email in p.emails { lines.append("EMAIL;TYPE=INTERNET,\(typeParam(email.label)):\(esc(email.value))") }
        for a in p.addresses {
            lines.append("ADR;TYPE=\(typeParam(a.label)):;;\(esc(a.street));\(esc(a.city));\(esc(a.state));\(esc(a.postalCode));\(esc(a.country))")
        }
        for s in p.socials {
            if s.service.lowercased() == "website" {
                lines.append("URL:\(esc(s.url))")
            } else {
                lines.append("X-SOCIALPROFILE;TYPE=\(typeParam(s.service));X-USER=\(esc(s.username)):\(esc(s.url))")
            }
        }
        if let b = p.birthday {
            if b.year > 0 {
                lines.append(String(format: "BDAY:%04d-%02d-%02d", b.year, b.month, b.day))
            } else {
                lines.append(String(format: "BDAY:--%02d-%02d", b.month, b.day))
            }
        }
        if !p.notes.isEmpty { lines.append("NOTE:\(esc(p.notes.joined(separator: "\n\n")))") }
        if let photoJPEG {
            lines.append("PHOTO;ENCODING=b;TYPE=JPEG:\(photoJPEG.base64EncodedString())")
        }
        lines.append("END:VCARD")
        return lines.map(fold).joined(separator: "\r\n") + "\r\n"
    }

    public static func encode(_ people: [PersonSnapshot]) -> String {
        people.map { encode($0) }.joined()
    }

    public static func decode(_ text: String) -> [PersonSnapshot] {
        // Unfold continuation lines.
        let unfolded = text
            .replacingOccurrences(of: "\r\n ", with: "")
            .replacingOccurrences(of: "\r\n\t", with: "")
            .replacingOccurrences(of: "\n ", with: "")
        var results: [PersonSnapshot] = []
        var current: PersonSnapshot?
        for raw in unfolded.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            let upper = line.uppercased()
            if upper == "BEGIN:VCARD" { current = PersonSnapshot(); continue }
            if upper == "END:VCARD" { if let c = current { results.append(c) }; current = nil; continue }
            guard current != nil, let colon = line.firstIndex(of: ":") else { continue }
            let head = String(line[..<colon])
            let value = String(line[line.index(after: colon)...])
            var params = head.components(separatedBy: ";")
            let key = params.removeFirst().uppercased().components(separatedBy: ".").last ?? ""
            let type = params.first(where: { $0.uppercased().hasPrefix("TYPE=") })
                .map { String($0.dropFirst(5)).components(separatedBy: ",").filter { $0.uppercased() != "INTERNET" && $0.uppercased() != "PREF" }.first ?? "" }?
                .lowercased() ?? ""
            switch key {
            case "N":
                let f = splitEsc(value)
                current!.familyName = f[safe: 0] ?? ""
                current!.givenName = f[safe: 1] ?? ""
                current!.middleName = f[safe: 2] ?? ""
            case "FN":
                if current!.givenName.isEmpty && current!.familyName.isEmpty {
                    let parts = unesc(value).split(separator: " ").map(String.init)
                    current!.givenName = parts.first ?? ""
                    current!.familyName = parts.dropFirst().joined(separator: " ")
                }
            case "NICKNAME": current!.nickname = unesc(value)
            case "ORG":
                let f = splitEsc(value)
                current!.organization = f[safe: 0] ?? ""
                current!.department = f[safe: 1] ?? ""
            case "TITLE": current!.jobTitle = unesc(value)
            case "TEL": current!.phones.append(.init(label: type.isEmpty ? "mobile" : type, value: unesc(value)))
            case "EMAIL": current!.emails.append(.init(label: type.isEmpty ? "home" : type, value: unesc(value)))
            case "ADR":
                let f = splitEsc(value)
                current!.addresses.append(.init(label: type.isEmpty ? "home" : type, street: f[safe: 2] ?? "",
                                                city: f[safe: 3] ?? "", state: f[safe: 4] ?? "",
                                                postalCode: f[safe: 5] ?? "", country: f[safe: 6] ?? ""))
            case "URL": current!.socials.append(.init(service: "website", username: "", url: unesc(value)))
            case "X-SOCIALPROFILE":
                let user = params.first(where: { $0.uppercased().hasPrefix("X-USER=") }).map { unesc(String($0.dropFirst(7))) } ?? ""
                current!.socials.append(.init(service: type.isEmpty ? "social" : type, username: user, url: unesc(value)))
            case "BDAY":
                current!.birthday = parseDate(value)
            case "NOTE": current!.notes = [unesc(value)]
            default: break
            }
        }
        return results
    }

    static func parseDate(_ raw: String) -> PersonSnapshot.DayMonth? {
        let v = raw.replacingOccurrences(of: "-", with: "")
        if raw.hasPrefix("--") {
            let digits = raw.dropFirst(2).replacingOccurrences(of: "-", with: "")
            guard digits.count >= 4, let m = Int(digits.prefix(2)), let d = Int(digits.dropFirst(2).prefix(2)) else { return nil }
            return .init(label: "birthday", day: d, month: m)
        }
        guard v.count >= 8, let y = Int(v.prefix(4)), let m = Int(v.dropFirst(4).prefix(2)), let d = Int(v.dropFirst(6).prefix(2)) else { return nil }
        return .init(label: "birthday", day: d, month: m, year: y == 1604 ? 0 : y)
    }

    static func typeParam(_ label: String) -> String {
        let cleaned = label.replacingOccurrences(of: "_$!<", with: "").replacingOccurrences(of: ">!$_", with: "")
        return cleaned.uppercased().replacingOccurrences(of: " ", with: "-")
    }

    static func esc(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: ",", with: "\\,")
            .replacingOccurrences(of: ";", with: "\\;")
    }

    static func unesc(_ s: String) -> String {
        var out = ""
        var escaping = false
        for ch in s {
            if escaping {
                out.append(ch == "n" || ch == "N" ? "\n" : ch)
                escaping = false
            } else if ch == "\\" {
                escaping = true
            } else {
                out.append(ch)
            }
        }
        return out
    }

    /// Splits on unescaped semicolons, then unescapes each field.
    static func splitEsc(_ s: String) -> [String] {
        var fields: [String] = []
        var cur = ""
        var escaping = false
        for ch in s {
            if escaping { cur.append("\\"); cur.append(ch); escaping = false; continue }
            if ch == "\\" { escaping = true; continue }
            if ch == ";" { fields.append(unesc(cur)); cur = ""; continue }
            cur.append(ch)
        }
        fields.append(unesc(cur))
        return fields
    }

    static func fold(_ line: String) -> String {
        guard line.utf8.count > 75 else { return line }
        var out = ""
        var count = 0
        for ch in line {
            let len = String(ch).utf8.count
            if count + len > 75 { out += "\r\n "; count = 1 }
            out.append(ch)
            count += len
        }
        return out
    }
}

extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
