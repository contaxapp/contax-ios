import Contacts
import CoreData
import Foundation

// iOS has no public way to read the Contacts "My Card": `CNContactStore.unifiedMeContactWithKeysToFetch`
// is macOS-only (`NS_AVAILABLE(10_11, NA)` in the iOS 26 SDK). So Contax finds your own card from what it
// knows about you and links it to "your contact card" (the isMe person), asking when it isn't sure.

// MARK: - Detection

/// What Contax knows about you, used to recognise your own card in Apple Contacts.
struct MeIdentity {
    /// Folded full names ("arpit bansal"): your card's name, the name you typed, your Apple ID name.
    var fullNames: Set<String> = []
    /// Your card's phone numbers (`SyncMerge.phoneKey`) and lowercased emails.
    var phones: Set<String> = []
    var emails: Set<String> = []
    /// The email Sign in with Apple shared (lowercased), if any.
    var appleIDEmail: String?
    /// Folded names of people you confirmed are your partner or family.
    var familyNames: Set<String> = []
    /// People your confirmed partner/family's cards point at (their relation back to you).
    var familyPointsAt: Set<UUID> = []

    init() {}

    init(me: Person?, userName: String, appleName: String, appleEmail: String, family: [Person]) {
        func add(_ name: String) {
            let key = ContactMatcher.nameKey(name, "")
            if key.contains(" ") { fullNames.insert(key) }
        }
        if let me {
            add([me.givenName ?? "", me.familyName ?? ""].joined(separator: " "))
            phones = Set(me.phoneList.compactMap(\.value).map(SyncMerge.phoneKey).filter { $0.count >= 6 })
            emails = Set(me.emailList.compactMap { $0.value?.lowercased() }.filter { !$0.isEmpty })
        }
        add(userName)
        add(appleName)
        let email = appleEmail.trimmingCharacters(in: .whitespaces).lowercased()
        // Hide-my-email relay addresses never appear on a contact card.
        if email.contains("@"), !email.hasSuffix("privaterelay.appleid.com") { appleIDEmail = email }
        for p in family {
            familyNames.insert(ContactMatcher.nameKey(p.givenName ?? "", p.familyName ?? ""))
            for r in p.relationshipList where FamilySignals.familyKinds.contains(r.kind ?? "") && !r.isToMe {
                if let id = r.otherPersonID { familyPointsAt.insert(id) }
            }
        }
        familyNames.remove("")
    }

    var isEmpty: Bool { fullNames.isEmpty && appleIDEmail == nil }
}

enum MeCardDetector {
    struct Candidate {
        var cnIdentifier: String
        var snapshot: PersonSnapshot
        /// The Contax person already linked to this card on this device, if any.
        var personID: UUID?
    }

    struct Match: Equatable {
        var cnIdentifier: String
        var personID: UUID?
        var score: Int
        var isStrong: Bool
        var reasons: [String]
    }

    enum Decision: Equatable {
        /// A unique strong match: link without asking.
        case link(Match)
        /// A likely match: ask "Is this you?".
        case ask(Match)
        case none
    }

    /// Scores one card against you.
    ///  - exact full name: 4 · shared phone: 3 · shared email: 3 · your Apple ID email: 6
    ///  - your partner/family point back at it (by link or related name): 2
    /// Strong = exact full name plus a phone or email shared with your card, or your Apple ID email.
    static func score(_ c: Candidate, _ me: MeIdentity) -> Match {
        var score = 0
        var reasons: [String] = []
        let name = ContactMatcher.nameKey(c.snapshot.givenName, c.snapshot.familyName)
        let exactName = name.contains(" ") && me.fullNames.contains(name)
        if exactName { score += 4; reasons.append("name") }
        let phones = Set(c.snapshot.phones.map { SyncMerge.phoneKey($0.value) }.filter { $0.count >= 6 })
        let emails = Set(c.snapshot.emails.map { $0.value.lowercased() })
        let sharedPhone = !phones.isDisjoint(with: me.phones)
        let sharedEmail = !emails.isDisjoint(with: me.emails)
        if sharedPhone { score += 3; reasons.append("phone") }
        if sharedEmail { score += 3; reasons.append("email") }
        let appleEmail = me.appleIDEmail.map(emails.contains) ?? false
        if appleEmail { score += 6; reasons.append("apple id email") }
        let relationNames = Set(c.snapshot.relations.filter { FamilySignals.familyKinds.contains($0.label.lowercased()) }
            .map { ContactMatcher.nameKey($0.value, "") })
        if !relationNames.isDisjoint(with: me.familyNames) || c.personID.map(me.familyPointsAt.contains) == true {
            score += 2; reasons.append("family")
        }
        let strong = (exactName && (sharedPhone || sharedEmail)) || appleEmail
        return Match(cnIdentifier: c.cnIdentifier, personID: c.personID, score: score, isStrong: strong, reasons: reasons)
    }

