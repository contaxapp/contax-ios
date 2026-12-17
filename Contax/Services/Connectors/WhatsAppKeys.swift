import Foundation

/// Interaction keys for WhatsApp touchpoints, shared by the iPhone's chat-export import and the
/// Mac companion's WhatsApp for Mac reader so both upsert the same interactions:
///
///     whatsapp:<personUUID>:<yyyy-MM-dd>:<in|out>          (1:1, per direction)
///     whatsapp:<personUUID>:<yyyy-MM-dd>:in:g<chatKey>     (group, per sender)
enum WhatsAppKeys {
    /// The day in the given (local) calendar.
    static func key(person: String, day: Date, direction: ImportedTouchpoint.Direction, calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: day)
        return key(person: person, day: String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0), direction: direction)
    }

    /// `day` is already formatted as yyyy-MM-dd.
    static func key(person: String, day: String, direction: ImportedTouchpoint.Direction) -> String {
        "whatsapp:\(person.lowercased()):\(day):\(direction == .outgoing ? "out" : "in")"
    }

    static func groupKey(person: String, day: String, chatKey: String) -> String {
        key(person: person, day: day, direction: .incoming) + ":g" + chatKey
    }
}
