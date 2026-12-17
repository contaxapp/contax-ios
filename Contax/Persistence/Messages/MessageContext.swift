import Foundation
import NaturalLanguage

/// Read-only access to a person's stored messages, for briefs, Ask Contax and (later) local AI agents such as
/// an MCP server running on the Mac.
///
/// - Works only when the user chose **Full content** in Contax for Mac (and, on iPhone, when the message store
///   has synced and the key has arrived through iCloud Keychain).
/// - Everything here runs on device. Results contain message text, so callers must only hand them to
///   on-device models: never to Gemini or any other cloud service.
/// - Text only: there are no attachments, file names or paths in the store.
///
/// ```swift
/// let hits = MessageContext.search(personID: id, query: "goa trip", limit: 5)
/// let lastWeek = MessageContext.recent(personID: id, days: 7)
/// ```
enum MessageContext {
    struct Snippet: Sendable, Equatable {
        var date: Date
        var fromMe: Bool
        var text: String
        var source: StoredMessage.Source
        var isGroup: Bool
        /// 0…1 relevance (recency + keywords + meaning). 0 for `recent`.
        var score: Double
    }

    /// Set at launch when a message store is open (nil = no Full content on this device).
    nonisolated(unsafe) static var store: MessageStore?

    static var isAvailable: Bool { store != nil }

    /// The person's messages from the last `days` days, newest first.
    static func recent(personID: UUID, days: Int = 30, limit: Int = 50, now: Date = .now) -> [Snippet] {
        guard let store else { return [] }
        let since = Calendar.current.date(byAdding: .day, value: -days, to: now)
        return store.messages(personID: personID, since: since, limit: limit).map {
            Snippet(date: $0.date, fromMe: $0.fromMe, text: $0.text, source: $0.source, isGroup: $0.isGroup, score: 0)
        }
    }

    /// The person's messages most relevant to `query` (recency + keyword overlap + sentence-embedding similarity).
    /// An empty query returns the most recent ones.
    static func search(personID: UUID, query: String, limit: Int = 8, now: Date = .now) -> [Snippet] {
        guard let store else { return [] }
        return rank(store.messages(personID: personID, limit: 1500), query: query, limit: limit, now: now)
    }

    /// Pure ranking, shared by `search` and tests.
    static func rank(_ messages: [StoredMessage], query: String, limit: Int, now: Date = .now,
                     embedding: NLEmbedding? = NLEmbedding.sentenceEmbedding(for: .english)) -> [Snippet] {
        let terms = Set(tokens(query))
        func recency(_ d: Date) -> Double { exp(-max(0, now.timeIntervalSince(d)) / (30 * 86_400)) }
        func keyword(_ text: String) -> Double {
            guard !terms.isEmpty else { return 0 }
            let t = Set(tokens(text))
            return Double(terms.intersection(t).count) / Double(terms.count)
        }
        // Useless for retrieval: "ok", "haha", emoji-only.
        let usable = messages.filter { tokens($0.text).count >= 2 }
        var scored = usable.map { m -> (StoredMessage, Double) in
            (m, terms.isEmpty ? recency(m.date) : 0.35 * recency(m.date) + 0.45 * keyword(m.text))
        }
        scored.sort { $0.1 > $1.1 }
        if !terms.isEmpty, let embedding {
            // Meaning, on the best few hundred only (embeddings are slowish).
            scored = Array(scored.prefix(200)).map { m, s in
                let d = embedding.distance(between: query.lowercased(), and: m.text.lowercased())
                let sim = d.isFinite ? max(0, 1 - d / 2) : 0
                return (m, s + 0.2 * sim)
            }
            scored.sort { $0.1 > $1.1 }
        }
        return scored.prefix(limit).map { m, s in
            Snippet(date: m.date, fromMe: m.fromMe, text: m.text, source: m.source, isGroup: m.isGroup, score: min(1, s))
        }
    }

    static func tokens(_ s: String) -> [String] {
        let stop: Set<String> = ["the", "and", "you", "for", "are", "was", "but", "not", "with", "that", "this", "have", "just", "what", "its", "it's"]
        return s.lowercased().split { !$0.isLetter && !$0.isNumber && $0 != "'" }.map(String.init).filter { $0.count >= 3 && !stop.contains($0) }
    }

    /// Lines for an on-device prompt: "[12 Nov] Them: …". Trimmed, newest first. Never send these to a cloud model.
    static func promptLines(_ snippets: [Snippet], maxChars: Int = 1200) -> [String] {
        var out: [String] = []
        var used = 0
        let f = DateFormatter()
        f.dateFormat = "d MMM"
        for s in snippets.sorted(by: { $0.date > $1.date }) {
            let line = "[\(f.string(from: s.date))] \(s.fromMe ? "You" : "Them"): \(s.text.prefix(220))"
            if used + line.count > maxChars { break }
            out.append(line)
            used += line.count
        }
        return out
    }
}
