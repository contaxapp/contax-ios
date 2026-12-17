import Foundation

/// Rejects model output that states things the context doesn't: invented months, dates, numbers, names,
/// companies or projects, or output that talks *to* the person instead of describing them to the user.
/// Used for every generation that describes a person's facts (briefs, meeting briefs, recaps, Ask Contax).
/// Drafts the user will send are allowed to be first person and aren't checked here.
enum Grounding {
    struct Options {
        /// Reject greetings, first person ("I", "I've", "me") and "How can I assist": the brief describes
        /// the person to the user, never addresses them.
        var persona = true
        /// Reject questions.
        var noQuestions = true
        /// Capitalised words at the start of a sentence must be common words, or appear in the context.
        var strictSentenceStarts = true
        /// Extra allowed tokens (e.g. [3]-style reference numbers).
        var allowed: Set<String> = []

        static let brief = Options()
        static let recap = Options(persona: true, noQuestions: false, strictSentenceStarts: false)
        static let answer = Options(persona: false, noQuestions: false, strictSentenceStarts: false)
    }

    static let months: Set<String> = [
        "january", "february", "march", "april", "may", "june", "july", "august", "september", "october", "november", "december",
        "jan", "feb", "mar", "apr", "jun", "jul", "aug", "sep", "sept", "oct", "nov", "dec",
    ]

    /// Ordinary words that may start a sentence (or appear capitalised) without being in the context.
    static let commonWords: Set<String> = [
        "you", "your", "you're", "youre", "you've", "youve", "they", "their", "them", "she", "her", "he", "his", "him", "it", "its",
        "the", "a", "an", "this", "that", "these", "those", "there", "here", "last", "latest", "next", "no", "not", "nothing", "none",
        "open", "met", "works", "lives", "both", "since", "recently", "also", "in", "at", "on", "with", "from", "when", "most", "some",
        "and", "but", "so", "or", "as", "of", "to", "for", "by", "one", "two", "three", "few", "many", "all", "each", "every",
        "talked", "spoke", "known", "knew", "keep", "remember", "ask", "follow", "upcoming", "soon", "today", "yesterday", "tomorrow",
        "core", "circle", "network", "orbit", "contax", "family", "friend", "friends", "colleague", "partner", "wife", "husband",
        "is", "was", "are", "were", "has", "had", "have", "be", "been", "being", "will", "would", "could", "should", "can",
        "note", "notes", "birthday", "anniversary", "it's", "theyre", "they're", "she's", "he's", "shes", "hes", "overall", "together",
        "year", "years", "month", "months", "week", "weeks", "day", "days", "ago", "people", "person", "consider", "try", "maybe",
        "great", "good", "warm", "close", "closest", "new", "first", "still", "often", "regularly", "usually",
        "lately", "message", "messages", "call", "calls", "promised", "asked", "said", "talk", "talked", "about", "twice", "once",
    ]

    static let greetings: Set<String> = ["hi", "hello", "hey", "dear", "greetings", "hiya", "yo", "namaste"]

    /// Words in `text`, lower-cased, with original capitalisation and sentence-start flags.
    private struct Word { let raw: String; let lower: String; let sentenceStart: Bool }

    private static func scan(_ text: String) -> [Word] {
        var out: [Word] = []
        var current = ""
        var start = true
        var nextStart = true
        func flush() {
            guard !current.isEmpty else { return }
            let w = current.trimmingCharacters(in: CharacterSet(charactersIn: "'’"))
            if !w.isEmpty { out.append(Word(raw: w, lower: w.lowercased().replacingOccurrences(of: "’", with: "'"), sentenceStart: start)) }
            current = ""
        }
        for ch in text {
            if ch.isLetter || ch.isNumber || ch == "'" || ch == "’" {
                if current.isEmpty { start = nextStart; nextStart = false }
                current.append(ch)
            } else {
                flush()
                if ".!?:\n—–\"“”•".contains(ch) { nextStart = true }
            }
        }
        flush()
        return out
    }

    /// Lower-cased tokens of the context (words and numbers), plus each word's possessive-free form.
    static func vocabulary(_ context: String) -> Set<String> {
        var v = Set<String>()
        for w in scan(context) {
            v.insert(w.lower)
            if w.lower.hasSuffix("'s") { v.insert(String(w.lower.dropLast(2))) }
        }
        return v
    }

    /// Why the output isn't grounded, or nil when it's fine.
    static func violation(_ output: String, context: String, names: [String] = [], options: Options = .brief) -> String? {
        let text = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "empty" }
        let vocab = vocabulary(context).union(options.allowed)
        let nameWords = Set(names.flatMap { scan($0).map(\.lower) })
        let words = scan(text)
        let lower = " " + text.lowercased().replacingOccurrences(of: "’", with: "'") + " "

        if options.persona {
            if let first = words.first, greetings.contains(first.lower) { return "greeting" }
            for phrase in ["how can i", "assist", "i've", "i'm", "i'd", "i'll", " me ", " me.", " me,", " my ", " myself"] where lower.contains(phrase) {
                return "first person: \(phrase.trimmingCharacters(in: .whitespaces))"
            }
            if words.contains(where: { $0.raw == "I" }) { return "first person: I" }
        }
        if options.noQuestions, text.contains("?") { return "question" }

        for w in words {
            let bare = w.lower.hasSuffix("'s") ? String(w.lower.dropLast(2)) : w.lower
            let known = vocab.contains(w.lower) || vocab.contains(bare) || nameWords.contains(bare)
            if w.lower.first?.isNumber == true || w.lower.contains(where: \.isNumber) {
                if !known { return "number: \(w.raw)" }
                continue
            }
            if months.contains(bare), w.raw.first?.isUppercase == true {
                if !known { return "month: \(w.raw)" }
                continue
            }
            guard let f = w.raw.first, f.isUppercase else { continue }
            if known { continue }
            if commonWords.contains(bare) { continue }
            if w.sentenceStart && !options.strictSentenceStarts { continue }
            return "unknown name: \(w.raw)"
        }
        return nil
    }

    static func isGrounded(_ output: String, context: String, names: [String] = [], options: Options = .brief) -> Bool {
        violation(output, context: context, names: names, options: options) == nil
    }
}
