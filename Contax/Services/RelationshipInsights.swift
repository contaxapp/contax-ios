import Foundation
import SwiftUI
#if canImport(FoundationModels)
import FoundationModels
#endif

// MARK: - Warmth

extension Person {
    /// 0 (cold) … 1 (warm). Decays with time since you last connected, relative to the person's
    /// circle cadence (or a year when no cadence is set). Shown as the warmth ring and drives Orbit.
    var warmth: Double {
        let interval = Double(effectiveReconnectDays > 0 ? effectiveReconnectDays : 365)
        let days = Double(daysSinceTouch)
        // Unknown or weak history is neutral, not "cold": nothing says the relationship is drifting.
        guard lastTouch != .distantPast, !lastTouchIsWeak else { return isPartner || isConfirmedFamily ? 0.8 : 0.5 }
        let w = max(0, min(1, 1 - days / (interval * 2)))
        // Partners and confirmed family are never shown as drifting.
        return isPartner || isConfirmedFamily ? max(w, 0.8) : w
    }

    var warmthLabel: String {
        // "Family · Wife", "Family · Parent": a positive state, never "Cold".
        if isPartner || isConfirmedFamily {
            let t = relationToMeTitle ?? "Family"
            return t == "Family" ? "Family" : "Family · \(t)"
        }
        guard hasLoggedContact, !lastTouchIsWeak else { return "Not sure yet" }
        return switch warmth {
        case 0.75...: "Warm"
        case 0.45..<0.75: "Steady"
        case 0.2..<0.45: "Cooling"
        default: "Cold"
        }
    }
}

enum Warmth {
    /// Warm amber → cool blue.
    static func color(_ w: Double) -> Color {
        let w = max(0, min(1, w))
        return Color(hue: 0.58 - 0.5 * w, saturation: 0.55 + 0.25 * w, brightness: 0.95)
    }
}

// MARK: - Conversation starters

/// Short, specific openers built from what you know about someone — the "what do I even say?" fix.
/// Apple's on-device model (iOS 26) → Gemini (opt-in, redacted context) → templates.
@MainActor
enum ConversationStarters {
    private static var cache: [UUID: (Date, Intelligent<[String]>)] = [:]

    static func starters(for person: Person, count: Int = 3) async -> [String] {
        await startersWithSource(for: person, count: count).value
    }

    static func startersWithSource(for person: Person, count: Int = 3) async -> Intelligent<[String]> {
        if let cached = cache[person.uuid], Calendar.current.isDateInToday(cached.0) { return cached.1 }
        let templates = templateStarters(for: person)
        var onDevice: (() async throws -> [String])?
        #if canImport(FoundationModels)
        onDevice = {
            if #available(iOS 26.0, macOS 26.0, *) { return try await modelStarters(for: person, count: count) }
            throw OnDeviceLLM.LLMError.unavailable
        }
        #endif
        let ctx = context(for: person)
        let r = await Intelligence.run(.conversationStarters, onDevice: onDevice, cloud: {
            try await CloudLLM.strings(system: """
            You help someone stay in touch with people they care about. Suggest 2–3 natural, specific openers they could text.
            Use only facts in the context. Under 14 words each. No hashtags or quotes.
            """, prompt: ctx)
        }, accept: { !$0.isEmpty }, rules: { templates })
        let merged = r.source == .rules ? templates : r.value + templates
        let unique = Array((NSOrderedSet(array: merged).array as? [String] ?? merged).prefix(count))
        let result = Intelligent(value: unique, source: r.source)
        cache[person.uuid] = (.now, result)
        return result
    }

