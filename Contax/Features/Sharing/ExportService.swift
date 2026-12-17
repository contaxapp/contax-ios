import Foundation

/// Writes people to vCard / CSV files in a temporary folder (for the share sheet, backups
/// before bulk deletes, and "Export all" in Settings).
@MainActor
enum ExportService {
    static var directory: URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Contax Exports", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func vCardFile(for people: [Person], name: String) -> URL? {
        guard !people.isEmpty else { return nil }
        let text = people.map { p in
            let photo = p.thumbnailData ?? p.photoData.flatMap { ImageTools.thumbnail(from: $0, side: 320) }
            return VCardCodec.encode(p.snapshot(), photoJPEG: photo)
        }.joined()
        return write(text, name: name, ext: "vcf")
    }

    static func csvFile(for people: [Person], name: String) -> URL? {
        guard !people.isEmpty else { return nil }
        let header = ["First name", "Last name", "Nickname", "Phones", "Emails", "Company", "Job title", "City", "Country", "Birthday", "Groups", "Where you met", "Notes", "Added"]
        let df = ISO8601DateFormatter()
        df.formatOptions = [.withFullDate]
        var rows = [header.map(csvEscape).joined(separator: ",")]
        for p in people {
            let birthday: String = p.birthday.map { b in
                b.year > 0 ? String(format: "%04d-%02d-%02d", b.year, b.month, b.day) : String(format: "--%02d-%02d", b.month, b.day)
            } ?? ""
            let fields: [String] = [
                p.givenName ?? "",
                p.familyName ?? "",
                p.nickname ?? "",
                p.phoneList.map { "\($0.label ?? "phone"): \($0.value ?? "")" }.joined(separator: "; "),
                p.emailList.map { $0.value ?? "" }.joined(separator: "; "),
                p.organization ?? "",
                p.jobTitle ?? "",
                p.city ?? p.addressList.first?.city ?? "",
                p.country ?? "",
                birthday,
                p.groupList.map(\.displayName).joined(separator: "; "),
                [p.metEvent ?? "", p.metAt ?? ""].filter { !$0.isEmpty }.joined(separator: " · "),
                (p.noteList.compactMap(\.body) + [p.importedNote ?? ""]).filter { !$0.isEmpty }.joined(separator: " | "),
                p.createdAt.map { df.string(from: $0) } ?? "",
            ]
            rows.append(fields.map(csvEscape).joined(separator: ","))
        }
        return write(rows.joined(separator: "\r\n") + "\r\n", name: name, ext: "csv")
    }

    static func csvEscape(_ s: String) -> String {
        if s.contains(where: { $0 == "," || $0 == "\"" || $0 == "\n" || $0 == "\r" }) {
            return "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        return s
    }

    private static func write(_ text: String, name: String, ext: String) -> URL? {
        let safe = name.components(separatedBy: CharacterSet(charactersIn: "/\\:?%*|\"<>")).joined(separator: "-")
            .trimmingCharacters(in: .whitespaces)
        let url = directory.appendingPathComponent((safe.isEmpty ? "Contacts" : safe) + "." + ext)
        do {
            try text.data(using: .utf8)?.write(to: url, options: .atomic)
            return url
        } catch {
            log.error("Export failed: \(error.localizedDescription)")
            return nil
        }
    }
}
