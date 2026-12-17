import Foundation
import Network

/// IMAP account presets. iCloud Mail and most providers need an app-specific password.
enum IMAPPreset: String, CaseIterable, Identifiable, Codable {
    case icloud, fastmail, yahoo, outlook, gmail, custom
    var id: String { rawValue }
    var title: String {
        switch self {
        case .icloud: "iCloud Mail"
        case .fastmail: "Fastmail"
        case .yahoo: "Yahoo Mail"
        case .outlook: "Outlook.com"
        case .gmail: "Gmail (app password)"
        case .custom: "Other (IMAP)"
        }
    }
    var host: String {
        switch self {
        case .icloud: "imap.mail.me.com"
        case .fastmail: "imap.fastmail.com"
        case .yahoo: "imap.mail.yahoo.com"
        case .outlook: "outlook.office365.com"
        case .gmail: "imap.gmail.com"
        case .custom: ""
        }
    }
    var passwordHelpURL: URL? {
        switch self {
        case .icloud: URL(string: "https://appleid.apple.com/account/manage")
        case .fastmail: URL(string: "https://app.fastmail.com/settings/security/devicekeys")
        case .yahoo: URL(string: "https://login.yahoo.com/account/security")
        case .gmail: URL(string: "https://myaccount.google.com/apppasswords")
        default: nil
        }
    }
}

struct IMAPAccount: Codable, Equatable {
    var preset: IMAPPreset
    var host: String
    var port: Int = 993
    var username: String
}

enum IMAPError: LocalizedError {
    case connection(String), login, command(String), timeout
    var errorDescription: String? {
        switch self {
        case .connection(let m): "Couldn't connect: \(m)"
        case .login: "The email or app-specific password was rejected."
        case .command(let m): "The mail server said: \(m)"
        case .timeout: "The mail server took too long to answer."
        }
    }
}

/// Tiny IMAP client over TLS (Network.framework). Only what we need: LOGIN, LIST, SELECT, UID SEARCH, UID FETCH ENVELOPE.
final class IMAPClient: @unchecked Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "contax.imap")
    private var buffer = Data()
    private var tagCounter = 0

    init(host: String, port: Int) {
        connection = NWConnection(host: .init(host), port: .init(integerLiteral: UInt16(port)), using: .tls)
    }

    func connect() async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            var resumed = false
            connection.stateUpdateHandler = { state in
                guard !resumed else { return }
                switch state {
                case .ready: resumed = true; cont.resume()
                case .failed(let e), .waiting(let e): resumed = true; cont.resume(throwing: IMAPError.connection(e.localizedDescription))
                default: break
                }
            }
            connection.start(queue: queue)
        }
        _ = try await readUntil { $0.contains("\r\n") } // greeting
    }

    func close() {
        connection.cancel()
    }

    /// Sends a tagged command and returns the full reply (untagged lines + literals + tagged status).
    @discardableResult
    func command(_ cmd: String, timeout: Double = 30) async throws -> String {
        tagCounter += 1
        let tag = "C\(tagCounter)"
        try await send("\(tag) \(cmd)\r\n")
        let reply = try await readUntil(timeout: timeout) { text in
            text.range(of: "\r\n\(tag) ") != nil || text.hasPrefix("\(tag) ")
        }
        let status = reply.components(separatedBy: "\r\n").last { $0.hasPrefix("\(tag) ") } ?? ""
        guard status.dropFirst(tag.count + 1).hasPrefix("OK") else {
            if cmd.hasPrefix("LOGIN") { throw IMAPError.login }
            throw IMAPError.command(String(status.dropFirst(tag.count + 1)))
        }
        return reply
    }

    private func send(_ text: String) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            connection.send(content: text.data(using: .utf8), completion: .contentProcessed { error in
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            })
        }
    }

    private func readUntil(timeout: Double = 30, _ done: @escaping (String) -> Bool) async throws -> String {
        let deadline = Date.now.addingTimeInterval(timeout)
        while true {
            // Done once the condition holds and the last line is complete. (A chunk can split a UTF-8
            // character, in which case decoding fails and we keep reading.)
            if let text = String(data: buffer, encoding: .utf8), text.hasSuffix("\r\n"), done(text) {
                buffer.removeAll()
                return text
            }
            if Date.now > deadline { throw IMAPError.timeout }
            try Task.checkCancellation()
            let chunk: Data = try await withCheckedThrowingContinuation { cont in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, error in
                    if let error { cont.resume(throwing: error) }
                    else if let data { cont.resume(returning: data) }
                    else if isComplete { cont.resume(throwing: IMAPError.connection("closed")) }
                    else { cont.resume(returning: Data()) }
                }
            }
            buffer.append(chunk)
        }
    }
}

/// Syncs Inbox (incoming) and Sent (outgoing) envelopes into touchpoints. Credentials in the Keychain.
enum IMAPConnector {
    static var account: IMAPAccount? {
        get { ConnectorKeychain.get("imap.account").flatMap { $0.data(using: .utf8) }.flatMap { try? JSONDecoder().decode(IMAPAccount.self, from: $0) } }
        set { ConnectorKeychain.set(newValue.flatMap { try? JSONEncoder().encode($0) }.flatMap { String(data: $0, encoding: .utf8) }, for: "imap.account") }
    }

