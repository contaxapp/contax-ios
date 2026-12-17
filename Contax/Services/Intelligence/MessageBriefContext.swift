import Foundation

/// "You message most days on WhatsApp; last talked today; you call about twice a week" — from real touchpoints.
enum TouchpointStats {
    struct Touch: Equatable {
        var date: Date
        var kind: InteractionKind
        var source: String?
    }

    struct Summary: Equatable {
        var messageFrequency: String?
        var channel: String?
        var lastTalked: String?
        var callFrequency: String?

        var isEmpty: Bool { messageFrequency == nil && lastTalked == nil && callFrequency == nil }

        /// For model context.
        var contextLine: String {
            var parts: [String] = []
            if let f = messageFrequency { parts.append("You message \(f)" + (channel.map { " on \($0)" } ?? "")) }
            if let l = lastTalked { parts.append("last talked \(l)") }
            if let c = callFrequency { parts.append("you call \(c)") }
            return parts.joined(separator: "; ")
        }

        /// For the template brief: "You message most days on WhatsApp and talked today. You call about twice a week."
        var sentence: String? {
            var out: [String] = []
            if let f = messageFrequency {
                out.append("You message \(f)" + (channel.map { " on \($0)" } ?? "") + (lastTalked.map { " and \($0 == "today" || $0 == "yesterday" ? "talked \($0)" : "last talked \($0)")" } ?? "") + ".")
            } else if let l = lastTalked {
                out.append("You last talked \(l).")
            }
            if let c = callFrequency { out.append("You call \(c).") }
            return out.isEmpty ? nil : out.joined(separator: " ")
        }
    }

    static func channelName(_ source: String?) -> String? {
        switch source ?? "" {
        case "whatsapp", "macWhatsApp": "WhatsApp"
        case "macMessages": "Messages"
        default: nil
        }
    }

    static func summarize(_ touches: [Touch], now: Date = .now, calendar: Calendar = .current) -> Summary {
        let contact = touches.filter { ![.note, .lifeEvent].contains($0.kind) && $0.date <= now.addingTimeInterval(3600) }
        var s = Summary()
        let monthAgo = calendar.date(byAdding: .day, value: -30, to: now) ?? now
        let recent = contact.filter { $0.date >= monthAgo }
        let messages = recent.filter { $0.kind == .message }
        let messageDays = Set(messages.map { calendar.startOfDay(for: $0.date) }).count
        switch messageDays {
        case 18...: s.messageFrequency = "most days"
        case 8..<18: s.messageFrequency = "a few times a week"
        case 4..<8: s.messageFrequency = "about once a week"
        case 1..<4: s.messageFrequency = "now and then"
        default: break
        }
        if !messages.isEmpty {
            var counts: [String: Int] = [:]
            for m in messages { if let c = channelName(m.source) { counts[c, default: 0] += 1 } }
            if let top = counts.max(by: { $0.value < $1.value }), Double(top.value) >= Double(messages.count) * 0.6 { s.channel = top.key }
        }
        if let last = contact.map(\.date).max() {
            let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: last), to: calendar.startOfDay(for: now)).day ?? 0
            s.lastTalked = days <= 0 ? "today" : days == 1 ? "yesterday" : days < 60 ? "\(days) days ago" : nil
        }
        let calls = recent.filter { $0.kind == .call || $0.kind == .video }.count
        let perWeek = Double(calls) / (30.0 / 7.0)
        switch perWeek {
        case 4.5...: s.callFrequency = "most days"
        case 2.5..<4.5: s.callFrequency = "a few times a week"
        case 1.5..<2.5: s.callFrequency = "about twice a week"
        case 0.7..<1.5: s.callFrequency = "about once a week"
        default: if calls > 0 { s.callFrequency = calls == 1 ? "now and then" : "a couple of times a month" }
        }
        return s
    }
}

extension Person {
    var touchpointStats: TouchpointStats.Summary {
        TouchpointStats.summarize(interactionList.compactMap { i in i.date.map { TouchpointStats.Touch(date: $0, kind: i.interactionKind, source: i.source) } })
    }

    /// The open loop to surface first: something you promised, or they asked for, newest first.
    var openLoopFacts: [Fact] {
        (factList + messageSuggestions).filter { ($0.kind?.isOpenLoop ?? false) && !(FactSource.isMessages($0.source) && $0.factStatus == .dismissed) }
            .sorted { ($0.evidenceDate ?? .distantPast) > ($1.evidenceDate ?? .distantPast) }
    }
}

/// Everything a relationship brief may use, split by where it may go.
///
/// `onDevice` adds message-derived suggestions, the "lately" line and retrieved message text, and is only ever
/// given to Apple's on-device model. `cloud` never contains any of those.
struct BriefContext: Equatable {
    var base: String
    var stats: String?
    /// High-confidence suggestions from messages, not yet accepted ("Work: Started at Acme").
    var suggestedFacts: [String] = []
    var lately: String?
    /// Retrieved message lines (Full content only). On-device only.
    var messages: [String] = []

    var onDevice: String {
        var lines = [base]
        if let stats, !stats.isEmpty { lines.append("Touchpoints: \(stats)") }
        lines += suggestedFacts.map { "From messages: \($0)" }
        if let lately { lines.append("Lately: \(lately)") }
        if !messages.isEmpty { lines.append("Recent messages (private):\n" + messages.joined(separator: "\n")) }
        return lines.joined(separator: "\n")
    }

    /// Safe for a cloud model: no message text, no "lately", no unaccepted message insights.
    var cloud: String {
        var lines = [base]
        if let stats, !stats.isEmpty { lines.append("Touchpoints: \(stats)") }
        return lines.joined(separator: "\n")
    }
}
