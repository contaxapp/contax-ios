import AuthenticationServices
import CryptoKit
import Foundation
import UIKit

struct OAuthConfig {
    var authURL: URL
    var tokenURL: URL
    var clientID: String
    var redirectURI: String
    var scopes: [String]
    var extraAuthParams: [String: String] = [:]

    var callbackScheme: String { URL(string: redirectURI)?.scheme ?? "" }
}

struct OAuthTokens: Codable, Equatable {
    var accessToken: String
    var refreshToken: String?
    var expiresAt: Date

    var isExpired: Bool { expiresAt < Date.now.addingTimeInterval(60) }
}

enum OAuthError: LocalizedError {
    case notConfigured, cancelled, badCallback(String), tokenExchange(String)
    var errorDescription: String? {
        switch self {
        case .notConfigured: "This account type isn't configured in this build."
        case .cancelled: "Sign-in was cancelled."
        case .badCallback(let m): "Sign-in failed: \(m)"
        case .tokenExchange(let m): "Couldn't finish signing in: \(m)"
        }
    }
}

/// OAuth 2.0 Authorization Code + PKCE (S256) with ASWebAuthenticationSession. Everything runs on device;
/// tokens live in the Keychain.
@MainActor
final class OAuthPKCE: NSObject, ASWebAuthenticationPresentationContextProviding {
    static let shared = OAuthPKCE()
    private var session: ASWebAuthenticationSession?

    // MARK: PKCE

    nonisolated static func codeVerifier() -> String {
        var bytes = [UInt8](repeating: 0, count: 48)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return base64URL(Data(bytes))
    }

    nonisolated static func codeChallenge(for verifier: String) -> String {
        base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    nonisolated static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    // MARK: Flow

    func authorize(_ config: OAuthConfig) async throws -> OAuthTokens {
        guard !config.clientID.isEmpty else { throw OAuthError.notConfigured }
        let verifier = Self.codeVerifier()
        let state = UUID().uuidString
        var comps = URLComponents(url: config.authURL, resolvingAgainstBaseURL: false)!
        comps.queryItems = [
            .init(name: "client_id", value: config.clientID),
            .init(name: "response_type", value: "code"),
            .init(name: "redirect_uri", value: config.redirectURI),
            .init(name: "scope", value: config.scopes.joined(separator: " ")),
            .init(name: "code_challenge", value: Self.codeChallenge(for: verifier)),
            .init(name: "code_challenge_method", value: "S256"),
            .init(name: "state", value: state),
        ] + config.extraAuthParams.map { .init(name: $0.key, value: $0.value) }
        let callback: URL = try await withCheckedThrowingContinuation { cont in
            let s = ASWebAuthenticationSession(url: comps.url!, callbackURLScheme: config.callbackScheme) { url, error in
                if let url { cont.resume(returning: url) }
                else if let e = error as? ASWebAuthenticationSessionError, e.code == .canceledLogin { cont.resume(throwing: OAuthError.cancelled) }
                else { cont.resume(throwing: OAuthError.badCallback(error?.localizedDescription ?? "no callback")) }
            }
            s.presentationContextProvider = self
            s.prefersEphemeralWebBrowserSession = false
            session = s
            s.start()
        }
        let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
        guard items.first(where: { $0.name == "state" })?.value == state else { throw OAuthError.badCallback("state mismatch") }
        if let err = items.first(where: { $0.name == "error" })?.value { throw OAuthError.badCallback(err) }
        guard let code = items.first(where: { $0.name == "code" })?.value else { throw OAuthError.badCallback("no code") }
        return try await Self.token(config, params: [
            "grant_type": "authorization_code", "code": code, "redirect_uri": config.redirectURI, "code_verifier": verifier,
        ])
    }

    nonisolated static func refresh(_ tokens: OAuthTokens, config: OAuthConfig) async throws -> OAuthTokens {
        guard let refresh = tokens.refreshToken else { throw OAuthError.tokenExchange("no refresh token") }
        var t = try await token(config, params: ["grant_type": "refresh_token", "refresh_token": refresh, "scope": config.scopes.joined(separator: " ")])
        if t.refreshToken == nil { t.refreshToken = refresh }
        return t
    }

    nonisolated static func token(_ config: OAuthConfig, params: [String: String]) async throws -> OAuthTokens {
        var req = URLRequest(url: config.tokenURL)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "content-type")
        var all = params
        all["client_id"] = config.clientID
        req.httpBody = all.map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: .urlQueryValueAllowed) ?? "")" }
            .joined(separator: "&").data(using: .utf8)
        let (data, response) = try await URLSession.shared.data(for: req)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let access = json["access_token"] as? String else {
            throw OAuthError.tokenExchange(String(data: data, encoding: .utf8)?.prefix(200).description ?? "unknown")
        }
        let expires = (json["expires_in"] as? Double) ?? Double(json["expires_in"] as? String ?? "") ?? 3600
        return OAuthTokens(accessToken: access, refreshToken: json["refresh_token"] as? String, expiresAt: .now.addingTimeInterval(expires))
    }

    nonisolated func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        MainActor.assumeIsolated {
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows).first { $0.isKeyWindow } ?? ASPresentationAnchor()
        }
    }
}

