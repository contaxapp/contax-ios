import Contacts
import Foundation

/// Fields Contax and Apple Contacts both hold. The raw value is used in user-facing messages.
enum SyncField: String, CaseIterable, Sendable {
    case givenName = "first name", middleName = "middle name", familyName = "last name", nickname
    case jobTitle = "job title", department, organization = "company"
    case phoneticGivenName = "phonetic first name", phoneticFamilyName = "phonetic last name"
    case phones = "phone numbers", emails = "email addresses", addresses, socials = "profiles and websites"
    case birthday, dates, relations = "related names"

    static let scalars: [SyncField] = [.givenName, .middleName, .familyName, .nickname, .jobTitle, .department,
                                       .organization, .phoneticGivenName, .phoneticFamilyName]
}

/// One value of a multi-valued field, used to find values that linger in Apple Contacts.
enum SyncValue: Hashable {
    case phone(String)
    case email(String)
    case address(PersonSnapshot.Address)
    case social(PersonSnapshot.Social)
    case date(PersonSnapshot.DayMonth)
    case birthday(PersonSnapshot.DayMonth)
    case relation(PersonSnapshot.Labeled)

    var display: String {
        switch self {
        case .phone(let v), .email(let v): return v
        case .address(let a): return a.singleLine
        case .social(let s): return s.url.isEmpty ? s.username : s.url
        case .date(let d): return "the date \(d.day)/\(d.month)"
        case .birthday: return "the birthday"
        case .relation(let r): return r.value
        }
    }
}

/// Normalisation, three-way merge and write verification for the Contax ↔ Apple Contacts sync.
///
/// The link keeps the last snapshot both sides agreed on ("base"). For every field:
///   - Contax unchanged since base → Apple's value wins (an Apple-side edit flows in)
///   - Contax changed             → Contax's value wins (even if Apple changed too)
/// Multi-valued fields merge per value: a value removed in Contax stays removed even though
/// Apple still has it, and a value added in Apple comes in unless Contax touched it.
enum SyncMerge {
    // MARK: Normalised keys

    static func phoneKey(_ v: String) -> String {
        let n = PhoneNormalizer.normalize(v)
        return n.isEmpty ? trimmed(v).lowercased() : n
    }
    static func emailKey(_ v: String) -> String { trimmed(v).lowercased() }
    static func addressKey(_ a: PersonSnapshot.Address) -> String {
        // isoCountryCode is left out: Apple fills it in on its own.
        [a.street, a.city, a.state, a.postalCode, a.country].map { trimmed($0).lowercased() }.joined(separator: "|")
    }
    static func socialKey(_ s: PersonSnapshot.Social) -> String {
        let url = normalizedURL(s.url)
        if s.service == "website" { return "w|" + url }
        return "s|" + s.service.lowercased() + "|" + (url.isEmpty ? s.username.lowercased() : url)
    }
    static func dateKey(_ d: PersonSnapshot.DayMonth) -> String { "\(d.month)-\(d.day)-\(d.year)" }
    static func relationKey(_ r: PersonSnapshot.Labeled) -> String { r.label.lowercased() + "|" + folded(r.value) }

    static func normalizedURL(_ raw: String) -> String {
        var s = trimmed(raw).lowercased()
        for prefix in ["https://", "http://"] where s.hasPrefix(prefix) { s.removeFirst(prefix.count) }
        if s.hasPrefix("www.") { s.removeFirst(4) }
        while s.hasSuffix("/") { s.removeLast() }
        return s
    }

    /// Labels after a round trip through Apple's label constants, so "cell" and "mobile" compare equal.
    static func phoneLabel(_ l: String) -> String { LabelMapper.plain(LabelMapper.phoneLabel(l), fallback: "mobile") }
    static func genericLabel(_ l: String, fallback: String) -> String { LabelMapper.plain(LabelMapper.genericLabel(l), fallback: fallback) }

    private static func trimmed(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }
    private static func folded(_ s: String) -> String {
        trimmed(s).folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    }

    // MARK: Comparison

    /// The fields that sync, with everything Contax-only cleared.
    static func syncView(_ s: PersonSnapshot) -> PersonSnapshot {
        var c = s
        c.id = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!
        c.notes = []; c.groups = []
        c.city = ""; c.region = ""; c.country = ""; c.metAt = ""; c.metEvent = ""
        return c
    }

