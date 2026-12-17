import Foundation

/// Finds the Contax person that most likely represents a given contact record.
/// Strong signals: a shared phone number or email. Weak signal: identical full name
/// (only accepted when that name is unique among candidates).
final class ContactMatcher {
    private var byPhone: [String: [Person]] = [:]
    private var byEmail: [String: [Person]] = [:]
    private var byName: [String: [Person]] = [:]

    init(people: [Person]) {
        people.forEach(add)
    }

    func add(_ p: Person) {
        for phone in p.phoneList.compactMap(\.value).map(PhoneNormalizer.normalize) where phone.count >= 6 {
            byPhone[phone, default: []].append(p)
        }
        for email in p.emailList.compactMap({ $0.value?.lowercased() }) where !email.isEmpty {
            byEmail[email, default: []].append(p)
        }
        let key = Self.nameKey(p.givenName ?? "", p.familyName ?? "")
        if !key.isEmpty { byName[key, default: []].append(p) }
    }

    func remove(_ p: Person) {
        for k in byPhone.keys { byPhone[k]?.removeAll { $0 == p } }
        for k in byEmail.keys { byEmail[k]?.removeAll { $0 == p } }
        for k in byName.keys { byName[k]?.removeAll { $0 == p } }
    }

    func bestMatch(for s: PersonSnapshot) -> Person? {
        var scores: [NSManagedObjectIDKey: (Person, Int)] = [:]
        func bump(_ p: Person, _ by: Int) {
            let k = NSManagedObjectIDKey(p)
            scores[k] = (p, (scores[k]?.1 ?? 0) + by)
        }
        for phone in s.phones.map({ PhoneNormalizer.normalize($0.value) }) where phone.count >= 6 {
            byPhone[phone]?.forEach { bump($0, 3) }
        }
        for email in s.emails.map({ $0.value.lowercased() }) {
            byEmail[email]?.forEach { bump($0, 3) }
        }
        let key = Self.nameKey(s.givenName, s.familyName)
        if !key.isEmpty, let named = byName[key] {
            named.forEach { bump($0, named.count == 1 ? 2 : 1) }
        }
        guard let best = scores.values.max(by: { $0.1 < $1.1 }) else { return nil }
        // A name match alone needs to be unique; contact-point matches are strong enough.
        if best.1 >= 3 { return best.0 }
        if best.1 == 2, s.phones.isEmpty && s.emails.isEmpty || best.0.phoneList.isEmpty && best.0.emailList.isEmpty { return best.0 }
        if best.1 == 2 {
            // Same unique name but each side has contact points that don't overlap: likely different people.
            return nil
        }
        return nil
    }

    static func nameKey(_ given: String, _ family: String) -> String {
        let raw = (given + " " + family).trimmingCharacters(in: .whitespaces)
        return raw.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .components(separatedBy: .whitespaces).filter { !$0.isEmpty }.joined(separator: " ")
    }
}

struct NSManagedObjectIDKey: Hashable {
    let id: ObjectIdentifier
    init(_ p: Person) { id = ObjectIdentifier(p) }
}
