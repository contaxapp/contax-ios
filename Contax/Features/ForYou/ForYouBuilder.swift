import CoreData
import Foundation

/// Gathers For You's candidates from the store. Call inside `ctx.perform` on a background context: a few
/// dictionary fetches plus managed objects only for the people who might appear.
enum ForYouBuilder {
    struct Attendee: Sendable, Hashable {
        var name: String
        var email: String?
    }

    /// A calendar event of today's, read on the main actor (EventKit) and matched here.
    struct Meeting: Sendable {
        var id: String
        var title: String
        var start: Date
        var end: Date
        var attendees: [Attendee]
    }

    struct Inputs: Sendable {
        var stats: PersonStatsIndex
        var meetings: [Meeting] = []
        var doneLoopKeys: Set<String> = []
        var now: Date = .now
        /// Use the synced message store to split iMessage "both" days (off in tests).
        var useMessageStore = true
    }

    struct Output: Sendable {
        var candidates: [ForYouItem.Kind: [ForYouItem]] = [:]
        /// Eligible celebrations in the next 60 days, soonest first (for the empty state's "next up").
        var upcomingCelebrations: [ForYouItem] = []
    }

    static let lifeKinds: [InsightKind] = [.job, .location, .lifeEvent]
    static let promiseMaxAgeDays = 60
    static let lifeMaxAgeDays = 30