    static func savePassword(_ password: String?) { ConnectorKeychain.set(password, for: "imap.password") }

    /// Verifies the login and remembers the account.
    static func connect(_ acct: IMAPAccount, password: String) async throws {
        let client = IMAPClient(host: acct.host, port: acct.port)
        defer { client.close() }
        try await client.connect()
        try await client.command("LOGIN \(IMAPParser.quote(acct.username)) \(IMAPParser.quote(password))")
        _ = try? await client.command("LOGOUT")
        account = acct
        savePassword(password)
        await MainActor.run {
            ConnectorStateStore.shared.update(.imap) { $0.enabled = true; $0.account = acct.username; $0.lastError = nil }
        }
    }

    static func disconnect() {
        account = nil
        savePassword(nil)
    }

    /// First sync reads a year of envelopes (metadata only). Accounts connected before the one-year
    /// look-back existed get it once, on their next sync.
    static let lookBackDays = 365

    static func sync(maxPerFolder: Int = 4000) async throws -> [ImportedTouchpoint] {
        guard let acct = account, let password = ConnectorKeychain.get("imap.password") else { return [] }
        let client = IMAPClient(host: acct.host, port: acct.port)
        defer { client.close() }
        try await client.connect()
        try await client.command("LOGIN \(IMAPParser.quote(acct.username)) \(IMAPParser.quote(password))")
        let list = IMAPParser.parseList((try? await client.command("LIST \"\" \"*\"")) ?? "")
        let sentName = list.first { $0.attributes.contains { $0.caseInsensitiveCompare("\\Sent") == .orderedSame } }?.name
            ?? list.first { ["sent messages", "sent", "sent items", "[gmail]/sent mail"].contains($0.name.lowercased()) }?.name
        var folders: [(name: String, outgoing: Bool)] = [("INBOX", false)]
        if let sentName { folders.append((sentName, true)) }

        var out: [ImportedTouchpoint] = []
        let state = ConnectorStateStore.shared.state(.imap)
        let me = acct.username.lowercased()
        let since = Calendar.current.date(byAdding: .day, value: -lookBackDays, to: .now)!
        let needsBackfill = state.cursors["backfill1y"] == nil
        for folder in folders {
            try Task.checkCancellation()
            let select = try await client.command("EXAMINE \(IMAPParser.quote(folder.name))")
            let validity = select.range(of: #"UIDVALIDITY (\d+)"#, options: .regularExpression).map { String(select[$0]).filter(\.isNumber) } ?? "0"
            let cursorKey = "\(folder.name)|\(validity)"
            let lastUID = Int(state.cursors[cursorKey] ?? "") ?? 0
            let searchCmd = lastUID > 0 ? "UID SEARCH UID \(lastUID + 1):*" : "UID SEARCH SINCE \(IMAPParser.searchDate(since))"
            let search = try await client.command(searchCmd)
            var uids = Array(IMAPParser.searchUIDs(search).filter { $0 > lastUID }.suffix(maxPerFolder))
            if needsBackfill, lastUID > 0 {
                // Older mail from before the first (90-day) sync; already-counted messages are skipped by ID.
                let older = try await client.command("UID SEARCH SINCE \(IMAPParser.searchDate(since)) UID 1:\(lastUID)")
                uids = Array(IMAPParser.searchUIDs(older).filter { $0 <= lastUID }.suffix(maxPerFolder)) + uids
            }
            var maxUID = lastUID
            for chunk in Array(uids).chunked(into: 200) {
                try Task.checkCancellation()
                let set = chunk.map(String.init).joined(separator: ",")
                let reply = try await client.command("UID FETCH \(set) (UID ENVELOPE INTERNALDATE)", timeout: 60)
                for env in IMAPParser.parseFetch(reply) {
                    maxUID = max(maxUID, env.uid)
                    let people = (folder.outgoing ? env.to + env.cc : env.from).filter { $0.email != me }
                    guard !people.isEmpty else { continue }
                    let id = env.messageID.isEmpty ? "\(cursorKey)#\(env.uid)" : env.messageID
                    out.append(ImportedTouchpoint(handles: people.map(\.email), names: people.map(\.name), date: env.date ?? .now,
                                                  channel: .email, direction: folder.outgoing ? .outgoing : .incoming,
                                                  source: .imap, externalID: id))
                }
            }
            ConnectorStateStore.shared.update(.imap) { $0.cursors[cursorKey] = String(maxUID) }
        }
        _ = try? await client.command("LOGOUT")
        if needsBackfill { ConnectorStateStore.shared.update(.imap) { $0.cursors["backfill1y"] = "1" } }
        return out
    }
}

extension IMAPParser {
    static func searchUIDs(_ reply: String) -> [Int] {
        reply.components(separatedBy: "\r\n")
            .filter { $0.hasPrefix("* SEARCH") }
            .flatMap { $0.dropFirst(8).split(separator: " ").compactMap { Int($0) } }
    }
}

extension Array {
    func chunked(into size: Int) -> [[Element]] {
        stride(from: 0, to: count, by: size).map { Array(self[$0..<Swift.min($0 + size, count)]) }
    }
}
