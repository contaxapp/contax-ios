import CoreData
import Foundation
import NaturalLanguage

/// Turns text into a vector. Abstracted so tests can use a deterministic stub.
protocol SentenceVectorizer: Sendable {
    func vector(for text: String) -> [Double]?
}

/// Apple's on-device sentence embeddings (NaturalLanguage). Falls back to a hashed bag of lemmas
/// when the embedding asset isn't present on the device.
struct NLSentenceVectorizer: SentenceVectorizer {
    func vector(for text: String) -> [Double]? {
        let lang = NLAnalyzer.language(of: text)
        if let e = NLEmbedding.sentenceEmbedding(for: lang) ?? NLEmbedding.sentenceEmbedding(for: .english),
           let v = e.vector(for: text) {
            return v
        }
        return HashedKeywordVectorizer().vector(for: text)
    }
}

/// Cheap, always-available fallback: lemmatised keywords hashed into a fixed-size vector.
struct HashedKeywordVectorizer: SentenceVectorizer {
    var dimensions = 256
    func vector(for text: String) -> [Double]? {
        let words = NLAnalyzer.keywords(in: text)
        guard !words.isEmpty else { return nil }
        var v = [Double](repeating: 0, count: dimensions)
        for w in words { v[Int(SemanticIndex.stableHash(w) % UInt64(dimensions))] += 1 }
        return v
    }
}

/// On-device semantic index over what you know about each person (notes, facts, interactions, how you met).
/// "who loves climbing" finds the note "rock climbing in Yosemite". Vectors are cached per device on disk,
/// keyed by person and a hash of their text, and rebuilt incrementally off the main thread. Never synced.
@MainActor
final class SemanticIndex {
    static let shared = SemanticIndex()

    struct Entry: Codable {
        var hash: UInt64
        var snippets: [String]
        var vectors: [[Double]]
    }

    struct Hit: Equatable {
        let personID: UUID
        let score: Double
        let snippet: String
    }

    var vectorizer: SentenceVectorizer = NLSentenceVectorizer()
    /// Minimum cosine similarity for a "Related" hit.
    var threshold = 0.55
    private(set) var entries: [UUID: Entry] = [:]
    private var buildTask: Task<Void, Never>?
    private let fileURL: URL

    init(fileURL: URL? = nil) {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("Contax", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.fileURL = fileURL ?? dir.appendingPathComponent("semantic-index.json")
        if let data = try? Data(contentsOf: self.fileURL), let decoded = try? JSONDecoder().decode([UUID: Entry].self, from: data) {
            entries = decoded
        }
    }

    /// The text chunks we embed for a person.
    static func snippets(for p: Person) -> [String] {
        var out: [String] = []
        out += p.noteList.compactMap(\.body).filter { !$0.isEmpty }
        if let n = p.importedNote, !n.isEmpty { out.append(n) }
        out += p.factList.map { "\($0.label ?? ""): \($0.value ?? "")" }
        out += p.interactionList.prefix(20).compactMap(\.summary).filter { $0.count > 8 }
        let met = [p.metAt ?? "", p.metEvent ?? ""].filter { !$0.isEmpty }.joined(separator: ", ")
        if !met.isEmpty { out.append("Met at \(met)") }
        let work = [p.jobTitle ?? "", p.organization ?? ""].filter { !$0.isEmpty }.joined(separator: " at ")
        if !work.isEmpty { out.append(work) }
        return out.map { String($0.prefix(400)) }
    }

    /// FNV-1a — stable across launches (unlike `hashValue`).
    nonisolated static func stableHash(_ s: String) -> UInt64 {
        var h: UInt64 = 0xcbf29ce484222325
        for b in s.utf8 { h ^= UInt64(b); h = h &* 0x100000001b3 }
        return h
    }

    /// Re-embeds people whose text changed. Cheap to call often.
    func refresh(people: [Person]) {
        let work: [(UUID, UInt64, [String])] = people.compactMap { p in
            guard let id = p.id else { return nil }
            let s = Self.snippets(for: p)
            let h = Self.stableHash(s.joined(separator: "\u{1F}"))
            if entries[id]?.hash == h { return nil }
            return (id, h, s)
        }
        let liveIDs = Set(people.compactMap(\.id))
        entries = entries.filter { liveIDs.contains($0.key) }
        guard !work.isEmpty else { return }
        let vectorizer = self.vectorizer
        buildTask?.cancel()
        buildTask = Task.detached(priority: .utility) { [weak self] in
            var built: [UUID: Entry] = [:]
            for (id, hash, snippets) in work {
                // Keep what's built so far: a newer refresh only has to do the rest. (Returning here threw
                // away all progress, so frequent refreshes could keep the first full build from finishing.)
                if Task.isCancelled { break }
                var vs: [[Double]] = []
                var kept: [String] = []
                for s in snippets { if let v = vectorizer.vector(for: s) { vs.append(v); kept.append(s) } }
                built[id] = Entry(hash: hash, snippets: kept, vectors: vs)
            }
            await MainActor.run {
                guard let self else { return }
                for (k, v) in built { self.entries[k] = v }
                self.persist()
            }
        }
    }

    /// Semantic matches for a free-text query, best snippet per person.
    func search(_ query: String, limit: Int = 12) -> [Hit] {
        guard let q = vectorizer.vector(for: query) else { return [] }
        return Self.rank(query: q, entries: entries, threshold: threshold, limit: limit)
    }

    nonisolated static func rank(query: [Double], entries: [UUID: Entry], threshold: Double, limit: Int) -> [Hit] {
        var hits: [Hit] = []
        for (id, e) in entries {
            var best = (score: -1.0, snippet: "")
            for (i, v) in e.vectors.enumerated() {
                let s = cosine(query, v)
                if s > best.score { best = (s, e.snippets[i]) }
            }
            if best.score >= threshold { hits.append(Hit(personID: id, score: best.score, snippet: best.snippet)) }
        }
        return Array(hits.sorted { $0.score > $1.score }.prefix(limit))
    }

    nonisolated static func cosine(_ a: [Double], _ b: [Double]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        var dot = 0.0, na = 0.0, nb = 0.0
        for i in a.indices { dot += a[i] * b[i]; na += a[i] * a[i]; nb += b[i] * b[i] }
        guard na > 0, nb > 0 else { return 0 }
        return dot / (na.squareRoot() * nb.squareRoot())
    }

    func deleteCache() {
        buildTask?.cancel()
        entries = [:]
        try? FileManager.default.removeItem(at: fileURL)
    }

    var cacheSizeDescription: String {
        let bytes = (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? Int) ?? 0
        return ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(entries) { try? data.write(to: fileURL, options: .atomic) }
    }
}
