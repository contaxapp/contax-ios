import CoreData
import Foundation

// The rules behind For You, as pure functions over value types so they're testable without views.
// `ForYouBuilder` gathers the inputs on a background context; `ForYouModel` publishes the result.

// MARK: - Closeness

/// How close someone is, from what the user told Contax (partner, family, circles).
enum Closeness: Int, Comparable, Sendable {
    case partner = 0, family, core, circle, other

    static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }

    var isClose: Bool { self != .other }

    static func of(_ p: Person) -> Closeness {
        if p.isPartner { return .partner }
        if p.isFamilyMember { return .family }
        switch p.accessLevel?.accessRank {
        case 1: return .core
        case 2: return .circle
        default: return .other
        }
    }
}

// MARK: - Touchpoints as values

/// One interaction row, reduced to what the rules need.
struct Touch: Sendable, Equatable {
    enum Channel: Sendable { case message, call, meeting, other }
    enum Direction: Sendable { case incoming, outgoing, both, unknown }

    var date: Date
    var channel: Channel
    var direction: Direction
    var isGroup = false
    /// `Interaction.source` ("macWhatsApp", "whatsapp", "macMessages", "" = logged in Contax…).
    var source = ""

    /// You reached them. Rows logged in Contax itself ("Sent birthday wishes", a call from the app) have no
    /// direction and count as yours.
    var isOutgoing: Bool { direction == .outgoing || direction == .both || (direction == .unknown && source.isEmpty) }
    var isWhatsApp: Bool { source.lowercased().contains("whatsapp") }

    init(date: Date, channel: Channel, direction: Direction, isGroup: Bool = false, source: String = "") {
        self.date = date
        self.channel = channel
        self.direction = direction
        self.isGroup = isGroup
        self.source = source
    }

    /// From a dictionary-fetched `Interaction` row (keys: date, kind, direction, externalID, summary, source).
    init?(row: NSDictionary) {
        guard let date = row["date"] as? Date else { return nil }
        let kind = InteractionKind(rawValue: row["kind"] as? String ?? "")
        let channel: Channel = switch kind {
        case .message: .message
        case .call, .video: .call
        case .meeting: .meeting
        default: .other
        }
        let direction: Direction = switch row["direction"] as? String {
        case "in": .incoming
        case "out": .outgoing
        case "both": .both
        default: .unknown
        }
        self.init(date: date, channel: channel, direction: direction,
                  isGroup: Self.isGroupRow(externalID: row["externalID"] as? String, summary: row["summary"] as? String),
                  source: row["source"] as? String ?? "")
    }

    /// Group-chat rows: the Mac companion and the WhatsApp import key them `…:in:g<chatKey>` and title them "Group chat".
    static func isGroupRow(externalID: String?, summary: String?) -> Bool {
        (externalID ?? "").contains(":in:g") || summary == "Group chat"
    }

    static let fetchKeys = ["person", "date", "kind", "direction", "externalID", "summary", "source"]
}

// MARK: - Waiting on you

enum WaitingRule {
    /// Give the user a night before calling it "waiting".
    static let minimumAge: TimeInterval = 18 * 3600
    /// Older than this, it's not a reply any more.
    static let maximumAge: TimeInterval = 14 * 86_400

    /// Their latest 1:1 message, when it's the newest thing between you (no message from you and no call after
    /// it, nothing you logged since) and it's between ~18 hours and 14 days old. Group traffic never counts.
    static func pending(_ touches: [Touch], lastContactedAt: Date? = nil, now: Date = .now) -> Touch? {
        let direct = touches.filter { !$0.isGroup && $0.date <= now.addingTimeInterval(300) }
        guard let latest = direct.filter({ $0.channel == .message }).max(by: { $0.date < $1.date }),
              latest.direction == .incoming else { return nil }
        // WhatsApp splits a day into an "in" and an "out" row; a reply or a call at or after it answers it.
        let answered = direct.contains { t in
            t.date >= latest.date && t != latest && ((t.channel == .message && t.isOutgoing) || t.channel == .call || t.channel == .meeting)
        }
        if answered { return nil }
        if let manual = lastContactedAt, manual >= latest.date { return nil }
        let age = now.timeIntervalSince(latest.date)
        guard age > minimumAge, age < maximumAge else { return nil }
        return latest
    }

