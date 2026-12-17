import Foundation

// MARK: - Your style with someone

/// How the user writes to one person, read from their own outgoing messages: language mix, length, emoji
/// and greeting. Feeds the on-device draft prompt.
struct StyleProfile: Equatable, Sendable {
    var medianWords = 0
    /// Share of messages with an emoji.
    var emojiRate = 0.0
    /// Romanised Hindi mixed with English ("haan bhai, kal milte hai").
    var hinglish = false
    /// Hindi in Devanagari.
    var devanagari = false
    /// The opener the user uses most ("Hey", "Bro"), when there's a habit.
    var greeting: String?
    /// Usually starts in lower case.
    var lowercase = false

    static let hinglishWords: Set<String> = [
        "hai", "hain", "ho", "hoon", "hu", "kya", "kyu", "kyun", "nahi", "nahin", "haan", "han", "yaar", "bhai", "acha", "accha", "achha",
        "kar", "karo", "karna", "raha", "rahi", "rahe", "tha", "thi", "kaise", "kaisa", "theek", "thik", "bhi", "mein", "main", "mai",
        "tum", "tu", "aap", "apna", "kal", "aaj", "abhi", "chal", "chalo", "milte", "batao", "bata", "kuch", "sab", "bahut", "bohot",
        "matlab", "toh", "ki", "ka", "ke", "ko", "se", "pe", "na", "ji", "bas", "wala", "wali", "kab", "kahan", "kaha", "dekh", "dekho",
    ]
    static let greetings = ["hey", "hi", "hello", "yo", "hii", "heyy", "bro", "bhai", "dude", "oye", "namaste", "hola", "sup"]

    static func analyze(_ texts: [String]) -> StyleProfile {
        let msgs = texts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !msgs.isEmpty else { return StyleProfile() }
        var s = StyleProfile()
        let counts = msgs.map { $0.split(whereSeparator: \.isWhitespace).count }.sorted()
        s.medianWords = counts[counts.count / 2]
        s.emojiRate = Double(msgs.filter { $0.unicodeScalars.contains { $0.properties.isEmojiPresentation } }.count) / Double(msgs.count)
        let words = msgs.flatMap { $0.lowercased().split { !$0.isLetter }.map(String.init) }
        let hindi = words.filter { hinglishWords.contains($0) }.count
        s.hinglish = words.count >= 6 && Double(hindi) / Double(words.count) >= 0.12
        s.devanagari = msgs.contains { $0.unicodeScalars.contains { (0x0900...0x097F).contains($0.value) } }
        let openers = msgs.compactMap { $0.lowercased().split { !$0.isLetter }.first.map(String.init) }.filter { greetings.contains($0) }
        if let top = Dictionary(grouping: openers, by: { $0 }).max(by: { $0.value.count < $1.value.count }), top.value.count >= 2 {
            s.greeting = top.key.prefix(1).uppercased() + top.key.dropFirst()
        }
        let letters = msgs.compactMap { $0.first(where: \.isLetter) }
        s.lowercase = !letters.isEmpty && Double(letters.filter(\.isLowercase).count) / Double(letters.count) > 0.6
        return s
    }

    /// The style, as instructions for the model.
    var prompt: String {
        var lines: [String] = []
        if devanagari { lines.append("Write Hindi in Devanagari, mixed with English the way the user does.") }
        else if hinglish { lines.append("Write in Hinglish: Hindi in Latin letters mixed with English, the way the user does. Don't translate it into pure English.") }
        else { lines.append("Write in English.") }
        lines.append("Length: about \(max(3, medianWords)) words, never more than \(max(12, medianWords * 3)).")
        lines.append(emojiRate >= 0.3 ? "The user often uses emoji; one is fine." : emojiRate > 0.05 ? "The user rarely uses emoji; at most one." : "Don't use emoji.")
        if let greeting { lines.append("The user often opens with \"\(greeting)\".") } else { lines.append("The user usually skips greetings.") }
        if lowercase { lines.append("Write in lower case like the user.") }
        return lines.joined(separator: " ")
    }
}

// MARK: - Drafting

/// "Draft" on For You: a message in the user's own voice, written by Apple's on-device model only (it reads
/// message text), grounded in the last ~20 messages with that person. Refuses rather than writing something
/// generic. Never sends anything.
enum ReplyDrafter {
    enum Purpose: Equatable, Sendable {
        case reply
        case celebrate(occasion: String)
        case congratulate(news: String)

        var instruction: String {
            switch self {
            case .reply: "Write the user's reply to the other person's latest messages."
            case .celebrate(let o): "Write the user's message wishing them a happy \(o.lowercased())."
            case .congratulate(let n): "Write the user's message congratulating them on this news: \(n)."
            }
        }
    }

    enum Refusal: Equatable, Sendable {
        case noModel, noMessages, notEnough, ungrounded