    static func build(in ctx: NSManagedObjectContext, inputs: Inputs) -> Output {
        let interval = Perf.begin("ForYou.build")
        defer { Perf.end(interval) }
        let now = inputs.now
        let stats = inputs.stats
        var out = Output()

        // 1. Recent 1:1 touchpoints → who's waiting on a reply.
        let recent = recentTouches(in: ctx, since: now.addingTimeInterval(-WaitingRule.maximumAge - 86_400))
        var waiting: [NSManagedObjectID: Touch] = [:]
        for (oid, rows) in recent {
            var touches = rows
            if inputs.useMessageStore, MessageContext.isAvailable, let uuid = stats[oid]?.uuid,
               let latest = touches.filter({ !$0.isGroup && $0.channel == .message }).max(by: { $0.date < $1.date }),
               latest.direction == .both, now.timeIntervalSince(latest.date) < WaitingRule.maximumAge {
                let since = Calendar.current.startOfDay(for: latest.date)
                let stored = MessageContext.store?.messages(personID: uuid, since: since, limit: 60) ?? []
                let pairs = stored.filter { !$0.isGroup }.map { (date: $0.date, fromMe: $0.fromMe) }
                touches = touches.flatMap { $0 == latest ? WaitingRule.splitBothRow($0, using: pairs) : [$0] }
            }
            if let t = WaitingRule.pending(touches, now: now) { waiting[oid] = t }
        }

        // 2. Drifting, from the precomputed stats.
        var drifting: [NSManagedObjectID: PersonStats] = [:]
        for s in stats.byObjectID.values where DriftRule.isDrifting(daysSince: s.daysSinceLastContact(now: now), gap: s.typicalGapDays) {
            drifting[s.personID] = s
        }

        // 3. Message-derived facts: open loops and life updates.
        let facts = fetchFacts(in: ctx, now: now)

        // 4. Today's meetings → people.
        let meetingPeople = match(inputs.meetings, in: ctx)

        // People who might appear, as objects (circles, relationships and phones prefetched).
        var ids = Set(waiting.keys).union(drifting.keys).union(meetingPeople.values.flatMap { $0 })
        for f in facts { if let p = f.person { ids.insert(p.objectID) } }
        let people = fetchPeople(ids, in: ctx)

        // Waiting on you.
        out.candidates[.waiting] = waiting.compactMap { oid, touch -> ForYouItem? in
            guard let p = people[oid], !p.looksTransactional else { return nil }
            if let manual = p.lastContactedAt, manual >= touch.date { return nil }
            var item = baseItem(p, kind: .waiting, id: "waiting:\(p.uuid.uuidString):\(Int(touch.date.timeIntervalSince1970 / 60))",
                                date: touch.date, stats: stats[oid])
            item.reason = WaitingRule.reason(firstName: p.firstName, touch: touch, now: now)
            item.channel = touch.isWhatsApp ? .whatsapp : .messages
            item.symbol = touch.isWhatsApp ? "bubble.left.and.text.bubble.right.fill" : "message.fill"
            return item
        }

        // Today.
        out.candidates[.meeting] = inputs.meetings.compactMap { m -> ForYouItem? in
            let known = (meetingPeople[m.id] ?? []).compactMap { people[$0] }
            guard let first = known.first, m.end > now else { return nil }
            var item = baseItem(first, kind: .meeting, id: "meeting:\(m.id):\(Int(m.start.timeIntervalSince1970))", date: m.start, stats: stats[first.objectID])
            item.title = m.title.trimmingCharacters(in: .whitespaces).isEmpty ? "Meeting with \(first.firstName)" : m.title
            let others = known.count - 1
            let with = others > 0 ? "\(first.firstName) and \(others) other\(others == 1 ? "" : "s")" : first.displayName
            let when = m.start <= now ? "Now" : m.start.formatted(date: .omitted, time: .shortened)
            item.reason = "\(when) with \(with)"
            item.eventID = m.id
            item.symbol = "calendar"
            return item
        }

        // Promises and life updates.
        var promises: [ForYouItem] = []
        var life: [ForYouItem] = []
        for f in facts {
            guard let pid = f.person?.objectID, let p = people[pid], let kind = f.kind, let value = f.value, !value.isEmpty else { continue }
            let date = f.evidenceDate ?? f.createdAt ?? now
            let key = OpenLoops.key(f)
            let from = f.source?.contains("WhatsApp") == true ? "WhatsApp" : "your messages"
            if kind.isOpenLoop {
                guard !inputs.doneLoopKeys.contains(key),
                      date > now.addingTimeInterval(-Double(promiseMaxAgeDays) * 86_400) else { continue }
                var item = baseItem(p, kind: .promise, id: "promise:\(key)", date: date, stats: stats[pid])
                item.title = OpenLoops.title(f, person: p)
                item.reason = "From \(from), \(ForYouText.relativeDay(date, now: now))"
                item.factURI = f.objectID.uriRepresentation()
                item.symbol = kind.symbol
                promises.append(item)
            } else if lifeKinds.contains(kind) {
                let sure = f.factStatus == .accepted || (f.factStatus == .suggested && f.confidence >= 0.8)
                guard sure, f.isFromMessages, date > now.addingTimeInterval(-Double(lifeMaxAgeDays) * 86_400) else { continue }
                var item = baseItem(p, kind: .lifeUpdate, id: "life:\(key)", date: date, stats: stats[pid])
                item.reason = "\(value.trimmingCharacters(in: CharacterSet(charactersIn: " ."))) · from \(from), \(ForYouText.relativeDay(date, now: now))"
                item.factURI = f.objectID.uriRepresentation()
                item.symbol = kind.symbol
                life.append(item)
            }
        }
        out.candidates[.promise] = promises
        out.candidates[.lifeUpdate] = life

        // Drifting.
        let driftQualified = drifting.compactMap { oid, s -> (Person, PersonStats, Closeness)? in
            guard let p = people[oid], !p.looksTransactional else { return nil }
            if let snooze = p.snoozedUntil, snooze > now { return nil }
            let closeness = Closeness.of(p)
            guard DriftRule.qualifies(closeness: closeness, contactDaysLastYear: s.contactDaysLastYear, neverNudge: p.reconnectDays < 0) else { return nil }
            return (p, s, closeness)
        }
        // Only the top few can show; don't build rows (and fault history) for everyone.
        .sorted { $0.2 != $1.2 ? $0.2 < $1.2 : $0.1.contactDaysLastYear > $1.1.contactDaysLastYear }
        .prefix(12)
        out.candidates[.drifting] = driftQualified.compactMap { p, s, _ -> ForYouItem? in
            guard let gap = s.typicalGapDays, let days = s.daysSinceLastContact(now: now) else { return nil }
            var item = baseItem(p, kind: .drifting, id: "drift:\(p.uuid.uuidString)", date: s.lastContactAt ?? now, stats: s)
            item.reason = DriftRule.reason(firstName: p.firstName, gap: gap, daysSince: days)
            item.symbol = "wind"
            return item
        }

        // Celebrations: next 7 days for the section, 60 for "next up".
        let celebrations = CelebrationRule.upcoming(in: ctx, within: 60, now: now).filter { $0.reason != nil }
        let items = celebrations.map { c -> ForYouItem in
            var item = ForYouItem(id: "celebrate:\(c.personUUID.uuidString):\(c.label.lowercased()):\(Calendar.current.component(.year, from: c.date))",
                                  kind: .celebration, personID: c.personID, personUUID: c.personUUID, firstName: c.firstName,
                                  name: c.displayName, title: c.displayName, reason: "", date: c.date)
            let turning = c.turning.map { $0 > 0 && $0 < 120 ? ", turns \($0)" : "" } ?? ""
            item.reason = "\(c.label) \(ForYouText.dayName(c.date, now: now).lowercased())\(turning) · \(c.reason?.text ?? "")"
            item.closeness = c.closeness
            item.phone = c.phone
            item.channel = c.channel
            item.occasion = c.label
            item.symbol = c.symbol
            return item
        }
        let weekEnd = Calendar.current.date(byAdding: .day, value: 7, to: Calendar.current.startOfDay(for: now)) ?? now
        out.candidates[.celebration] = items.filter { $0.date <= weekEnd }
        out.upcomingCelebrations = items
        return out
    }

