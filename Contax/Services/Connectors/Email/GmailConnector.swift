import Foundation

/// Gmail via the Gmail API with the `gmail.metadata` scope (headers and labels only, never bodies).
/// Needs an iOS OAuth client in Google Cloud; its client ID goes in Info.plist `GoogleOAuthClientID`.
/// Note: `gmail.metadata` is a restricted scope; a public launch needs Google's verification.
enum GmailConnector {
    static var clientID: String { Bundle.main.object(forInfoDictionaryKey: "GoogleOAuthClientID") as? String ?? "" }
    static var isConfigured: Bool { !clientID.isEmpty }

    /// Google iOS clients use the reversed client ID as the redirect scheme.
    static var redirectURI: String {
        let reversed = clientID.split(separator: ".").reversed().joined(separator: ".")
        return "\(reversed):/oauth2redirect"
    }

    static var config: OAuthConfig {
        OAuthConfig(
            authURL: URL(string: "https://accounts.google.com/o/oauth2/v2/auth")!,
            tokenURL: URL(string: "https://oauth2.googleapis.com/token")!,
            clientID: clientID,
            redirectURI: redirectURI,
            scopes: ["https://www.googleapis.com/auth/gmail.metadata"],
            extraAuthParams: ["access_type": "offline", "prompt": "consent"])
    }

    static let api = "https://gmail.googleapis.com/gmail/v1/users/me"

    @MainActor
    static func connect() async throws {
        let tokens = try await OAuthPKCE.shared.authorize(config)
        TokenStore.save(tokens, for: .gmail)
        let profile = try? await getJSON(URL(string: "\(api)/profile")!, token: tokens.accessToken)
        ConnectorStateStore.shared.update(.gmail) { $0.enabled = true; $0.account = profile?["emailAddress"] as? String; $0.lastError = nil }
    }

    /// First run lists the last 90 days; later runs use the History API from the stored historyId.
    static func sync(maxMessages: Int = 1500) async throws -> [ImportedTouchpoint] {
        let token = try await TokenStore.validAccessToken(.gmail, config: config)
        let state = ConnectorStateStore.shared.state(.gmail)
        let profile = try await getJSON(URL(string: "\(api)/profile")!, token: token)
        let currentHistory = (profile?["historyId"] as? String) ?? ""

        var ids: [String] = []
        if let start = state.cursors["historyId"], !start.isEmpty {
            do {
                ids = try await historyMessageIDs(since: start, token: token, limit: maxMessages)
            } catch GmailError.historyExpired {
                ids = try await listMessageIDs(query: "newer_than:7d", token: token, limit: maxMessages)
            }
        } else {
            ids = try await listMessageIDs(query: "newer_than:90d", token: token, limit: maxMessages)
        }
        let unseen = ids.filter { !ConnectorStateStore.shared.hasSeen("gmail:\($0)") }
        let selfEmail = state.account ?? (profile?["emailAddress"] as? String)

        // Bounded concurrency (8) for per-message metadata fetches.
        var result: [ImportedTouchpoint] = []
        try await withThrowingTaskGroup(of: [ImportedTouchpoint].self) { group in
            var iterator = unseen.makeIterator()
            func addNext() -> Bool {
                guard let id = iterator.next() else { return false }
                group.addTask {
                    var comps = URLComponents(string: "\(api)/messages/\(id)")!
                    comps.queryItems = [.init(name: "format", value: "metadata")] + ["From", "To", "Cc", "Date"].map { .init(name: "metadataHeaders", value: $0) }
                    guard let data = try? await getData(comps.url!, token: token) else { return [] }
                    return touchpoints(fromGmailMessage: data, selfEmail: selfEmail)
                }
                return true
            }
            for _ in 0..<8 { if !addNext() { break } }
            while let tps = try await group.next() {
                result += tps
                try Task.checkCancellation()
                _ = addNext()
            }
        }
        if !currentHistory.isEmpty { ConnectorStateStore.shared.update(.gmail) { $0.cursors["historyId"] = currentHistory } }
        return result
    }