    static func context(for p: Person) -> String {
        var lines: [String] = ["Name: \(p.firstName)"]
        if !p.subtitle.isEmpty { lines.append("Work: \(p.subtitle)") }
        if !p.locationLine.isEmpty { lines.append("Lives in: \(p.locationLine)") }
        if let e = p.metEvent, !e.isEmpty { lines.append("Met at: \(e)") }
        if let a = p.metAt, !a.isEmpty { lines.append("Met at place: \(a)") }
        if p.lastTouch != .distantPast { lines.append("Days since last contact: \(p.daysSinceTouch)") } else { lines.append("No contact logged yet") }
        for f in p.factList.prefix(8) { lines.append("\(f.label ?? ""): \(f.value ?? "")") }
        for n in p.noteList.prefix(4) { if let b = n.body { lines.append("Note: \(b.prefix(200))") } }
        // Imported history (calendar titles, chats, mail) never goes into model prompts; only what you logged yourself.
        if let last = p.interactionList.first, (last.source ?? "").isEmpty, let s = last.summary, !s.isEmpty { lines.append("Last time: \(s)") }
        for d in p.upcomingDates(within: 21) { lines.append("Upcoming: \(d.label) in \(d.daysAway) days") }
        return lines.joined(separator: "\n")
    }

    static func templateStarters(for p: Person) -> [String] {
        var out: [String] = []
        if let d = p.upcomingDates(within: 14).first {
            out.append(d.daysAway == 0 ? "Wish \(p.firstName) a happy \(d.label.lowercased()) 🎉" : "\(p.firstName)'s \(d.label.lowercased()) is \(d.daysAway == 1 ? "tomorrow" : "in \(d.daysAway) days"). Plan something?")
        }
        if let fact = p.factList.first(where: { [.likes, .family].contains($0.factCategory) }), let v = fact.value, !v.isEmpty {
            out.append("Ask about \(v.lowercased().prefix(60))")
        }
        if let note = p.noteList.first?.body, !note.isEmpty {
            out.append("Follow up on: “\(note.prefix(70))”")
        }
        if let e = p.metEvent, !e.isEmpty, p.daysSinceTouch < 45 {
            out.append("Say it was great meeting at \(e)")
        }
        if let o = p.organization, !o.isEmpty {
            out.append("Ask what's new at \(o)")
        }
        if p.lastTouch != .distantPast, p.daysSinceTouch > 60 {
            out.append("It's been \(ReconnectEngine.humanDuration(days: p.daysSinceTouch).lowercased()). Just say hi 👋")
        }
        if out.isEmpty { out.append("Ask \(p.firstName) how their week's going") }
        return out
    }

    #if canImport(FoundationModels)
    @available(iOS 26.0, macOS 26.0, *)
    @Generable
    struct Openers {
        @Guide(description: "Two or three short, warm, specific conversation openers (under 14 words each) based only on the given context", .count(2...3))
        var openers: [String]
    }

    @available(iOS 26.0, macOS 26.0, *)
    static func modelStarters(for p: Person, count: Int) async throws -> [String] {
        let session = LanguageModelSession(instructions: """
        You help someone stay in touch with people they care about. Suggest natural openers they could text.
        Use only facts in the context. Be specific, friendly and brief. No hashtags, no quotes.
        """)
        let r = try await session.respond(to: context(for: p), generating: Openers.self)
        return r.content.openers
    }
    #endif
}

// MARK: - Smart call timing

extension Person {
    /// The person's local hour, if their time zone is known.
    var localHour: Int? {
        guard let tz = TimeZoneResolver.timeZone(for: self) else { return nil }
        var cal = Calendar.current
        cal.timeZone = tz
        return cal.component(.hour, from: .now)
    }

    /// True when it's probably sleeping hours for them (22:00–07:59 local).
    var isOutsideWakingHours: Bool {
        guard let h = localHour, TimeZoneResolver.timeZone(for: self) != TimeZone.current else { return false }
        return h >= 22 || h < 8
    }

    /// Next 9:00 in their time zone, expressed in absolute time.
    var nextGoodTimeToCall: Date? {
        guard let tz = TimeZoneResolver.timeZone(for: self) else { return nil }
        var cal = Calendar.current
        cal.timeZone = tz
        return cal.nextDate(after: .now, matching: DateComponents(hour: 9, minute: 0), matchingPolicy: .nextTime)
    }
}
