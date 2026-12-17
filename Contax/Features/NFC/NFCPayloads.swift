import Contacts
import CoreNFC
import Foundation

/// What a scanned NFC card contains, independent of the reader session (testable).
enum NFCItem: Equatable {
    case vcard(Data)
    case url(URL)
    case text(String)
}

enum NFCPayloadRouter {
    static let vcardTypes: Set<String> = ["text/vcard", "text/x-vcard", "text/directory"]

    /// Flattens all records of all messages into items, best ones first (vCard > URL > text).
    static func items(from messages: [NFCNDEFMessage]) -> [NFCItem] {
        var out: [NFCItem] = []
        for message in messages {
            for record in message.records {
                if let item = item(from: record) { out.append(item) }
            }
        }
        return out.sorted { rank($0) < rank($1) }
    }

    static func item(from record: NFCNDEFPayload) -> NFCItem? {
        switch record.typeNameFormat {
        case .media:
            let type = (String(data: record.type, encoding: .utf8) ?? "").lowercased()
            if vcardTypes.contains(type) { return .vcard(record.payload) }
            if type.hasPrefix("text/"), let s = String(data: record.payload, encoding: .utf8) { return .text(s) }
            return nil
        case .nfcWellKnown:
            if let url = record.wellKnownTypeURIPayload() { return .url(url) }
            let (text, _) = record.wellKnownTypeTextPayload()
            if let text, !text.isEmpty { return .text(text) }
            return nil
        case .absoluteURI:
            if let s = String(data: record.payload, encoding: .utf8) ?? String(data: record.type, encoding: .utf8),
               let url = URL(string: s) { return .url(url) }
            return nil
        default:
            return nil
        }
    }

    private static func rank(_ i: NFCItem) -> Int {
        switch i {
        case .vcard: 0
        case .url: 1
        case .text: 2
        }
    }

    enum URLKind: Equatable {
        case contaxLink        // contax.app App Clip / update links: route through the app
        case vcardFile         // a .vcf to download
        case profilePage       // Popl, Linq, Blinq, Linktree, personal site…
    }

    static func classify(_ url: URL) -> URLKind {
        if url.host?.lowercased() == ContactLinkCodec.host { return .contaxLink }
        let ext = url.pathExtension.lowercased()
        if ext == "vcf" || ext == "vcard" { return .vcardFile }
        return .profilePage
    }

    /// Parses vCard data with Apple's parser, falling back to Contax's codec.
    static func snapshots(fromVCard data: Data) -> [PersonSnapshot] {
        if let contacts = try? CNContactVCardSerialization.contacts(with: data), !contacts.isEmpty {
            return contacts.map { PersonSnapshot(cn: $0, includeNotes: false) }
        }
        guard let text = String(data: data, encoding: .utf8) else { return [] }
        return VCardCodec.decode(text)
    }

    /// Builds the NDEF message Contax writes: an App Clip link, plus the vCard when it fits.
    static func message(link: URL, vcard: Data?, capacity: Int) -> NFCNDEFMessage? {
        guard let uri = NFCNDEFPayload.wellKnownTypeURIPayload(url: link) else { return nil }
        var records = [uri]
        if let vcard {
            let v = NFCNDEFPayload(format: .media, type: Data("text/vcard".utf8), identifier: Data(), payload: vcard)
            let withCard = NFCNDEFMessage(records: [uri, v])
            if withCard.length <= capacity { records.append(v) }
        }
        let msg = NFCNDEFMessage(records: records)
        return msg.length <= capacity ? msg : nil
    }
}

/// Pulls a person out of a digital business-card web page (Popl, Linq, Blinq, Linktree, personal sites).
/// Pure + on-device: Open Graph / meta tags, JSON-LD `Person`, `.vcf` links and social links.
enum ProfilePageExtractor {
    struct Result: Equatable {
        var snapshot = PersonSnapshot()
        var vcardURL: URL?
        var headline: String = ""
    }

