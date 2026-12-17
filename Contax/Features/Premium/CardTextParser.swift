import Foundation

/// Turns OCR'd business-card lines into a contact. Pure and deterministic (unit-testable).
///
/// Contact points come from NSDataDetector (phones, emails, websites, addresses). The rest is
/// heuristic: company lines carry a legal suffix or match the email domain; titles contain role
/// keywords; the name is the most prominent (tallest) line of 2–4 capitalised words without digits.
enum CardTextParser {
    struct Line: Equatable {
        var text: String
        /// Relative text height (0 when unknown). Taller lines are more likely to be the name.
        var height: Double = 0
        /// Relative vertical position, 1 = top of the card.
        var top: Double = 0
    }

    static let companySuffixes: Set<String> = [
        "inc", "inc.", "llc", "l.l.c.", "ltd", "ltd.", "limited", "gmbh", "corp", "corp.", "corporation", "co.", "company",
        "plc", "pvt", "pvt.", "llp", "s.a.", "sa", "ag", "bv", "b.v.", "oy", "ab", "srl", "s.r.l.", "pte", "pty", "k.k.",
        "group", "labs", "studio", "studios", "technologies", "technology", "capital", "partners", "ventures", "holdings",
        "consulting", "solutions", "systems", "bank", "university", "agency", "foundation", "associates",
    ]

    static let titleKeywords: Set<String> = [
        "ceo", "cto", "cfo", "coo", "cmo", "cpo", "cio", "founder", "co-founder", "cofounder", "owner", "president", "vp",
        "vice", "director", "manager", "head", "lead", "engineer", "developer", "designer", "partner", "principal",
        "consultant", "analyst", "officer", "associate", "architect", "specialist", "executive", "coordinator", "chief",
        "advisor", "adviser", "scientist", "researcher", "professor", "attorney", "lawyer", "counsel", "doctor", "md",
        "representative", "sales", "marketing", "product", "operations", "recruiter", "intern", "chairman", "editor",
        "producer", "strategist", "administrator", "assistant", "agent", "broker", "investor", "accountant", "secretary",
    ]

    static let freeMailDomains: Set<String> = [
        "gmail", "googlemail", "yahoo", "outlook", "hotmail", "icloud", "me", "mac", "aol", "proton", "protonmail",
        "live", "msn", "yandex", "zoho", "gmx", "mail", "rediffmail", "qq", "163",
    ]

    static func parse(text: String) -> PersonSnapshot {
        parse(lines: text.components(separatedBy: .newlines).map { Line(text: $0) })
    }

