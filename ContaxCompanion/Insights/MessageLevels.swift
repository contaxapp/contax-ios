import Foundation

/// How much of your messages Contax for Mac reads. Chosen in onboarding and Settings; Metadata only by default.
enum DataLevel: String, CaseIterable, Identifiable, Codable, Sendable {
    /// Who, when and how often. No message text is ever read.
    case metadata
    /// Text is read on this Mac by a local open model; only short notes and a "lately" line sync.
    case insights
    /// Message text (text only) is copied into Contax's encrypted message store, for briefs and AI agents.
    case fullContent

    var id: String { rawValue }
    var title: String {
        switch self {
        case .metadata: "Metadata only"
        case .insights: "Insights"
        case .fullContent: "Full content"
        }
    }
    var summary: String {
        switch self {
        case .metadata: "Who, when and how often. Message text is never read."
        case .insights: "Contax reads your recent messages on this Mac to note things like new jobs, moves and promises. Messages never leave your Mac — only short notes sync to your iCloud. Processing uses " + InsightRuntime.processingCopy + "."
        case .fullContent: "Your full message history is copied into Contax on this Mac (encrypted) so Contax and AI agents on your devices can use it. Text only — no photos, videos, voice notes or files. Other people's messages are included; only you can see them."
        }
    }
    var readsText: Bool { self != .metadata }
    var rank: Int { switch self { case .metadata: 0; case .insights: 1; case .fullContent: 2 } }
}

/// Whose messages are read when the level reads text.
enum InsightScope: String, CaseIterable, Identifiable, Codable, Sendable {
    case coreAndCircle, chosen, everyone
    var id: String { rawValue }
    var title: String {
        switch self {
        case .coreAndCircle: "Core & Circle"
        case .chosen: "Chosen people"
        case .everyone: "Everyone I message"
        }
    }
    /// The seeded Core and Circle circles (DataStore.accessLevels).
    static let coreAndCircleIDs: Set<UUID> = [
        UUID(uuidString: "C0DE0001-0000-4000-8000-00000000C0DE")!,
        UUID(uuidString: "C0DE0002-0000-4000-8000-00000000C0DE")!,
    ]
}

/// The message settings, persisted in UserDefaults (settings only — never any message text).
struct MessageSettings: Equatable, Codable, Sendable {
    var level: DataLevel = .metadata
    var scope: InsightScope = .coreAndCircle
    var chosenPeople: Set<UUID> = []
    /// Full content: keep the message store on this Mac only (off = also syncs to your iPhone through iCloud).
    var keepOnMacOnly = false
    /// Insights window.
    var insightDays = 90

    var syncsMessages: Bool { level == .fullContent && !keepOnMacOnly }

    static let defaultsKey = "companion.messageSettings"

    static func load(_ d: UserDefaults = .standard) -> MessageSettings {
        guard let data = d.data(forKey: defaultsKey), let s = try? JSONDecoder().decode(MessageSettings.self, from: data) else { return .init() }
        return s
    }

    func save(_ d: UserDefaults = .standard) {
        d.set(try? JSONEncoder().encode(self), forKey: Self.defaultsKey)
    }

    /// Flags iPhones read from the shared iCloud key-value store.
    func publish(to kvs: NSUbiquitousKeyValueStore = .default) {
        kvs.set(level.rawValue, forKey: Self.kvsLevel)
        kvs.set(level.readsText, forKey: Self.kvsInsights)
        kvs.set(syncsMessages, forKey: Self.kvsMessagesSync)
        kvs.synchronize()
    }

    static let kvsLevel = "macCompanion.dataLevel"
    static let kvsInsights = "macCompanion.messageInsights"
    static let kvsMessagesSync = "macCompanion.messagesSync"
}

/// What changing the level needs from the user first.
enum LevelChange: Equatable {
    case none
    /// Turning on Full content: confirm, showing the estimated iCloud space (nil while unknown / Mac only).
    case confirmFullContent(estimatedBytes: Int64?)
    /// Leaving Full content: the stored text is deleted, after confirmation.
    case confirmDeleteStoredText(count: Int)

    static func required(from old: DataLevel, to new: DataLevel, storedMessages: Int, estimate: Int64?) -> LevelChange {
        if old == new { return .none }
        if new == .fullContent { return .confirmFullContent(estimatedBytes: estimate) }
        if old == .fullContent && storedMessages > 0 { return .confirmDeleteStoredText(count: storedMessages) }
        return .none
    }
}