    static func decide(_ candidates: [Candidate], me: MeIdentity) -> Decision {
        guard !me.isEmpty || !me.phones.isEmpty || !me.emails.isEmpty else { return .none }
        let matches = candidates.map { score($0, me) }.filter { $0.score > 0 }
        let strong = matches.filter(\.isStrong)
        if strong.count == 1 { return .link(strong[0]) }
        // Exactly one card in all of Contacts carries your full name (first + last, from what you typed or
        // Sign in with Apple): that's yours. Common in practice, since the in-app card often has no number yet.
        // Only when your in-app card has no number of its own; a different number on that card means "ask".
        if strong.isEmpty, me.phones.isEmpty {
            let byName = matches.filter { $0.reasons.contains("name") }
            if byName.count == 1 { var m = byName[0]; m.isStrong = true; return .link(m) }
        }
        // Several strong matches (two cards with your name and number): don't guess, ask about the best.
        let pool = strong.isEmpty ? matches.filter { $0.reasons.contains("name") || $0.reasons.contains("apple id email") } : strong
        guard let top = pool.max(by: { $0.score < $1.score }), top.score >= 4,
              pool.filter({ $0.score == top.score }).count == 1 else { return .none }
        var ask = top
        ask.isStrong = false
        return .ask(ask)
    }
}

// MARK: - State

/// Where the link to your own Apple card lives.
///  - Per device (UserDefaults): which card it is (`myCardCNIdentifier`, CNContact ids differ per device),
///    whether that card is your real My Card (`meCardLinked`), cards an older Contax created for NameDrop,
///    cards you said aren't you, and the pending "Is this you?" suggestion.
///  - Synced (iCloud key-value, mirrored to UserDefaults): that a card is linked, people merged into your
///    card, and people you said aren't you, so other devices re-link by matching and never ask again.
final class MeCardStore: @unchecked Sendable {
    static let shared = MeCardStore(defaults: .standard, cloud: .default)

    static let cnKey = "myCardCNIdentifier"
    static let linkedKey = "meCardLinked"
    static let legacyKey = "myCardLegacyCNIdentifiers"
    static let suggestionKey = "meCardSuggestion"
    static let suggestionCNKey = "meCardSuggestionCN"
    static let declinedCNKey = "meCardDeclinedCN"
    static let toastKey = "meCardLinkToastShown"
    static let syncedLinkedKey = "meCardLinkedSomewhere"
    static let syncedMergedKey = "meCardMergedPeople"
    static let syncedDeclinedKey = "meCardDeclinedPeople"

    let defaults: UserDefaults
    private let cloud: NSUbiquitousKeyValueStore?
    /// Your Sign in with Apple name and email (Keychain), overridable in tests.
    var appleIDProfile: () -> (name: String, email: String)

    init(defaults: UserDefaults, cloud: NSUbiquitousKeyValueStore?) {
        self.defaults = defaults
        self.cloud = cloud
        appleIDProfile = { [defaults] in
            guard let id = defaults.string(forKey: "appleUserID"), !id.isEmpty else { return ("", "") }
            let name = [Keychain.read("apple.\(id).given") ?? "", Keychain.read("apple.\(id).family") ?? ""].joined(separator: " ")
            return (name, Keychain.read("apple.\(id).email") ?? "")
        }
    }

    // Per device

    /// The Apple card NameDrop uses: your linked My Card, or (before linking) the one MyCardSync created.
    var cnIdentifier: String? { defaults.string(forKey: Self.cnKey) }

    /// True when `cnIdentifier` is your real Apple card, two-way synced with your Contax card.
    var isLinked: Bool { defaults.bool(forKey: Self.linkedKey) && cnIdentifier != nil }

    var linkedCNIdentifier: String? { isLinked ? cnIdentifier : nil }

    /// Cards an older Contax created for NameDrop. Left untouched, never imported.
    var legacyCNIdentifiers: Set<String> {
        var out = Set(defaults.stringArray(forKey: Self.legacyKey) ?? [])
        if !defaults.bool(forKey: Self.linkedKey), let id = cnIdentifier { out.insert(id) }
        return out
    }

    func setLinked(_ cnID: String) {
        if !defaults.bool(forKey: Self.linkedKey), let old = cnIdentifier, old != cnID {
            defaults.set(Array(Set(defaults.stringArray(forKey: Self.legacyKey) ?? []).union([old])), forKey: Self.legacyKey)
        }
        defaults.set(cnID, forKey: Self.cnKey)
        defaults.set(true, forKey: Self.linkedKey)
        clearSuggestion()
        putSynced(true, Self.syncedLinkedKey)
    }

    /// The linked card is gone from Apple Contacts on this device.
    func clearLink() {
        defaults.removeObject(forKey: Self.cnKey)
        defaults.set(false, forKey: Self.linkedKey)
    }