    // MARK: Pieces

    static func baseItem(_ p: Person, kind: ForYouItem.Kind, id: String, date: Date, stats: PersonStats?) -> ForYouItem {
        var item = ForYouItem(id: id, kind: kind, personID: p.objectID, personUUID: p.uuid, firstName: p.firstName,
                              name: p.displayName, title: p.displayName, reason: "", date: date)
        item.closeness = Closeness.of(p)
        item.contactDaysLastYear = stats?.contactDaysLastYear ?? 0
        item.phone = p.bestPhone
        item.channel = p.prefersWhatsApp ? .whatsapp : .messages
        return item
    }

    /// Message, call and meeting rows since `since`, per person.
    static func recentTouches(in ctx: NSManagedObjectContext, since: Date) -> [NSManagedObjectID: [Touch]] {
        let req = NSFetchRequest<NSDictionary>(entityName: "Interaction")
        req.resultType = .dictionaryResultType
        req.predicate = NSPredicate(format: "person != nil AND date >= %@ AND kind IN %@", since as NSDate,
                                    [InteractionKind.message, .call, .video, .meeting].map(\.rawValue))
        req.propertiesToFetch = Touch.fetchKeys
        var out: [NSManagedObjectID: [Touch]] = [:]
        for row in (try? ctx.fetch(req)) ?? [] {
            guard let oid = row["person"] as? NSManagedObjectID, let t = Touch(row: row) else { continue }
            out[oid, default: []].append(t)
        }
        return out
    }

    /// Message and call rows for these people (all history the rules look at).
    static func touches(for ids: Set<NSManagedObjectID>, in ctx: NSManagedObjectContext, since: Date) -> [NSManagedObjectID: [Touch]] {
        guard !ids.isEmpty else { return [:] }
        let req = NSFetchRequest<NSDictionary>(entityName: "Interaction")
        req.resultType = .dictionaryResultType
        req.predicate = NSPredicate(format: "person IN %@ AND date >= %@ AND kind IN %@", Array(ids), since as NSDate,
                                    [InteractionKind.message, .call, .video].map(\.rawValue))
        req.propertiesToFetch = Touch.fetchKeys
        var out: [NSManagedObjectID: [Touch]] = [:]
        for row in (try? ctx.fetch(req)) ?? [] {
            guard let oid = row["person"] as? NSManagedObjectID, let t = Touch(row: row) else { continue }
            out[oid, default: []].append(t)
        }
        return out
    }

    static func fetchPeople(_ ids: Set<NSManagedObjectID>, in ctx: NSManagedObjectContext) -> [NSManagedObjectID: Person] {
        guard !ids.isEmpty else { return [:] }
        let req = Person.fetchRequest()
        req.predicate = NSPredicate(format: "self IN %@ AND isMe == NO AND isArchived == NO", Array(ids))
        req.relationshipKeyPathsForPrefetching = ["groups", "relationships", "phones"]
        var out: [NSManagedObjectID: Person] = [:]
        for p in (try? ctx.fetch(req)) ?? [] { out[p.objectID] = p }
        return out
    }