    private static func scalar(_ s: PersonSnapshot, _ f: SyncField) -> String {
        switch f {
        case .givenName: s.givenName
        case .middleName: s.middleName
        case .familyName: s.familyName
        case .nickname: s.nickname
        case .jobTitle: s.jobTitle
        case .department: s.department
        case .organization: s.organization
        case .phoneticGivenName: s.phoneticGivenName
        case .phoneticFamilyName: s.phoneticFamilyName
        default: ""
        }
    }

    private static func setScalar(_ s: inout PersonSnapshot, _ f: SyncField, _ v: String) {
        switch f {
        case .givenName: s.givenName = v
        case .middleName: s.middleName = v
        case .familyName: s.familyName = v
        case .nickname: s.nickname = v
        case .jobTitle: s.jobTitle = v
        case .department: s.department = v
        case .organization: s.organization = v
        case .phoneticGivenName: s.phoneticGivenName = v
        case .phoneticFamilyName: s.phoneticFamilyName = v
        default: break
        }
    }

    /// Sorted (key, label) pairs for a list field; labels left out when `labels` is false.
    private static func signature(_ s: PersonSnapshot, _ f: SyncField, labels: Bool) -> [String] {
        func pair(_ k: String, _ l: String) -> String { labels ? k + "#" + l : k }
        let items: [String]
        switch f {
        case .phones: items = s.phones.filter { !$0.value.isEmpty }.map { pair(phoneKey($0.value), phoneLabel($0.label)) }
        case .emails: items = s.emails.filter { !$0.value.isEmpty }.map { pair(emailKey($0.value), genericLabel($0.label, fallback: "home")) }
        case .addresses: items = s.addresses.filter { !$0.singleLine.isEmpty }.map { pair(addressKey($0), genericLabel($0.label, fallback: "home")) }
        case .socials: items = s.socials.filter { !($0.url.isEmpty && $0.username.isEmpty) }.map { socialKey($0) }
        case .dates: items = s.dates.map { pair(dateKey($0), genericLabel($0.label, fallback: "anniversary")) }
        case .relations: items = s.relations.filter { !$0.value.isEmpty }.map { relationKey($0) }
        case .birthday: items = s.birthday.map { [dateKey($0)] } ?? []
        default: items = [trimmed(scalar(s, f))]
        }
        return Array(Set(items)).sorted()
    }

    static func equal(_ a: PersonSnapshot, _ b: PersonSnapshot, _ f: SyncField, labels: Bool = true) -> Bool {
        signature(a, f, labels: labels) == signature(b, f, labels: labels)
    }

    /// Fields whose content differs (labels included).
    static func differences(_ a: PersonSnapshot, _ b: PersonSnapshot) -> [SyncField] {
        SyncField.allCases.filter { !equal(a, b, $0) }
    }

    // MARK: Three-way merge

    static func merge(base: PersonSnapshot, contax: PersonSnapshot, apple: PersonSnapshot) -> PersonSnapshot {
        var out = contax
        for f in SyncField.scalars where equal(contax, base, f) {
            setScalar(&out, f, scalar(apple, f))
        }
        if equal(contax, base, .birthday) { out.birthday = apple.birthday }
        out.phones = mergeList(base.phones, contax.phones, apple.phones, key: { phoneKey($0.value) },
                               same: { phoneLabel($0.label) == phoneLabel($1.label) })
        out.emails = mergeList(base.emails, contax.emails, apple.emails, key: { emailKey($0.value) },
                               same: { genericLabel($0.label, fallback: "home") == genericLabel($1.label, fallback: "home") })
        out.addresses = mergeList(base.addresses, contax.addresses, apple.addresses, key: addressKey,
                                  same: { genericLabel($0.label, fallback: "home") == genericLabel($1.label, fallback: "home") })
        out.socials = mergeList(base.socials, contax.socials, apple.socials, key: socialKey, same: { _, _ in true })
        out.dates = mergeList(base.dates, contax.dates, apple.dates, key: dateKey,
                              same: { genericLabel($0.label, fallback: "anniversary") == genericLabel($1.label, fallback: "anniversary") })
        out.relations = mergeList(base.relations, contax.relations, apple.relations, key: relationKey, same: { _, _ in true })
        return out
    }

