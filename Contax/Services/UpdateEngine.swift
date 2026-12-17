import CoreData
import FirebaseAI
import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Which part of a person a proposed update touches.
enum UpdateField: String, CaseIterable, Codable {
    case organization, jobTitle, city, country, phone, email, social, birthday, nickname, lifeEvent

    var title: String {
        switch self {
        case .organization: "Company"
        case .jobTitle: "Title"
        case .city: "City"
        case .country: "Country"
        case .phone: "Phone"
        case .email: "Email"
        case .social: "Profile"
        case .birthday: "Birthday"
        case .nickname: "Nickname"
        case .lifeEvent: "Life update"
        }
    }

    var symbol: String {
        switch self {
        case .organization: "building.2.fill"
        case .jobTitle: "briefcase.fill"
        case .city, .country: "mappin.circle.fill"
        case .phone: "phone.fill"
        case .email: "envelope.fill"
        case .social: "link"
        case .birthday: "gift.fill"
        case .nickname: "person.text.rectangle"
        case .lifeEvent: "sparkle"
        }
    }

    /// Additive fields add a new value; the rest replace the old one.
    var isAdditive: Bool { [.phone, .email, .social, .lifeEvent].contains(self) }
}

/// Where a proposed update came from (shown as a badge so the user can judge trust).
enum UpdateSource: String, CaseIterable, Codable {
    case them, notes, calendar, card, share, exa, contacts
    /// Message insights from Contax for Mac.
    case messages

    var title: String {
        switch self {
        case .them: "From them"
        case .notes: "Your notes"
        case .calendar: "Calendar"
        case .card: "Business card"
        case .share: "Shared to Contax"
        case .exa: "Web (Exa)"
        case .messages: "Your messages"
        case .contacts: "Apple Contacts"
        }
    }

    var symbol: String {
        switch self {
        case .them: "person.crop.circle.badge.checkmark"
        case .notes: "note.text"
        case .calendar: "calendar"
        case .card: "person.text.rectangle"
        case .share: "square.and.arrow.down"
        case .exa: "globe"
        case .messages: "laptopcomputer"
        case .contacts: "person.crop.circle"
        }
    }
}

/// Proposals, review and application of contact updates. Nothing is applied without the user.
@MainActor
enum UpdateEngine {

    struct Change: Equatable, Hashable {
        var field: UpdateField
        var label: String = ""
        var oldValue: String = ""
        var newValue: String
    }

    // MARK: Diff

    /// What `snapshot` would change about `person`. Empty incoming values never erase data.
    static func diff(_ person: Person, _ s: PersonSnapshot) -> [Change] {
        var out: [Change] = []
        func replace(_ field: UpdateField, old: String?, new: String) {
            let n = new.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !n.isEmpty, n.folded != (old ?? "").folded else { return }
            out.append(Change(field: field, oldValue: old ?? "", newValue: n))
        }
        replace(.organization, old: person.organization, new: s.organization)
        replace(.jobTitle, old: person.jobTitle, new: s.jobTitle)
        let incomingCity = s.city.isEmpty ? (s.addresses.first?.city ?? "") : s.city
        let currentCity = (person.city?.isEmpty == false ? person.city : person.addressList.first?.city) ?? ""
        replace(.city, old: currentCity, new: incomingCity)
        let incomingCountry = s.country.isEmpty ? (s.addresses.first?.country ?? "") : s.country
        let currentCountry = (person.country?.isEmpty == false ? person.country : person.addressList.first?.country) ?? ""
        replace(.country, old: currentCountry, new: incomingCountry)
        replace(.nickname, old: person.nickname, new: s.nickname)

        let phones = Set(person.phoneList.compactMap(\.value).map(PhoneNormalizer.normalize))
        for p in s.phones where !p.value.isEmpty && !phones.contains(PhoneNormalizer.normalize(p.value)) {
            out.append(Change(field: .phone, label: p.label, newValue: p.value))
        }
        let emails = Set(person.emailList.compactMap { $0.value?.lowercased() })
        for e in s.emails where !e.value.isEmpty && !emails.contains(e.value.lowercased()) {
            out.append(Change(field: .email, label: e.label, newValue: e.value))
        }
        let urls = Set(person.socialList.compactMap { $0.urlString.map(normalizedURL) })
        for so in s.socials where !so.url.isEmpty && !urls.contains(normalizedURL(so.url)) {
            out.append(Change(field: .social, label: so.service, newValue: so.url))
        }
        if let b = s.birthday, b != person.birthday {
            out.append(Change(field: .birthday, oldValue: person.birthday.map(birthdayString) ?? "", newValue: birthdayString(b)))
        }
        return out
    }