    static func extract(html: String, url: URL) -> Result {
        var r = Result()
        let ogTitle = meta(html, property: "og:title") ?? meta(html, name: "twitter:title") ?? tag(html, "title") ?? ""
        let ogDesc = meta(html, property: "og:description") ?? meta(html, name: "description") ?? ""
        r.headline = ogDesc

        // JSON-LD Person is the most reliable when present.
        if let person = jsonLDPerson(html) {
            if let name = person["name"] as? String { setName(name, on: &r.snapshot) }
            if let title = person["jobTitle"] as? String { r.snapshot.jobTitle = title }
            if let org = (person["worksFor"] as? [String: Any])?["name"] as? String { r.snapshot.organization = org }
            if let email = (person["email"] as? String)?.replacingOccurrences(of: "mailto:", with: "") { r.snapshot.emails = [.init(label: "work", value: email)] }
            if let tel = person["telephone"] as? String { r.snapshot.phones = [.init(label: "mobile", value: tel)] }
            if let addr = person["address"] as? [String: Any], let city = addr["addressLocality"] as? String { r.snapshot.city = city }
            if let same = person["sameAs"] as? [String] { for s in same { if let u = URL(string: s) { r.snapshot.socials.append(ContactParser.socialProfile(for: u)) } } }
        }

        if r.snapshot.givenName.isEmpty {
            // Titles look like "Sam Lee | Popl", "Sam Lee - Product @ Stripe", "Sam Lee's Linq".
            var name = ogTitle
            for sep in [" | ", " - ", " — ", " – ", " · ", ": "] { if let r = name.range(of: sep) { name = String(name[..<r.lowerBound]) } }
            name = name.replacingOccurrences(of: "'s Linq", with: "").replacingOccurrences(of: "’s Linq", with: "")
                .replacingOccurrences(of: "'s Popl", with: "").replacingOccurrences(of: "’s Popl", with: "")
                .trimmingCharacters(in: .whitespaces)
            if !name.isEmpty, name.split(separator: " ").count <= 4, !name.contains("@") { setName(name, on: &r.snapshot) }
        }
        // "Title at Company" from the title tail or description.
        if r.snapshot.jobTitle.isEmpty || r.snapshot.organization.isEmpty {
            let sources = [ogTitle, ogDesc]
            for s in sources {
                if let m = s.firstMatch(of: /([A-Z][\w&\/\- ]{1,40}?)\s+(?:at|@)\s+([A-Z][\w&.\- ]{1,40})/) {
                    if r.snapshot.jobTitle.isEmpty { r.snapshot.jobTitle = String(m.output.1).trimmingCharacters(in: .whitespaces) }
                    if r.snapshot.organization.isEmpty { r.snapshot.organization = companyName(String(m.output.2)) }
                    break
                }
            }
        }

        // Links on the page: vCard downloads, mailto/tel, social profiles.
        for href in hrefs(html) {
            guard let link = URL(string: href, relativeTo: url)?.absoluteURL else { continue }
            let lower = link.absoluteString.lowercased()
            if link.pathExtension.lowercased() == "vcf" || lower.contains("vcard") && !lower.hasPrefix("mailto") {
                if r.vcardURL == nil { r.vcardURL = link }
            } else if link.scheme == "mailto" {
                let e = link.absoluteString.replacingOccurrences(of: "mailto:", with: "").components(separatedBy: "?")[0]
                if !e.isEmpty, !r.snapshot.emails.contains(where: { $0.value == e }) { r.snapshot.emails.append(.init(label: "work", value: e)) }
            } else if link.scheme == "tel" {
                let t = link.absoluteString.replacingOccurrences(of: "tel:", with: "")
                if !t.isEmpty, !r.snapshot.phones.contains(where: { $0.value == t }) { r.snapshot.phones.append(.init(label: "mobile", value: t)) }
            } else if ["linkedin.com", "twitter.com", "x.com", "instagram.com", "github.com", "facebook.com"].contains(where: { link.host?.lowercased().hasSuffix($0) == true }) {
                let s = ContactParser.socialProfile(for: link)
                if !r.snapshot.socials.contains(where: { $0.url == s.url }) { r.snapshot.socials.append(s) }
            }
        }
        // The card page itself is worth keeping.
        if !r.snapshot.socials.contains(where: { $0.url == url.absoluteString }) {
            r.snapshot.socials.insert(.init(service: "website", username: "", url: url.absoluteString), at: 0)
        }
        return r
    }