    static func parse(lines rawLines: [Line]) -> PersonSnapshot {
        let lines = rawLines
            .map { Line(text: $0.text.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "|•·"))), height: $0.height, top: $0.top) }
            .filter { !$0.text.isEmpty }
        var s = PersonSnapshot()
        var used = Set<Int>()
        let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType([.phoneNumber, .link, .address]).rawValue)
        let emailRegex = /[A-Z0-9a-z._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}/

        for (i, line) in lines.enumerated() {
            let text = line.text
            let ns = text as NSString
            var covered = 0
            for m in text.matches(of: emailRegex) {
                let e = String(m.output).lowercased()
                if !s.emails.contains(where: { $0.value == e }) { s.emails.append(.init(label: "work", value: e)) }
                covered += m.output.count
            }
            for m in detector?.matches(in: text, range: NSRange(location: 0, length: ns.length)) ?? [] {
                switch m.resultType {
                case .phoneNumber:
                    guard let number = m.phoneNumber, number.filter(\.isNumber).count >= 6 else { continue }
                    let prefix = ns.substring(to: m.range.location)
                    s.phones.append(.init(label: phoneLabel(prefix: prefix), value: number))
                    covered += m.range.length
                case .link:
                    guard let url = m.url else { continue }
                    if url.scheme == "mailto" {
                        let e = url.absoluteString.replacingOccurrences(of: "mailto:", with: "").lowercased()
                        if !s.emails.contains(where: { $0.value == e }) { s.emails.append(.init(label: "work", value: e)) }
                    } else if !s.emails.contains(where: { url.absoluteString.contains($0.value) }) {
                        let social = ContactParser.socialProfile(for: url)
                        if !s.socials.contains(where: { $0.url == social.url }) { s.socials.append(social) }
                    }
                    covered += m.range.length
                case .address:
                    if let a = address(from: m), s.addresses.isEmpty { s.addresses.append(a) }
                    covered += m.range.length
                default: break
                }
            }
            let letters = text.filter { $0.isLetter || $0.isNumber }.count
            if covered > 0 && (Double(covered) / Double(max(ns.length, 1)) > 0.45 || letters < 4) { used.insert(i) }
        }

        // Multi-line addresses are only found when lines are joined.
        if s.addresses.isEmpty, let detector {
            let joined = lines.enumerated().filter { !used.contains($0.offset) }.map(\.element.text).joined(separator: "\n")
            let ns = joined as NSString
            if let m = detector.matches(in: joined, range: NSRange(location: 0, length: ns.length)).first(where: { $0.resultType == .address }),
               let a = address(from: m) {
                s.addresses.append(a)
                let matched = ns.substring(with: m.range)
                for (i, line) in lines.enumerated() where matched.contains(line.text) { used.insert(i) }
            }
        }
        if let a = s.addresses.first {
            s.city = a.city
            s.region = a.state
            s.country = a.country
        }

        // Company.
        let emailDomainRoot: String? = s.emails.lazy.compactMap { e -> String? in
            guard let domain = e.value.split(separator: "@").last else { return nil }
            let parts = domain.split(separator: ".")
            guard parts.count >= 2 else { return nil }
            let root = String(parts[parts.count - 2]).lowercased()
            return freeMailDomains.contains(root) ? nil : root
        }.first
        var companyIndex: Int?
        for (i, line) in lines.enumerated() where !used.contains(i) {
            let words = wordsOf(line.text)
            if words.contains(where: { companySuffixes.contains($0.lowercased()) }) { companyIndex = i; break }
        }
        if companyIndex == nil, let root = emailDomainRoot {
            companyIndex = lines.indices.first { !used.contains($0) && lines[$0].text.lowercased().replacingOccurrences(of: " ", with: "").contains(root) }
        }
        if let companyIndex {
            s.organization = lines[companyIndex].text
            used.insert(companyIndex)
        } else if let root = emailDomainRoot {
            s.organization = root.prefix(1).uppercased() + root.dropFirst()
        }

        // Title.
        var titleIndex: Int?
        for (i, line) in lines.enumerated() where !used.contains(i) {
            let words = wordsOf(line.text).map { $0.lowercased() }
            if words.contains(where: { titleKeywords.contains($0) }) && line.text.filter(\.isNumber).count < 3 {
                titleIndex = i
                break
            }
        }

        // Name: most prominent name-like line that isn't the title.
        let candidates = lines.enumerated().filter { !used.contains($0.offset) && $0.offset != titleIndex && isNameLike($0.element.text) }
        let nameLine = candidates.max { a, b in
            if a.element.height != b.element.height { return a.element.height < b.element.height }
            return a.offset > b.offset // earlier lines win ties
        }
        if let nameLine {
            used.insert(nameLine.offset)
            var parts = wordsOf(nameLine.element.text)
            let honorifics: Set<String> = ["dr", "dr.", "mr", "mr.", "mrs", "mrs.", "ms", "ms.", "prof", "prof."]
            if let first = parts.first, honorifics.contains(first.lowercased()) { parts.removeFirst() }
            let suffixes: Set<String> = ["jr", "jr.", "sr", "sr.", "phd", "ph.d.", "mba", "md", "cpa", "esq", "ii", "iii"]
            while let last = parts.last, parts.count > 1, suffixes.contains(last.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ","))) { parts.removeLast() }
            parts = parts.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: ",")) }
            let isAllCaps = nameLine.element.text == nameLine.element.text.uppercased()
            parts = parts.map { isAllCaps ? $0.lowercased().capitalized : $0 }
            s.givenName = parts.first ?? ""
            s.familyName = parts.dropFirst().joined(separator: " ")
        }
        if let titleIndex {
            s.jobTitle = lines[titleIndex].text
            used.insert(titleIndex)
        }
        // A company line identical to the name (freelancers) isn't a company.
        if !s.organization.isEmpty, s.organization.folded == [s.givenName, s.familyName].joined(separator: " ").folded {
            s.organization = ""
        }
        return s
    }

    static func isNameLike(_ text: String) -> Bool {
        guard text.count <= 40, !text.contains("@"), text.filter(\.isNumber).isEmpty else { return false }
        if text.contains("www") || text.contains(".com") || text.contains("http") { return false }
        let words = wordsOf(text)
        guard (2...4).contains(words.count) else { return false }
        let lowerWords = words.map { $0.lowercased() }
        if lowerWords.contains(where: { companySuffixes.contains($0) || titleKeywords.contains($0) }) { return false }
        let allowed = CharacterSet.letters.union(CharacterSet(charactersIn: "-.'’,"))
        return words.allSatisfy { w in
            guard let first = w.unicodeScalars.first, CharacterSet.uppercaseLetters.contains(first) else { return false }
            return w.unicodeScalars.allSatisfy { allowed.contains($0) }
        }
    }

    static func wordsOf(_ text: String) -> [String] {
        text.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
    }

    static func phoneLabel(prefix: String) -> String {
        let p = prefix.lowercased().trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: ":.|")))
        if p.hasSuffix("fax") || p.hasSuffix("f") { return "work fax" }
        if p.hasSuffix("mobile") || p.hasSuffix("mob") || p.hasSuffix("cell") || p.hasSuffix("m") || p.hasSuffix("c") { return "mobile" }
        if p.hasSuffix("home") || p.hasSuffix("h") { return "home" }
        if p.hasSuffix("tel") || p.hasSuffix("phone") || p.hasSuffix("office") || p.hasSuffix("t") || p.hasSuffix("o") || p.hasSuffix("p") || p.hasSuffix("direct") || p.hasSuffix("d") { return "work" }
        return "mobile"
    }

    static func address(from m: NSTextCheckingResult) -> PersonSnapshot.Address? {
        guard let c = m.addressComponents else { return nil }
        let a = PersonSnapshot.Address(label: "work", street: c[.street] ?? "", city: c[.city] ?? "", state: c[.state] ?? "",
                                       postalCode: c[.zip] ?? "", country: c[.country] ?? "")
        return a.singleLine.isEmpty ? nil : a
    }
}
