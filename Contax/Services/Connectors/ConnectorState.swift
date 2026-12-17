import Foundation
import Security

/// Per-device state for each connector: on/off, last sync, sync cursors, and the message IDs
/// already counted (so re-scans never double-count). Stored in Application Support, never synced.
struct ConnectorState: Codable, Equatable {
    var enabled = false
    var lastSync: Date?
    var importedCount = 0
    var lastError: String?
    /// Source-specific cursors: Gmail historyId, Outlook "since" dates, IMAP last UID per folder…
    var cursors: [String: String] = [:]
    /// Account label shown in the UI (email address).
    var account: String?
}

final class ConnectorStateStore: @unchecked Sendable {
    static let shared = ConnectorStateStore()

    private let queue = DispatchQueue(label: "contax.connectors")
    private var states: [ConnectorSource: ConnectorState] = [:]
    private var seen = Set<String>()
    private let stateURL: URL
    private let seenURL: URL
    private static let seenLimit = 50_000

    init(directory: URL? = nil) {
        let dir = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Contax/Connectors", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        stateURL = dir.appendingPathComponent("state.json")
        seenURL = dir.appendingPathComponent("seen.json")
        if let d = try? Data(contentsOf: stateURL), let s = try? JSONDecoder().decode([ConnectorSource: ConnectorState].self, from: d) { states = s }
        if let d = try? Data(contentsOf: seenURL), let s = try? JSONDecoder().decode([String].self, from: d) { seen = Set(s) }
    }

    func state(_ source: ConnectorSource) -> ConnectorState { queue.sync { states[source] ?? ConnectorState() } }

    func update(_ source: ConnectorSource, _ change: (inout ConnectorState) -> Void) {
        queue.sync {
            var s = states[source] ?? ConnectorState()
            change(&s)
            states[source] = s
        }
        persist()
    }

    func hasSeen(_ key: String) -> Bool { queue.sync { seen.contains(key) } }

    func markSeen(_ key: String) {
        queue.sync {
            seen.insert(key)
            if seen.count > Self.seenLimit { seen = Set(seen.shuffled().prefix(Self.seenLimit * 3 / 4)) }
        }
    }

    /// Forgets everything about a source (on disconnect).
    func reset(_ source: ConnectorSource) {
        queue.sync {
            states[source] = ConnectorState()
            seen = seen.filter { !$0.hasPrefix(source.rawValue + ":") }
        }
        persist()
    }

    func persist() {
        let (s, k) = queue.sync { (states, Array(seen)) }
        if let d = try? JSONEncoder().encode(s) { try? d.write(to: stateURL, options: .atomic) }
        if let d = try? JSONEncoder().encode(k) { try? d.write(to: seenURL, options: .atomic) }
    }
}

/// Minimal Keychain wrapper for connector secrets (OAuth tokens, IMAP app passwords).
enum ConnectorKeychain {
    private static let service = "app.contax.ios.connectors"

    static func set(_ value: String?, for key: String) {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: key]
        SecItemDelete(base as CFDictionary)
        guard let value, let data = value.data(using: .utf8) else { return }
        var add = base
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }

    static func get(_ key: String) -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: key, kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