    static func fetchFacts(in ctx: NSManagedObjectContext, now: Date) -> [Fact] {
        let kinds = (lifeKinds + [.promiseMade, .theyAsked]).map(\.rawValue)
        let since = now.addingTimeInterval(-Double(max(promiseMaxAgeDays, lifeMaxAgeDays)) * 86_400)
        let req = NSFetchRequest<Fact>(entityName: "Fact")
        req.predicate = NSPredicate(format: "person != nil AND insightKind IN %@ AND (status == nil OR status IN %@) AND (evidenceDate >= %@ OR (evidenceDate == nil AND createdAt >= %@))",
                                    kinds, [FactStatus.accepted.rawValue, FactStatus.suggested.rawValue], since as NSDate, since as NSDate)
        return (try? ctx.fetch(req)) ?? []
    }

    /// Event ID → known people, by attendee email, then by a unique full name.
    static func match(_ meetings: [Meeting], in ctx: NSManagedObjectContext) -> [String: [NSManagedObjectID]] {
        guard !meetings.isEmpty else { return [:] }
        let emailsReq = NSFetchRequest<NSDictionary>(entityName: "EmailAddress")
        emailsReq.resultType = .dictionaryResultType
        emailsReq.predicate = NSPredicate(format: "person != nil AND person.isMe == NO AND person.isArchived == NO")
        emailsReq.propertiesToFetch = ["value", "person"]
        var byEmail: [String: NSManagedObjectID] = [:]
        for row in (try? ctx.fetch(emailsReq)) ?? [] {
            if let v = (row["value"] as? String)?.lowercased(), let oid = row["person"] as? NSManagedObjectID { byEmail[v] = oid }
        }
        let namesReq = NSFetchRequest<NSDictionary>(entityName: "Person")
        namesReq.resultType = .dictionaryResultType
        namesReq.predicate = DataStore.activePeoplePredicate
        namesReq.propertiesToFetch = [PersonStatsIndex.objectIDExpression, "givenName", "familyName"]
        var byName: [String: [NSManagedObjectID]] = [:]
        for row in (try? ctx.fetch(namesReq)) ?? [] {
            guard let oid = row["oid"] as? NSManagedObjectID else { continue }
            let key = ContactMatcher.nameKey(row["givenName"] as? String ?? "", row["familyName"] as? String ?? "")
            if key.contains(" ") { byName[key, default: []].append(oid) }
        }
        var out: [String: [NSManagedObjectID]] = [:]
        for m in meetings {
            var found: [NSManagedObjectID] = []
            for a in m.attendees {
                var hit = a.email.flatMap { byEmail[$0.lowercased()] }
                if hit == nil {
                    let parts = a.name.split(separator: " ")
                    let key = ContactMatcher.nameKey(parts.first.map(String.init) ?? "", parts.dropFirst().joined(separator: " "))
                    if let named = byName[key], named.count == 1 { hit = named[0] }
                }
                if let hit, !found.contains(hit) { found.append(hit) }
            }
            if !found.isEmpty { out[m.id] = found }
        }
        return out
    }
}

// MARK: - Celebrations from the store

struct UpcomingCelebration: Sendable, Identifiable {
    var id: String { "\(personUUID.uuidString)-\(label)-\(date.timeIntervalSince1970)" }
    var personID: NSManagedObjectID
    var personUUID: UUID
    var firstName: String
    var displayName: String
    var label: String
    var date: Date
    var turning: Int?
    var closeness: Closeness
    var alwaysRemind: Bool
    /// nil: you probably wouldn't wish them; no notification, not on For You.
    var reason: CelebrationReason?
    var phone: String?
    var channel: ReplyChannel
    var symbol: String
}