    var suggestedPersonID: UUID? { defaults.string(forKey: Self.suggestionKey).flatMap(UUID.init(uuidString:)) }
    var suggestedCN: String? { defaults.string(forKey: Self.suggestionCNKey) }

    func suggest(cn: String, personID: UUID?) {
        defaults.set(cn, forKey: Self.suggestionCNKey)
        if let personID { defaults.set(personID.uuidString, forKey: Self.suggestionKey) } else { defaults.removeObject(forKey: Self.suggestionKey) }
    }

    func clearSuggestion() {
        defaults.removeObject(forKey: Self.suggestionKey)
        defaults.removeObject(forKey: Self.suggestionCNKey)
    }

    var declinedCNs: Set<String> { Set(defaults.stringArray(forKey: Self.declinedCNKey) ?? []) }

    /// "Not me": remembered for the person (synced) and the card (this device).
    func decline(personID: UUID?, cn: String?) {
        if let cn { defaults.set(Array(declinedCNs.union([cn])), forKey: Self.declinedCNKey) }
        if let personID { putSynced(Array(declinedPeople.union([personID]).map(\.uuidString)), Self.syncedDeclinedKey) }
        clearSuggestion()
    }

    // Synced

    var declinedPeople: Set<UUID> { syncedIDs(Self.syncedDeclinedKey) }
    var mergedPeople: Set<UUID> { syncedIDs(Self.syncedMergedKey) }
    var linkedOnAnotherDevice: Bool { cloud?.bool(forKey: Self.syncedLinkedKey) == true || defaults.bool(forKey: Self.syncedLinkedKey) }

    func noteMerged(_ id: UUID) {
        putSynced(Array(mergedPeople.union([id]).map(\.uuidString)), Self.syncedMergedKey)
    }

    var toastShown: Bool {
        get { defaults.bool(forKey: Self.toastKey) }
        set { defaults.set(newValue, forKey: Self.toastKey) }
    }

    private func syncedIDs(_ key: String) -> Set<UUID> {
        let local = defaults.stringArray(forKey: key) ?? []
        let remote = (cloud?.array(forKey: key) as? [String]) ?? []
        return Set((local + remote).compactMap(UUID.init(uuidString:)))
    }

    private func putSynced(_ value: Any, _ key: String) {
        defaults.set(value, forKey: key)
        cloud?.set(value, forKey: key)
    }

    /// What Contax knows about you right now. Call on `ctx`'s queue.
    func identity(me: Person?, in ctx: NSManagedObjectContext) -> MeIdentity {
        let apple = appleIDProfile()
        let family = DataStore.fetchPeople(in: ctx, predicate: NSPredicate(format: "isMe == NO AND ANY relationships.note BEGINSWITH %@", Relationship.toMeMarker))
            .filter { $0.isConfirmedFamily }
        return MeIdentity(me: me, userName: defaults.string(forKey: "userName") ?? "", appleName: apple.name, appleEmail: apple.email, family: family)
    }
}

// MARK: - Merging into your card

enum MeCardLinker {
    /// Merges another person into your card without touching Apple Contacts (the caller owns the links):
    /// interactions, facts, relationships, notes, reminders, photos and custom groups move; phones, emails and
    /// addresses are unioned (normalized), richer values kept. The duplicate is deleted, never its Apple card.
    static func mergeIntoMe(_ duplicate: Person, me: Person, store: MeCardStore, in ctx: NSManagedObjectContext) {
        guard duplicate != me else { return }
        let id = duplicate.uuid
        DataStore.merge(duplicate, into: me, in: ctx, touchAppleContacts: false, keepRicher: true)
        store.noteMerged(id)
        if store.suggestedPersonID == id { store.clearSuggestion() }
    }

    /// "This is me" on a person screen. Runs on the main context; the next contacts pass links the card.
    @MainActor
    static func confirm(_ person: Person, in ctx: NSManagedObjectContext, links: ContactLinkStore = .shared, store: MeCardStore = .shared) {
        guard !person.isMe else { return }
        let cn = links.link(for: person.uuid)?.cnIdentifier
        if let me = DataStore.me(in: ctx) {
            if let cn {
                links.remove(person.uuid)
                links.persist()
                store.setLinked(cn)
            }
            mergeIntoMe(person, me: me, store: store, in: ctx)
        } else {
            // No card yet: this person becomes it, keeping their link.
            person.isMe = true
            person.modifiedAt = .now
            if let cn { store.setLinked(cn) }
            store.clearSuggestion()
        }
        ctx.saveIfNeeded()
        SyncCoordinator.shared.scheduleContactsSync(after: 0.3)
    }

    @MainActor
    static func decline(_ personID: UUID, links: ContactLinkStore = .shared, store: MeCardStore = .shared) {
        store.decline(personID: personID, cn: links.link(for: personID)?.cnIdentifier ?? store.suggestedCN)
    }
}
