import CoreData
import Foundation

/// Domain operations on the store. Every function takes the context it should run on.
enum DataStore {

    // MARK: Seeding (idempotent across devices via fixed UUIDs + dedupe)

    struct AccessLevelSeed {
        let id: UUID
        let name: String
        let details: String
        let symbol: String
        let color: String
        let rank: Int16
        let reconnect: Int16
    }

    static let accessLevels: [AccessLevelSeed] = [
        .init(id: UUID(uuidString: "C0DE0001-0000-4000-8000-00000000C0DE")!, name: "Core",
              details: "The few people who matter most. Family and best friends.", symbol: "heart.fill", color: "pink", rank: 1, reconnect: 14),
        .init(id: UUID(uuidString: "C0DE0002-0000-4000-8000-00000000C0DE")!, name: "Circle",
              details: "Good friends and trusted colleagues you see often.", symbol: "star.fill", color: "orange", rank: 2, reconnect: 30),
        .init(id: UUID(uuidString: "C0DE0003-0000-4000-8000-00000000C0DE")!, name: "Network",
              details: "Professional contacts and friends-of-friends worth staying warm with.", symbol: "network", color: "blue", rank: 3, reconnect: 90),
        .init(id: UUID(uuidString: "C0DE0004-0000-4000-8000-00000000C0DE")!, name: "Orbit",
              details: "People you've met once or twice. Keep them on your radar.", symbol: "circle.dotted.circle", color: "gray", rank: 4, reconnect: 0),
    ]

    static let defaultIntroTemplateID = UUID(uuidString: "C0DE1000-0000-4000-8000-00000000C0DE")!

    static func seedDefaults(in ctx: NSManagedObjectContext) {
        let existing = (try? ctx.fetch(ContactGroup.fetchRequest())) ?? []
        let ids = Set(existing.compactMap(\.id))
        for seed in accessLevels where !ids.contains(seed.id) {
            let g = ContactGroup(context: ctx)
            g.id = seed.id
            g.name = seed.name
            g.details = seed.details
            g.symbolName = seed.symbol
            g.colorName = seed.color
            g.kind = .accessLevel
            g.accessRank = seed.rank
            g.reconnectDays = seed.reconnect
            g.sortOrder = seed.rank
        }
        let templates = (try? ctx.fetch(NSFetchRequest<IntroTemplate>(entityName: "IntroTemplate"))) ?? []
        if !templates.contains(where: { $0.id == defaultIntroTemplateID }) {
            let t = IntroTemplate(context: ctx)
            t.id = defaultIntroTemplateID
            t.name = "Warm intro"
            t.subject = "Intro: {{a.first}} <> {{b.first}}"
            t.body = """
            Hi {{a.first}} and {{b.first}},

            I've been meaning to connect you two. {{a.first}}{{a.role}}, meet {{b.first}}{{b.role}}.

            I think you'd really enjoy talking. I'll let you take it from here!

            Best,
            {{me.first}}
            """
            t.isDefault = true
        }
        let profiles = (try? ctx.fetch(NSFetchRequest<MeProfile>(entityName: "MeProfile"))) ?? []
        if profiles.isEmpty {
            let personal = MeProfile(context: ctx)
            personal.id = UUID(uuidString: "C0DE2001-0000-4000-8000-00000000C0DE")
            personal.name = "Personal"
            personal.symbolName = "person.crop.circle"
            personal.fields = [.name, .nickname, .photo, .personalPhone, .personalEmail, .birthday, .socials]
            personal.sortOrder = 0
            let pro = MeProfile(context: ctx)
            pro.id = UUID(uuidString: "C0DE2002-0000-4000-8000-00000000C0DE")
            pro.name = "Professional"
            pro.symbolName = "briefcase.fill"
            pro.fields = [.name, .photo, .work, .workPhone, .workEmail, .website, .socials]
            pro.sortOrder = 1
        }
        ctx.saveIfNeeded()
    }

    /// Objects seeded on several devices before their first sync arrive as duplicates
    /// with the same UUID. Keep one, move relationships onto it, delete the rest.
    static func dedupeSeededObjects(in ctx: NSManagedObjectContext) {
        let groups = (try? ctx.fetch(ContactGroup.fetchRequest())) ?? []
        for (_, dupes) in Dictionary(grouping: groups.filter { $0.id != nil }, by: { $0.id! }) where dupes.count > 1 {
            let sorted = dupes.sorted { ($0.createdAt ?? .distantFuture) < ($1.createdAt ?? .distantFuture) }
            let keeper = sorted[0]
            for extra in sorted.dropFirst() {
                for m in extra.memberList { m.addToGroups(keeper) }
                ctx.delete(extra)
            }
        }
        for entity in ["IntroTemplate", "MeProfile"] {
            let req = NSFetchRequest<NSManagedObject>(entityName: entity)
            let objs = (try? ctx.fetch(req)) ?? []
            let byID = Dictionary(grouping: objs, by: { $0.value(forKey: "id") as? UUID })
            for (id, dupes) in byID where id != nil && dupes.count > 1 {
                dupes.dropFirst().forEach(ctx.delete)
            }
        }
        // Several "me" records can appear if onboarding ran on two devices.
        let mes = fetchPeople(in: ctx, predicate: NSPredicate(format: "isMe == YES"))
        if mes.count > 1 {
            let sorted = mes.sorted { ($0.createdAt ?? .distantFuture) < ($1.createdAt ?? .distantFuture) }
            for extra in sorted.dropFirst() { merge(extra, into: sorted[0], in: ctx) }
        }
        ctx.saveIfNeeded()
    }

