import CoreData
import Foundation

// Briefing items that aren't about one person: "At <event>? Turn on event mode" in Today, and the
// seasonal Year in People recap. Both are ordinary items, so they share the eight-item cap, Done and Not now.

// MARK: - Year in People

enum YearInPeopleSeason {
    /// The year a recap opened today shows: last year in January, otherwise this one.
    static func defaultYear(now: Date = .now, calendar: Calendar = .current) -> Int {
        let year = calendar.component(.year, from: now)
        return calendar.component(.month, from: now) == 1 ? year - 1 : year
    }

    /// The year For You offers a recap of today, or nil. December and January, and the week after the
    /// anniversary of your first day with Contax.
    static func offeredYear(now: Date = .now, firstUse: Date?, calendar: Calendar = .current) -> Int? {
        let month = calendar.component(.month, from: now)
        if month == 12 || month == 1 { return defaultYear(now: now, calendar: calendar) }
        guard let firstUse else { return nil }
        let start = calendar.startOfDay(for: firstUse), today = calendar.startOfDay(for: now)
        guard let years = calendar.dateComponents([.year], from: start, to: today).year, years >= 1,
              let anniversary = calendar.date(byAdding: .year, value: years, to: start),
              let days = calendar.dateComponents([.day], from: anniversary, to: today).day,
              (0..<7).contains(days) else { return nil }
        return defaultYear(now: now, calendar: calendar)
    }
}

// MARK: - Event mode

enum EventModeDetector {
    struct Event: Sendable, Equatable {
        var id: String
        var title: String
        var start: Date
        var end: Date
    }

    private static let words: Set<String> = [
        "conference", "conf", "summit", "expo", "convention", "symposium", "congress", "meetup", "hackathon",
        "forum", "festival", "fest", "devday", "tradeshow", "unconference", "bootcamp",
    ]
    private static let phrases = ["trade show", "dev day", "demo day", "meet-up", "world tour", "tech week", "startup week"]

    /// "SaaStr Annual Summit", "RubyConf", "Founders Meetup": a title that reads like an event you'd meet people at.
    static func looksLikeEvent(_ title: String) -> Bool {
        let t = title.lowercased()
        if phrases.contains(where: { t.contains($0) }) { return true }
        let tokens = t.split { !$0.isLetter && !$0.isNumber }.map(String.init)
        return tokens.contains { words.contains($0) || ($0.count > 4 && ($0.hasSuffix("conf") || $0.hasSuffix("summit"))) }
    }

    /// Today's event to offer event mode for: the earliest one that looks like an event and hasn't ended.
    static func pick(_ events: [Event], now: Date = .now, calendar: Calendar = .current) -> Event? {
        let dayStart = calendar.startOfDay(for: now)
        guard let dayEnd = calendar.date(byAdding: .day, value: 1, to: dayStart) else { return nil }
        return events
            .filter { $0.end > now && $0.start < dayEnd && looksLikeEvent($0.title) }
            .min { $0.start < $1.start }
    }

    /// The event's name without dates or years tacked on ("Web Summit 2026 (Day 2)" → "Web Summit").
    static func cleanName(_ title: String) -> String {
        var t = title.replacingOccurrences(of: #"\s*[\(\[][^\)\]]*[\)\]]"#, with: "", options: .regularExpression)
        t = t.replacingOccurrences(of: #"\s*[-–—:|·]?\s*\b(19|20)\d{2}\b"#, with: "", options: .regularExpression)
        t = t.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "-–—:|·")))
        return t.isEmpty ? title.trimmingCharacters(in: .whitespaces) : t
    }
}

// MARK: - Items

extension ForYouItem {
    /// "At Web Summit? Turn on event mode", in Today.
    static func eventMode(_ event: EventModeDetector.Event, now: Date = .now) -> ForYouItem {
        let name = EventModeDetector.cleanName(event.title)
        let day = Int(Calendar.current.startOfDay(for: now).timeIntervalSince1970)
        var item = ForYouItem(id: "eventMode:\(event.id):\(day)", kind: .meeting, personID: NSManagedObjectID(), personUUID: UUID(),
                              firstName: "", name: name, title: "At \(name)?",
                              reason: "Turn on event mode and everyone you add is tagged with \(name).", date: event.start)
        item.symbol = "ticket.fill"
        item.special = .eventMode(name)
        item.eventID = event.id
        return item
    }

    /// "Your 2026 in people", a seasonal look back.
    static func yearInPeople(_ year: Int, now: Date = .now) -> ForYouItem {
        var item = ForYouItem(id: "yearInPeople:\(year)", kind: .lookBack, personID: NSManagedObjectID(), personUUID: UUID(),
                              firstName: "", name: "Year in People", title: "Your \(String(year)) in people",
                              reason: "Who you met, who you kept close, and the moments in between.", date: now)
        item.symbol = "sparkles"
        item.special = .yearInPeople(year)
        return item
    }
}