    static func normalizedURL(_ s: String) -> String {
        s.lowercased()
            .replacingOccurrences(of: "https://", with: "")
            .replacingOccurrences(of: "http://", with: "")
            .replacingOccurrences(of: "www.", with: "")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    static func birthdayString(_ b: PersonSnapshot.DayMonth) -> String {
        b.year > 0 ? "\(b.day).\(b.month).\(b.year)" : "\(b.day).\(b.month)"
    }

    // MARK: Propose

    /// Stores changes as pending proposals. Skips duplicates of pending or previously dismissed proposals.
    @discardableResult
    static func propose(_ changes: [Change], for person: Person, source: UpdateSource, detail: String = "") -> [ProposedUpdate] {
        guard let ctx = person.managedObjectContext else { return [] }
        let existing = (person.proposedUpdates as? Set<ProposedUpdate>) ?? []
        var created: [ProposedUpdate] = []
        for change in changes {
            let dup = existing.contains { u in
                u.field == change.field.rawValue && (u.suggestedValue ?? "").folded == change.newValue.folded && u.status != .accepted
            } || created.contains { $0.field == change.field.rawValue && ($0.suggestedValue ?? "").folded == change.newValue.folded }
            guard !dup else { continue }
            let u = ProposedUpdate(context: ctx)
            u.field = change.field.rawValue
            u.label = change.label
            u.previousValue = change.oldValue
            u.suggestedValue = change.newValue
            u.source = source.rawValue
            u.sourceDetail = detail
            u.person = person
            created.append(u)
        }
        return created
    }

    // MARK: Review

    static func accept(_ update: ProposedUpdate, newValue override: String? = nil) {
        guard let person = update.person, let ctx = person.managedObjectContext, update.status == .pending else { return }
        let before = person.snapshot()
        let value = (override ?? update.suggestedValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { dismiss(update); return }
        let old = update.previousValue ?? ""
        var lifeEvent: String?

        switch update.updateField {
        case .organization:
            let previous = person.organization ?? ""
            person.organization = value
            lifeEvent = previous.isEmpty ? "Started at \(value)" : "Moved from \(previous) to \(value)"
        case .jobTitle:
            let previous = person.jobTitle ?? ""
            person.jobTitle = value
            lifeEvent = previous.isEmpty ? "New role: \(value)" : "Role changed: \(previous) → \(value)"
        case .city:
            person.city = value
            lifeEvent = "Moved to \(value)"
            person.timeZoneID = ""
        case .country:
            person.country = value
            person.countryCode = TimeZoneResolver.countryCode(forName: value) ?? ""
            person.timeZoneID = ""
        case .nickname:
            person.nickname = value
        case .phone:
            let p = PhoneNumber(context: ctx)
            p.label = (update.label?.isEmpty == false ? update.label : "mobile")
            p.value = value
            p.sortIndex = Int16(person.phoneList.count)
            p.person = person
        case .email:
            let e = EmailAddress(context: ctx)
            e.label = (update.label?.isEmpty == false ? update.label : "work")
            e.value = value
            e.sortIndex = Int16(person.emailList.count)
            e.person = person
        case .social:
            let s = SocialProfile(context: ctx)
            if let url = URL(string: value.hasPrefix("http") ? value : "https://\(value)") {
                let parsed = ContactParser.socialProfile(for: url)
                s.service = update.label?.isEmpty == false ? update.label : parsed.service
                s.username = parsed.username
                s.urlString = parsed.url
            } else {
                s.service = update.label ?? "website"
                s.urlString = value
            }
            s.sortIndex = Int16(person.socialList.count)
            s.person = person
        case .birthday:
            if let b = ContactParser.parseDayMonth(value) { person.birthday = b }
        case .lifeEvent:
            lifeEvent = value
        }
        if person.timeZoneID?.isEmpty ?? true { person.timeZoneID = TimeZoneResolver.timeZoneID(for: person) }

        if let lifeEvent {
            DataStore.logInteraction(.lifeEvent, with: person, summary: lifeEvent)
        }
        let via = update.updateSource.title
        let summary = update.updateField == .lifeEvent
            ? "Life update: \(value) · \(via)"
            : old.isEmpty ? "\(update.updateField.title): \(value) · \(via)" : "\(update.updateField.title): \(old) → \(value) · \(via)"
        DataStore.recordRevision(for: person, previous: before, summary: summary, source: update.updateSource == .contacts ? "contacts" : "contax")
        update.suggestedValue = value
        update.status = .accepted
        person.lastVerifiedAt = .now
        person.modifiedAt = .now
    }

    static func dismiss(_ update: ProposedUpdate) {
        update.status = .dismissed
    }

    static func markVerified(_ person: Person) {
        person.lastVerifiedAt = .now
    }

    static func pendingCount(in ctx: NSManagedObjectContext) -> Int {
        let req = ProposedUpdate.fetchRequest()
        req.predicate = NSPredicate(format: "statusRaw == 0 AND person != nil")
        return (try? ctx.count(for: req)) ?? 0
    }

    static func pending(in ctx: NSManagedObjectContext) -> [ProposedUpdate] {
        let req = ProposedUpdate.fetchRequest()
        req.predicate = NSPredicate(format: "statusRaw == 0 AND person != nil")
        req.sortDescriptors = [NSSortDescriptor(key: "createdAt", ascending: false)]
        return (try? ctx.fetch(req)) ?? []
    }

    // MARK: Extract from free text ("she moved to London and joined Stripe as a PM")

    /// Heuristics always run; then on-device model (iOS 26) → Gemini (opt-in, redacted note) fill what they missed.
    @MainActor
    static func extractUpdates(from text: String, for person: Person) async -> [Change] {
        var changes = heuristicChanges(from: text, for: person)
        if text.split(separator: " ").count >= 4 {
            var onDevice: (() async throws -> [Change])?
            #if canImport(FoundationModels)
            onDevice = {
                if #available(iOS 26.0, macOS 26.0, *) { return try await modelChanges(from: text, for: person) }
                throw OnDeviceLLM.LLMError.unavailable
            }
            #endif
            let r = await Intelligence.run(.extractUpdates, onDevice: onDevice, cloud: { try await cloudChanges(from: text, for: person) }, rules: { [Change]() })
            // Model fills fields the heuristics missed; detectors stay authoritative for numbers/emails.
            for c in r.value where !changes.contains(where: { $0.field == c.field }) { changes.append(c) }
        }
        return changes.filter { c in
            switch c.field {
            case .organization: return c.newValue.folded != (person.organization ?? "").folded
            case .jobTitle: return c.newValue.folded != (person.jobTitle ?? "").folded
            case .city: return c.newValue.folded != (person.city ?? "").folded
            default: return true
            }
        }
    }

    private static let stopWords = [" as ", " in ", " and ", " at ", " for ", " with ", " on ", " but ", " so ", " since ", " last ", " this ", " next "]

    private static func clean(_ raw: Substring) -> String {
        var s = " " + String(raw) + " "
        for w in stopWords {
            if let r = s.range(of: w, options: .caseInsensitive), r.lowerBound > s.index(s.startIndex, offsetBy: 1) {
                s = String(s[..<r.lowerBound])
            }
        }
        return s.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
    }

    static func heuristicChanges(from text: String, for person: Person) -> [Change] {
        var out: [Change] = []
        let sentences = text.components(separatedBy: CharacterSet(charactersIn: ".!?\n;")).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }

        // Company
        let companyRe = /(?i)\b(?:joined|now at|now works at|works at|working at|started at|started working at|new job at|a job at|hired by|moved to work at|left [\w&.\- ]+ for)\s+([A-Z0-9][\w&.\-' ]{1,48})/
        // Title
        let titleRe = /(?i)\b(?:as an?|as the|promoted to|now an?|now the|new role as|became an?|became the)\s+([A-Za-z][\w&.\-\/ ]{1,48})/
        // City
        let cityRe = /(?i)\b(?:moved to|relocated to|lives in|living in|based in|now in|moving to|moved back to)\s+([A-Z][\w\-' ]{1,40})/

        var company: String?
        var title: String?
        var city: String?
        for s in sentences {
            if company == nil, let m = s.firstMatch(of: companyRe) {
                let v = clean(m.output.1)
                if !v.isEmpty, v.first?.isUppercase == true || v.first?.isNumber == true { company = v }
            }
            if title == nil, let m = s.firstMatch(of: titleRe) {
                let v = clean(m.output.1)
                if !v.isEmpty && v.split(separator: " ").count <= 6 { title = v }
            }
            if city == nil, let m = s.firstMatch(of: cityRe) {
                let v = clean(m.output.1)
                // "moved to Stripe" when Stripe is also the company → not a city.
                if !v.isEmpty, v.first?.isUppercase == true, v.folded != company?.folded { city = v }
            }
        }
        if let company { out.append(Change(field: .organization, oldValue: person.organization ?? "", newValue: company)) }
        if let title { out.append(Change(field: .jobTitle, oldValue: person.jobTitle ?? "", newValue: title.capitalizedFirst)) }
        if let city { out.append(Change(field: .city, oldValue: person.city ?? "", newValue: city)) }

        // Contact points
        if let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.phoneNumber.rawValue) {
            let ns = text as NSString
            for m in detector.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                if let p = m.phoneNumber, !person.phoneList.contains(where: { PhoneNormalizer.normalize($0.value ?? "") == PhoneNormalizer.normalize(p) }) {
                    out.append(Change(field: .phone, label: "mobile", newValue: p))
                }
            }
        }
        for m in text.matches(of: /[A-Z0-9a-z._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}/) {
            let e = String(m.output)
            if !person.emailList.contains(where: { $0.value?.lowercased() == e.lowercased() }) {
                out.append(Change(field: .email, label: "work", newValue: e))
            }
        }

        // Life events
        let lifeKeywords = ["got married", "engaged", "had a baby", "new baby", "baby boy", "baby girl", "graduated", "retired",
                            "promoted", "bought a house", "new house", "new home", "passed away", "divorced", "started a company",
                            "founded", "launched", "new puppy", "got a dog", "pregnant", "expecting"]
        for s in sentences {
            let l = s.lowercased()
            if lifeKeywords.contains(where: { l.contains($0) }) {
                out.append(Change(field: .lifeEvent, newValue: s.capitalizedFirst))
            }
        }
        return out
    }

    #if canImport(FoundationModels)
    @available(iOS 26.0, macOS 26.0, *)
    @Generable
    struct ModelUpdates {
        @Guide(description: "The company they now work at, only if the note says it changed or is new; otherwise empty")
        var newCompany: String
        @Guide(description: "Their new job title, only if mentioned; otherwise empty")
        var newTitle: String
        @Guide(description: "The city they moved to or now live in, only if mentioned; otherwise empty")
        var newCity: String
        @Guide(description: "The country they moved to, only if mentioned; otherwise empty")
        var newCountry: String
        @Guide(description: "A significant life event mentioned (wedding, baby, graduation, new home…) as a short phrase; otherwise empty")
        var lifeEvent: String
    }

    @available(iOS 26.0, macOS 26.0, *)
    static func modelChanges(from text: String, for person: Person) async throws -> [Change] {
        let session = LanguageModelSession(instructions: """
        You read a short note someone wrote about a friend or contact and extract what changed in that person's life.
        Only use facts stated in the note. Leave a field empty when it isn't mentioned. Never guess.
        """)
        let prompt = "Person: \(person.displayName)\(person.organization.map { ", previously at \($0)" } ?? "")\nNote: \(text)"
        let r = try await session.respond(to: prompt, generating: ModelUpdates.self).content
        var out: [Change] = []
        if !r.newCompany.isEmpty { out.append(Change(field: .organization, oldValue: person.organization ?? "", newValue: r.newCompany)) }
        if !r.newTitle.isEmpty { out.append(Change(field: .jobTitle, oldValue: person.jobTitle ?? "", newValue: r.newTitle)) }
        if !r.newCity.isEmpty { out.append(Change(field: .city, oldValue: person.city ?? "", newValue: r.newCity)) }
        if !r.newCountry.isEmpty { out.append(Change(field: .country, oldValue: person.country ?? "", newValue: r.newCountry)) }
        if !r.lifeEvent.isEmpty { out.append(Change(field: .lifeEvent, newValue: r.lifeEvent)) }
        return out
    }
    #endif

    @MainActor
    static func cloudChanges(from text: String, for person: Person) async throws -> [Change] {
        struct CloudUpdates: Decodable { let newCompany: String?, newTitle: String?, newCity: String?, newCountry: String?, lifeEvent: String? }
        let schema = Schema.object(properties: [
            "newCompany": .string(), "newTitle": .string(), "newCity": .string(), "newCountry": .string(), "lifeEvent": .string(),
        ], optionalProperties: ["newCompany", "newTitle", "newCity", "newCountry", "lifeEvent"])
        let r = try await CloudAI.json(CloudUpdates.self, system: """
        You read a short note someone wrote about a contact and extract what changed in that person's life.
        Only use facts stated in the note. Omit fields that aren't mentioned. Never guess.
        """, prompt: "Person: \(person.firstName)\(person.organization.map { ", previously at \($0)" } ?? "")\nNote: \(Redactor.redact(text))", schema: schema)
        var out: [Change] = []
        if let v = r.newCompany, !v.isEmpty { out.append(Change(field: .organization, oldValue: person.organization ?? "", newValue: v)) }
        if let v = r.newTitle, !v.isEmpty { out.append(Change(field: .jobTitle, oldValue: person.jobTitle ?? "", newValue: v)) }
        if let v = r.newCity, !v.isEmpty { out.append(Change(field: .city, oldValue: person.city ?? "", newValue: v)) }
        if let v = r.newCountry, !v.isEmpty { out.append(Change(field: .country, oldValue: person.country ?? "", newValue: v)) }
        if let v = r.lifeEvent, !v.isEmpty { out.append(Change(field: .lifeEvent, newValue: v)) }
        return out
    }

    /// Runs extraction and stores proposals; returns how many were created.
    @MainActor
    @discardableResult
    static func proposeFromNotes(_ text: String, for person: Person) async -> Int {
        let changes = await extractUpdates(from: text, for: person)
        let created = propose(changes, for: person, source: .notes, detail: String(text.prefix(140)))
        person.managedObjectContext?.saveIfNeeded()
        return created.count
    }
}

// MARK: - Freshness

extension Person {
    /// Days since the details were last confirmed or edited.
    var infoAge: Int {
        let anchor = [lastVerifiedAt, modifiedAt, isAddedDateKnown ? createdAt : nil].compactMap { $0 }.max() ?? .distantPast
        guard anchor != .distantPast else { return Int.max }
        return Calendar.current.dateComponents([.day], from: anchor, to: .now).day ?? 0
    }

    /// Worth a quick "Still at Acme?" check.
    var needsVerification: Bool {
        guard !isMe, !isArchived else { return false }
        let hasFacts = !(organization ?? "").isEmpty || !(city ?? "").isEmpty
        return hasFacts && infoAge > 365
    }

    var verifiedDescription: String {
        if let v = lastVerifiedAt {
            return "Verified \(v.formatted(.relative(presentation: .named)))"
        }
        let age = infoAge
        if age == Int.max { return "Not verified yet" }
        if age < 1 { return "Updated today" }
        return "Last updated \(ReconnectEngine.humanDuration(days: age).lowercased()) ago"
    }
}

// MARK: - Touchpoints & rhythm

extension Person {
    // `contactInteractions` (memoized) lives with the other relationship accessors in ManagedObjects.swift.

    func touchpoints(inLast days: Int) -> Int {
        let since = Calendar.current.date(byAdding: .day, value: -days, to: .now) ?? .distantPast
        return contactInteractions.filter { ($0.date ?? .distantPast) >= since }.count
    }

    func touchpointCounts(inLast days: Int = 365) -> [InteractionKind: Int] {
        let since = Calendar.current.date(byAdding: .day, value: -days, to: .now) ?? .distantPast
        var out: [InteractionKind: Int] = [:]
        for i in contactInteractions where (i.date ?? .distantPast) >= since { out[i.interactionKind, default: 0] += 1 }
        return out
    }

    /// Median gap in days between separate days of contact; nil with fewer than 3 contact days.
    var typicalGapDays: Int? {
        Self.typicalGap(for: contactInteractions.compactMap(\.date))
    }

    static func typicalGap(for dates: [Date]) -> Int? {
        let cal = Calendar.current
        let days = Array(Set(dates.map { cal.startOfDay(for: $0) })).sorted()
        guard days.count >= 3 else { return nil }
        let gaps = zip(days, days.dropFirst()).compactMap { cal.dateComponents([.day], from: $0, to: $1).day }.sorted()
        guard !gaps.isEmpty else { return nil }
        let mid = gaps.count / 2
        return gaps.count % 2 == 0 ? (gaps[mid - 1] + gaps[mid]) / 2 : gaps[mid]
    }

    var rhythmDescription: String? {
        guard let gap = typicalGapDays else { return nil }
        let label: String
        switch gap {
        case ..<2: label = "almost daily"
        case 2..<6: label = "every few days"
        case 6..<10: label = "about weekly"
        case 10..<18: label = "every ~2 weeks"
        case 18..<25: label = "every ~3 weeks"
        case 25..<45: label = "about monthly"
        case 45..<75: label = "every ~2 months"
        case 75..<120: label = "every ~3 months"
        case 120..<250: label = "a couple of times a year"
        default: label = "about once a year"
        }
        return "You usually talk \(label)"
    }

    /// Longer than twice your usual gap since you last talked.
    var isOffRhythm: Bool {
        guard let gap = typicalGapDays, gap >= 3, lastTouch != .distantPast else { return false }
        return daysSinceTouch > gap * 2
    }
}