        func text(_ name: String) -> String {
            switch self {
            case .noModel: "Drafts are written only by Apple Intelligence on this iPhone, because they read your messages. It isn't available here, so Contax won't write one."
            case .noMessages: "Contax needs your synced messages with \(name) to write like you. Turn on Full content in Contax for Mac."
            case .notEnough: "There aren't enough of your messages with \(name) to match how you write to them. Contax won't guess."
            case .ungrounded: "The draft mentioned things that aren't in your messages with \(name), so Contax didn't show it."
            }
        }
    }

    enum Preparation: Equatable, Sendable {
        case refuse(Refusal)
        case ready(instructions: String, prompt: String, context: String, style: StyleProfile)
    }

    enum Result: Equatable, Sendable {
        case draft(String)
        case refused(Refusal)
    }

    static let messageCount = 20
    static let minimumMessages = 6
    static let minimumOutgoing = 3
    static let allowedWords: Set<String> = ["happy", "birthday", "bday", "anniversary", "congratulations", "congrats", "many", "returns", "wishes", "cheers"]

    static let instructions = """
    You write one short chat message that the user will send to someone they know. Write it as the user, in the user's own voice. \
    Follow the style notes exactly: language mix, length, emoji, greeting and capitalisation. \
    Use only what the conversation mentions. Never invent plans, places, dates, times, numbers or names. \
    Output only the message text: no quotes, no labels, no sign-off, no hashtags.
    """

    /// Decides whether there's enough to go on, and builds the prompt. Pure.
    static func prepare(purpose: Purpose, firstName: String, snippets: [MessageContext.Snippet], modelAvailable: Bool,
                        storeAvailable: Bool = true) -> Preparation {
        guard modelAvailable else { return .refuse(.noModel) }
        guard storeAvailable else { return .refuse(.noMessages) }
        let direct = snippets.filter { !$0.isGroup && !$0.text.trimmingCharacters(in: .whitespaces).isEmpty }
            .sorted { $0.date > $1.date }.prefix(messageCount)
        guard !direct.isEmpty else { return .refuse(.noMessages) }
        let mine = direct.filter(\.fromMe)
        guard direct.count >= minimumMessages, mine.count >= minimumOutgoing else { return .refuse(.notEnough) }
        if purpose == .reply, direct.first?.fromMe == true { return .refuse(.notEnough) }
        let style = StyleProfile.analyze(mine.map(\.text))
        let f = DateFormatter()
        f.dateFormat = "d MMM"
        let convo = direct.reversed().map { "[\(f.string(from: $0.date))] \($0.fromMe ? "User" : firstName): \($0.text.prefix(240))" }
        let prompt = """
        \(purpose.instruction)
        The other person is \(firstName).
        Style notes: \(style.prompt)
        Conversation, oldest first:
        \(convo.joined(separator: "\n"))
        """
        var context = direct.map(\.text).joined(separator: "\n")
        if case .congratulate(let n) = purpose { context += "\n" + n }
        if case .celebrate(let o) = purpose { context += "\n" + o }
        return .ready(instructions: instructions, prompt: prompt, context: context, style: style)
    }

    /// Strips wrapping quotes and "User:"-style labels the model sometimes adds.
    static func clean(_ raw: String) -> String {
        var t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["User:", "You:", "Message:", "Reply:"] where t.hasPrefix(prefix) { t = String(t.dropFirst(prefix.count)) }
        t = t.trimmingCharacters(in: CharacterSet(charactersIn: " \"“”'\n"))
        return t
    }

    /// Grounded in the retrieved messages (no invented names, months or numbers) and a plausible length.
    static func accept(_ text: String, context: String, names: [String], style: StyleProfile) -> Bool {
        let words = text.split(whereSeparator: \.isWhitespace).count
        guard words > 0, words <= max(20, style.medianWords * 4) else { return false }
        let options = Grounding.Options(persona: false, noQuestions: false, strictSentenceStarts: false, allowed: allowedWords)
        return Grounding.isGrounded(text, context: context, names: names, options: options)
    }

    /// Runs the on-device model (never the cloud). Two tries, then refuses.
    @MainActor
    static func draft(purpose: Purpose, personID: UUID, firstName: String, names: [String]) async -> Result {
        let modelAvailable = Intelligence.onDeviceModelAvailable
        await MessageSync.open()
        let storeAvailable = MessageContext.isAvailable
        let snippets = await Task.detached(priority: .userInitiated) {
            MessageContext.recent(personID: personID, days: 3 * 365, limit: 60)
        }.value
        guard case let .ready(instructions, prompt, context, style) = prepare(purpose: purpose, firstName: firstName, snippets: snippets,
                                                                               modelAvailable: modelAvailable, storeAvailable: storeAvailable) else {
            if case .refuse(let r) = prepare(purpose: purpose, firstName: firstName, snippets: snippets, modelAvailable: modelAvailable, storeAvailable: storeAvailable) {
                return .refused(r)
            }
            return .refused(.notEnough)
        }
        for _ in 0..<2 {
            guard let raw = try? await OnDeviceLLM.text(instructions: instructions, prompt: prompt) else { return .refused(.noModel) }
            let text = clean(raw)
            if accept(text, context: context, names: names, style: style) { return .draft(text) }
        }
        return .refused(.ungrounded)
    }
}