    /// Cuts a captured company at the first sentence/list break: "Stripe. Coffee, climbing" → "Stripe",
    /// while keeping dotted names such as "Acme Inc." or "Booking.com".
    static func companyName(_ raw: String) -> String {
        var name = raw
        for sep in [". ", ", ", " | ", " · ", " - ", " — ", "; "] {
            if let r = name.range(of: sep) { name = String(name[..<r.lowerBound]) }
        }
        return name.trimmingCharacters(in: .whitespaces)
    }

    static func setName(_ full: String, on s: inout PersonSnapshot) {
        let parts = full.split(separator: " ").map(String.init)
        s.givenName = parts.first ?? ""
        s.familyName = parts.dropFirst().joined(separator: " ")
    }

    static func meta(_ html: String, property: String) -> String? { metaContent(html, attr: "property", value: property) }
    static func meta(_ html: String, name: String) -> String? { metaContent(html, attr: "name", value: name) }

    private static func metaContent(_ html: String, attr: String, value: String) -> String? {
        let pattern = "<meta[^>]*\(attr)=[\"']\(NSRegularExpression.escapedPattern(for: value))[\"'][^>]*>"
        guard let tagRange = html.range(of: pattern, options: [.regularExpression, .caseInsensitive]) else { return nil }
        let tag = String(html[tagRange])
        guard let c = tag.range(of: "content=[\"']([^\"']*)[\"']", options: .regularExpression) else { return nil }
        let raw = tag[c].dropFirst(9).dropLast()
        return decode(String(raw)).trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    }

    static func tag(_ html: String, _ name: String) -> String? {
        guard let r = html.range(of: "<\(name)[^>]*>([\\s\\S]*?)</\(name)>", options: [.regularExpression, .caseInsensitive]) else { return nil }
        let inner = String(html[r]).replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        return decode(inner).trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    }

    static func hrefs(_ html: String) -> [String] {
        guard let re = try? NSRegularExpression(pattern: "href=[\"']([^\"']+)[\"']", options: .caseInsensitive) else { return [] }
        let ns = html as NSString
        return re.matches(in: html, range: NSRange(location: 0, length: ns.length)).map { decode(ns.substring(with: $0.range(at: 1))) }
    }

    static func jsonLDPerson(_ html: String) -> [String: Any]? {
        guard let re = try? NSRegularExpression(pattern: "<script[^>]*application/ld\\+json[^>]*>([\\s\\S]*?)</script>", options: .caseInsensitive) else { return nil }
        let ns = html as NSString
        for m in re.matches(in: html, range: NSRange(location: 0, length: ns.length)) {
            let json = ns.substring(with: m.range(at: 1))
            guard let data = json.data(using: .utf8), let obj = try? JSONSerialization.jsonObject(with: data) else { continue }
            let candidates: [Any] = (obj as? [Any]) ?? ((obj as? [String: Any])?["@graph"] as? [Any]) ?? [obj]
            for c in candidates {
                if let d = c as? [String: Any], (d["@type"] as? String) == "Person" { return d }
            }
        }
        return nil
    }

    private static func decode(_ s: String) -> String {
        s.replacingOccurrences(of: "&amp;", with: "&").replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'").replacingOccurrences(of: "&#x27;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
    }
}