    /// iMessage rows collapse a day into one "both" row, which can't say who spoke last. With the synced
    /// message store, replaces that row with the day's last message from each side.
    static func splitBothRow(_ row: Touch, using messages: [(date: Date, fromMe: Bool)]) -> [Touch] {
        guard row.direction == .both, row.channel == .message else { return [row] }
        let day = Calendar.current.startOfDay(for: row.date)
        let sameDay = messages.filter { $0.date >= day && $0.date <= row.date.addingTimeInterval(60) }
        guard !sameDay.isEmpty else { return [row] }
        var out: [Touch] = []
        if let theirs = sameDay.filter({ !$0.fromMe }).map(\.date).max() {
            out.append(Touch(date: theirs, channel: .message, direction: .incoming, source: row.source))
        }
        if let mine = sameDay.filter(\.fromMe).map(\.date).max() {
            out.append(Touch(date: mine, channel: .message, direction: .outgoing, source: row.source))
        }
        return out.isEmpty ? [row] : out
    }

    /// "Rahul messaged you on WhatsApp 2 days ago".
    static func reason(firstName: String, touch: Touch, now: Date = .now) -> String {
        let verb = touch.isWhatsApp ? "messaged you on WhatsApp" : touch.source == "macMessages" ? "texted you" : "messaged you"
        return "\(firstName) \(verb) \(ForYouText.relativeDay(touch.date, now: now))"
    }
}

// MARK: - Drifting

enum DriftRule {
    /// Quiet for longer than 2.5× their usual gap, and at least a week.
    static func threshold(gap: Double) -> Double { max(2.5 * gap, 7) }

    static func isDrifting(daysSince: Int?, gap: Double?) -> Bool {
        guard let daysSince, let gap, gap > 0 else { return false }
        return Double(daysSince) > threshold(gap: gap)
    }

    /// Close enough to nudge: family or Core/Circle, or someone you talked to on 12+ days last year. Never your
    /// partner (you don't need a reminder) or anyone set to "never nudge".
    static func qualifies(closeness: Closeness, contactDaysLastYear: Int, neverNudge: Bool = false) -> Bool {
        guard closeness != .partner, !neverNudge else { return false }
        return closeness.isClose || contactDaysLastYear >= 12
    }

    /// "You usually talk to Rahul every week; it's been 5 weeks".
    static func reason(firstName: String, gap: Double, daysSince: Int) -> String {
        "You usually talk to \(firstName) \(rhythm(gap)); it's been \(ForYouText.span(days: daysSince))"
    }

    static func rhythm(_ gap: Double) -> String {
        switch gap {
        case ..<1.6: "every day"
        case ..<4.5: "every few days"
        case ..<10: "every week"
        case ..<20: "every couple of weeks"
        case ..<45: "every month"
        case ..<100: "every couple of months"
        default: "a few times a year"
        }
    }
}

// MARK: - Celebrations: would you actually wish them?

struct CelebrationReason: Equatable, Sendable {
    enum Kind: Equatable, Sendable { case wishedBefore(year: Int), talksOften, close, recentContact, alwaysRemind }
    let kind: Kind
    let text: String
}

enum CelebrationRule {
    /// Why you'd wish them, or nil when you probably wouldn't (no notification, not on For You).
    ///
    /// Yes when any of: partner, family, Core or Circle; a 1:1 message or call in the last 12 months; you messaged
    /// or called them within a day of this date in an earlier year; or "Always remind me" is on.
    static func reason(firstName: String, month: Int, day: Int, occurrence: Date, closeness: Closeness,
                       alwaysRemind: Bool, touches: [Touch], now: Date = .now, calendar: Calendar = .current) -> CelebrationReason? {
        let direct = touches.filter { !$0.isGroup && ($0.channel == .message || $0.channel == .call) && $0.date <= now }
        let yearAgo = calendar.date(byAdding: .day, value: -365, to: now) ?? now
        let lastYear = direct.filter { $0.date >= yearAgo }
        let contactDays = Set(lastYear.map { calendar.startOfDay(for: $0.date) }).count
        let wished = wishedYear(month: month, day: day, before: occurrence, touches: direct, calendar: calendar)
        let thisYear = calendar.component(.year, from: occurrence)

        if contactDays >= 40 { return .init(kind: .talksOften, text: "You talk most weeks") }
        if let y = wished {
            return .init(kind: .wishedBefore(year: y), text: y == thisYear - 1 ? "You wished \(firstName) last year" : "You wished \(firstName) in \(y)")
        }
        if contactDays >= 12 { return .init(kind: .talksOften, text: "You talk most months") }
        switch closeness {
        case .partner: return .init(kind: .close, text: "Your partner")
        case .family: return .init(kind: .close, text: "Family")
        case .core: return .init(kind: .close, text: "In your Core circle")
        case .circle: return .init(kind: .close, text: "In your Circle")
        case .other: break
        }
        if let last = lastYear.map(\.date).max() {
            return .init(kind: .recentContact, text: "You last talked \(ForYouText.relativeDay(last, now: now))")
        }
        if alwaysRemind { return .init(kind: .alwaysRemind, text: "You asked to always be reminded") }
        return nil
    }

