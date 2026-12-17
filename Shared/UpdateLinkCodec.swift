import Foundation

/// Server-free "Ask for an update" round trip.
///   1. You send a request link: https://contax.app/u#<payload> (what you have on file + your name).
///   2. They open it (App Clip), correct their details and send back a reply link: https://contax.app/r#<payload>.
///   3. You open the reply; Contax shows what changed for you to approve.
/// Payloads live in the URL fragment, which browsers never send to a server.
public enum UpdateLinkCodec {

    public struct Request: Codable, Hashable, Sendable {
        public var requestID: UUID
        public var requesterName: String
        public var snapshot: PersonSnapshot
        public init(requestID: UUID = UUID(), requesterName: String, snapshot: PersonSnapshot) {
            self.requestID = requestID; self.requesterName = requesterName; self.snapshot = snapshot
        }
    }

    public struct Reply: Codable, Hashable, Sendable {
        public var requestID: UUID
        public var snapshot: PersonSnapshot
        public var message: String
        public init(requestID: UUID, snapshot: PersonSnapshot, message: String = "") {
            self.requestID = requestID; self.snapshot = snapshot; self.message = message
        }
    }

    public enum Kind { case request(Request), reply(Reply) }

    public static func requestURL(_ r: Request) -> URL? { url(path: "u", value: r) }
    public static func replyURL(_ r: Reply) -> URL? { url(path: "r", value: r) }

    public static func decode(_ url: URL) -> Kind? {
        guard url.host == ContactLinkCodec.host, let token = token(from: url) else { return nil }
        switch url.path {
        case "/u": return decodeToken(token, as: Request.self).map(Kind.request)
        case "/r": return decodeToken(token, as: Reply.self).map(Kind.reply)
        default: return nil
        }
    }

    public static func isUpdateLink(_ url: URL) -> Bool {
        url.host == ContactLinkCodec.host && (url.path == "/u" || url.path == "/r")
    }

    /// Only the fields someone would reasonably confirm about themselves.
    public static func slim(_ s: PersonSnapshot) -> PersonSnapshot {
        var o = PersonSnapshot(id: s.id)
        o.givenName = s.givenName; o.familyName = s.familyName; o.nickname = s.nickname
        o.jobTitle = s.jobTitle; o.organization = s.organization
        o.phones = s.phones; o.emails = s.emails; o.socials = s.socials
        o.city = s.city; o.country = s.country; o.birthday = s.birthday
        return o
    }

    // MARK: Encoding

    static func url<T: Encodable>(path: String, value: T) -> URL? {
        guard let json = try? JSONEncoder().encode(value),
              let compressed = try? (json as NSData).compressed(using: .zlib) as Data else { return nil }
        let token = compressed.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return URL(string: "https://\(ContactLinkCodec.host)/\(path)#\(token)")
    }

    static func token(from url: URL) -> String? {
        if let f = url.fragment, !f.isEmpty { return f }
        return URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "d" })?.value
    }

    static func decodeToken<T: Decodable>(_ token: String, as type: T.Type) -> T? {
        var b64 = token.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        guard let data = Data(base64Encoded: b64),
              let json = try? (data as NSData).decompressed(using: .zlib) as Data else { return nil }
        return try? JSONDecoder().decode(type, from: json)
    }
}