    /// Per-value merge. `same` says whether two values with the same key are otherwise identical (label).
    static func mergeList<T>(_ base: [T], _ contax: [T], _ apple: [T], key: (T) -> String, same: (T, T) -> Bool) -> [T] {
        func index(_ list: [T]) -> [String: T] {
            var d: [String: T] = [:]
            for v in list where d[key(v)] == nil { d[key(v)] = v }
            return d
        }
        let b = index(base), c = index(contax), a = index(apple)
        var out: [T] = []
        var seen = Set<String>()
        for v in contax {
            let k = key(v)
            guard seen.insert(k).inserted else { continue }
            if let old = b[k] {
                if let theirs = a[k] {
                    // Both still have it: take Apple's version unless Contax edited it (e.g. the label).
                    out.append(same(v, old) ? theirs : v)
                } else if !same(v, old) {
                    out.append(v) // Apple removed it but Contax edited it: Contax wins.
                }
                // else: removed in Apple and untouched in Contax → removal flows in.
            } else {
                out.append(v) // Added in Contax.
            }
        }
        for v in apple {
            let k = key(v)
            // Added in Apple. Values Contax removed (in base, not in Contax) stay removed.
            if b[k] == nil, c[k] == nil, seen.insert(k).inserted { out.append(v) }
        }
        return out
    }

    /// Copies the synced fields of `merged` onto a full Contax snapshot, keeping Contax-only fields.
    static func copySyncFields(from m: PersonSnapshot, into s: inout PersonSnapshot) {
        for f in SyncField.scalars { setScalar(&s, f, scalar(m, f)) }
        s.phones = m.phones; s.emails = m.emails; s.addresses = m.addresses; s.socials = m.socials
        s.birthday = m.birthday; s.dates = m.dates; s.relations = m.relations
    }

    // MARK: Verification

    struct Verification {
        /// Values Apple still shows that Contax removed or replaced.
        var lingering: [SyncValue] = []
        /// Values Contax has that Apple didn't keep.
        var missing: [SyncValue] = []
        /// Single-value fields that didn't take.
        var mismatched: [SyncField] = []
        var isClean: Bool { lingering.isEmpty && missing.isEmpty && mismatched.isEmpty }
    }

    /// Compares what Apple Contacts now shows with what Contax intended. Labels and formatting are ignored.
    static func verify(intended i: PersonSnapshot, actual a: PersonSnapshot) -> Verification {
        var v = Verification()
        for f in SyncField.scalars where !equal(i, a, f, labels: false) { v.mismatched.append(f) }

        func diff<T>(_ want: [T], _ have: [T], key: (T) -> String, wrap: (T) -> SyncValue) {
            let wk = Set(want.map(key)), hk = Set(have.map(key))
            var seen = Set<String>()
            for x in have where !wk.contains(key(x)) && seen.insert(key(x)).inserted { v.lingering.append(wrap(x)) }
            for x in want where !hk.contains(key(x)) && seen.insert(key(x)).inserted { v.missing.append(wrap(x)) }
        }
        diff(i.phones.filter { !$0.value.isEmpty }, a.phones, key: { phoneKey($0.value) }, wrap: { .phone($0.value) })
        diff(i.emails.filter { !$0.value.isEmpty }, a.emails, key: { emailKey($0.value) }, wrap: { .email($0.value) })
        diff(i.addresses.filter { !$0.singleLine.isEmpty }, a.addresses, key: addressKey, wrap: { .address($0) })
        diff(i.dates, a.dates, key: dateKey, wrap: { .date($0) })
        diff(i.relations.filter { !$0.value.isEmpty }, a.relations, key: relationKey, wrap: { .relation($0) })

        // Socials: Apple may fill in a URL from a username (or the reverse), so match either way.
        let want = i.socials.filter { !($0.url.isEmpty && $0.username.isEmpty) }
        for s in a.socials where !want.contains(where: { socialEquivalent($0, s) }) { v.lingering.append(.social(s)) }
        for s in want where !a.socials.contains(where: { socialEquivalent($0, s) }) { v.missing.append(.social(s)) }

        switch (i.birthday, a.birthday) {
        case (nil, let b?): v.lingering.append(.birthday(b))
        case (let w?, nil): v.missing.append(.birthday(w))
        case (let w?, let h?) where dateKey(w) != dateKey(h): v.lingering.append(.birthday(h)); v.missing.append(.birthday(w))
        default: break
        }
        return v
    }

