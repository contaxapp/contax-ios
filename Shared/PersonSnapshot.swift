import Foundation

/// A portable, Codable copy of a person. Used for iCloud sharing payloads, App Clip links,
/// edit history (revisions), vCard import/export and the widget.
public struct PersonSnapshot: Codable, Hashable, Identifiable, Sendable {
    public struct Labeled: Codable, Hashable, Sendable {
        public var label: String
        public var value: String
        public init(label: String, value: String) { self.label = label; self.value = value }
    }

    public struct Address: Codable, Hashable, Sendable {
        public var label: String
        public var street: String
        public var city: String
        public var state: String
        public var postalCode: String
        public var country: String
        public var isoCountryCode: String
        public init(label: String = "home", street: String = "", city: String = "", state: String = "",
                    postalCode: String = "", country: String = "", isoCountryCode: String = "") {
            self.label = label; self.street = street; self.city = city; self.state = state
            self.postalCode = postalCode; self.country = country; self.isoCountryCode = isoCountryCode
        }
        public var singleLine: String {
            [street, city, state, postalCode, country].filter { !$0.isEmpty }.joined(separator: ", ")
        }
    }

    public struct Social: Codable, Hashable, Sendable {
        public var service: String
        public var username: String
        public var url: String
        public init(service: String, username: String, url: String) {
            self.service = service; self.username = username; self.url = url
        }
    }

    public struct DayMonth: Codable, Hashable, Sendable {
        public var label: String
        public var day: Int
        public var month: Int
        /// 0 when the year is unknown.
        public var year: Int
        public init(label: String, day: Int, month: Int, year: Int = 0) {
            self.label = label; self.day = day; self.month = month; self.year = year
        }
    }

    public var id: UUID
    public var givenName: String = ""
    public var middleName: String = ""
    public var familyName: String = ""
    public var nickname: String = ""
    public var jobTitle: String = ""
    public var department: String = ""
    public var organization: String = ""
    public var phones: [Labeled] = []
    public var emails: [Labeled] = []
    public var addresses: [Address] = []
    public var socials: [Social] = []
    public var birthday: DayMonth? = nil
    public var dates: [DayMonth] = []
    public var city: String = ""
    public var region: String = ""
    public var country: String = ""
    public var metAt: String = ""
    public var metEvent: String = ""
    public var notes: [String] = []
    public var groups: [String] = []
    public var phoneticGivenName: String = ""
    public var phoneticFamilyName: String = ""
    /// Related names (label = relation kind, value = name).
    public var relations: [Labeled] = []

    public init(id: UUID = UUID()) { self.id = id }

    public var displayName: String {
        let full = [givenName, middleName, familyName].filter { !$0.isEmpty }.joined(separator: " ")
        if !full.isEmpty { return full }
        if !nickname.isEmpty { return nickname }
        if !organization.isEmpty { return organization }
        if let p = phones.first?.value, !p.isEmpty { return p }
        if let e = emails.first?.value, !e.isEmpty { return e }
        return "No Name"
    }

    public var initials: String {
        let parts = [givenName, familyName].compactMap { $0.first.map(String.init) }
        if !parts.isEmpty { return parts.joined().uppercased() }
        return String(displayName.prefix(1)).uppercased()
    }

    public var subtitle: String {
        [jobTitle, organization].filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

// MARK: - App Clip / share links

/// Encodes a person into a self-contained URL so a shared card can be opened in the
/// App Clip without any server. The payload lives in the URL fragment, which browsers never send to a server.
public enum ContactLinkCodec {
    public static let host = "contax.app"

    public static func url(for snapshot: PersonSnapshot) -> URL? {
        var slim = snapshot
        slim.notes = []
        slim.groups = []
        guard let json = try? JSONEncoder().encode(slim),
              let compressed = try? (json as NSData).compressed(using: .zlib) as Data else { return nil }
        let token = compressed.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return URL(string: "https://\(host)/c#\(token)")
    }

    public static func snapshot(from url: URL) -> PersonSnapshot? {
        let token: String?
        if let fragment = url.fragment, !fragment.isEmpty {
            token = fragment
        } else {
            token = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "d" })?.value
        }
        guard var b64 = token else { return nil }
        b64 = b64.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        guard let data = Data(base64Encoded: b64),
              let json = try? (data as NSData).decompressed(using: .zlib) as Data else { return nil }
        return try? JSONDecoder().decode(PersonSnapshot.self, from: json)
    }
}
