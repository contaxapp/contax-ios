import Foundation

// MARK: - Family signals

/// Who's family, from signals already in the address book: relations on your own card, what you told
/// Contax ("Princy is my wife"), how you saved them ("Mom", "Dinesh Mama"…), and the "Family" group.
/// Pure helpers are testable without a store.
///
/// The rules, most important first:
///  - A relation word is *yours* only when it is essentially the whole name ("Mom", "Papa ❤️", "My Wife").
///  - "<someone>'s Mom", "Priya Mom", "Rahul ki mummy", "Mom of Kabir" are someone else's relatives.
///  - Indian honorifics (Aunty, Uncle, Bhaiya, Didi, Bhai, Ji, Sir…) are used for neighbours, friends'
///    parents, drivers and shopkeepers. Alone they're no family signal.
///  - Specific kin titles after a name ("Dinesh Mama", "Pushpa Nani", "SN Mausaji") are likely relatives:
///    extended family, never Core.
///  - Hearts and pet names ("Princy ❤️", "Bacchu") suggest a partner but need the user to confirm.
enum FamilySignals {
    /// Weekly for parents.
    static let parentCadence: Int16 = 7
    /// A per-person cadence meaning "never nudge" (partners: you talk every day anyway).
    static let noCadence: Int16 = -1

    static let momWords: Set<String> = ["mom", "mum", "mother", "mommy", "mummy", "mama", "mamma", "maa", "amma", "ammi", "mammi", "mumma",
                                        "aai", "ammu", "mummyji", "maaji", "ma"]
    static let dadWords: Set<String> = ["dad", "father", "daddy", "papa", "pappa", "baba", "appa", "abba", "pops", "pitaji", "papaji", "abbu",
                                        "bapu", "daddyji", "pa"]
    /// Words people save parents as.
    static var parentWords: Set<String> { momWords.union(dadWords) }
    /// Explicit partner words.
    static let partnerWords: Set<String> = ["wife", "wifey", "husband", "hubby", "partner", "spouse", "girlfriend", "boyfriend", "gf", "bf", "fiance", "fiancee", "patni", "pati"]
    /// Pet names: suggestive of a partner, never certain.
    static let petNames: Set<String> = ["babe", "baby", "bae", "jaan", "jaanu", "janu", "love", "lovey", "sweetheart", "sweetie", "honey",
                                        "hunny", "bacchu", "bachhu", "bachu", "darling", "shona", "sona", "boo", "cutie", "beloved", "mylove"]
    /// Heart and love emoji.
    static let loveEmoji: Set<Unicode.Scalar> = ["❤", "♥", "💕", "💖", "💗", "💘", "💞", "😍", "🥰", "💑", "💍", "💓", "💝", "😘", "💜", "💙", "💚", "🧡", "💛", "🤍", "🖤", "🩷", "❣", "💋", "💏"]
    static let siblingWords: Set<String> = ["bro", "brother", "sis", "sister", "bhai", "bhaiya", "bhaiyya", "bhaia", "didi", "di", "behen", "behna", "bhaijaan"]
    static let childWords: Set<String> = ["son", "daughter", "beta", "beti"]
    /// Specific kin titles ("Dinesh Mama" is your maternal uncle Dinesh). Likely relatives, extended family.
    static let extendedWords: Set<String> = [
        "mama", "mamaji", "mamu", "mami", "mamiji", "nana", "nanaji", "nani", "naniji", "nanu", "dada", "dadaji", "dadi", "dadiji",
        "mausa", "mausaji", "mausi", "mausiji", "masi", "masiji", "maasi", "chacha", "chachaji", "chachu", "chachi", "chachiji",
        "bua", "buaji", "fufa", "fufaji", "phupha", "phuphaji", "tau", "tauji", "tai", "taiji", "sala", "saala", "saali", "sali", "devar",
        "nanad", "nanand", "grandma", "grandpa", "granny", "grandmother", "grandfather", "cousin", "nephew", "niece", "inlaw",
        "bhatija", "bhatiji", "bhanja", "bhanji", "jiju", "jija", "jijaji", "jijuji", "bhabhi", "bhabi", "bhabhiji", "bhaujai",
    ]
    /// Kin titles that are also honorifics: they need the same surname (or another signal) to count.
    static let honorificKin: Set<String> = ["jiju", "jija", "jijaji", "jijuji", "bhabhi", "bhabi", "bhabhiji"]
    /// Respect words, not kinship.
    static let honorifics: Set<String> = [
        "aunty", "auntie", "aunt", "uncle", "bhaiya", "bhaiyya", "bhaia", "didi", "di", "bhai", "ji", "sir", "madam", "maam", "mam",
        "uncleji", "auntyji", "auntieji", "didiji", "bhaiyaji", "sahab", "saab", "bhaisahab", "anna", "akka", "dost",
    ]
    /// Relation nouns that belong to whoever is named before them ("Priya Mom" is Priya's mom).
    static var relationNouns: Set<String> { parentWords.union(partnerWords).union(childWords).union(["brother", "sister", "bro", "sis", "behen"]) }

