import Foundation

// Data contracts between the app and its extensions. Extensions never open the CloudKit-backed
// Core Data store; they exchange small JSON files through the App Group container instead.

// MARK: - Actions from widgets, Live Activities and controls

/// An action performed outside the app (interactive widget, Live Activity button, control).
/// Queued in the App Group and applied by the app the next time it runs (foreground, push or background refresh).
public struct PendingAction: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case markContacted
        case snooze
        case endConference
        case completeReminder
    }
    public var id = UUID()
    public var kind: Kind
    public var personID: UUID?
    public var reminderID: UUID?
    public var days: Int?
    public var date = Date()

    public init(kind: Kind, personID: UUID? = nil, reminderID: UUID? = nil, days: Int? = nil) {
        self.kind = kind; self.personID = personID; self.reminderID = reminderID; self.days = days
    }
}

public enum PendingActionQueue {
    static var url: URL { AppGroup.containerURL.appendingPathComponent("pending-actions.json") }
    private static let lock = NSLock()

    public static func enqueue(_ action: PendingAction) {
        lock.lock(); defer { lock.unlock() }
        var all = read()
        all.append(action)
        write(all)
    }

    /// Returns and clears all queued actions.
    public static func drain() -> [PendingAction] {
        lock.lock(); defer { lock.unlock() }
        let all = read()
        if !all.isEmpty { write([]) }
        return all
    }

    private static func read() -> [PendingAction] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([PendingAction].self, from: data)) ?? []
    }

    private static func write(_ actions: [PendingAction]) {
        if let data = try? JSONEncoder().encode(actions) { try? data.write(to: url, options: .atomic) }
    }
}

// MARK: - Share extension inbox

/// Something shared into Contax from another app ("Share to Contax").
public struct InboxItem: Codable, Hashable, Identifiable, Sendable {
    public enum Kind: String, Codable, Sendable { case text, vcard, image, url, whatsapp }
    public var id = UUID()
    public var kind: Kind
    /// Text / URL string, or the file name (in the inbox folder) for vcard/image.
    public var payload: String
    public var note: String = ""
    public var createdAt = Date()
    /// Original file name for shared files (a WhatsApp export's name says who the chat is with).
    public var fileName: String?

    public init(kind: Kind, payload: String, note: String = "", fileName: String? = nil) {
        self.kind = kind; self.payload = payload; self.note = note; self.fileName = fileName
    }
}

public enum ShareInbox {
    public static var folder: URL {
        let u = AppGroup.containerURL.appendingPathComponent("Inbox", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }
    static var indexURL: URL { folder.appendingPathComponent("index.json") }

    public static func add(_ item: InboxItem) {
        var all = items()
        all.append(item)
        if let data = try? JSONEncoder().encode(all) { try? data.write(to: indexURL, options: .atomic) }
    }

    /// Stores file data in the inbox and returns the file name to use as `payload`.
    public static func store(_ data: Data, ext: String) -> String {
        let name = UUID().uuidString + "." + ext
        try? data.write(to: folder.appendingPathComponent(name), options: .atomic)
        return name
    }

    public static func fileURL(for item: InboxItem) -> URL { folder.appendingPathComponent(item.payload) }

    public static func items() -> [InboxItem] {
        guard let data = try? Data(contentsOf: indexURL) else { return [] }
        return (try? JSONDecoder().decode([InboxItem].self, from: data)) ?? []
    }

    public static func remove(_ item: InboxItem) {
        let rest = items().filter { $0.id != item.id }
        if let data = try? JSONEncoder().encode(rest) { try? data.write(to: indexURL, options: .atomic) }
        if item.kind == .vcard || item.kind == .image || item.kind == .whatsapp { try? FileManager.default.removeItem(at: fileURL(for: item)) }
    }
}

// MARK: - Call Directory (caller ID)

/// Caller-ID labels for numbers that aren't in Apple Contacts (number-only "anonymous" contacts,
/// people shared by teammates, or everyone when write-back is off). iOS only shows Call Directory
/// labels for numbers that aren't already saved in Contacts.
public struct CallDirectoryEntry: Codable, Hashable, Sendable {
    /// E.164 digits without "+", e.g. 14155550134.
    public var number: Int64
    public var label: String
    public init(number: Int64, label: String) { self.number = number; self.label = label }
}

public enum CallDirectoryData {
    public static let extensionIdentifier = "app.contax.ios.calldirectory"
    static var url: URL { AppGroup.containerURL.appendingPathComponent("call-directory.json") }

    public static func save(_ entries: [CallDirectoryEntry]) {
        // CallKit requires ascending, unique numbers.
        var seen = Set<Int64>()
        let sorted = entries.sorted { $0.number < $1.number }.filter { seen.insert($0.number).inserted }
        if let data = try? JSONEncoder().encode(sorted) { try? data.write(to: url, options: .atomic) }
    }

    public static func load() -> [CallDirectoryEntry] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([CallDirectoryEntry].self, from: data)) ?? []
    }
}
