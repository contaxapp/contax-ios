import CoreData
import Foundation

// MARK: - Person

@objc(Person)
public final class Person: NSManagedObject, Identifiable {
    @NSManaged public var id: UUID?
    @NSManaged public var givenName: String?
    @NSManaged public var middleName: String?
    @NSManaged public var familyName: String?
    @NSManaged public var nickname: String?
    @NSManaged public var jobTitle: String?
    @NSManaged public var department: String?
    @NSManaged public var organization: String?
    @NSManaged public var photoData: Data?
    @NSManaged public var thumbnailData: Data?
    @NSManaged public var cardFrontData: Data?
    @NSManaged public var cardBackData: Data?
    @NSManaged public var birthdayDay: Int16
    @NSManaged public var birthdayMonth: Int16
    @NSManaged public var birthdayYear: Int16
    @NSManaged public var city: String?
    @NSManaged public var region: String?
    @NSManaged public var country: String?
    @NSManaged public var countryCode: String?
    @NSManaged public var timeZoneID: String?
    @NSManaged public var metAt: String?
    @NSManaged public var metEvent: String?
    @NSManaged public var metDate: Date?
    @NSManaged public var createdAt: Date?
    @NSManaged public var modifiedAt: Date?
    @NSManaged public var createdLatitude: Double
    @NSManaged public var createdLongitude: Double
    @NSManaged public var createdPlace: String?
    @NSManaged public var lastViewedAt: Date?
    @NSManaged public var lastContactedAt: Date?
    /// Denormalized: date of the newest interaction that counts as contact (not a note or life update).
    /// Kept current by `InteractionDenormalizer` on save and reconciled after CloudKit imports by
    /// `PersonStatsIndex.reconcileLastInteraction`. Use it for fetch predicates and sorting; `lastTouch` is
    /// the authoritative in-memory value.
    @NSManaged public var lastInteractionAt: Date?
    /// "Always remind me" for this person's birthday and other dates, even when For You's "would you actually
    /// wish them?" test says no (no recent contact, not in a close circle).
    @NSManaged public var alwaysRemindDates: Bool
    @NSManaged public var isFavorite: Bool
    @NSManaged public var isMe: Bool
    @NSManaged public var isAnonymous: Bool
    @NSManaged public var expiresAt: Date?
    @NSManaged public var reconnectDays: Int16
    @NSManaged public var snoozedUntil: Date?
    @NSManaged public var sourceCardID: String?
    @NSManaged public var sourceCardModifiedAt: Date?
    @NSManaged public var importedNote: String?
    @NSManaged public var phoneticGivenName: String?
    @NSManaged public var phoneticFamilyName: String?
    @NSManaged public var pronunciationAudio: Data?
    @NSManaged public var isArchived: Bool
    @NSManaged public var lastVerifiedAt: Date?
    @NSManaged public var proposedUpdates: NSSet?
    @NSManaged public var photos: NSSet?
    @NSManaged public var facts: NSSet?
    @NSManaged public var relationships: NSSet?
    @NSManaged public var addedDateSource: Int16
    @NSManaged public var importOrder: Int32
    /// "Lately" from the Mac companion's on-device message insights: 1–2 sentences of recent themes, never quotes.
    @NSManaged public var latelySummary: String?
    @NSManaged public var latelyUpdatedAt: Date?
    /// "macMessages" / "macWhatsApp" (or both, comma-separated).
    @NSManaged public var latelySource: String?
    @NSManaged public var phones: NSSet?
    @NSManaged public var emails: NSSet?
    @NSManaged public var addresses: NSSet?
    @NSManaged public var socials: NSSet?
    @NSManaged public var dates: NSSet?
    @NSManaged public var notes: NSSet?
    @NSManaged public var interactions: NSSet?
    @NSManaged public var reminders: NSSet?
    @NSManaged public var revisions: NSSet?
    @NSManaged public var groups: NSSet?

    @nonobjc public class func fetchRequest() -> NSFetchRequest<Person> {
        NSFetchRequest<Person>(entityName: "Person")
    }

    public override func awakeFromInsert() {
        super.awakeFromInsert()
        if id == nil { id = UUID() }
        let now = Date()
        if createdAt == nil { createdAt = now }
        if modifiedAt == nil { modifiedAt = now }
    }

    // MARK: Convenience accessors

    var uuid: UUID { id ?? UUID(uuidString: "00000000-0000-0000-0000-000000000000")! }