    /// Everything that marks a relative; used by the calendar matcher for aliases.
    static var allKinWords: Set<String> { parentWords.union(partnerWords).union(siblingWords).union(childWords).union(extendedWords) }

    /// Fillers allowed around a whole-name relation word ("My Mom", "Mom ❤️").
    static let fillers: Set<String> = ["my", "meri", "mera", "mere", "the", "dear", "dearest", "sweet", "home", "own"]

    /// Relation kinds that count as family when set on a person (from your card or confirmed in Contax).
    static let familyKinds: Set<String> = ["spouse", "partner", "parent", "child", "sibling", "family"]
    static let partnerKinds: Set<String> = ["spouse", "partner"]

    // MARK: Classification

    enum Confidence: Int, Comparable, Codable {
        case none, low, medium, high
        static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
    }

    struct Classification: Equatable {
        enum Kind: Equatable {
            /// Nothing to go on.
            case none
            /// Your parent, sibling, partner or child.
            case immediate
            /// A likely relative (Mama, Nani, Mausaji…).
            case extended
            /// Hearts or pet names: ask before treating them as your partner.
            case likelyPartner
            /// Someone else's relative ("Palit's Mom", "Anita Husband").
            case othersRelation
            /// A respect word only ("Anju Aunty", "Bunty Bhaiya").
            case honorific
        }
        var kind: Kind = .none
        var confidence: Confidence = .none
        /// "parent", "spouse", "sibling", "child", "family" for immediate/extended.
        var relation: String?
        /// The word as saved ("mama").
        var word: String?
        /// Whose relative this is, for `.othersRelation` ("palit").
        var owner: String?

        static let none = Classification()

        var isFamily: Bool { kind == .immediate || kind == .extended }
        var isParent: Bool { kind == .immediate && relation == "parent" }
    }

    private struct Token { var text: String; var possessive: Bool }