extension CelebrationRule {
    /// Every birthday and date in the next `days` days, with the "would you actually wish them?" verdict.
    /// Call inside `ctx.perform`. Used by For You, All birthdays and the date notifications.
    static func upcoming(in ctx: NSManagedObjectContext, within days: Int, now: Date = .now, calendar: Calendar = .current) -> [UpcomingCelebration] {
        struct Occurrence { let oid: NSManagedObjectID; let label: String; let day: Int; let month: Int; let year: Int; let date: Date }
        let today = calendar.startOfDay(for: now)
        var occurrences: [Occurrence] = []
        func add(_ oid: NSManagedObjectID, _ label: String, _ day: Int, _ month: Int, _ year: Int) {
            guard day > 0, month > 0, let next = Person.nextOccurrence(day: day, month: month, after: today),
                  (calendar.dateComponents([.day], from: today, to: next).day ?? 999) <= days else { return }
            occurrences.append(Occurrence(oid: oid, label: label, day: day, month: month, year: year, date: next))
        }

        let bReq = NSFetchRequest<NSDictionary>(entityName: "Person")
        bReq.resultType = .dictionaryResultType
        bReq.predicate = NSPredicate(format: "isMe == NO AND isArchived == NO AND birthdayMonth > 0 AND birthdayDay > 0")
        bReq.propertiesToFetch = [PersonStatsIndex.objectIDExpression, "birthdayDay", "birthdayMonth", "birthdayYear"]
        for row in (try? ctx.fetch(bReq)) ?? [] {
            guard let oid = row["oid"] as? NSManagedObjectID else { continue }
            add(oid, "Birthday", (row["birthdayDay"] as? Int) ?? 0, (row["birthdayMonth"] as? Int) ?? 0, (row["birthdayYear"] as? Int) ?? 0)
        }
        let dReq = NSFetchRequest<NSDictionary>(entityName: "SignificantDate")
        dReq.resultType = .dictionaryResultType
        dReq.predicate = NSPredicate(format: "person != nil AND person.isMe == NO AND person.isArchived == NO AND month > 0 AND day > 0")
        dReq.propertiesToFetch = ["person", "label", "day", "month", "year"]
        for row in (try? ctx.fetch(dReq)) ?? [] {
            guard let oid = row["person"] as? NSManagedObjectID else { continue }
            add(oid, ((row["label"] as? String) ?? "date").capitalized, (row["day"] as? Int) ?? 0, (row["month"] as? Int) ?? 0, (row["year"] as? Int) ?? 0)
        }
        guard !occurrences.isEmpty else { return [] }

        let ids = Set(occurrences.map(\.oid))
        let people = ForYouBuilder.fetchPeople(ids, in: ctx)
        let history = ForYouBuilder.touches(for: ids, in: ctx, since: calendar.date(byAdding: .year, value: -8, to: now) ?? now)
        return occurrences.compactMap { o -> UpcomingCelebration? in
            guard let p = people[o.oid] else { return nil }
            let closeness = Closeness.of(p)
            let touches = history[o.oid] ?? []
            let reason = CelebrationRule.reason(firstName: p.firstName, month: o.month, day: o.day, occurrence: o.date, closeness: closeness,
                                                alwaysRemind: p.alwaysRemindDates, touches: touches, now: now, calendar: calendar)
            let lastDirect = touches.filter { !$0.isGroup && $0.channel == .message }.max { $0.date < $1.date }
            let symbol = o.label == "Birthday" ? "gift.fill" : o.label.lowercased().contains("anniversary") ? "heart.fill" : "calendar"
            return UpcomingCelebration(personID: o.oid, personUUID: p.uuid, firstName: p.firstName, displayName: p.displayName,
                                       label: o.label, date: o.date, turning: o.year > 0 ? calendar.component(.year, from: o.date) - o.year : nil,
                                       closeness: closeness, alwaysRemind: p.alwaysRemindDates, reason: reason, phone: p.bestPhone,
                                       channel: (lastDirect?.isWhatsApp ?? p.prefersWhatsApp) ? .whatsapp : .messages, symbol: symbol)
        }
        .sorted { $0.date == $1.date ? $0.closeness < $1.closeness : $0.date < $1.date }
    }
}

// MARK: - Person helpers

extension Person {
    /// A mobile number if there is one.
    var bestPhone: String? {
        let phones = phoneList.compactMap { p -> (String, String)? in
            guard let v = p.value, !v.isEmpty else { return nil }
            return (v, (p.label ?? "").lowercased())
        }
        return (phones.first { $0.1.contains("mobile") || $0.1.contains("iphone") || $0.1.contains("cell") } ?? phones.first)?.0
    }

    /// Their latest 1:1 message came through WhatsApp.
    var prefersWhatsApp: Bool {
        contactInteractions.first { $0.interactionKind == .message && !Touch.isGroupRow(externalID: $0.externalID, summary: $0.summary) }?
            .source?.lowercased().contains("whatsapp") ?? false
    }

    /// Short codes, sender IDs and number-only entries: not someone to reply to or nudge about.
    var looksTransactional: Bool {
        ForYouText.looksTransactional(given: givenName ?? "", family: familyName ?? "", nickname: nickname ?? "",
                                      organization: organization ?? "", phones: phoneList.compactMap(\.value))
    }
}