    var phoneList: [PhoneNumber] {
        (phones as? Set<PhoneNumber> ?? []).sorted { $0.sortIndex < $1.sortIndex }
    }
    var emailList: [EmailAddress] {
        (emails as? Set<EmailAddress> ?? []).sorted { $0.sortIndex < $1.sortIndex }
    }
    var addressList: [PostalAddress] {
        (addresses as? Set<PostalAddress> ?? []).sorted { $0.sortIndex < $1.sortIndex }
    }
    var socialList: [SocialProfile] {
        (socials as? Set<SocialProfile> ?? []).sorted { $0.sortIndex < $1.sortIndex }
    }
    var dateList: [SignificantDate] {
        (dates as? Set<SignificantDate> ?? []).sorted { $0.sortIndex < $1.sortIndex }
    }
    var noteList: [Note] {
        (notes as? Set<Note> ?? []).sorted { ($0.createdAt ?? .distantPast) > ($1.createdAt ?? .distantPast) }
    }
    var interactionList: [Interaction] {
        memoized("interactionList") {
            (interactions as? Set<Interaction> ?? []).sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
        }
    }
    /// Interactions that count as contact (everything but notes and life updates), newest first.
    var contactInteractions: [Interaction] {
        memoized("contactInteractions") {
            interactionList.filter { $0.interactionKind != .note && $0.interactionKind != .lifeEvent }
        }
    }
    var reminderList: [Reminder] {
        (reminders as? Set<Reminder> ?? []).sorted { ($0.dueDate ?? .distantFuture) < ($1.dueDate ?? .distantFuture) }
    }
    var revisionList: [Revision] {
        (revisions as? Set<Revision> ?? []).sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
    }
    var groupList: [ContactGroup] {
        memoized("groupList") {
            (groups as? Set<ContactGroup> ?? []).sorted { $0.sortOrder == $1.sortOrder ? $0.displayName < $1.displayName : $0.sortOrder < $1.sortOrder }
        }
    }
    /// "Things to remember": facts you added and message insights you accepted. Suggestions from your
    /// messages (and dismissed or superseded ones) are in `allFacts` / `messageSuggestions`.
    var factList: [Fact] {
        memoized("factList") { allFacts.filter { $0.factStatus == .accepted } }
    }
    var allFacts: [Fact] {
        memoized("allFacts") {
            (facts as? Set<Fact> ?? []).sorted { $0.sortIndex == $1.sortIndex ? ($0.createdAt ?? .distantPast) < ($1.createdAt ?? .distantPast) : $0.sortIndex < $1.sortIndex }
        }
    }
    var relationshipList: [Relationship] {
        memoized("relationshipList") {
            (relationships as? Set<Relationship> ?? []).sorted { ($0.kind ?? "") < ($1.kind ?? "") }
        }
    }
    var customGroups: [ContactGroup] { groupList.filter { $0.kind != .accessLevel } }

    var accessLevel: ContactGroup? { groupList.first { $0.kind == .accessLevel } }

    var displayName: String {
        let full = [givenName, middleName, familyName].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
        if !full.isEmpty { return full }
        if let n = nickname, !n.isEmpty { return n }
        if let o = organization, !o.isEmpty { return o }
        if let p = phoneList.first?.value, !p.isEmpty { return p }
        if let e = emailList.first?.value, !e.isEmpty { return e }
        return "No Name"
    }

    var firstName: String {
        if let g = givenName, !g.isEmpty { return g }
        if let n = nickname, !n.isEmpty { return n }
        return displayName
    }

    var initials: String {
        let parts = [givenName, familyName].compactMap { $0?.first.map(String.init) }
        if !parts.isEmpty { return parts.joined().uppercased() }
        let name = displayName
        return name.first.map { String($0).uppercased() } ?? "?"
    }