    /// Lower-cased, diacritic-free words in a name ("Mom ❤️" → ["mom"]).
    static func words(_ text: String) -> [String] {
        text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current).lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
    }

    /// Words with possessive marks kept ("Palit's" → palit, possessive), and "ji" folded into the word before it.
    private static func tokens(_ text: String) -> [Token] {
        let raw = text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current).lowercased()
            .replacingOccurrences(of: "’", with: "'").replacingOccurrences(of: "‘", with: "'")
            .split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == "'") })
        var out: [Token] = []
        for piece in raw {
            var t = String(piece)
            var possessive = false
            if t.hasSuffix("'s") { t.removeLast(2); possessive = true } else if t.hasSuffix("s'") { t.removeLast(1); possessive = true }
            t = t.replacingOccurrences(of: "'", with: "")
            guard !t.isEmpty else { continue }
            if t == "ji", let last = out.last, !last.possessive { out[out.count - 1].text += "ji"; continue }
            out.append(Token(text: t, possessive: possessive))
        }
        return out
    }

    static func hasLoveEmoji(_ text: String) -> Bool {
        text.unicodeScalars.contains(where: loveEmoji.contains)
    }

    private static func isKin(_ w: String) -> Bool {
        parentWords.contains(w) || partnerWords.contains(w) || siblingWords.contains(w) || childWords.contains(w) || extendedWords.contains(w)
    }

    private static func immediateRelation(_ w: String) -> String? {
        if parentWords.contains(w) { return "parent" }
        if partnerWords.contains(w) { return w == "partner" || w == "girlfriend" || w == "boyfriend" || w == "gf" || w == "bf" ? "partner" : "spouse" }
        if siblingWords.contains(w) { return "sibling" }
        if childWords.contains(w) { return "child" }
        return nil
    }

    /// Classifies one name string (a full name, or a nickname on its own).
    private static func classifyText(_ text: String, sameSurname: Bool, meFamily: String) -> Classification {
        var toks = tokens(text)
        guard !toks.isEmpty else { return .none }
        // "Mom of Kabir": a relation word followed by "of".
        if let i = toks.firstIndex(where: { $0.text == "of" }), i > 0, toks[..<i].contains(where: { isKin($0.text) }) {
            return Classification(kind: .othersRelation, confidence: .high, word: toks[..<i].last { isKin($0.text) }?.text,
                                  owner: toks[(i + 1)...].map(\.text).joined(separator: " "))
        }
        // "Palit's Mom", "Rani bhabi's Brother": anything possessive before a relation word.
        if let i = toks.firstIndex(where: \.possessive), toks[(i + 1)...].contains(where: { isKin($0.text) || honorifics.contains($0.text) }) {
            return Classification(kind: .othersRelation, confidence: .high, word: toks[(i + 1)...].first { isKin($0.text) || honorifics.contains($0.text) }?.text,
                                  owner: toks[...i].map(\.text).joined(separator: " "))
        }
        // "Rahul ki mummy", "Priya ka bhai", "Sonu ke papa".
        if let i = toks.firstIndex(where: { ["ki", "ka", "ke"].contains($0.text) }), i > 0, i + 1 < toks.count,
           isKin(toks[i + 1].text) || honorifics.contains(toks[i + 1].text) {
            return Classification(kind: .othersRelation, confidence: .high, word: toks[i + 1].text, owner: toks[..<i].map(\.text).joined(separator: " "))
        }
        // "Palits Mom" (no apostrophe) is covered below: a name followed by a relation noun is that person's relative.

        // Drop fillers and your own surname.
        let mine = meFamily
        toks.removeAll { fillers.contains($0.text) || (!mine.isEmpty && $0.text == mine) }
        guard !toks.isEmpty else { return .none }
        let kinIdx = toks.indices.filter { isKin(toks[$0].text) || honorifics.contains(toks[$0].text) || petNames.contains(toks[$0].text) }
        let names = toks.indices.filter { !kinIdx.contains($0) }

        // Whole name is relation words: "Mom", "Papa", "Wife", "Nani", "Didi", "Uncle", "Jaanu".
        if names.isEmpty {
            let w = toks[kinIdx[0]].text
            if parentWords.contains(w) { return Classification(kind: .immediate, confidence: .high, relation: "parent", word: w) }
            if partnerWords.contains(w) { return Classification(kind: .immediate, confidence: .high, relation: immediateRelation(w), word: w) }
            if siblingWords.contains(w) {
                // "Didi" or "Bhaiya" alone is as often a neighbour as a sibling.
                if honorifics.contains(w) && !sameSurname { return Classification(kind: .honorific, word: w) }
                return Classification(kind: .immediate, confidence: sameSurname ? .high : .medium, relation: "sibling", word: w)
            }
            if childWords.contains(w) { return Classification(kind: .immediate, confidence: .medium, relation: "child", word: w) }
            if extendedWords.contains(w) {
                if honorificKin.contains(w) && !sameSurname { return Classification(kind: .honorific, word: w) }
                return Classification(kind: .extended, confidence: .medium, relation: "family", word: w)
            }
            if petNames.contains(w) { return Classification(kind: .likelyPartner, confidence: .medium, relation: "partner", word: w) }
            return sameSurname ? Classification(kind: .extended, confidence: .low, relation: "family", word: w) : Classification(kind: .honorific, word: w)
        }

        // A name plus relation words.
        let firstName = names[0]
        for i in kinIdx {
            let w = toks[i].text
            let afterName = i > firstName
            if afterName {
                // "Dinesh Mama", "Pushpa Nani", "SN Mausaji": your likely relative.
                if extendedWords.contains(w) && !honorificKin.contains(w) && !(relationNouns.contains(w) && !["mama", "nana", "dada", "baba"].contains(w)) {
                    return Classification(kind: .extended, confidence: .medium, relation: "family", word: w)
                }
                if honorificKin.contains(w) {
                    return sameSurname ? Classification(kind: .extended, confidence: .medium, relation: "family", word: w) : Classification(kind: .honorific, word: w)
                }
                // "Rahul Bansal Bhai" with your surname: a sibling. "Bunty Bhaiya": a respect word.
                if siblingWords.contains(w) && honorifics.contains(w) {
                    return sameSurname ? Classification(kind: .immediate, confidence: .high, relation: "sibling", word: w) : Classification(kind: .honorific, word: w)
                }
                // "Priya Mom", "Bai Anita Husband": that person's relative.
                if relationNouns.contains(w) {
                    if sameSurname, siblingWords.contains(w) { return Classification(kind: .immediate, confidence: .high, relation: "sibling", word: w) }
                    return Classification(kind: .othersRelation, confidence: .high, word: w, owner: toks[..<i].map(\.text).joined(separator: " "))
                }
                if honorifics.contains(w) {
                    return sameSurname ? Classification(kind: .extended, confidence: .low, relation: "family", word: w) : Classification(kind: .honorific, word: w)
                }
            } else {
                // "Mom Sunita", "Bhai Rahul": possibly yours, not certain.
                if parentWords.contains(w) { return Classification(kind: .immediate, confidence: .medium, relation: "parent", word: w) }
                if partnerWords.contains(w) { return Classification(kind: .likelyPartner, confidence: .medium, relation: "partner", word: w) }
                if extendedWords.contains(w) && !honorificKin.contains(w) { return Classification(kind: .extended, confidence: .medium, relation: "family", word: w) }
                if siblingWords.contains(w), sameSurname { return Classification(kind: .immediate, confidence: .high, relation: "sibling", word: w) }
                if honorifics.contains(w) || honorificKin.contains(w) || siblingWords.contains(w) {
                    return sameSurname ? Classification(kind: .extended, confidence: .low, relation: "family", word: w) : Classification(kind: .honorific, word: w)
                }
            }
            if petNames.contains(w) { return Classification(kind: .likelyPartner, confidence: .medium, relation: "partner", word: w) }
        }
        return .none
    }

    /// Classifies a contact from how it's saved. `meFamilyName` is your own surname, if known.
    static func classify(given: String, family: String = "", nickname: String = "", meFamilyName: String = "") -> Classification {
        let mine = words(meFamilyName).joined(separator: " ")
        let sameSurname = !mine.isEmpty && mine.count >= 2 && words(family).joined(separator: " ") == mine
        let name = classifyText([given, family].filter { !$0.isEmpty }.joined(separator: " "), sameSurname: sameSurname, meFamily: mine)
        let nick = classifyText(nickname, sameSurname: sameSurname, meFamily: mine)
        func priority(_ c: Classification) -> Int {
            switch c.kind {
            case .immediate: c.confidence == .high ? 60 : 50
            case .extended: 40 + c.confidence.rawValue
            case .likelyPartner: 30
            case .othersRelation: 20
            case .honorific: 10
            case .none: 0
            }
        }
        var best = priority(nick) > priority(name) ? nick : name
        // Someone else's relative stays that way, even with a pet-name nickname.
        if name.kind == .othersRelation, best.kind != .immediate || best.confidence < .high { return name }
        if [.none, .honorific].contains(best.kind), hasLoveEmoji(given + family + nickname) {
            best = Classification(kind: .likelyPartner, confidence: .medium, relation: "partner", word: "❤️")
        }
        return best
    }

    /// The family word you saved them with, when it marks *your* relative ("Mom", "Dinesh Mama"). Nil for honorifics
    /// and other people's relatives.
    static func kinWord(given: String, nickname: String, family: String = "") -> String? {
        let c = classify(given: given, family: family, nickname: nickname)
        return c.isFamily && c.confidence >= .medium ? c.word : nil
    }

    static func isParentWord(_ w: String?) -> Bool { w.map(parentWords.contains) ?? false }

    // MARK: Partner prompt

    private static let partnerDismissedKey = "family.partnerPromptDismissed"

    /// "No" on "Is Princy your partner?" — not asked again.
    static func dismissPartnerPrompt(_ id: UUID, defaults: UserDefaults = .standard) {
        var s = Set(defaults.stringArray(forKey: partnerDismissedKey) ?? [])
        s.insert(id.uuidString)
        defaults.set(Array(s), forKey: partnerDismissedKey)
    }

    static func partnerPromptDismissed(_ id: UUID, defaults: UserDefaults = .standard) -> Bool {
        (defaults.stringArray(forKey: partnerDismissedKey) ?? []).contains(id.uuidString)
    }
}