    // MARK: Fetching

    static func fetchPeople(in ctx: NSManagedObjectContext, predicate: NSPredicate? = nil, limit: Int = 0) -> [Person] {
        let req = Person.fetchRequest()
        req.predicate = predicate
        req.fetchLimit = limit
        req.sortDescriptors = [NSSortDescriptor(key: "givenName", ascending: true, selector: #selector(NSString.localizedCaseInsensitiveCompare(_:)))]
        return (try? ctx.fetch(req)) ?? []
    }

    static func allPeople(in ctx: NSManagedObjectContext) -> [Person] {
        fetchPeople(in: ctx, predicate: NSPredicate(format: "isMe == NO AND isArchived == NO"))
    }

    /// Predicate for the main people lists (excludes the Me card and archived people).
    static let activePeoplePredicate = NSPredicate(format: "isMe == NO AND isArchived == NO")

    static func person(id: UUID, in ctx: NSManagedObjectContext) -> Person? {
        fetchPeople(in: ctx, predicate: NSPredicate(format: "id == %@", id as CVarArg), limit: 1).first
    }

    static func me(in ctx: NSManagedObjectContext) -> Person? {
        fetchPeople(in: ctx, predicate: NSPredicate(format: "isMe == YES"), limit: 1).first
    }

    static func groups(in ctx: NSManagedObjectContext, kind: GroupKind? = nil) -> [ContactGroup] {
        let req = ContactGroup.fetchRequest()
        if let kind { req.predicate = NSPredicate(format: "kindRaw == %d", kind.rawValue) }
        req.sortDescriptors = [NSSortDescriptor(key: "sortOrder", ascending: true), NSSortDescriptor(key: "name", ascending: true)]
        return (try? ctx.fetch(req)) ?? []
    }

    static func group(id: UUID, in ctx: NSManagedObjectContext) -> ContactGroup? {
        let req = ContactGroup.fetchRequest()
        req.predicate = NSPredicate(format: "id == %@", id as CVarArg)
        req.fetchLimit = 1
        return try? ctx.fetch(req).first
    }

    // MARK: Creating & editing

    static func addFact(category: FactCategory, label: String, value: String, to person: Person) {
        guard let ctx = person.managedObjectContext, !value.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        let f = Fact(context: ctx)
        f.category = category.rawValue
        f.label = label
        f.value = value
        f.sortIndex = Int16(person.factList.count)
        f.person = person
        person.modifiedAt = .now
    }

    /// Links two people; the inverse link is added to the other person so the graph stays symmetric.
    static func link(_ a: Person, to b: Person, kind: RelationshipKind, note: String = "") {
        guard let ctx = a.managedObjectContext, a != b else { return }
        func add(_ from: Person, _ to: Person, _ k: RelationshipKind) {
            if from.relationshipList.contains(where: { $0.otherPersonID == to.id && $0.kind == k.rawValue }) { return }
            let r = Relationship(context: ctx)
            r.kind = k.rawValue
            r.otherPersonID = to.id
            r.otherName = to.displayName
            r.note = note
            r.person = from
        }
        add(a, b, kind)
        add(b, a, kind.inverse)
        a.modifiedAt = .now
        b.modifiedAt = .now
    }

    @discardableResult
    static func createPerson(from snapshot: PersonSnapshot, in ctx: NSManagedObjectContext, source: String = "contax") -> Person {
        let p = Person(context: ctx)
        p.id = snapshot.id
        p.apply(snapshot)
        p.createdAt = .now
        recordRevision(for: p, summary: "Created", source: source)
        return p
    }

    /// Records an edit-history entry when the snapshot actually changed.
    static func recordRevision(for person: Person, previous: PersonSnapshot? = nil, summary: String? = nil, source: String = "contax") {
        guard let ctx = person.managedObjectContext else { return }
        let current = person.snapshot()
        if let previous, previous == current { return }
        let r = Revision(context: ctx)
        r.person = person
        r.source = source
        r.summary = summary ?? previous.map { diffSummary(from: $0, to: current) } ?? "Updated"
        r.snapshot = (try? JSONEncoder().encode(current)).flatMap { String(data: $0, encoding: .utf8) }
        // Keep history bounded.
        let list = person.revisionList
        if list.count > 50 { list.suffix(from: 50).forEach(ctx.delete) }
    }

    static func diffSummary(from a: PersonSnapshot, to b: PersonSnapshot) -> String {
        var changes: [String] = []
        if a.displayName != b.displayName { changes.append("name") }
        if a.phones != b.phones { changes.append("phone") }
        if a.emails != b.emails { changes.append("email") }
        if a.organization != b.organization || a.jobTitle != b.jobTitle { changes.append("work") }
        if a.addresses != b.addresses { changes.append("address") }
        if a.city != b.city || a.country != b.country { changes.append("location") }
        if a.birthday != b.birthday || a.dates != b.dates { changes.append("dates") }
        if a.socials != b.socials { changes.append("social profiles") }
        if a.notes != b.notes { changes.append("notes") }
        if a.metAt != b.metAt || a.metEvent != b.metEvent { changes.append("how you met") }
        if a.groups != b.groups { changes.append("groups") }
        return changes.isEmpty ? "Updated" : "Changed " + ListFormatter.localizedString(byJoining: changes)
    }

    static func addNote(_ body: String, to person: Person) {
        guard let ctx = person.managedObjectContext, !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let n = Note(context: ctx)
        n.body = body
        n.person = person
        person.modifiedAt = .now
    }

    static func logInteraction(_ kind: InteractionKind, with person: Person, summary: String = "", related: Person? = nil, date: Date = .now) {
        guard let ctx = person.managedObjectContext else { return }
        let i = Interaction(context: ctx)
        i.kind = kind.rawValue
        i.summary = summary
        i.date = date
        i.relatedPersonID = related?.id
        i.person = person
        if kind != .note && kind != .lifeEvent { person.lastContactedAt = max(person.lastContactedAt ?? .distantPast, date) }
        person.snoozedUntil = nil
    }

    static func setAccessLevel(_ level: ContactGroup?, for person: Person) {
        for g in person.groupList where g.kind == .accessLevel { person.removeFromGroups(g) }
        if let level { person.addToGroups(level) }
        person.modifiedAt = .now
    }

    static func delete(_ people: [Person], in ctx: NSManagedObjectContext) {
        people.forEach(ctx.delete)
    }

    /// Merges `duplicate` into `primary`: fills empty fields, unions labeled values, moves notes, interactions,
    /// reminders, facts, relationships, photos and groups, repoints links to the duplicate, then deletes it.
    ///  - touchAppleContacts: false leaves the device's Apple Contacts links to the caller (your own card).
    ///  - keepRicher: a value that extends the other ("Contax" → "Contax Inc", a number with its country code) wins.
    static func merge(_ duplicate: Person, into primary: Person, in ctx: NSManagedObjectContext,
                      touchAppleContacts: Bool = true, keepRicher: Bool = false) {
        let before = primary.snapshot()
        var a = before
        let b = duplicate.snapshot()
        func fill(_ kp: WritableKeyPath<PersonSnapshot, String>) {
            if a[keyPath: kp].isEmpty { a[keyPath: kp] = b[keyPath: kp]; return }
            guard keepRicher else { return }
            let x = a[keyPath: kp].trimmingCharacters(in: .whitespaces), y = b[keyPath: kp].trimmingCharacters(in: .whitespaces)
            if y.count > x.count, y.lowercased().hasPrefix(x.lowercased()) { a[keyPath: kp] = y }
        }
        [\PersonSnapshot.givenName, \.middleName, \.familyName, \.nickname, \.jobTitle, \.department, \.organization, \.city, \.region, \.country, \.metAt, \.metEvent].forEach(fill)
        func union<T: Hashable>(_ x: [T], _ y: [T]) -> [T] { var seen = Set(x); return x + y.filter { seen.insert($0).inserted } }
        if keepRicher {
            // Same number written two ways: keep the one with more digits (country code).
            for p in b.phones {
                if let i = a.phones.firstIndex(where: { PhoneNormalizer.normalize($0.value) == PhoneNormalizer.normalize(p.value) }),
                   p.value.filter(\.isNumber).count > a.phones[i].value.filter(\.isNumber).count {
                    a.phones[i].value = p.value
                }
            }
        }
        a.phones = union(a.phones, b.phones.filter { p in !a.phones.contains { PhoneNormalizer.normalize($0.value) == PhoneNormalizer.normalize(p.value) } })
        a.emails = union(a.emails, b.emails.filter { e in !a.emails.contains { $0.value.lowercased() == e.value.lowercased() } })
        a.addresses = union(a.addresses, b.addresses.filter { ad in !a.addresses.contains { $0.singleLine.lowercased() == ad.singleLine.lowercased() } })
        a.socials = union(a.socials, b.socials.filter { s in !a.socials.contains { !s.url.isEmpty && $0.url.lowercased() == s.url.lowercased() } })
        a.dates = union(a.dates, b.dates)
        if a.birthday == nil { a.birthday = b.birthday }
        a.notes = []
        primary.apply(a)
        if primary.photoData == nil { primary.photoData = duplicate.photoData; primary.thumbnailData = duplicate.thumbnailData }
        if primary.cardFrontData == nil { primary.cardFrontData = duplicate.cardFrontData; primary.cardBackData = duplicate.cardBackData }
        for n in duplicate.noteList { n.person = primary }
        for i in duplicate.interactionList { i.person = primary }
        for r in duplicate.reminderList { r.person = primary }
        for f in (duplicate.facts as? Set<Fact>) ?? [] { f.person = primary }
        for ph in (duplicate.photos as? Set<NSManagedObject>) ?? [] { ph.setValue(primary, forKey: "person") }
        for u in (duplicate.proposedUpdates as? Set<NSManagedObject>) ?? [] { u.setValue(primary, forKey: "person") }
        // Relationships: move the duplicate's (skipping ones the primary already has, and links to itself).
        let have = Set(primary.relationshipList.map { "\(($0.kind ?? "").lowercased())|\($0.otherPersonID?.uuidString ?? $0.displayOtherName.folded)" })
        for r in (duplicate.relationships as? Set<Relationship>) ?? [] {
            let key = "\((r.kind ?? "").lowercased())|\(r.otherPersonID?.uuidString ?? r.displayOtherName.folded)"
            if have.contains(key) || r.otherPersonID == primary.id || (r.isToMe && primary.isMe) { ctx.delete(r) } else { r.person = primary }
        }
        // Everyone (and everything) that pointed at the duplicate now points at the primary.
        if let dupID = duplicate.id, let primaryID = primary.id {
            let rq = NSFetchRequest<Relationship>(entityName: "Relationship")
            rq.predicate = NSPredicate(format: "otherPersonID == %@", dupID as CVarArg)
            for r in (try? ctx.fetch(rq)) ?? [] {
                if r.person == primary { ctx.delete(r) } else { r.otherPersonID = primaryID; r.otherName = primary.displayName }
            }
            let iq = NSFetchRequest<Interaction>(entityName: "Interaction")
            iq.predicate = NSPredicate(format: "relatedPersonID == %@", dupID as CVarArg)
            for i in (try? ctx.fetch(iq)) ?? [] { i.relatedPersonID = primaryID }
        }
        // Your own card isn't in circles or smart groups (they're for other people); custom groups move.
        for g in duplicate.groupList where !(primary.isMe && (g.kind == .accessLevel || g.kind == .smart)) { primary.addToGroups(g) }
        if (primary.importedNote ?? "").isEmpty { primary.importedNote = duplicate.importedNote }
        primary.isFavorite = primary.isMe ? false : (primary.isFavorite || duplicate.isFavorite)
        primary.createdAt = min(primary.createdAt ?? .now, duplicate.createdAt ?? .now)
        primary.lastContactedAt = [primary.lastContactedAt, duplicate.lastContactedAt].compactMap { $0 }.max()
        recordRevision(for: primary, previous: before, summary: "Merged with a duplicate")
        if touchAppleContacts {
            // Each Contax person maps to at most one Apple Contacts record per device. If both were
            // linked, remove the duplicate's Apple record (when write-back is on) so it isn't re-imported.
            let links = ContactLinkStore.shared
            if links.link(for: primary.uuid) != nil, links.link(for: duplicate.uuid) != nil {
                if UserDefaults.standard.object(forKey: "writeBackToContacts") as? Bool ?? true {
                    AppleContactsSync.shared.deleteLinked([duplicate.uuid])
                } else {
                    links.remove(duplicate.uuid)
                    links.persist()
                }
            } else {
                links.transferLinks(from: duplicate.uuid, to: primary.uuid)
            }
        }
        ctx.delete(duplicate)
    }
}

// MARK: - Generated-style relationship accessors

extension Person {
    @objc(addGroupsObject:) @NSManaged public func addToGroups(_ value: ContactGroup)
    @objc(removeGroupsObject:) @NSManaged public func removeFromGroups(_ value: ContactGroup)
}

extension ContactGroup {
    @objc(addMembersObject:) @NSManaged public func addToMembers(_ value: Person)
    @objc(removeMembersObject:) @NSManaged public func removeFromMembers(_ value: Person)
}

// MARK: - Phone normalization

enum PhoneNormalizer {
    /// Digits only, keeping the last 10 for loose matching across country-code formats.
    static func normalize(_ raw: String) -> String {
        let digits = raw.filter(\.isNumber)
        return String(digits.suffix(10))
    }
}