    var subtitle: String {
        [jobTitle ?? "", organization ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    var locationLine: String {
        [city ?? "", country ?? ""].filter { !$0.isEmpty }.joined(separator: ", ")
    }

    /// Section key used by the alphabetical list.
    var sectionLetter: String {
        let candidates = [familyName ?? "", givenName ?? "", displayName]
        let key = candidates.first { !$0.isEmpty } ?? ""
        guard let first = key.folding(options: .diacriticInsensitive, locale: .current).uppercased().first,
              first.isLetter else { return "#" }
        return String(first)
    }

    var sortKey: String {
        let parts = [givenName ?? "", familyName ?? ""].filter { !$0.isEmpty }
        return (parts.isEmpty ? displayName : parts.joined(separator: " ")).lowercased()
    }

    var birthday: PersonSnapshot.DayMonth? {
        get {
            guard birthdayMonth > 0, birthdayDay > 0 else { return nil }
            return .init(label: "birthday", day: Int(birthdayDay), month: Int(birthdayMonth), year: Int(birthdayYear))
        }
        set {
            birthdayDay = Int16(newValue?.day ?? 0)
            birthdayMonth = Int16(newValue?.month ?? 0)
            birthdayYear = Int16(newValue?.year ?? 0)
        }
    }

    // MARK: Relationship health

    /// Days between check-ins, from the person override, then access level, then default.
    var effectiveReconnectDays: Int {
        // Negative means "never nudge" for this person (partners).
        if reconnectDays < 0 || isPartner { return 0 }
        if reconnectDays > 0 { return Int(reconnectDays) }
        if let level = accessLevel, level.reconnectDays > 0 { return Int(level.reconnectDays) }
        return 0
    }

    var lastTouch: Date {
        // Notes and life updates aren't contact.
        let latestInteraction = contactInteractions.first?.date
        // An estimated "added" date is just the first import moment, so it isn't evidence of contact.
        let added = addedSource == .estimated ? nil : createdAt
        return [lastContactedAt, latestInteraction, added].compactMap { $0 }.max() ?? .distantPast
    }

    /// True once any contact has been logged (call, message, meeting…) or the person was added with a known date.
    var hasLoggedContact: Bool { lastTouch != .distantPast }

    /// Days since you last connected. With nothing logged, counts from when Contax first knew about
    /// them (for people imported from Contacts that's the first sync), never from `.distantPast`.
    var daysSinceTouch: Int {
        // Estimated imports have a synthetic createdAt (the import moment); treat them as never contacted.
        let since = hasLoggedContact ? lastTouch : (addedSource == .estimated ? .distantPast : (createdAt ?? .now))
        return max(0, Calendar.current.dateComponents([.day], from: since, to: .now).day ?? 0)
    }

    /// Due only when there's a real (or user-estimated) date to measure from. Unknown history is
    /// never "overdue": people imported before Contax with nothing logged get a "When did you
    /// last talk?" ask instead (see `ReconnectEngine.lastTalkedAsks`).
    var isDueForReconnect: Bool {
        let interval = effectiveReconnectDays
        guard interval > 0, hasLoggedContact, !lastTouchIsWeak else { return false }
        if let snooze = snoozedUntil, snooze > .now { return false }
        return daysSinceTouch >= interval
    }

    /// Days since you last connected, or nil when nothing is known.
    var daysSinceKnownTouch: Int? { hasLoggedContact ? daysSinceTouch : nil }

    /// The only evidence of contact is weak and old: calendar events that merely *name* them (or just the date they
    /// were added), older than three times their cadence, with nothing more recent from a reliable source.
    /// "6 months since you last connected" would be a guess; Contax asks "When did you last talk?" instead.
    var lastTouchIsWeak: Bool {
        let interval = effectiveReconnectDays
        guard interval > 0 else { return false }
        let contacts = contactInteractions
        guard contacts.allSatisfy(\.isCalendarTitleMatch) else { return false }
        let latestTitle = contacts.first?.date ?? .distantPast
        // Something more recent and reliable (a logged contact, or being added in Contax) wins.
        if let last = lastContactedAt, last > latestTitle.addingTimeInterval(60) { return false }
        guard hasLoggedContact else { return false }
        return daysSinceTouch > interval * 3
    }

    /// Worth asking "When did you last talk?": nothing known, or only weak, old evidence.
    var needsLastTalkedAsk: Bool { !hasLoggedContact || lastTouchIsWeak }

    /// The most recent contact is only the user's own estimate ("about a month ago").
    var lastTouchIsEstimate: Bool {
        guard let latest = contactInteractions.first,
              latest.source == ConnectorSource.estimate.rawValue, let d = latest.date else { return false }
        return (lastContactedAt ?? .distantPast) <= d
    }

    // MARK: Completeness

    struct Completeness {
        var score: Double
        var missing: [String]
    }

    var completeness: Completeness {
        var checks: [(String, Bool)] = [
            ("Name", !(givenName ?? "").isEmpty || !(familyName ?? "").isEmpty),
            ("Phone", !phoneList.isEmpty),
            ("Email", !emailList.isEmpty),
            ("Photo", photoData != nil || thumbnailData != nil),
            ("Company", !(organization ?? "").isEmpty || !(jobTitle ?? "").isEmpty),
            ("Location", !(city ?? "").isEmpty || !addressList.isEmpty),
            ("Birthday", birthday != nil),
            ("Where you met", !(metAt ?? "").isEmpty || !(metEvent ?? "").isEmpty),
            ("Notes", !noteList.isEmpty || !(importedNote ?? "").isEmpty),
        ]
        if !isMe { checks.append(("Group", !customGroups.isEmpty || accessLevel != nil)) }
        let done = checks.filter(\.1).count
        return Completeness(score: Double(done) / Double(checks.count), missing: checks.filter { !$0.1 }.map(\.0))
    }

    var isIncomplete: Bool {
        guard !isMe else { return false }
        return completeness.score < 0.5 || (phoneList.isEmpty && emailList.isEmpty)
    }

    // MARK: Dates

    struct UpcomingDate: Identifiable {
        var id: String { "\(person.objectID.uriRepresentation())-\(label)" }
        let person: Person
        let label: String
        let date: Date
        let turning: Int?
        var symbol: String {
            switch label.lowercased() {
            case "birthday": return "gift.fill"
            case let l where l.contains("anniversary"): return "heart.fill"
            default: return "calendar"
            }
        }
        var daysAway: Int { Calendar.current.dateComponents([.day], from: Calendar.current.startOfDay(for: .now), to: date).day ?? 0 }
    }

    func upcomingDates(within days: Int, from now: Date = .now) -> [UpcomingDate] {
        var all: [PersonSnapshot.DayMonth] = dateList.map { .init(label: $0.label ?? "date", day: Int($0.day), month: Int($0.month), year: Int($0.year)) }
        if let b = birthday { all.insert(b, at: 0) }
        let cal = Calendar.current
        let today = cal.startOfDay(for: now)
        return all.compactMap { dm in
            guard let next = Self.nextOccurrence(day: dm.day, month: dm.month, after: today) else { return nil }
            let delta = cal.dateComponents([.day], from: today, to: next).day ?? 999
            guard delta <= days else { return nil }
            let turning = dm.year > 0 ? cal.component(.year, from: next) - dm.year : nil
            return UpcomingDate(person: self, label: dm.label.capitalized, date: next, turning: turning)
        }
    }

    static func nextOccurrence(day: Int, month: Int, after date: Date) -> Date? {
        let cal = Calendar.current
        var comps = DateComponents(month: month, day: day)
        comps.hour = 0
        return cal.nextDate(after: date.addingTimeInterval(-1), matching: comps, matchingPolicy: .nextTimePreservingSmallerComponents)
    }

    // MARK: Snapshot conversion

    func snapshot(includeNotes: Bool = true) -> PersonSnapshot {
        var s = PersonSnapshot(id: uuid)
        s.givenName = givenName ?? ""
        s.middleName = middleName ?? ""
        s.familyName = familyName ?? ""
        s.nickname = nickname ?? ""
        s.jobTitle = jobTitle ?? ""
        s.department = department ?? ""
        s.organization = organization ?? ""
        s.phones = phoneList.map { .init(label: $0.label ?? "mobile", value: $0.value ?? "") }
        s.emails = emailList.map { .init(label: $0.label ?? "home", value: $0.value ?? "") }
        s.addresses = addressList.map { .init(label: $0.label ?? "home", street: $0.street ?? "", city: $0.city ?? "", state: $0.state ?? "", postalCode: $0.postalCode ?? "", country: $0.country ?? "", isoCountryCode: $0.isoCountryCode ?? "") }
        s.socials = socialList.map { .init(service: $0.service ?? "website", username: $0.username ?? "", url: $0.urlString ?? "") }
        s.birthday = birthday
        s.dates = dateList.map { .init(label: $0.label ?? "date", day: Int($0.day), month: Int($0.month), year: Int($0.year)) }
        s.city = city ?? ""
        s.region = region ?? ""
        s.country = country ?? ""
        s.metAt = metAt ?? ""
        s.metEvent = metEvent ?? ""
        if includeNotes {
            s.notes = noteList.compactMap(\.body).filter { !$0.isEmpty }
            if let imported = importedNote, !imported.isEmpty, s.notes.isEmpty { s.notes = [imported] }
        }
        s.groups = customGroups.map(\.displayName)
        s.phoneticGivenName = phoneticGivenName ?? ""
        s.phoneticFamilyName = phoneticFamilyName ?? ""
        s.relations = relationshipList.filter { $0.isAppleSyncable }.map { .init(label: $0.kind ?? "friend", value: $0.displayOtherName) }
        return s
    }

    /// Replaces this person's fields with a snapshot. Notes and groups are additive.
    func apply(_ s: PersonSnapshot, replaceNotes: Bool = false) {
        guard let ctx = managedObjectContext else { return }
        givenName = s.givenName
        middleName = s.middleName
        familyName = s.familyName
        nickname = s.nickname
        jobTitle = s.jobTitle
        department = s.department
        organization = s.organization
        phoneticGivenName = s.phoneticGivenName
        phoneticFamilyName = s.phoneticFamilyName
        birthday = s.birthday
        if !s.city.isEmpty || !s.country.isEmpty { city = s.city; region = s.region; country = s.country }
        if !s.metAt.isEmpty { metAt = s.metAt }
        if !s.metEvent.isEmpty { metEvent = s.metEvent }

        phoneList.forEach(ctx.delete)
        for (i, p) in s.phones.enumerated() where !p.value.isEmpty {
            let o = PhoneNumber(context: ctx); o.label = p.label; o.value = p.value; o.sortIndex = Int16(i); o.person = self
        }
        emailList.forEach(ctx.delete)
        for (i, e) in s.emails.enumerated() where !e.value.isEmpty {
            let o = EmailAddress(context: ctx); o.label = e.label; o.value = e.value; o.sortIndex = Int16(i); o.person = self
        }
        addressList.forEach(ctx.delete)
        for (i, a) in s.addresses.enumerated() where !a.singleLine.isEmpty {
            let o = PostalAddress(context: ctx)
            o.label = a.label; o.street = a.street; o.city = a.city; o.state = a.state
            o.postalCode = a.postalCode; o.country = a.country; o.isoCountryCode = a.isoCountryCode
            o.sortIndex = Int16(i); o.person = self
        }
        socialList.forEach(ctx.delete)
        for (i, so) in s.socials.enumerated() where !(so.url.isEmpty && so.username.isEmpty) {
            let o = SocialProfile(context: ctx); o.service = so.service; o.username = so.username; o.urlString = so.url; o.sortIndex = Int16(i); o.person = self
        }
        dateList.forEach(ctx.delete)
        for (i, d) in s.dates.enumerated() {
            let o = SignificantDate(context: ctx); o.label = d.label; o.day = Int16(d.day); o.month = Int16(d.month); o.year = Int16(d.year); o.sortIndex = Int16(i); o.person = self
        }
        // Apple Contacts "related names" ↔ Contax relationships (name-based; links to people are kept).
        let syncable = relationshipList.filter(\.isAppleSyncable)
        let incoming = Set(s.relations.map { "\($0.label.lowercased())|\($0.value.folded)" })
        for r in syncable where !incoming.contains("\((r.kind ?? "").lowercased())|\(r.displayOtherName.folded)") { ctx.delete(r) }
        let existingKeys = Set(syncable.map { "\(($0.kind ?? "").lowercased())|\($0.displayOtherName.folded)" })
        for rel in s.relations where !existingKeys.contains("\(rel.label.lowercased())|\(rel.value.folded)") && !rel.value.isEmpty {
            let r = Relationship(context: ctx)
            r.kind = rel.label.lowercased()
            r.otherName = rel.value
            r.person = self
        }
        if replaceNotes {
            noteList.forEach(ctx.delete)
        }
        // Deleted objects stay in to-many relationships until pending changes are processed;
        // without this, snapshot() right after apply() still sees the old values.
        ctx.processPendingChanges()
        let existing = Set(noteList.compactMap(\.body))
        for body in s.notes where !body.isEmpty && !existing.contains(body) {
            let n = Note(context: ctx); n.body = body; n.person = self
        }
        modifiedAt = .now
    }
}

// MARK: - Date added

/// iOS doesn't expose when a contact was created, so Contax tracks where each "added" date came from.
enum AddedDateSource: Int16 {
    /// Created in Contax — exact.
    case exact = 0
    /// New in Apple Contacts, first seen by Contax sync (accurate to the sync interval).
    case detected = 1
    /// Existed before Contax was installed; only the relative order is known
    /// (from the Contacts database's insertion order). `createdAt` is a synthetic, order-preserving value.
    case estimated = 2
    /// Set by the user.
    case manual = 3
}

extension Person {
    var addedSource: AddedDateSource {
        get { AddedDateSource(rawValue: addedDateSource) ?? .exact }
        set { addedDateSource = newValue.rawValue }
    }

    var isAddedDateKnown: Bool { addedSource != .estimated }

    /// Human description for the person screen.
    var addedDescription: String {
        let date = (createdAt ?? .now).formatted(date: .abbreviated, time: .omitted)
        switch addedSource {
        case .exact, .manual: return "Added \(date)"
        case .detected: return "Added to Contacts around \(date)"
        case .estimated: return "Added before you started using Contax"
        }
    }

    /// Section title when sorting by date added.
    var addedSectionTitle: String {
        guard isAddedDateKnown, let d = createdAt else { return "Before Contax" }
        let cal = Calendar.current
        if cal.isDateInToday(d) { return "Today" }
        if cal.isDateInYesterday(d) { return "Yesterday" }
        if let days = cal.dateComponents([.day], from: d, to: .now).day, days < 7 { return "This Week" }
        if cal.isDate(d, equalTo: .now, toGranularity: .month) { return "This Month" }
        return d.formatted(.dateTime.month(.wide).year())
    }

    /// Newest first; "Before Contax" people follow, in Contacts-database order (newest first).
    static let addedDateSortDescriptors: [NSSortDescriptor] = [
        NSSortDescriptor(key: "createdAt", ascending: false),
    ]
}

// MARK: - Labeled values

@objc(PhoneNumber)
public final class PhoneNumber: NSManagedObject {
    @NSManaged public var label: String?
    @NSManaged public var value: String?
    @NSManaged public var sortIndex: Int16
    @NSManaged public var person: Person?
}

@objc(EmailAddress)
public final class EmailAddress: NSManagedObject {
    @NSManaged public var label: String?
    @NSManaged public var value: String?
    @NSManaged public var sortIndex: Int16
    @NSManaged public var person: Person?
}

@objc(PostalAddress)
public final class PostalAddress: NSManagedObject {
    @NSManaged public var label: String?
    @NSManaged public var street: String?
    @NSManaged public var city: String?
    @NSManaged public var state: String?
    @NSManaged public var postalCode: String?
    @NSManaged public var country: String?
    @NSManaged public var isoCountryCode: String?
    @NSManaged public var sortIndex: Int16
    @NSManaged public var person: Person?

    var singleLine: String {
        [street, city, state, postalCode, country].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
    }
}

@objc(SocialProfile)
public final class SocialProfile: NSManagedObject {
    @NSManaged public var service: String?
    @NSManaged public var username: String?
    @NSManaged public var urlString: String?
    @NSManaged public var sortIndex: Int16
    @NSManaged public var person: Person?
}

@objc(SignificantDate)
public final class SignificantDate: NSManagedObject {
    @NSManaged public var label: String?
    @NSManaged public var day: Int16
    @NSManaged public var month: Int16
    @NSManaged public var year: Int16
    @NSManaged public var sortIndex: Int16
    @NSManaged public var person: Person?
}

// MARK: - Notes, interactions, reminders, revisions

@objc(Note)
public final class Note: NSManagedObject, Identifiable {
    @NSManaged public var id: UUID?
    @NSManaged public var body: String?
    @NSManaged public var createdAt: Date?
    @NSManaged public var modifiedAt: Date?
    @NSManaged public var person: Person?

    public override func awakeFromInsert() {
        super.awakeFromInsert()
        if id == nil { id = UUID() }
        if createdAt == nil { createdAt = .now }
        modifiedAt = .now
    }
}

enum InteractionKind: String, CaseIterable, Identifiable {
    case call, message, email, meeting, video, introduction, note, gift, lifeEvent
    /// "We talked" with no channel, e.g. the user's answer to "When did you last talk?".
    case catchUp
    var id: String { rawValue }
    /// Kinds offered when logging by hand.
    static var loggable: [InteractionKind] { allCases.filter { $0 != .catchUp } }
    var title: String {
        switch self {
        case .call: "Call"
        case .message: "Message"
        case .email: "Email"
        case .meeting: "Met up"
        case .video: "Video call"
        case .introduction: "Introduction"
        case .note: "Note"
        case .gift: "Gift"
        case .lifeEvent: "Life update"
        case .catchUp: "Talked"
        }
    }
    var symbol: String {
        switch self {
        case .call: "phone.fill"
        case .message: "message.fill"
        case .email: "envelope.fill"
        case .meeting: "person.2.fill"
        case .video: "video.fill"
        case .introduction: "point.3.connected.trianglepath.dotted"
        case .note: "note.text"
        case .gift: "gift.fill"
        case .lifeEvent: "sparkle"
        case .catchUp: "bubble.left.and.bubble.right.fill"
        }
    }
}

@objc(Interaction)
public final class Interaction: NSManagedObject, Identifiable {
    @NSManaged public var id: UUID?
    @NSManaged public var kind: String?
    @NSManaged public var date: Date?
    @NSManaged public var summary: String?
    @NSManaged public var relatedPersonID: UUID?
    /// Where an imported touchpoint came from ("calendar", "gmail", "outlook", "imap", "shortcuts", "journal", "calls",
    /// "whatsapp", or "estimate" for the user's own "when did you last talk?" answer); empty = logged in Contax.
    @NSManaged public var source: String?
    /// Stable ID from the source for de-duplication (event ID, message ID, UID…).
    @NSManaged public var externalID: String?
    /// "in", "out" or "both" for imported messages/emails.
    @NSManaged public var direction: String?
    /// How many messages/emails this touchpoint collapses (one per person, channel and day).
    @NSManaged public var messageCount: Int16
    @NSManaged public var durationSeconds: Int32
    @NSManaged public var person: Person?

    public override func awakeFromInsert() {
        super.awakeFromInsert()
        if id == nil { id = UUID() }
        if date == nil { date = .now }
    }

    var interactionKind: InteractionKind { InteractionKind(rawValue: kind ?? "") ?? .note }

    /// A calendar event that only named the person in its title ("Dinner w/ Priya"), not an invite they were on.
    var isCalendarTitleMatch: Bool { source == ConnectorSource.calendar.rawValue && (externalID ?? "").contains("#title:") }

    /// A message touchpoint (iMessage, WhatsApp, SMS via Shortcuts…), logged or imported.
    var isMessageTouchpoint: Bool { interactionKind == .message }
}

@objc(Reminder)
public final class Reminder: NSManagedObject, Identifiable {
    @NSManaged public var id: UUID?
    @NSManaged public var title: String?
    @NSManaged public var dueDate: Date?
    @NSManaged public var isDone: Bool
    @NSManaged public var createdAt: Date?
    @NSManaged public var person: Person?

    public override func awakeFromInsert() {
        super.awakeFromInsert()
        if id == nil { id = UUID() }
        if createdAt == nil { createdAt = .now }
    }
}

@objc(Revision)
public final class Revision: NSManagedObject, Identifiable {
    @NSManaged public var id: UUID?
    @NSManaged public var date: Date?
    @NSManaged public var summary: String?
    @NSManaged public var snapshot: String?
    @NSManaged public var source: String?
    @NSManaged public var person: Person?

    public override func awakeFromInsert() {
        super.awakeFromInsert()
        if id == nil { id = UUID() }
        if date == nil { date = .now }
    }

    var decodedSnapshot: PersonSnapshot? {
        guard let data = snapshot?.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(PersonSnapshot.self, from: data)
    }
}

// MARK: - Facts ("Things to remember") & relationships

enum FactCategory: String, CaseIterable, Identifiable {
    case family, food, likes, gifts, work, health, other
    var id: String { rawValue }
    var title: String {
        switch self {
        case .family: "Family"
        case .food: "Food & drink"
        case .likes: "Likes & interests"
        case .gifts: "Gift ideas"
        case .work: "Work"
        case .health: "Health"
        case .other: "Other"
        }
    }
    var symbol: String {
        switch self {
        case .family: "figure.2.and.child.holdinghands"
        case .food: "cup.and.saucer.fill"
        case .likes: "heart.fill"
        case .gifts: "gift.fill"
        case .work: "briefcase.fill"
        case .health: "cross.case.fill"
        case .other: "sparkles"
        }
    }
    /// Suggested labels shown when adding a fact.
    var suggestions: [String] {
        switch self {
        case .family: ["Partner", "Kids", "Pets", "Parents"]
        case .food: ["Coffee order", "Favourite food", "Allergies", "Diet"]
        case .likes: ["Hobbies", "Sports team", "Music", "Books", "Travel"]
        case .gifts: ["Gift idea", "Sizes", "Wishlist"]
        case .work: ["Working on", "Goals", "Reports to"]
        case .health: ["Allergies", "Notes"]
        case .other: ["Fun fact", "Pronouns", "Languages"]
        }
    }
}

@objc(Fact)
public final class Fact: NSManagedObject, Identifiable {
    @NSManaged public var id: UUID?
    @NSManaged public var category: String?
    @NSManaged public var label: String?
    @NSManaged public var value: String?
    @NSManaged public var sortIndex: Int16
    @NSManaged public var createdAt: Date?
    /// nil / "manual": added by you. "macMessages" / "macWhatsApp": derived on a Mac from your messages.
    @NSManaged public var source: String?
    /// `InsightKind` raw value for message insights.
    @NSManaged public var insightKind: String?
    @NSManaged public var confidence: Double
    /// When the supporting message was sent.
    @NSManaged public var evidenceDate: Date?
    /// `FactStatus` raw value; nil means accepted (every fact you add yourself).
    @NSManaged public var status: String?
    /// Deterministic per person + kind + normalized value, so two Macs converge on one fact.
    @NSManaged public var externalKey: String?
    @NSManaged public var person: Person?

    public override func awakeFromInsert() {
        super.awakeFromInsert()
        if id == nil { id = UUID() }
        if createdAt == nil { createdAt = .now }
    }

    var factCategory: FactCategory { FactCategory(rawValue: category ?? "") ?? .other }
    var factStatus: FactStatus {
        get { FactStatus(rawValue: status ?? "") ?? .accepted }
        set { status = newValue == .accepted && !isFromMessages ? nil : newValue.rawValue }
    }
    var isFromMessages: Bool { FactSource.isMessages(source) }
    var kind: InsightKind? { insightKind.flatMap(InsightKind.init(rawValue:)) }
}

enum RelationshipKind: String, CaseIterable, Identifiable {
    case partner, spouse, child, parent, sibling, friend, colleague, manager, report, introducedBy, introducedTo, assistant, other
    var id: String { rawValue }
    var title: String {
        switch self {
        case .partner: "Partner"
        case .spouse: "Spouse"
        case .child: "Child"
        case .parent: "Parent"
        case .sibling: "Sibling"
        case .friend: "Friend"
        case .colleague: "Colleague"
        case .manager: "Manager"
        case .report: "Reports to them"
        case .introducedBy: "Introduced by"
        case .introducedTo: "Introduced to"
        case .assistant: "Assistant"
        case .other: "Related"
        }
    }
    var symbol: String {
        switch self {
        case .partner, .spouse: "heart.fill"
        case .child, .parent, .sibling: "figure.2.and.child.holdinghands"
        case .friend: "person.2.fill"
        case .colleague, .manager, .report, .assistant: "briefcase.fill"
        case .introducedBy, .introducedTo: "point.3.connected.trianglepath.dotted"
        case .other: "link"
        }
    }
    /// The relationship from the other side, used to keep links symmetric.
    var inverse: RelationshipKind {
        switch self {
        case .child: .parent
        case .parent: .child
        case .manager: .report
        case .report: .manager
        case .introducedBy: .introducedTo
        case .introducedTo: .introducedBy
        default: self
        }
    }
}

@objc(Relationship)
public final class Relationship: NSManagedObject, Identifiable {
    @NSManaged public var id: UUID?
    @NSManaged public var kind: String?
    @NSManaged public var otherPersonID: UUID?
    @NSManaged public var otherName: String?
    @NSManaged public var note: String?
    @NSManaged public var createdAt: Date?
    @NSManaged public var person: Person?

    public override func awakeFromInsert() {
        super.awakeFromInsert()
        if id == nil { id = UUID() }
        if createdAt == nil { createdAt = .now }
    }

    var relationshipKind: RelationshipKind { RelationshipKind(rawValue: kind ?? "") ?? .other }

    var otherPerson: Person? {
        guard let otherPersonID, let ctx = managedObjectContext else { return nil }
        return DataStore.person(id: otherPersonID, in: ctx)
    }

    var displayOtherName: String { otherPerson?.displayName ?? otherName ?? "" }

    /// Family/colleague links mirror Apple Contacts' "related names"; Contax-only kinds don't.
    /// "What they are to you" (`isToMe`) stays in Contax: it would otherwise land on *their* Apple card.
    var isAppleSyncable: Bool { !isToMe && ![.introducedBy, .introducedTo].contains(relationshipKind) }
}

// MARK: - Groups

enum GroupKind: Int16, CaseIterable {
    case custom = 0, accessLevel = 1, smart = 2, event = 3

    var title: String {
        switch self {
        case .custom: "Group"
        case .accessLevel: "Circle"
        case .smart: "Smart Group"
        case .event: "Event"
        }
    }
}

@objc(ContactGroup)
public final class ContactGroup: NSManagedObject, Identifiable {
    @NSManaged public var id: UUID?
    @NSManaged public var name: String?
    @NSManaged public var details: String?
    @NSManaged public var symbolName: String?
    @NSManaged public var colorName: String?
    @NSManaged public var imageData: Data?
    @NSManaged public var kindRaw: Int16
    @NSManaged public var accessRank: Int16
    @NSManaged public var reconnectDays: Int16
    @NSManaged public var sortOrder: Int16
    @NSManaged public var smartRules: String?
    @NSManaged public var isPinned: Bool
    @NSManaged public var createdAt: Date?
    @NSManaged public var eventDate: Date?
    @NSManaged public var members: NSSet?

    @nonobjc public class func fetchRequest() -> NSFetchRequest<ContactGroup> {
        NSFetchRequest<ContactGroup>(entityName: "ContactGroup")
    }

    public override func awakeFromInsert() {
        super.awakeFromInsert()
        if id == nil { id = UUID() }
        if createdAt == nil { createdAt = .now }
    }

    var kind: GroupKind {
        get { GroupKind(rawValue: kindRaw) ?? .custom }
        set { kindRaw = newValue.rawValue }
    }

    var displayName: String { (name?.isEmpty == false ? name : nil) ?? "Untitled Group" }

    var memberList: [Person] {
        // Each key built once (circles can hold 1,000+ people; `sortKey` allocates strings).
        // Your own card isn't one of the people in a group.
        (members as? Set<Person> ?? []).filter { !$0.isMe }.map { ($0, $0.sortKey) }.sorted { $0.1 < $1.1 }.map(\.0)
    }

    /// Cheap (no faulting). Your card is never in circles or smart groups, so this matches `memberList` there.
    var memberCount: Int { members?.count ?? 0 }
}

// MARK: - Templates & profiles

@objc(IntroTemplate)
public final class IntroTemplate: NSManagedObject, Identifiable {
    @NSManaged public var id: UUID?
    @NSManaged public var name: String?
    @NSManaged public var subject: String?
    @NSManaged public var body: String?
    @NSManaged public var isDefault: Bool
    @NSManaged public var createdAt: Date?

    public override func awakeFromInsert() {
        super.awakeFromInsert()
        if id == nil { id = UUID() }
        if createdAt == nil { createdAt = .now }
    }
}

@objc(MeProfile)
public final class MeProfile: NSManagedObject, Identifiable {
    @NSManaged public var id: UUID?
    @NSManaged public var name: String?
    @NSManaged public var symbolName: String?
    @NSManaged public var includedFields: String?
    @NSManaged public var sortOrder: Int16

    public override func awakeFromInsert() {
        super.awakeFromInsert()
        if id == nil { id = UUID() }
    }

    var fields: Set<ProfileField> {
        get { Set((includedFields ?? "").split(separator: ",").compactMap { ProfileField(rawValue: String($0)) }) }
        set { includedFields = newValue.map(\.rawValue).sorted().joined(separator: ",") }
    }
}

/// Fields that can be toggled on a "Me" profile (personal vs professional card).
enum ProfileField: String, CaseIterable, Identifiable, Hashable {
    case name, nickname, photo, work, workPhone, personalPhone, workEmail, personalEmail, address, birthday, socials, website
    var id: String { rawValue }
    var title: String {
        switch self {
        case .name: "Name"
        case .nickname: "Nickname"
        case .photo: "Photo"
        case .work: "Job & company"
        case .workPhone: "Work phone"
        case .personalPhone: "Personal phone"
        case .workEmail: "Work email"
        case .personalEmail: "Personal email"
        case .address: "Address"
        case .birthday: "Birthday"
        case .socials: "Social profiles"
        case .website: "Website"
        }
    }
}

// MARK: - Sharing

enum SharedCollectionKind: Int16 {
    case people = 0
    case meCard = 1
}

@objc(SharedCollection)
public final class SharedCollection: NSManagedObject, Identifiable {
    @NSManaged public var id: UUID?
    @NSManaged public var title: String?
    @NSManaged public var kindRaw: Int16
    @NSManaged public var createdAt: Date?
    @NSManaged public var modifiedAt: Date?
    @NSManaged public var ownerName: String?
    @NSManaged public var cards: NSSet?

    @nonobjc public class func fetchRequest() -> NSFetchRequest<SharedCollection> {
        NSFetchRequest<SharedCollection>(entityName: "SharedCollection")
    }

    public override func awakeFromInsert() {
        super.awakeFromInsert()
        if id == nil { id = UUID() }
        if createdAt == nil { createdAt = .now }
        modifiedAt = .now
    }

    var kind: SharedCollectionKind { SharedCollectionKind(rawValue: kindRaw) ?? .people }

    var cardList: [SharedCard] {
        (cards as? Set<SharedCard> ?? []).sorted { ($0.decoded?.displayName ?? "") < ($1.decoded?.displayName ?? "") }
    }
}

@objc(SharedCard)
public final class SharedCard: NSManagedObject, Identifiable {
    @NSManaged public var id: UUID?
    @NSManaged public var sourcePersonID: UUID?
    @NSManaged public var payload: String?
    @NSManaged public var photoData: Data?
    @NSManaged public var comment: String?
    @NSManaged public var modifiedAt: Date?
    @NSManaged public var collection: SharedCollection?

    public override func awakeFromInsert() {
        super.awakeFromInsert()
        if id == nil { id = UUID() }
        modifiedAt = .now
    }

    var decoded: PersonSnapshot? {
        guard let data = payload?.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(PersonSnapshot.self, from: data)
    }

    func store(_ snapshot: PersonSnapshot) {
        payload = (try? JSONEncoder().encode(snapshot)).flatMap { String(data: $0, encoding: .utf8) }
        modifiedAt = .now
    }
}