// MARK: - Relationship to you

extension Relationship {
    /// Marks a Relationship that says what this person is *to you* ("Princy is my wife"). Stored on their record,
    /// never synced to their Apple card. The optional suffix is the label you chose (":wife").
    static let toMeMarker = "contax.me"

    var isToMe: Bool { note?.hasPrefix(Self.toMeMarker) ?? false }

    /// "wife", "husband", or nil.
    var toMeLabel: String? {
        guard let n = note, n.hasPrefix(Self.toMeMarker + ":") else { return nil }
        let l = String(n.dropFirst(Self.toMeMarker.count + 1))
        return l.isEmpty ? nil : l
    }
}

extension Person {
    /// What you told Contax this person is to you.
    var relationToMeRecord: Relationship? { relationshipList.first(where: \.isToMe) }

    /// "spouse", "partner", "parent", "child", "sibling", "family", "friend", "colleague", or nil.
    var confirmedRelationToMe: String? { relationToMeRecord?.kind }

    var isPartner: Bool { confirmedRelationToMe.map(FamilySignals.partnerKinds.contains) ?? false }

    /// Confirmed family: set on the person screen, or by confirming a suggestion.
    var isConfirmedFamily: Bool { confirmedRelationToMe.map(FamilySignals.familyKinds.contains) ?? false }

