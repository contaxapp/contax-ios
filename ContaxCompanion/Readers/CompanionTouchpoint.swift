import CryptoKit
import Foundation

/// Where a companion touchpoint was read from.
enum CompanionSource: String, CaseIterable, Codable, Sendable, Identifiable {
    case messages, calls, whatsapp
    var id: String { rawValue }

    var title: String {
        switch self {
        case .messages: "Messages"
        case .calls: "Calls"
        case .whatsapp: "WhatsApp"
        }
    }

    var symbol: String {
        switch self {
        case .messages: "message.fill"
        case .calls: "phone.fill"
        case .whatsapp: "bubble.left.and.text.bubble.right.fill"
        }
    }
}

/// A neutral, metadata-only touchpoint. Never carries message text, attachments or call contents.
///
/// Message-style touchpoints (Messages, WhatsApp chats) are **absolute per-day totals**: a re-scan of the
/// same day yields the same `externalID` with an equal or higher `count`, so consumers should keep the
/// highest count rather than add. Calls are one touchpoint per call record.
struct CompanionTouchpoint: Hashable, Sendable {
    enum Channel: String, Sendable { case message, call, video }
    enum Direction: String, Sendable { case incoming = "in", outgoing = "out", both }

    /// The other parties' handles: E.164-ish phone numbers ("+15551234567") or lowercased emails.
    var handles: [String]
    /// Display names, only when the source has no usable handle (WhatsApp privacy IDs). Used as a matching fallback.
    var names: [String] = []
    /// The latest moment in the bucket (messages) or the call start (calls).
    var date: Date
    var channel: Channel
    var direction: Direction
    /// Messages in the day bucket; 1 for calls.
    var count: Int
    /// Message-style touchpoints: how many of `count` they sent and you sent.
    var incomingCount: Int = 0
    var outgoingCount: Int = 0
    var durationSeconds: Int = 0
    var isGroup: Bool = false
    /// Group chats: a stable, hashed chat key (same for every sender in that chat).
    var groupKey: String? = nil
    /// Calls only: false for missed / unanswered calls.
    var answered: Bool = true
    var source: CompanionSource
    /// Deterministic across re-runs and across Macs reading the same synced history.
    var externalID: String
    /// "yyyy-MM-dd" of the bucket in the reader's time zone (message-style touchpoints).
    var day: String? = nil
}

/// A per-source incremental position. Stored by the app between scans.
struct ReaderCursor: Codable, Equatable, Sendable {
    /// Highest primary key (ROWID / Z_PK) already read.
    var lastRowID: Int64 = 0
    /// Secondary table position (WhatsApp call events).
    var lastSecondaryRowID: Int64? = nil
}

struct ReaderResult: Sendable {
    var touchpoints: [CompanionTouchpoint]
    var cursor: ReaderCursor
    /// Raw rows looked at (after filtering out tapbacks / system rows).
    var rowsRead: Int
}

/// Shared helpers for normalizing handles and building stable IDs.
enum CompanionIDs {
    /// Phones → "+digits" (or bare digits when no country code was stored); emails → lowercased.
    static func normalizeHandle(_ raw: String) -> String? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for prefix in ["mailto:", "tel:", "sms:"] where s.hasPrefix(prefix) { s.removeFirst(prefix.count) }
        if s.isEmpty { return nil }
        if s.contains("@") { return s }
        let digits = s.filter(\.isNumber)
        guard digits.count >= 3 else { return nil }
        return s.hasPrefix("+") ? "+" + digits : digits
    }

    /// A short, stable, non-reversible token so raw handles never end up inside synced IDs.
    static func token(_ s: String) -> String {
        let d = SHA256.hash(data: Data(s.utf8))
        return d.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    static func dayFormatter(_ tz: TimeZone) -> DateFormatter {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = tz
        f.dateFormat = "yyyy-MM-dd"
        return f
    }
}

/// Collapses individual message rows into per-(key, day) buckets.
///
/// 1:1 conversations bucket per other person. Group chats bucket per (chat, sender): only people who
/// actually wrote that day get a touchpoint, and it reads "both" when you also posted in that chat that day.
struct DayBucketer {
    struct Bucket {
        var handles: [String]
        var names: [String] = []
        var isGroup: Bool
        var groupKey: String?
        var latest: Date
        var incoming = 0
        var outgoing = 0
        var day: String
    }

