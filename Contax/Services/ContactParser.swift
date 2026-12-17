import FirebaseAI
import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Turns rough text into a contact, e.g.
///   "Arpit 9876543210 bday 31.10 cmpy Acme met at Code Conf"
///   "Met Sarah Lee from Stripe at the YC dinner, she's a PM in SF, sarah@stripe.com"
/// Uses Apple's on-device model on iOS 26+, and a rule-based parser everywhere else.
/// Phones, emails and URLs always come from NSDataDetector for accuracy.
enum ContactParser {

    struct Result: Equatable {
        var snapshot = PersonSnapshot()
        var groupNames: [String] = []
        var note: String = ""
        var usedModel = false
        var source: IntelligenceSource = .rules
    }

    static var isModelAvailable: Bool {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, macOS 26.0, *) {
            if case .available = SystemLanguageModel.default.availability { return true }
        }
        #endif
        return false
    }

    /// On-device model (iOS 26) → Gemini (opt-in, longer notes) → rules + NaturalLanguage entity recognition.
    @MainActor
    static func parse(_ text: String) async -> Result {
        let rules = enrichWithEntities(parseWithRules(text), text: text)
        let wordCount = text.split(separator: " ").count
        var onDevice: (() async throws -> Result)?
        #if canImport(FoundationModels)
        if wordCount >= 4 {
            onDevice = {
                if #available(iOS 26.0, macOS 26.0, *) { return try await parseWithModel(text) }
                throw OnDeviceLLM.LLMError.unavailable
            }
        }
        #endif
        let cloud: (() async throws -> Result)? = (wordCount >= 8 || text.count > 60) ? { try await parseWithCloud(text) } : nil
        let r = await Intelligence.run(.parseContact, onDevice: onDevice, cloud: cloud, rules: { rules })
        var out = r.source == .rules ? r.value : merge(model: r.value, rules: rules)
        out.source = r.source
        out.usedModel = r.source != .rules
        return out
    }

    /// Fills gaps in the rule-based parse with Apple's named-entity recognition (people, organisations, places).
    static func enrichWithEntities(_ result: Result, text: String) -> Result {
        var r = result
        let e = NLAnalyzer.entities(in: text)
        if let name = e.people.first, r.snapshot.givenName.isEmpty || (r.snapshot.familyName.isEmpty && name.contains(" ") && name.hasPrefix(r.snapshot.givenName)) {
            let parts = name.split(separator: " ").map(String.init)
            r.snapshot.givenName = parts.first ?? r.snapshot.givenName
            r.snapshot.familyName = parts.dropFirst().joined(separator: " ")
        }
        if r.snapshot.organization.isEmpty, let org = e.organizations.first.flatMap(cleanOrganization) { r.snapshot.organization = org }
        if r.snapshot.city.isEmpty, let place = e.places.first(where: { $0.folded != r.snapshot.metEvent.folded }) { r.snapshot.city = place }
        return r
    }

    /// Gemini fallback (redacted: phones/emails come from data detectors instead).
    @MainActor
    static func parseWithCloud(_ text: String) async throws -> Result {
        struct CloudContact: Decodable {
            let firstName: String?, lastName: String?, company: String?, jobTitle: String?
            let city: String?, metAtEvent: String?, birthday: String?, note: String?
        }
        let schema = Schema.object(properties: [
            "firstName": .string(), "lastName": .string(), "company": .string(), "jobTitle": .string(),
            "city": .string(), "metAtEvent": .string(), "birthday": .string(description: "day.month, e.g. 31.10"), "note": .string(),
        ], optionalProperties: ["lastName", "company", "jobTitle", "city", "metAtEvent", "birthday", "note"])
        let c = try await CloudAI.json(CloudContact.self, system: """
        Extract contact details from a short note someone typed right after meeting a person.
        Only use information in the note; leave fields empty when unknown. Never invent details.
        The company is only its proper name; put any description of it in the note.
        """, prompt: "Note: \(Redactor.redact(text))", schema: schema)
        var r = Result()
        r.snapshot.givenName = c.firstName ?? ""
        r.snapshot.familyName = c.lastName ?? ""
        r.snapshot.organization = c.company ?? ""
        r.snapshot.jobTitle = c.jobTitle ?? ""
        r.snapshot.city = c.city ?? ""
        r.snapshot.metEvent = c.metAtEvent ?? ""
        r.snapshot.birthday = (c.birthday ?? "").isEmpty ? nil : parseDayMonth(c.birthday!)
        r.note = c.note ?? ""
        return r
    }

    // MARK: Rule-based

    static let keywordFields: [String: String] = [
        "bday": "birthday", "birthday": "birthday", "b'day": "birthday", "dob": "birthday", "born": "birthday",
        "cmpy": "company", "company": "company", "co": "company", "works": "company", "org": "company", "@": "company",
        "title": "title", "role": "title", "job": "title", "position": "title",
        "city": "city", "lives": "city", "from": "city", "in": "city", "location": "city",
        "met": "met", "event": "met",
        "note": "note", "notes": "note", "nb": "note",
        "nick": "nickname", "nickname": "nickname", "aka": "nickname",
        "group": "group", "#": "group",
    ]

    /// `region` decides how bare national phone numbers are read (e.g. a ten-digit Indian mobile becomes +91).
    static func parseWithRules(_ text: String, region: String? = Locale.current.region?.identifier) -> Result {
        var r = Result()
        let text = normalizeSpoken(text)
        var remaining = text

        // Contact points via data detectors.
        let types: NSTextCheckingResult.CheckingType = [.phoneNumber, .link]
        if let detector = try? NSDataDetector(types: types.rawValue) {
            let ns = text as NSString
            for m in detector.matches(in: text, range: NSRange(location: 0, length: ns.length)).reversed() {
                let s = ns.substring(with: m.range)
                if m.resultType == .phoneNumber, let phone = m.phoneNumber {
                    r.snapshot.phones.insert(.init(label: "mobile", value: normalizePhone(phone, region: region)), at: 0)
                } else if m.resultType == .link, let url = m.url {
                    if url.scheme == "mailto" {
                        r.snapshot.emails.insert(.init(label: "work", value: url.absoluteString.replacingOccurrences(of: "mailto:", with: "")), at: 0)
                    } else {
                        r.snapshot.socials.insert(socialProfile(for: url), at: 0)
                    }
                }
                remaining = remaining.replacingOccurrences(of: s, with: " ")
            }
        }
        // Emails without mailto are reported as links on some OS versions; catch plain ones too.
        let emailRegex = /[A-Z0-9a-z._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}/
        for m in remaining.matches(of: emailRegex) {
            let e = String(m.output)
            if !r.snapshot.emails.contains(where: { $0.value == e }) { r.snapshot.emails.append(.init(label: "work", value: e)) }
        }
        remaining = remaining.replacing(emailRegex, with: " ")
        r.snapshot.socials.removeAll { s in r.snapshot.emails.contains { s.url.contains($0.value) } }

        // Hashtag groups.
        for m in remaining.matches(of: /#(\w+)/) { r.groupNames.append(String(m.output.1)) }
        remaining = remaining.replacing(/#\w+/, with: " ")

        // Sentence patterns first, so descriptive clauses never leak into a field.
        let p = extractPatterns(&remaining)

        // Walk words, switching field when a keyword appears.
        let words = remaining.replacingOccurrences(of: ",", with: " , ").split(separator: " ").map(String.init)
        var current = "name"
        var buckets: [String: [String]] = [:]
        var i = 0
        while i < words.count {
            let w = words[i]
            let lw = w.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ":.;"))
            if lw.isEmpty { i += 1; continue }
            if w == "," { current = current == "name" ? "name_done" : current; i += 1; continue }
            if lw == "at", current == "met" { i += 1; continue }
            if lw == "met" && i + 1 < words.count && words[i + 1].lowercased() == "at" { current = "met"; i += 2; continue }
            // "Just met Rahul …": a leading "met" introduces the name, not the event.
            if (lw == "met" || lw == "meet"), current == "name", (buckets["name"] ?? []).allSatisfy({ nameFillers.contains($0.lowercased()) }) { i += 1; continue }
            if lw == "at" && current != "met" { current = buckets["company"] == nil && p.organization.isEmpty ? "company" : "met"; i += 1; continue }
            if let field = keywordFields[lw] {
                current = field
                i += 1
                continue
            }
            if ["she's", "he's", "they're", "is", "a", "an", "the", "works", "from"].contains(lw) && current == "name_done" { i += 1; continue }
            buckets[current, default: []].append(w)
            i += 1
        }

        let nameWords = (buckets["name"] ?? []).filter { $0.rangeOfCharacter(from: .letters) != nil && !nameFillers.contains($0.lowercased()) }
        if let first = nameWords.first { r.snapshot.givenName = first.capitalizedFirst }
        if nameWords.count > 1 { r.snapshot.familyName = nameWords.dropFirst().map(\.capitalizedFirst).joined(separator: " ") }
        func joined(_ k: String) -> String { (buckets[k] ?? []).joined(separator: " ").trimmingCharacters(in: .whitespaces) }
        r.snapshot.organization = p.organization.nilIfEmpty ?? cleanOrganization(joined("company")) ?? ""
        r.snapshot.jobTitle = p.jobTitle.nilIfEmpty ?? joined("title")
        r.snapshot.city = p.city.nilIfEmpty ?? joined("city").capitalized
        r.snapshot.metEvent = joined("met")
        r.snapshot.nickname = joined("nickname")
        let leftover = (buckets["name_done"] ?? []).filter { !noteFillers.contains($0.lowercased().trimmingCharacters(in: .punctuationCharacters)) }
        r.note = (p.notes + [joined("note"), leftover.joined(separator: " ")]).filter { !$0.isEmpty }.joined(separator: " ")
        if let g = buckets["group"] { r.groupNames += g }
        if let bday = p.birthday { r.snapshot.birthday = bday }
        else if let bday = joined("birthday").nilIfEmpty { r.snapshot.birthday = parseDayMonth(bday) }
        return r
    }

    static let nameFillers: Set<String> = ["met", "i", "just", "today", "yesterday", "this", "so", "and", "um", "uh", "okay", "ok"]
    static let noteFillers: Set<String> = [
        "number", "phone", "mobile", "cell", "contact", "email", "mail", "id", "is", "his", "her", "their", "my", "and",
        "there", "he", "she", "they", "it's", "its", "the", "a", "an", "on", "of", "to", "also", "so", "um", "uh",
    ]

    // MARK: Spoken-language normalisation

    /// Undoes how dictation writes contact details: "rahul at gmail dot com" → "rahul@gmail.com",
    /// "nine eight double seven …" → digits.
    static func normalizeSpoken(_ text: String) -> String {
        var s = text
        // Emails. The domain must contain "dot" or ".", so "Rahul at Zerodha" is left alone.
        let local = #"[A-Za-z0-9_%+-]+(?:\s+(?:dot|underscore|dash|hyphen)\s+[A-Za-z0-9_%+-]+)*"#
        let domain = #"[A-Za-z0-9-]+(?:(?:\s+dot\s+|\.)[A-Za-z0-9-]+)+"#
        let email = "\\b(\(local))\\s+(?i:at\\s+the\\s+rate(?:\\s+of)?|at)\\s+(\(domain))\\b"
        s = replaceMatches(email, in: s) { g in
            func tidy(_ part: String) -> String {
                part.replacingOccurrences(of: #"\s+(?i:dot)\s+"#, with: ".", options: .regularExpression)
                    .replacingOccurrences(of: #"\s+(?i:underscore)\s+"#, with: "_", options: .regularExpression)
                    .replacingOccurrences(of: #"\s+(?i:dash|hyphen)\s+"#, with: "-", options: .regularExpression)
            }
            guard let l = g[1], let d = g[2] else { return nil }
            let tld = d.split(whereSeparator: { $0 == "." || $0 == " " }).last.map(String.init) ?? ""
            guard tld.count >= 2, tld.allSatisfy(\.isLetter) else { return nil }
            return (tidy(l) + "@" + tidy(d)).lowercased()
        }
        return digitsFromWords(s)
    }

    private static let digitWords: [String: String] = [
        "zero": "0", "oh": "0", "one": "1", "two": "2", "three": "3", "four": "4", "five": "5",
        "six": "6", "seven": "7", "eight": "8", "nine": "9",
    ]

    /// Collapses runs of spoken digits ("nine eight double seven …", "98765 43210") into one number.
    /// Only runs of 7+ digits change, so "one of the founders" is untouched.
    static func digitsFromWords(_ text: String) -> String {
        let tokens = text.split(separator: " ").map(String.init)
        var out: [String] = []
        var run: [String] = []      // original tokens of the current run
        var digits = ""
        var repeatNext = 1
        func flush(suffix: String = "") {
            if digits.count >= 7 { out.append(digits + suffix) } else { out += run }
            run = []; digits = ""; repeatNext = 1
        }
        for t in tokens {
            let core = t.lowercased().trimmingCharacters(in: .punctuationCharacters)
            let trailing = t.last.map { ",.;!?".contains($0) } == true ? String(t.last!) : ""
            if core == "double" || core == "triple" {
                repeatNext = core == "double" ? 2 : 3
                run.append(t)
                continue
            }
            let d: String? = digitWords[core] ?? ((!core.isEmpty && core.allSatisfy(\.isASCII) && core.allSatisfy(\.isNumber)) ? core : nil)
            if let d {
                digits += d.count == 1 ? String(repeating: d, count: repeatNext) : d
                repeatNext = 1
                run.append(t)
                if !trailing.isEmpty { flush(suffix: trailing) }
                continue
            }
            flush()
            out.append(t)
        }
        flush()
        return out.joined(separator: " ")
    }

    /// Ten-digit Indian mobiles (6–9 first digit) become "+91 98765 43210" when the user is in India.
    static func normalizePhone(_ raw: String, region: String?) -> String {
        let digits = raw.filter(\.isNumber)
        let hasPlus = raw.trimmingCharacters(in: .whitespaces).hasPrefix("+")
        func indian(_ ten: Substring) -> String { "+91 \(ten.prefix(5)) \(ten.suffix(5))" }
        let mobile: (Substring) -> Bool = { $0.count == 10 && "6789".contains($0.first!) }
        if hasPlus || region != "IN" {
            if hasPlus, digits.hasPrefix("91"), mobile(digits.dropFirst(2)) { return indian(digits.dropFirst(2)) }
            return raw
        }
        if mobile(Substring(digits)) { return indian(Substring(digits)) }
        if digits.count == 11, digits.hasPrefix("0"), mobile(digits.dropFirst()) { return indian(digits.dropFirst()) }
        if digits.count == 12, digits.hasPrefix("91"), mobile(digits.dropFirst(2)) { return indian(digits.dropFirst(2)) }
        return raw
    }

    // MARK: Sentence patterns

    struct Patterns {
        var organization = "", jobTitle = "", city = ""
        var birthday: PersonSnapshot.DayMonth?
        var notes: [String] = []
    }

    /// Well-known cities, so "from Bangalore" is a place and "from Stockgrove" is a company.
    static let knownPlaces: Set<String> = [
        "bangalore", "bengaluru", "mumbai", "bombay", "delhi", "new delhi", "hyderabad", "chennai", "madras", "pune",
        "kolkata", "calcutta", "gurgaon", "gurugram", "noida", "ahmedabad", "jaipur", "kochi", "cochin", "chandigarh",
        "lucknow", "indore", "goa", "surat", "nagpur", "bhopal", "coimbatore", "mysore", "mysuru", "india",
        "london", "new york", "nyc", "sf", "san francisco", "bay area", "seattle", "boston", "austin", "los angeles", "la",
        "singapore", "dubai", "toronto", "sydney", "melbourne", "berlin", "paris", "tokyo", "hong kong", "amsterdam",
        "usa", "us", "uk", "canada", "australia", "germany",
    ]
    static func isPlace(_ s: String) -> Bool { knownPlaces.contains(s.folded) }

    /// Words that end a spoken proper noun ("from Zerodha He's …" has no punctuation).
    static let properNounStops: Set<String> = [
        "he", "she", "they", "he's", "she's", "they're", "his", "her", "their", "i", "we", "and", "the", "a", "an",
        "which", "who", "that", "number", "phone", "email", "birthday", "met", "is", "was", "in", "at", "from",
    ]
    static func trimProperNoun(_ s: String) -> String {
        var out: [Substring] = []
        for w in s.split(separator: " ") {
            if properNounStops.contains(w.lowercased()) { break }
            out.append(w)
        }
        return out.joined(separator: " ").trimmingCharacters(in: CharacterSet(charactersIn: " .'"))
    }

    private static let properNoun = #"[A-Z0-9][\w&'.-]*(?:\s+(?:[A-Z0-9][\w&'.-]*|&))*"#
    private static let titleWords = #"[A-Za-z][\w&/+-]*(?:\s+[A-Za-z][\w&/+-]*){0,5}?"#
    private static let pronounBe = #"(?i:he|she|they)(?:'s|’s|'re|\s+is|\s+are|\s+was)"#

    /// Pulls structured clauses out of `text` (replacing them with a comma), most specific first.
    static func extractPatterns(_ text: inout String) -> Patterns {
        var p = Patterns()
        let end = #"(?=\s*(?:[,.;!?]|$)|\s+(?i:there|in|at|from|based|for|with|and|since|number|phone|email|his|her|their)\b)"#

        // Birthday: "his birthday is on 12th March", "bday 31.10", "born on March 3rd".
        let date = #"(\d{1,2}(?:st|nd|rd|th)?(?:\s+of)?\s+[A-Za-z]{3,9}\.?(?:,?\s+\d{4})?|[A-Za-z]{3,9}\.?\s+\d{1,2}(?:st|nd|rd|th)?(?:,?\s+\d{4})?|\d{1,2}[./-]\d{1,2}(?:[./-]\d{2,4})?)"#
        let bday = #"(?i:(?:(?:his|her|their|my)\s+)?(?:birthday|bday|b'day|dob|born)(?:\s+(?:is|was|falls|on|of|date|:))*)\s+"# + date
        text = replaceMatches(bday, in: text) { g in
            guard p.birthday == nil, let d = g[1], let parsed = parseDayMonth(d) else { return nil }
            p.birthday = parsed
            return " , "
        }

        // "works at Zerodha as head of growth", "who works for Razorpay".
        let works = #"(?i:(?:who\s+)?(?:works?|working|worked|is\s+working)\s+(?:at|for|with))\s+("# + properNoun + ")" + #"(?:\s+(?i:as)\s+(?:(?i:a|an|the)\s+)?("# + titleWords + #")"# + end + ")?"
        text = replaceMatches(works, in: text) { g in
            guard p.organization.isEmpty, let org = g[1].map(trimProperNoun), !org.isEmpty else { return nil }
            p.organization = org
            if let t = g[2], !t.isEmpty { p.jobTitle = t }
            return " , "
        }

        // City: "she is from Bangalore", "lives in Pune", "based out of Mumbai".
        let place = #"([A-Z][\w.-]*(?:\s+[A-Z][\w.-]*){0,2}|[a-z][\w.-]*)"#
        let city = #"(?i:(?:\b(?:he|she|they|i)\s+)?(?:is|'s|’s|are|am|was|comes?|originally|hails)\s+from|(?:lives?|living|based|stays?|staying|located|settled)\s+(?:in|at|out\s+of))\s+"# + place
        text = replaceMatches(city, in: text) { g in
            guard p.city.isEmpty, let c = g[1].map(trimProperNoun), !c.isEmpty else { return nil }
            p.city = c.capitalizedFirst
            return " , "
        }

        // Title: "he's the head of growth there", "she is a PM at Stripe".
        let title = pronounBe + #"\s+(?i:the|a|an)\s+("# + titleWords + ")" + end + #"(?:\s+(?i:there))?(?:\s+(?i:at|with|of)\s+("# + properNoun + "))?"
        text = replaceMatches(title, in: text) { g in
            guard p.jobTitle.isEmpty, let t = g[1], !t.isEmpty, !looksLikeDescription(t) else { return nil }
            p.jobTitle = t
            if p.organization.isEmpty, let o = g[2].map(trimProperNoun), !o.isEmpty { p.organization = o }
            return " , "
        }

        // Organization: the proper noun after from/at, e.g. "Rahul from Zerodha", "Sam at Stripe, which …".
        let orgEnd = #"(?=\s*(?:[,.;!?]|$)|\s+(?i:which|who|that|and|as|where|he|she|they|his|her|their|number|phone|email|mobile|birthday|bday|in|since|for|is|was|met)\b)"#
        let org = #"(?<![Mm]et\s)\b(?i:from|at|with|joined)\s+("# + properNoun + ")" + orgEnd
        text = replaceMatches(org, in: text) { g in
            guard p.organization.isEmpty, let o = g[1].map(trimProperNoun), !o.isEmpty, o.first?.isLetter == true else { return nil }
            if isPlace(o) {
                if p.city.isEmpty { p.city = o }
                return " , "
            }
            p.organization = o
            return " , "
        }

        // Descriptions go to the note: ", which is a large trading firm that …", ", a payments company".
        let relative = #",?\s*\b(?i:which|who|that)\s+(?i:is|'s|’s|are|was|were|runs?|makes?|builds?|has|does|operates?|offers?|sells?|provides?|owns?|helps?|focuses)\b[^,.;!?]*"#
        text = replaceMatches(relative, in: text) { g in
            let clause = (g[0] ?? "").trimmingCharacters(in: CharacterSet(charactersIn: ", "))
            let body = clause.replacingOccurrences(of: #"^(?i:which|who|that)\s+(?i:is|'s|’s|are|was|were)\s+"#, with: "", options: .regularExpression)
            p.notes.append(body.capitalizedFirst)
            return " , "
        }
        let appositive = #",\s*((?i:a|an)\s+[^,.;!?]*?\b(?i:firm|company|startup|start-up|business|agency|bank|fund|platform|app|brand|studio|labs?|group|organisation|organization|enterprise|corporation|consultancy|ngo|fintech|unicorn|marketplace|exchange|broker|brokerage)s?\b)"#
        text = replaceMatches(appositive, in: text) { g in
            guard let d = g[1] else { return nil }
            p.notes.append(d.capitalizedFirst)
            return " , "
        }
        return p
    }

    /// Descriptive phrases a model or parser sometimes returns as a "company".
    static func looksLikeDescription(_ s: String) -> Bool {
        let words = s.split(separator: " ").map { $0.lowercased() }
        guard let first = words.first else { return false }
        if ["a", "an", "the", "which", "who", "that", "this", "some", "one"].contains(first) { return true }
        if words.count > 5 { return true }
        return words.contains { ["which", "that", "who", "runs", "is", "very", "large", "popular"].contains($0) }
    }

    /// Returns a clean organization name or nil when the text is a description, not a name.
    static func cleanOrganization(_ s: String) -> String? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ",.;")))
        guard !t.isEmpty, !looksLikeDescription(t) else { return nil }
        return t
    }

    /// NSRegularExpression replace with a closure; returning nil keeps the original match.
    static func replaceMatches(_ pattern: String, in text: String, _ transform: ([String?]) -> String?) -> String {
        guard let re = try? NSRegularExpression(pattern: pattern) else {
            assertionFailure("Bad pattern: \(pattern)")
            return text
        }
        let ns = text as NSString
        // Transform in reading order (so "first match wins" guards behave), replace back to front.
        var edits: [(NSRange, String)] = []
        for m in re.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            let groups: [String?] = (0..<m.numberOfRanges).map { i in
                let r = m.range(at: i)
                return r.location == NSNotFound ? nil : ns.substring(with: r)
            }
            if let replacement = transform(groups) { edits.append((m.range, replacement)) }
        }
        var out = ns
        for (range, replacement) in edits.reversed() { out = out.replacingCharacters(in: range, with: replacement) as NSString }
        return out as String
    }

    /// Accepts "31.10", "31/10/1990", "Oct 31", "31 October".
    static func parseDayMonth(_ raw: String) -> PersonSnapshot.DayMonth? {
        // Spoken forms: "on 12th of March", "March 3rd," → "12 March", "March 3".
        let s = raw
            .replacingOccurrences(of: #"(\d)(?:st|nd|rd|th)\b"#, with: "$1", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: #"^\s*(?i:on|is|was|the)\s+"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s+(?i:of)\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: ",.;")))
        let parts = s.split(whereSeparator: { "./-".contains($0) }).map(String.init)
        if parts.count >= 2, let a = Int(parts[0]), let b = Int(parts[1]) {
            let year = parts.count > 2 ? Int(parts[2]).map { $0 < 100 ? 1900 + $0 : $0 } ?? 0 : 0
            // Prefer day-first unless impossible (Contax users write "31.10").
            if a > 12 || Locale.current.region?.identifier != "US" || b > 12 {
                if (1...31).contains(a), (1...12).contains(b) { return .init(label: "birthday", day: a, month: b, year: year) }
            }
            if (1...12).contains(a), (1...31).contains(b) { return .init(label: "birthday", day: b, month: a, year: year) }
        }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        for fmt in ["MMM d", "d MMM", "MMMM d", "d MMMM", "MMM d yyyy", "d MMM yyyy", "d MMMM yyyy", "MMMM d, yyyy", "MMM d, yyyy", "MMMM d yyyy"] {
            f.dateFormat = fmt
            if let d = f.date(from: s) {
                let c = Calendar.current.dateComponents([.day, .month, .year], from: d)
                let y = fmt.contains("yyyy") ? c.year ?? 0 : 0
                return .init(label: "birthday", day: c.day ?? 1, month: c.month ?? 1, year: y)
            }
        }
        return nil
    }

    static func socialProfile(for url: URL) -> PersonSnapshot.Social {
        let host = (url.host ?? "").lowercased()
        let user = url.pathComponents.filter { $0 != "/" && $0 != "in" }.first ?? ""
        let service: String
        switch true {
        case host.contains("linkedin"): service = "linkedin"
        case host.contains("twitter") || host == "x.com": service = "twitter"
        case host.contains("instagram"): service = "instagram"
        case host.contains("facebook"): service = "facebook"
        case host.contains("github"): service = "github"
        default: service = "website"
        }
        var s = url.absoluteString
        if url.scheme == nil { s = "https://" + s }
        return .init(service: service, username: service == "website" ? "" : user, url: s)
    }

    static func merge(model ai: Result, rules: Result) -> Result {
        var out = ai
        out.usedModel = true
        // Detector results are authoritative for contact points.
        if !rules.snapshot.phones.isEmpty { out.snapshot.phones = rules.snapshot.phones }
        if !rules.snapshot.emails.isEmpty { out.snapshot.emails = rules.snapshot.emails }
        if !rules.snapshot.socials.isEmpty { out.snapshot.socials = rules.snapshot.socials }
        if out.snapshot.birthday == nil { out.snapshot.birthday = rules.snapshot.birthday }
        if out.snapshot.givenName.isEmpty { out.snapshot.givenName = rules.snapshot.givenName; out.snapshot.familyName = rules.snapshot.familyName }
        // Models sometimes return a description ("A large financial trading firm…") as the company.
        let modelOrg = out.snapshot.organization
        if cleanOrganization(modelOrg) == nil {
            if !modelOrg.isEmpty, !out.note.localizedCaseInsensitiveContains(modelOrg) {
                out.note = [modelOrg, out.note].filter { !$0.isEmpty }.joined(separator: ". ")
            }
            out.snapshot.organization = rules.snapshot.organization
        }
        if out.snapshot.city.isEmpty { out.snapshot.city = rules.snapshot.city }
        if out.snapshot.jobTitle.isEmpty { out.snapshot.jobTitle = rules.snapshot.jobTitle }
        if out.note.isEmpty { out.note = rules.note }
        out.groupNames = Array(Set(out.groupNames + rules.groupNames))
        return out
    }

    // MARK: On-device model (iOS 26+)

    #if canImport(FoundationModels)
    @available(iOS 26.0, macOS 26.0, *)
    @Generable
    struct ModelContact {
        @Guide(description: "The person's first / given name")
        var firstName: String
        @Guide(description: "The person's last / family name, empty if unknown")
        var lastName: String
        @Guide(description: "Proper name of the company or organization they work at, e.g. 'Zerodha'. Never a description of it. Empty if unknown")
        var company: String
        @Guide(description: "Job title or role, empty if unknown")
        var jobTitle: String
        @Guide(description: "City they live or work in, empty if unknown")
        var city: String
        @Guide(description: "Event or occasion where the user met them, e.g. 'YC dinner', empty if unknown")
        var metAtEvent: String
        @Guide(description: "Birthday as day.month (e.g. 31.10), empty if unknown")
        var birthday: String
        @Guide(description: "Any other useful context about the person, as a short note")
        var note: String
    }

    @available(iOS 26.0, macOS 26.0, *)
    static func parseWithModel(_ text: String) async throws -> Result {
        let session = LanguageModelSession(instructions: """
        You extract contact details from a short, informal note someone typed right after meeting a person.
        Only use information present in the note. Leave fields empty when unknown. Never invent details.
        The company is only its proper name (e.g. "Stockgrove"); put any description of it in the note.
        The note may come from speech recognition, so it can lack punctuation.
        """)
        let response = try await session.respond(to: "Note: \(text)", generating: ModelContact.self)
        let c = response.content
        var r = Result()
        r.snapshot.givenName = c.firstName
        r.snapshot.familyName = c.lastName
        r.snapshot.organization = c.company
        r.snapshot.jobTitle = c.jobTitle
        r.snapshot.city = c.city
        r.snapshot.metEvent = c.metAtEvent
        r.snapshot.birthday = c.birthday.isEmpty ? nil : parseDayMonth(c.birthday)
        r.note = c.note
        return r
    }
    #endif
}

extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