    /// "Wife", "Husband", "Partner", "Parent", "Family", "Friend"…
    var relationToMeTitle: String? {
        guard let r = relationToMeRecord else { return nil }
        if let l = r.toMeLabel { return l.capitalized }
        if r.kind == "family" { return "Family" }
        return r.relationshipKind.title
    }

    var familyClassification: FamilySignals.Classification {
        FamilySignals.classify(given: givenName ?? "", family: familyName ?? "", nickname: nickname ?? "")
    }

    /// Hearts or a pet name, and you haven't told Contax yet (or said "No").
    var isLikelyPartnerUnconfirmed: Bool {
        guard !isMe, !isArchived, relationToMeRecord == nil, !FamilySignals.partnerPromptDismissed(uuid) else { return false }
        return familyClassification.kind == .likelyPartner
    }

    /// Your family: confirmed, or saved with a family word that is yours ("Mom", "Dinesh Mama"), or in the "Family" group.
    /// Honorifics ("Anju Aunty") and other people's relatives ("Palit's Mom") aren't.
    var isFamilyMember: Bool {
        if let k = confirmedRelationToMe { return FamilySignals.familyKinds.contains(k) }
        let c = familyClassification
        if c.isFamily && c.confidence >= .medium { return true }
        return customGroups.contains { $0.displayName.folded == "family" }
    }

    /// A parent-like person you'd *call* ("Call Mom"), rather than "check in with".
    var isParentLike: Bool {
        if let k = confirmedRelationToMe { return k == "parent" }
        return familyClassification.isParent || (reconnectDays == FamilySignals.parentCadence && isFamilyMember)
    }

    /// Warm, specific verb for nudges: "Call Mom", "Catch up with Didi", "Reach out to Sam".
    var reachOutPhrase: String {
        if isParentLike { return "Call \(firstName)" }
        if isFamilyMember { return "Catch up with \(firstName)" }
        return "Reach out to \(firstName)"
    }
}
