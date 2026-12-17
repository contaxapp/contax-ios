import Foundation

/// Drops messages that are never about the relationship (OTPs, 2FA, bank, payments, deliveries) before any
/// extraction, by sender and by content.
enum TransactionalFilter {
    /// Short codes ("56161") and alphanumeric sender IDs ("VM-HDFCBK", "AMAZON") are services, not people.
    static func isServiceSender(_ handle: String?) -> Bool {
        guard let h = handle?.lowercased(), !h.isEmpty else { return false }
        if h.contains("@") {
            let local = h.split(separator: "@").first.map(String.init) ?? ""
            return ["noreply", "no-reply", "donotreply", "do-not-reply", "alerts", "notifications", "otp", "verify"].contains { local.contains($0) }
        }
        let digits = h.filter(\.isNumber)
        if h.contains(where: \.isLetter) { return true }
        return digits.count < 7
    }

    private static let patterns: [NSRegularExpression] = [
        #"\b(otp|one[- ]time (pass(word|code)|pin)|verification code|security code|login code|auth(entication)? code|2fa|passcode)\b"#,
        #"\b(is your|your) (code|pin|otp)\b"#,
        #"\bdo not share\b|\bdon'?t share (this|it|the code)\b|\bnever share\b"#,
        #"\b(debited|credited|a/c|acct\.?|account no|avl\.? bal|available balance|txn|transaction (id|of)|upi( ref)?|neft|imps|rtgs|ifsc|emi due|statement)\b"#,
        #"\b(rs\.?|inr|₹|usd|\$)\s?\d[\d,]*(\.\d+)?\b.*\b(debited|credited|spent|paid|received|charged)\b"#,
        #"\b(out for delivery|has been (shipped|delivered|dispatched)|track(ing)? (id|number|your)|awb|order (#|no|id|number)|your order)\b"#,
        #"\b(\d{4,8})\b.*\b(code|otp|pin)\b|\b(code|otp|pin)\b.*\b(\d{4,8})\b"#,
    ].map { try! NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }

    static func isTransactional(_ text: String) -> Bool {
        let range = NSRange(text.startIndex..., in: text)
        return patterns.contains { $0.firstMatch(in: text, range: range) != nil }
    }

    static func keep(_ m: ContentMessage) -> Bool {
        // Messages read back from the message store carry a person ID ("pid:…"), already matched to a contact.
        let sender = m.senderHandle ?? (m.isGroup ? nil : m.handles.first)
        if let sender, !sender.hasPrefix("pid:"), isServiceSender(sender) { return false }
        return !isTransactional(m.text)
    }
}

/// Rejects extracted facts and "lately" lines that could leak something sensitive or quote messages.
enum InsightGuard {
    static let minimumConfidence = 0.6
    static let maxValueLength = 80
    /// Longest run of consecutive words that may match the messages verbatim.
    static let maxQuotedWords = 5

    private static let piiPatterns: [NSRegularExpression] = [
        // Phone numbers: 7+ digits, allowing separators.
        #"(\+?\d[\d\s().-]{6,}\d)"#,
        // Emails.
        #"[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}"#,
        // OTP-like codes: a standalone 4–8 digit number, or letter-digit codes ("G-482913").
        #"\b(?!(?:19|20)\d{2}\b)\d{4,8}\b"#,
        #"\b[A-Z]{1,3}-\d{4,8}\b"#,
        // Street addresses: a number then a street word.
        #"\b\d{1,5}[a-z]?,?\s+(\w+\s){0,3}(street|st|road|rd|avenue|ave|lane|ln|blvd|boulevard|drive|dr|way|marg|nagar|sector|block|flat|apt|apartment|floor|house no)\b"#,
        #"\b(flat|apt|apartment|house|plot|door) ?(no\.?|number|#)\s?\w+"#,
        // Card / bank numbers and banking words.
        #"\b(?:\d[ -]?){12,19}\b"#,
        #"\b(iban|ifsc|swift|sort code|routing number|account number|a/c|card number|cvv)\b"#,
        // Passwords.
        #"\b(password|passcode|passwd|pwd|pin is|login is|credentials)\b"#,
    ].map { try! NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }

    static func containsPII(_ s: String) -> Bool {
        let range = NSRange(s.startIndex..., in: s)
        return piiPatterns.contains { $0.firstMatch(in: s, range: range) != nil }
    }

    /// True when `output` repeats more than `maxQuotedWords` consecutive words of `source`.
    static func quotes(_ output: String, from source: String) -> Bool {
        let o = InsightKeys.normalize(output).split(separator: " ").map(String.init)
        let n = maxQuotedWords + 1
        guard o.count >= n else { return false }
        let src = " " + InsightKeys.normalize(source) + " "
        for i in 0...(o.count - n) {
            if src.contains(" " + o[i..<(i + n)].joined(separator: " ") + " ") { return true }
        }
        return false
    }

    /// A clean fact candidate, or nil when it must be dropped. With a context, speaker/subject and category
    /// rules are enforced in code (`InsightAttribution`), not just asked of the model.
    static func validate(_ raw: RawFact, transcript: String, window: ClosedRange<Date>, context: ExtractionContext? = nil) -> InsightMerger.Candidate? {
        let kind: InsightKind
        var value = raw.value.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"“”'.")))
        if let context {
            guard let a = InsightAttribution.resolve(raw, value: value, context: context, transcript: transcript) else { return nil }
            kind = a.kind
            value = a.value
        } else {
            guard let k = InsightKind.parse(raw.category) else { return nil }
            kind = k
        }
        guard value.count >= 2, value.count <= maxValueLength else { return nil }
        guard raw.confidence >= minimumConfidence, raw.confidence <= 1.0001 else { return nil }
        guard !containsPII(value), !quotes(value, from: transcript) else { return nil }
        guard !value.contains("\""), !value.contains("“") else { return nil }
        let date = raw.evidenceDate.flatMap(parseDay).map { min(max($0, window.lowerBound), window.upperBound) } ?? window.upperBound
        return InsightMerger.Candidate(kind: kind, value: value, confidence: min(1, raw.confidence), evidenceDate: date)
    }

    /// A clean "lately" line, or nil.
    static func validateLately(_ text: String?, transcript: String) -> String? {
        guard var s = text?.trimmingCharacters(in: .whitespacesAndNewlines), s.count >= 12 else { return nil }
        s = s.replacingOccurrences(of: "\n", with: " ")
        guard s.count <= 260 else { return nil }
        let sentences = s.split(whereSeparator: { ".!?".contains($0) }).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        guard sentences.count <= 2 else { return nil }
        guard !s.contains("\""), !s.contains("“"), !s.contains("”") else { return nil }
        guard !containsPII(s), !quotes(s, from: transcript) else { return nil }
        // Third person about them (or "you" for the user); never the model speaking.
        let lower = " " + s.lowercased() + " "
        if [" i ", " i'm ", " i've ", " me ", " my "].contains(where: lower.contains) { return nil }
        if s.contains("?") { return nil }
        return s
    }

    static func parseDay(_ s: String) -> Date? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian)
        for fmt in ["yyyy-MM-dd", "yyyy/MM/dd", "d MMM yyyy"] {
            f.dateFormat = fmt
            if let d = f.date(from: s.trimmingCharacters(in: .whitespaces)) { return d }
        }
        return nil
    }
}


/// Who said what, and what each category may hold, enforced in code after the model answers.
enum InsightAttribution {
    /// Where the contact's own commitments go. `theyPromised` once the app knows that kind; until then they're
    /// open loops phrased for the reader ("submit the app for review (Satyam said they would)").
    static let theyPromisedKind: InsightKind = InsightKind(rawValue: "theyPromised") ?? .theyAsked
    static var hasTheyPromisedKind: Bool { theyPromisedKind.rawValue == "theyPromised" }