    enum GmailError: Error { case historyExpired }

    static func listMessageIDs(query: String, token: String, limit: Int) async throws -> [String] {
        var ids: [String] = []
        var pageToken: String?
        repeat {
            var comps = URLComponents(string: "\(api)/messages")!
            comps.queryItems = [.init(name: "q", value: query), .init(name: "maxResults", value: "500")]
            if let pageToken { comps.queryItems?.append(.init(name: "pageToken", value: pageToken)) }
            let json = try await getJSON(comps.url!, token: token)
            ids += ((json?["messages"] as? [[String: Any]]) ?? []).compactMap { $0["id"] as? String }
            pageToken = json?["nextPageToken"] as? String
        } while pageToken != nil && ids.count < limit
        return Array(ids.prefix(limit))
    }

    static func historyMessageIDs(since historyId: String, token: String, limit: Int) async throws -> [String] {
        var ids: [String] = []
        var pageToken: String?
        repeat {
            var comps = URLComponents(string: "\(api)/history")!
            comps.queryItems = [.init(name: "startHistoryId", value: historyId), .init(name: "historyTypes", value: "messageAdded")]
            if let pageToken { comps.queryItems?.append(.init(name: "pageToken", value: pageToken)) }
            var req = URLRequest(url: comps.url!)
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            let (data, response) = try await URLSession.shared.data(for: req)
            if (response as? HTTPURLResponse)?.statusCode == 404 { throw GmailError.historyExpired }
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            for h in (json?["history"] as? [[String: Any]]) ?? [] {
                for added in (h["messagesAdded"] as? [[String: Any]]) ?? [] {
                    if let id = (added["message"] as? [String: Any])?["id"] as? String { ids.append(id) }
                }
            }
            pageToken = json?["nextPageToken"] as? String
        } while pageToken != nil && ids.count < limit
        return Array(Set(ids))
    }

    /// Maps one `format=metadata` message: SENT label → outgoing to To/Cc; otherwise incoming from From.
    static func touchpoints(fromGmailMessage data: Data, selfEmail: String?) -> [ImportedTouchpoint] {
        guard let m = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], let id = m["id"] as? String else { return [] }
        let labels = Set(m["labelIds"] as? [String] ?? [])
        if labels.contains("SPAM") || labels.contains("TRASH") || labels.contains("CATEGORY_PROMOTIONS") { return [] }
        let headers = ((m["payload"] as? [String: Any])?["headers"] as? [[String: Any]]) ?? []
        func header(_ name: String) -> String {
            headers.first { ($0["name"] as? String)?.lowercased() == name.lowercased() }?["value"] as? String ?? ""
        }
        let date: Date = {
            if let ms = Double(m["internalDate"] as? String ?? "") { return Date(timeIntervalSince1970: ms / 1000) }
            return .now
        }()
        let sent = labels.contains("SENT")
        let me = selfEmail?.lowercased()
        let people = (sent ? EmailAddressParser.parse(header("To")) + EmailAddressParser.parse(header("Cc"))
                           : EmailAddressParser.parse(header("From"))).filter { $0.email != me }
        guard !people.isEmpty else { return [] }
        return [ImportedTouchpoint(handles: people.map(\.email), names: people.map(\.name), date: date, channel: .email,
                                   direction: sent ? .outgoing : .incoming, source: .gmail, externalID: id)]
    }

    private static func getData(_ url: URL, token: String) async throws -> Data {
        var req = URLRequest(url: url)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: req)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw OAuthError.tokenExchange("Gmail \((response as? HTTPURLResponse)?.statusCode ?? 0)")
        }
        return data
    }

    private static func getJSON(_ url: URL, token: String) async throws -> [String: Any]? {
        try JSONSerialization.jsonObject(with: try await getData(url, token: token)) as? [String: Any]
    }
}
