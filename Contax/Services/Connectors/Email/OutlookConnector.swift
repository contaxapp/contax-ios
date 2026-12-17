import Foundation

/// Outlook / Microsoft 365 via Microsoft Graph (`Mail.ReadBasic`: headers only, never bodies).
/// Needs an Azure app registration (public client, iOS redirect URI); the client ID goes in Info.plist `MSGraphClientID`.
enum OutlookConnector {
    static var clientID: String { Bundle.main.object(forInfoDictionaryKey: "MSGraphClientID") as? String ?? "" }
    static var isConfigured: Bool { !clientID.isEmpty }

    static var config: OAuthConfig {
        OAuthConfig(
            authURL: URL(string: "https://login.microsoftonline.com/common/oauth2/v2.0/authorize")!,
            tokenURL: URL(string: "https://login.microsoftonline.com/common/oauth2/v2.0/token")!,
            clientID: clientID,
            redirectURI: "msauth.app.contax.ios://auth",
            scopes: ["offline_access", "Mail.ReadBasic", "User.Read"],
            extraAuthParams: ["prompt": "select_account"])
    }

    @MainActor
    static func connect() async throws {
        let tokens = try await OAuthPKCE.shared.authorize(config)
        TokenStore.save(tokens, for: .outlook)
        let me = try? await get(URL(string: "https://graph.microsoft.com/v1.0/me?$select=mail,userPrincipalName")!, token: tokens.accessToken)
        let account = (me?["mail"] as? String) ?? (me?["userPrincipalName"] as? String)
        ConnectorStateStore.shared.update(.outlook) { $0.enabled = true; $0.account = account; $0.lastError = nil }
    }

    /// Fetches inbox + sent since the last sync (first run: 90 days), pages up to `maxPages` per folder.
    static func sync(maxPages: Int = 40) async throws -> [ImportedTouchpoint] {
        let token = try await TokenStore.validAccessToken(.outlook, config: config)
        let state = ConnectorStateStore.shared.state(.outlook)
        let iso = ISO8601DateFormatter()
        let since = state.cursors["since"].flatMap(iso.date(from:)) ?? Calendar.current.date(byAdding: .day, value: -90, to: .now)!
        let startedAt = Date.now
        var all: [ImportedTouchpoint] = []
        for folder in Folder.allCases {
            let field = folder == .inbox ? "receivedDateTime" : "sentDateTime"
            var comps = URLComponents(string: "https://graph.microsoft.com/v1.0/me/mailFolders/\(folder.rawValue)/messages")!
            comps.queryItems = [
                .init(name: "$select", value: "id,from,toRecipients,ccRecipients,receivedDateTime,sentDateTime"),
                .init(name: "$filter", value: "\(field) ge \(iso.string(from: since))"),
                .init(name: "$orderby", value: "\(field) desc"),
                .init(name: "$top", value: "50"),
            ]
            var next: URL? = comps.url
            var pages = 0
            while let url = next, pages < maxPages {
                try Task.checkCancellation()
                let data = try await getData(url, token: token)
                all += touchpoints(fromGraph: data, folder: folder, selfEmail: state.account)
                next = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["@odata.nextLink"].flatMap { $0 as? String }.flatMap(URL.init(string:))
                pages += 1
            }
        }
        ConnectorStateStore.shared.update(.outlook) { $0.cursors["since"] = iso.string(from: startedAt.addingTimeInterval(-3600)) }
        return all
    }

    enum Folder: String, CaseIterable { case inbox, sentitems }

    /// Maps a Graph `messages` page to touchpoints: received → incoming from sender; sent → outgoing to recipients.
    static func touchpoints(fromGraph data: Data, folder: Folder, selfEmail: String?) -> [ImportedTouchpoint] {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let messages = json["value"] as? [[String: Any]] else { return [] }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        let isoFrac = ISO8601DateFormatter()
        isoFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        func address(_ obj: Any?) -> EmailAddressParser.Address? {
            guard let ea = (obj as? [String: Any])?["emailAddress"] as? [String: Any], let a = ea["address"] as? String else { return nil }
            return .init(name: ea["name"] as? String ?? "", email: a.lowercased())
        }
        let me = selfEmail?.lowercased()
        return messages.compactMap { m in
            guard let id = m["id"] as? String else { return nil }
            let dateString = (folder == .inbox ? m["receivedDateTime"] : m["sentDateTime"]) as? String ?? ""
            let date = iso.date(from: dateString) ?? isoFrac.date(from: dateString) ?? .now
            let people: [EmailAddressParser.Address]
            if folder == .inbox {
                people = [address(m["from"])].compactMap { $0 }
            } else {
                people = ((m["toRecipients"] as? [Any] ?? []) + (m["ccRecipients"] as? [Any] ?? [])).compactMap(address)
            }
            let others = people.filter { $0.email != me }
            guard !others.isEmpty else { return nil }
            return ImportedTouchpoint(handles: others.map(\.email), names: others.map(\.name), date: date, channel: .email,
                                      direction: folder == .inbox ? .incoming : .outgoing, source: .outlook, externalID: id)
        }
    }

    private static func getData(_ url: URL, token: String) async throws -> Data {
        var req = URLRequest(url: url)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: req)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw OAuthError.tokenExchange("Graph \((response as? HTTPURLResponse)?.statusCode ?? 0)")
        }
        return data
    }

    private static func get(_ url: URL, token: String) async throws -> [String: Any]? {
        try JSONSerialization.jsonObject(with: try await getData(url, token: token)) as? [String: Any]
    }
}