    private(set) var buckets: [String: Bucket] = [:]
    /// "groupKey:day" for group chats where you posted.
    private var myGroupDays = Set<String>()
    private let formatter: DateFormatter

    init(timeZone: TimeZone) { formatter = CompanionIDs.dayFormatter(timeZone) }

    func day(for date: Date) -> String { formatter.string(from: date) }

    mutating func add(key: String, handles: [String], names: [String] = [], isGroup: Bool = false, groupKey: String? = nil, date: Date, fromMe: Bool) {
        let d = day(for: date)
        let id = "\(key):\(d)"
        var b = buckets[id] ?? Bucket(handles: handles, names: names, isGroup: isGroup, groupKey: groupKey, latest: date, day: d)
        b.latest = max(b.latest, date)
        for h in handles where !b.handles.contains(h) { b.handles.append(h) }
        if fromMe { b.outgoing += 1 } else { b.incoming += 1 }
        buckets[id] = b
    }

    /// You posted in a group chat (not attributed to anyone; turns that day's group touchpoints into "both").
    mutating func markMine(groupKey: String, date: Date) {
        myGroupDays.insert("\(groupKey):\(day(for: date))")
    }

    func touchpoints(source: CompanionSource, idPrefix: String) -> [CompanionTouchpoint] {
        buckets.compactMap { id, b -> CompanionTouchpoint? in
            guard !b.handles.isEmpty || !b.names.isEmpty else { return nil }
            let iPosted = b.outgoing > 0 || (b.groupKey.map { myGroupDays.contains("\($0):\(b.day)") } ?? false)
            let dir: CompanionTouchpoint.Direction = b.incoming > 0 && iPosted ? .both : b.incoming > 0 ? .incoming : .outgoing
            return CompanionTouchpoint(handles: b.handles.sorted(), names: b.names, date: b.latest, channel: .message, direction: dir,
                                       count: b.incoming + b.outgoing, incomingCount: b.incoming, outgoingCount: b.outgoing,
                                       isGroup: b.isGroup, groupKey: b.groupKey, source: source,
                                       externalID: "\(idPrefix):\(id)", day: b.day)
        }
        .sorted { ($0.date, $0.externalID) < ($1.date, $1.externalID) }
    }
}

/// Guards against silently importing garbage when an app changes its database format.
/// Readers don't guess: if required tables/columns are missing or the data looks wrong, they throw
/// `CompanionReadError.unsupportedSchema` and the app stops importing from that source.
struct PlausibilityCheck {
    /// WhatsApp launched in 2009; iMessage in 2011. Nothing real predates that.
    static let earliest = Date(timeIntervalSince1970: 1_230_768_000) // 2009-01-01
    var now: Date = .now
    private(set) var good = 0
    private(set) var bad = 0

    init(now: Date = .now) { self.now = now }

    /// Returns true when the row's date is usable.
    mutating func accept(_ date: Date) -> Bool {
        if date >= Self.earliest && date <= now.addingTimeInterval(86_400) { good += 1; return true }
        bad += 1
        return false
    }

    /// Up to 1% of odd rows are tolerated (and skipped); more than that means we're misreading the format.
    func validate(_ what: String) throws {
        let total = good + bad
        if bad > 0 && Double(bad) > Double(total) * 0.01 {
            throw CompanionReadError.unsupportedSchema("\(what): \(bad) of \(total) dates out of range")
        }
    }

    /// A first full read of a sizeable database that finds no rows at all means the query no longer fits it.
    static func requireRows(_ rows: Int, rawRowCount: Int64, isFirstRead: Bool, what: String) throws {
        if isFirstRead && rows == 0 && rawRowCount > 50 {
            throw CompanionReadError.unsupportedSchema("\(what): \(rawRowCount) rows but none readable")
        }
    }

    static func require(_ needed: Set<String>, in columns: Set<String>, table: String) throws {
        let missing = needed.subtracting(columns)
        if !missing.isEmpty {
            throw CompanionReadError.unsupportedSchema("\(table) missing \(missing.sorted().joined(separator: ", "))")
        }
    }
}