    struct Resolved: Equatable { var kind: InsightKind; var value: String }

    static func isEphemeral(_ value: String, name: String) -> Bool {
        let v = value.lowercased()
        let patterns = [#"\bin \d+\s*(min|mins|minutes|hr|hrs|hour|hours)\b"#, #"\b(right now|now|later|in a bit|shortly)\b"#,
                        #"^(call|ring|ping|text|message|whatsapp)\b.*\bback\b"#, #"^(call|ring|ping|text)( \w+)?$"#, #"\b(on my way|reach(ed)? home|leave for home)\b"#]
        return patterns.contains { v.range(of: $0, options: .regularExpression) != nil }
    }

    static func resolve(_ raw: RawFact, value rawValue: String, context: ExtractionContext, transcript: String) -> Resolved? {
        let cat = raw.category.lowercased().filter(\.isLetter)
        let speaker = raw.speaker?.lowercased()
        let subject = raw.subject?.lowercased()
        let theirPromise = ["theypromised", "promisetheymade", "theywill"].contains(cat)
        guard let parsed = theirPromise ? InsightKind.promiseMade : InsightKind.parse(raw.category) else { return nil }
        var value = rawValue

        // Never hand the reader's own family to the contact.
        let family = readerFamily(context: context, transcript: transcript)
        if mentionsAny(value, family), parsed != .promiseMade, parsed != .theyAsked { return nil }

        switch parsed {
        case .promiseMade, .theyAsked:
            // Who committed / who asked comes from the speaker, not the category the model picked.
            // A commitment needs a clear owner: no speaker, no open loop.
            let them: Bool
            switch speaker {
            case "them": them = true
            case "me": them = false
            default: return nil
            }
            // A status ("hotel is booked") isn't a commitment.
            if matches(value, statusPattern) { return nil }
            // Same-day logistics ("call you back", "in 10 minutes", "leave now") aren't worth remembering.
            if isEphemeral(value, name: context.name) { return nil }
            value = bareAction(value, name: context.name)
            guard isClearAction(value) else { return nil }
            if parsed == .theyAsked || cat == "theyasked" {
                guard them else { return nil }          // the reader asking isn't "they asked you"
                return Resolved(kind: .theyAsked, value: value)
            }
            if them {
                if hasTheyPromisedKind { return Resolved(kind: theyPromisedKind, value: value) }
                let phrased = "\(value) (\(context.name) said they would)"
                return Resolved(kind: theyPromisedKind, value: phrased.count <= InsightGuard.maxValueLength ? phrased : value)
            }
            return Resolved(kind: .promiseMade, value: value)

        case .job, .location, .family, .interests, .health, .education:
            // About the contact, or not at all.
            if let subject, subject != "them" { return nil }
            if parsed == .interests, speaker == "me" { return nil }
            if parsed == .location {
                if matches(value, planPattern) {
                    // A plan isn't where they live; at most it's a life event.
                    guard meaningfulWords(value) >= 3 else { return nil }
                    return Resolved(kind: .lifeEvent, value: value)
                }
            }
            if parsed == .family, matches(value, readerFamilyWords) { return nil }
            guard meaningfulWords(value) >= 3 else { return nil }
            return Resolved(kind: parsed, value: value)

        case .lifeEvent:
            // The contact's own change (their job, baby, move, wedding), not a feeling about one, not someone else's.
            if let subject, subject != "them" { return nil }
            guard !matches(value, greetingPattern), !matches(value, reactionPattern), !matches(value, birthdayPattern),
                  matches(value, lifeEventPattern), meaningfulWords(value) >= 3 else { return nil }
            if mentionsSomeoneElse(value, contact: context.name) { return nil }
            return Resolved(kind: .lifeEvent, value: value)

        case .moneyOwed:
            // A debt, not a payment that already happened: "owes", "lent", "pay back", "borrowed", "settle".
            let v = value.lowercased()
            let debt = ["owe", "owes", "owed", "lent", "lend", "borrow", "pay back", "pay you back", "payback", "settle", "due to you", "you owe"]
            let past = ["transferred", "sent ", "paid", "credited", "received"]
            guard !matches(value, greetingPattern), meaningfulWords(value) >= 3,
                  debt.contains(where: v.contains), !past.contains(where: v.contains) else { return nil }
            return Resolved(kind: .moneyOwed, value: value)

        case .upcomingDate:
            guard !matches(value, greetingPattern), meaningfulWords(value) >= 3 else { return nil }
            return Resolved(kind: parsed, value: value)
        }
    }

    // MARK: Reader's family

    /// The reader's family names: from Contax (passed in) plus anyone the reader calls "my wife Princy" in their own lines.
    static func readerFamily(context: ExtractionContext, transcript: String) -> Set<String> {
        var names = Set(context.readerFamily.map { $0.lowercased() })
        for line in transcript.split(separator: "\n") where line.contains("] Me: ") {
            let l = String(line)
            for re in myFamilyPatterns {
                for m in re.matches(in: l, range: NSRange(l.startIndex..., in: l)) {
                    if let r = Range(m.range(withName: "name"), in: l) { names.insert(l[r].lowercased()) }
                }
            }
        }
        names.remove(context.name.lowercased())
        return names.filter { $0.count >= 2 }
    }

    private static let relWords = "wife|husband|partner|daughter|son|kid|child|baby|mom|mother|mum|dad|father|brother|sister|bro|sis|in-law|fiance|fiancee"
    private static let myFamilyPatterns: [NSRegularExpression] = [
        "\\bmy (?:\(relWords))\\s+(?<name>[A-Z][a-z]+)",
        "\\b(?<name>[A-Z][a-z]+),? (?:is )?my (?:\(relWords))\\b",
    ].map { try! NSRegularExpression(pattern: $0) }

    static func mentionsAny(_ value: String, _ names: Set<String>) -> Bool {
        let words = Set(InsightKeys.normalize(value).split(separator: " ").map(String.init))
        return names.contains { name in
            let n = InsightKeys.normalize(name)
            return words.contains(n) || words.contains(n + "s")
        }
    }

    // MARK: Phrasing

    private static let framingPrefix = try! NSRegularExpression(pattern:
        #"^(?:(?:you|i|we|me|they|he|she|the user|user|the reader|reader|the contact|contact|NAME)(?:'ll| will| would| have| has| had| are| is| am)?\s+)?(?:(?:promised|promises|agreed|agrees|offered|offers|committed|commits|said|says|plans?|planned|intends?|needs?|needed|has|have|had|wants?|wanted|is going|are going|am going|was going|asked(?: you| me)?|asks(?: you| me)?|will|would|should|must|can|could|to)\s+(?:to\s+)?)+"#,
        options: [.caseInsensitive])

    /// "You promised to buy rasgulla…" → "buy rasgulla…"; "Satyam will submit the app" → "submit the app".
    static func bareAction(_ v: String, name: String) -> String {
        let pattern = framingPrefix.pattern.replacingOccurrences(of: "NAME", with: NSRegularExpression.escapedPattern(for: name.isEmpty ? "\u{0}" : name))
        let re = (try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])) ?? framingPrefix
        var s = v.trimmingCharacters(in: .whitespacesAndNewlines)
        s = re.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "")
        s = s.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        guard let f = s.first else { return s }
        return f.lowercased() + s.dropFirst()
    }

    /// A real future action: at least three words, starting with a present-tense verb-like word, no stray one-letter tokens.
    static func isClearAction(_ v: String) -> Bool {
        let words = v.split(separator: " ").map(String.init)
        guard words.count >= 3, let first = words.first?.lowercased(), first.allSatisfy(\.isLetter), first.count >= 2 else { return false }
        // Past tense ("booked the hotel") reports what happened; it isn't something still to do.
        if first.hasSuffix("ed"), !["need", "feed", "seed", "speed", "embed", "shed", "bleed", "breed", "proceed", "succeed", "exceed", "heed", "weed"].contains(first) { return false }
        if ["is", "are", "was", "were", "been", "be", "has", "have", "had", "already", "done", "got"].contains(first) { return false }
        if ["the", "a", "an", "some", "something", "stuff", "things", "this", "that", "it", "reply", "replies", "message", "messages"].contains(first) { return false }
        // Garbled ("send x reply opportunities"): one-letter tokens other than "a"/"i".
        if words.contains(where: { $0.count == 1 && $0.first!.isLetter && !["a", "i", "A", "I"].contains($0) }) { return false }
        return true
    }

    static func meaningfulWords(_ v: String) -> Int {
        InsightKeys.normalize(v).split(separator: " ").filter { $0.count >= 2 || $0.allSatisfy(\.isNumber) }.count
    }

    private static func matches(_ s: String, _ re: NSRegularExpression) -> Bool {
        re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
    }

    private static let planPattern = try! NSRegularExpression(pattern:
        #"\b(plan|plans|planning|planned|thinking|might|may|considering|consider|want|wants|wanting|hoping|hope|will|going to|soon|next (week|month|year)|moving|relocating|shifting|eventually|someday)\b"#, options: [.caseInsensitive])
    private static let greetingPattern = try! NSRegularExpression(pattern:
        #"^\W*(happy|congrats|congratulations|good (morning|night|evening|afternoon)|best wishes|wishing|wishes|many happy|merry|cheers|thank|thanks|welcome)\b|\bhappy (birthday|bday|anniversary|new year|diwali|holi|eid|christmas|holidays)\b"#, options: [.caseInsensitive])
    private static let lifeEventPattern = try! NSRegularExpression(pattern:
        #"\b(job|joined|joining|promot\w*|hired|laid off|quit|resign\w*|retir\w*|baby|born|pregnan\w*|expecting|wedding|married|marry|engag\w*|divorc\w*|mov(e|ed|ing)|relocat\w*|graduat\w*|degree|admission|admitted|surgery|operation|hospital\w*|diagnos\w*|passed away|died|funeral|bought|house|home|apartment|launched|started|founded|company|startup|new)\b"#, options: [.caseInsensitive])
    /// "Atharv's birthday", "Riya's wedding": someone other than the contact.
    static func mentionsSomeoneElse(_ v: String, contact: String) -> Bool {
        let re = try! NSRegularExpression(pattern: #"\b([A-Z][a-z]+)['’]s\b"#)
        let c = contact.lowercased()
        return re.matches(in: v, range: NSRange(v.startIndex..., in: v)).contains { m in
            guard let r = Range(m.range(at: 1), in: v) else { return false }
            return v[r].lowercased() != c
        }
    }

    private static let statusPattern = try! NSRegularExpression(pattern:
        #"\b(is|are|was|were|been|got|already|all)\s+(\w+\s+)?(booked|done|sent|confirmed|paid|finished|completed|ready|sorted|fixed|arranged|delivered|reserved|bought|received|settled|cleared)\b"#, options: [.caseInsensitive])
    private static let reactionPattern = try! NSRegularExpression(pattern:
        #"\b(excited|thrilled|happy|glad|delighted|sad|upset|worried|nervous|anxious|missing|misses|missed|miss|looking forward|can'?t wait|proud|feels?|feeling)\b"#, options: [.caseInsensitive])
    private static let birthdayPattern = try! NSRegularExpression(pattern: #"\b(birthday|bday|b'day|anniversary)\b"#, options: [.caseInsensitive])
    private static let readerFamilyWords = try! NSRegularExpression(pattern: #"\b(your|my|the reader'?s|reader'?s|user'?s)\b"#, options: [.caseInsensitive])
}