    static func socialEquivalent(_ a: PersonSnapshot.Social, _ b: PersonSnapshot.Social) -> Bool {
        let aw = a.service == "website", bw = b.service == "website"
        guard aw == bw else { return false }
        if !aw && a.service.lowercased() != b.service.lowercased() { return false }
        let au = normalizedURL(a.url), bu = normalizedURL(b.url)
        if !au.isEmpty && au == bu { return true }
        return !a.username.isEmpty && a.username.lowercased() == b.username.lowercased()
    }

    // MARK: Card editing

    static func contains(_ card: CNContact, _ value: SyncValue) -> Bool {
        let s = PersonSnapshot(cn: card, includeNotes: false)
        switch value {
        case .phone(let p): return s.phones.contains { phoneKey($0.value) == phoneKey(p) }
        case .email(let e): return s.emails.contains { emailKey($0.value) == emailKey(e) }
        case .address(let a): return s.addresses.contains { addressKey($0) == addressKey(a) }
        case .social(let x): return s.socials.contains { socialEquivalent($0, x) }
        case .date(let d): return s.dates.contains { dateKey($0) == dateKey(d) }
        case .birthday(let d): return s.birthday.map { dateKey($0) == dateKey(d) } ?? false
        case .relation(let r): return s.relations.contains { relationKey($0) == relationKey(r) }
        }
    }

    /// Removes the values from a card. Returns whether anything changed.
    @discardableResult
    static func remove(_ values: [SyncValue], from m: CNMutableContact) -> Bool {
        var changed = false
        func keep<T>(_ list: [T], _ drop: (T) -> Bool) -> [T] {
            let kept = list.filter { !drop($0) }
            if kept.count != list.count { changed = true }
            return kept
        }
        for value in values {
            switch value {
            case .phone(let p):
                m.phoneNumbers = keep(m.phoneNumbers) { phoneKey($0.value.stringValue) == phoneKey(p) }
            case .email(let e):
                m.emailAddresses = keep(m.emailAddresses) { emailKey($0.value as String) == emailKey(e) }
            case .address(let a):
                m.postalAddresses = keep(m.postalAddresses) {
                    let v = $0.value
                    return addressKey(.init(street: v.street, city: v.city, state: v.state, postalCode: v.postalCode, country: v.country)) == addressKey(a)
                }
            case .social(let x):
                m.socialProfiles = keep(m.socialProfiles) {
                    socialEquivalent(.init(service: $0.value.service.lowercased(), username: $0.value.username, url: $0.value.urlString), x)
                }
                m.urlAddresses = keep(m.urlAddresses) { socialEquivalent(.init(service: "website", username: "", url: $0.value as String), x) }
            case .date(let d):
                m.dates = keep(m.dates) {
                    let c = $0.value as DateComponents
                    return c.month == d.month && c.day == d.day && (c.year ?? 0) == d.year
                }
            case .birthday(let d):
                if let b = m.birthday, b.month == d.month, b.day == d.day, (b.year ?? 0) == d.year {
                    m.birthday = nil
                    changed = true
                }
            case .relation(let r):
                m.contactRelations = keep(m.contactRelations) {
                    relationKey(.init(label: LabelMapper.relationKind($0.label), value: $0.value.name)) == relationKey(r)
                }
            }
        }
        return changed
    }

    /// Name keys that identify the same person across linked cards: given+family, and nickname.
    static func nameKeys(_ c: CNContact) -> Set<String> {
        var keys = Set<String>()
        let full = ContactMatcher.nameKey(c.givenName, c.familyName)
        if !full.isEmpty { keys.insert("n|" + full) }
        let nick = folded(c.nickname)
        if !nick.isEmpty { keys.insert("k|" + nick) }
        return keys
    }
}