    /// The latest earlier year in which you messaged or called them within a day of this date.
    static func wishedYear(month: Int, day: Int, before occurrence: Date, touches: [Touch], calendar: Calendar = .current) -> Int? {
        let outgoing = touches.filter { $0.isOutgoing && !$0.isGroup && ($0.channel == .message || $0.channel == .call) && $0.date < calendar.startOfDay(for: occurrence).addingTimeInterval(-2 * 86_400) }
        guard !outgoing.isEmpty else { return nil }
        // Local calendar days (era ordinals drift by one east of UTC at midnight).
        let days = Set(outgoing.map { calendar.startOfDay(for: $0.date) })
        let year = calendar.component(.year, from: occurrence)
        for y in stride(from: year - 1, through: year - 8, by: -1) {
            // 29 Feb in a common year: the 28th.
            var comps = DateComponents(year: y, month: month, day: day)
            if calendar.date(from: comps).map({ calendar.component(.month, from: $0) != month }) ?? true { comps.day = day - 1 }
            comps.hour = 12
            guard let noon = calendar.date(from: comps) else { continue }
            let target = calendar.startOfDay(for: noon)
            let window = [-1, 0, 1].compactMap { calendar.date(byAdding: .day, value: $0, to: target).map(calendar.startOfDay) }
            if window.contains(where: days.contains) { return y }
        }
        return nil
    }
}

// MARK: - Text

enum ForYouText {
    /// "today", "yesterday", "3 days ago", "last week", "in March".
    static func relativeDay(_ date: Date, now: Date = .now, calendar: Calendar = .current) -> String {
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day ?? 0
        switch days {
        case ..<1: return "earlier today"
        case 1: return "yesterday"
        case 2..<14: return "\(days) days ago"
        case 14..<60: return "\(days / 7) weeks ago"
        case 60..<365: return "in " + date.formatted(.dateTime.month(.wide))
        default: return "in " + date.formatted(.dateTime.month(.wide).year())
        }
    }

    /// "9 days", "5 weeks", "4 months", "2 years".
    static func span(days: Int) -> String {
        switch days {
        case ..<14: return "\(days) days"
        case 14..<60: return "\(days / 7) weeks"
        case 60..<365: return "\(days / 30) months"
        default:
            let y = days / 365
            return y == 1 ? "over a year" : "\(y) years"
        }
    }

    /// "Today", "Tomorrow", "Friday".
    static func dayName(_ date: Date, now: Date = .now, calendar: Calendar = .current) -> String {
        let d = calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: date)).day ?? 0
        return d == 0 ? "Today" : d == 1 ? "Tomorrow" : date.formatted(.dateTime.weekday(.wide))
    }

    /// Short codes, alphanumeric sender IDs ("VM-HDFCBK") and number-only entries: not a person you'd reply to.
    static func looksTransactional(given: String, family: String, nickname: String, organization: String, phones: [String]) -> Bool {
        let name = [given, family].filter { !$0.isEmpty }.joined(separator: " ").trimmingCharacters(in: .whitespaces)
        if name.isEmpty && nickname.isEmpty { return true }
        let shown = name.isEmpty ? nickname : name
        if shown.contains(where: \.isNumber) { return true }
        if shown.range(of: #"^[A-Z]{2}-[A-Z0-9]{3,}"#, options: .regularExpression) != nil { return true }
        let digits = phones.map { $0.filter(\.isNumber) }
        if !digits.isEmpty, digits.allSatisfy({ $0.count > 0 && $0.count < 7 }) { return true }
        let lower = shown.lowercased()
        let business = ["bank", "otp", "support", "customer care", "delivery", "noreply", "no-reply", "alerts", "pvt", "ltd", "services"]
        return business.contains { lower.contains($0) }
    }
}