/// Stores tokens per connector in the Keychain and refreshes them when they expire.
enum TokenStore {
    static func load(_ source: ConnectorSource) -> OAuthTokens? {
        ConnectorKeychain.get("oauth.\(source.rawValue)").flatMap { $0.data(using: .utf8) }.flatMap { try? JSONDecoder().decode(OAuthTokens.self, from: $0) }
    }

    static func save(_ tokens: OAuthTokens?, for source: ConnectorSource) {
        ConnectorKeychain.set(tokens.flatMap { try? JSONEncoder().encode($0) }.flatMap { String(data: $0, encoding: .utf8) }, for: "oauth.\(source.rawValue)")
    }

    static func validAccessToken(_ source: ConnectorSource, config: OAuthConfig) async throws -> String {
        guard var t = load(source) else { throw OAuthError.tokenExchange("not signed in") }
        if t.isExpired {
            t = try await OAuthPKCE.refresh(t, config: config)
            save(t, for: source)
        }
        return t.accessToken
    }
}

extension CharacterSet {
    static let urlQueryValueAllowed: CharacterSet = {
        var s = CharacterSet.urlQueryAllowed
        s.remove(charactersIn: "&+=?/:")
        return s
    }()
}

/// Parses address headers like `"Shah, Priya" <priya@stripe.com>, sam@x.com`.
enum EmailAddressParser {
    struct Address: Hashable { var name: String; var email: String }

    static func parse(_ header: String) -> [Address] {
        var out: [Address] = []
        var current = ""
        var inQuotes = false
        var depth = 0
        func flush() {
            let part = current.trimmingCharacters(in: .whitespaces)
            current = ""
            guard !part.isEmpty else { return }
            if let lt = part.lastIndex(of: "<"), let gt = part.lastIndex(of: ">"), lt < gt {
                let email = String(part[part.index(after: lt)..<gt]).trimmingCharacters(in: .whitespaces).lowercased()
                let name = part[..<lt].trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
                if email.contains("@") { out.append(.init(name: name, email: email)) }
            } else if part.contains("@") {
                out.append(.init(name: "", email: part.trimmingCharacters(in: CharacterSet(charactersIn: " <>\"")).lowercased()))
            }
        }
        for ch in header {
            if ch == "\"" { inQuotes.toggle() }
            if ch == "<" { depth += 1 }
            if ch == ">" { depth = max(0, depth - 1) }
            if ch == ",", !inQuotes, depth == 0 { flush() } else { current.append(ch) }
        }
        flush()
        return out
    }
}
