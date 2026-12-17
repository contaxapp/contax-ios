import CoreData
import Foundation

// MARK: - Per-person contact stats

/// Cheap, precomputed contact stats for one person, built from `Interaction` rows in one dictionary fetch
/// (no managed objects, no relationship faults). Read them through `PersonStatsStore.shared` on the main
/// actor, or compute an index yourself on any background context with `PersonStatsIndex.compute(in:)`.
struct PersonStats: Sendable, Equatable {
    enum Channel: String, CaseIterable, Sendable {
        case message, call, email, meeting, other

        init(kind: String?) {
            switch InteractionKind(rawValue: kind ?? "") {
            case .message: self = .message
            case .call, .video: self = .call
            case .email: self = .email
            case .meeting: self = .meeting
            default: self = .other
            }
        }
    }

    let personID: NSManagedObjectID
    var uuid: UUID?
    /// Newest of `Person.lastContactedAt` and the newest contact interaction. nil = nothing known.
    /// (Unlike `Person.lastTouch` this never falls back to the date the person was added.)
    var lastContactAt: Date?
    /// Newest interaction that counts as contact (not a note or life update), any channel.
    var lastInteractionAt: Date?
    /// Newest touchpoint per channel, whatever the direction.
    var lastAt: [Channel: Date] = [:]
    /// Newest touchpoint per channel where they reached you ("in" or "both").
    var lastIncomingAt: [Channel: Date] = [:]
    /// Newest touchpoint per channel where you reached them ("out" or "both").
    var lastOutgoingAt: [Channel: Date] = [:]
    /// Messages in the window: the sum of `messageCount` (imports collapse a day of messages into one row).
    var messagesInWindow = 0
    /// Calls and video calls in the window (rows).
    var callsInWindow = 0
    var callSecondsInWindow = 0
    var emailsInWindow = 0
    var meetingsInWindow = 0
    /// Contact rows of any kind in the window.
    var touchpointsInWindow = 0
    /// Distinct days with contact in the last 365 days.
    var contactDaysLastYear = 0
    /// Median gap in days between distinct contact days over the last two years (the user's own estimates
    /// excluded). nil when there are fewer than three contact days.
    var typicalGapDays: Double?

    func daysSinceLastContact(now: Date = .now, calendar: Calendar = .current) -> Int? {
        guard let d = lastContactAt else { return nil }
        return max(0, calendar.dateComponents([.day], from: d, to: now).day ?? 0)
    }

    /// Quiet for longer than twice their usual rhythm (needs a known rhythm).
    func isPastUsualRhythm(now: Date = .now) -> Bool {
        guard let gap = typicalGapDays, let days = daysSinceLastContact(now: now) else { return false }
        return Double(days) > max(gap * 2, gap + 7)
    }
}

/// Stats for everyone, keyed by object ID (and UUID). A value type: safe to hand across threads.
struct PersonStatsIndex: Sendable {
    let byObjectID: [NSManagedObjectID: PersonStats]
    let byUUID: [UUID: NSManagedObjectID]
    let computedAt: Date
    /// Length of the "in window" counts, in days.
    let windowDays: Int

    static let empty = PersonStatsIndex(byObjectID: [:], byUUID: [:], computedAt: .distantPast, windowDays: 90)

    var isEmpty: Bool { byObjectID.isEmpty }
    subscript(id: NSManagedObjectID) -> PersonStats? { byObjectID[id] }
    subscript(uuid: UUID) -> PersonStats? { byUUID[uuid].flatMap { byObjectID[$0] } }

    /// People ranked by touchpoints in the window (ties: most recent contact first).
    func mostContacted(limit: Int, minimumTouchpoints: Int = 1) -> [PersonStats] {
        byObjectID.values
            .filter { $0.touchpointsInWindow >= minimumTouchpoints }
            .sorted { a, b in
                if a.touchpointsInWindow != b.touchpointsInWindow { return a.touchpointsInWindow > b.touchpointsInWindow }
                return (a.lastContactAt ?? .distantPast) > (b.lastContactAt ?? .distantPast)
            }
            .prefix(limit).map { $0 }
    }

    // MARK: Compute

    /// Builds the index with two dictionary fetches. Call inside `ctx.perform` / `performAndWait` (any context;
    /// a background one keeps it off the main thread). ~2,300 people / ~9,300 interactions: tens of ms.
    static func compute(in ctx: NSManagedObjectContext, now: Date = .now, windowDays: Int = 90, calendar: Calendar = .current) -> PersonStatsIndex {
        let interval = Perf.begin("PersonStats.compute")
        var stats: [NSManagedObjectID: PersonStats] = [:]
        var byUUID: [UUID: NSManagedObjectID] = [:]

        let peopleReq = NSFetchRequest<NSDictionary>(entityName: "Person")
        peopleReq.resultType = .dictionaryResultType
        peopleReq.propertiesToFetch = [objectIDExpression, "id", "lastContactedAt"]
        for row in (try? ctx.fetch(peopleReq)) ?? [] {
            guard let oid = row["oid"] as? NSManagedObjectID else { continue }
            var s = PersonStats(personID: oid)
            s.uuid = row["id"] as? UUID
            s.lastContactAt = row["lastContactedAt"] as? Date
            stats[oid] = s
            if let u = s.uuid { byUUID[u] = oid }
        }

        let req = NSFetchRequest<NSDictionary>(entityName: "Interaction")
        req.resultType = .dictionaryResultType
        req.predicate = contactInteractionPredicate
        req.propertiesToFetch = ["person", "date", "kind", "direction", "messageCount", "durationSeconds", "source"]
        let windowStart = calendar.date(byAdding: .day, value: -windowDays, to: now) ?? now
        let yearStart = calendar.date(byAdding: .day, value: -365, to: now) ?? now
        let rhythmStart = calendar.date(byAdding: .day, value: -730, to: now) ?? now
        var contactDays: [NSManagedObjectID: Set<Int>] = [:]
        var yearDays: [NSManagedObjectID: Set<Int>] = [:]

        for row in (try? ctx.fetch(req)) ?? [] {
            guard let oid = row["person"] as? NSManagedObjectID, let date = row["date"] as? Date, var s = stats[oid] else { continue }
            let channel = PersonStats.Channel(kind: row["kind"] as? String)
            let direction = row["direction"] as? String ?? ""
            if date > (s.lastInteractionAt ?? .distantPast) { s.lastInteractionAt = date }
            if date > (s.lastAt[channel] ?? .distantPast) { s.lastAt[channel] = date }
            if direction == "in" || direction == "both", date > (s.lastIncomingAt[channel] ?? .distantPast) { s.lastIncomingAt[channel] = date }
            if direction == "out" || direction == "both", date > (s.lastOutgoingAt[channel] ?? .distantPast) { s.lastOutgoingAt[channel] = date }
            if date >= windowStart && date <= now.addingTimeInterval(86_400) {
                s.touchpointsInWindow += 1
                switch channel {
                case .message: s.messagesInWindow += max(1, (row["messageCount"] as? Int) ?? 1)
                case .call:
                    s.callsInWindow += 1
                    s.callSecondsInWindow += (row["durationSeconds"] as? Int) ?? 0
                case .email: s.emailsInWindow += max(1, (row["messageCount"] as? Int) ?? 1)
                case .meeting: s.meetingsInWindow += 1
                case .other: break
                }
            }
            let day = calendar.ordinality(of: .day, in: .era, for: date) ?? 0
            if date >= yearStart { yearDays[oid, default: []].insert(day) }
            if date >= rhythmStart, (row["source"] as? String) != ConnectorSourceName.estimate {
                contactDays[oid, default: []].insert(day)
            }
            stats[oid] = s
        }

        for (oid, var s) in stats {
            if let i = s.lastInteractionAt, i > (s.lastContactAt ?? .distantPast) { s.lastContactAt = i }
            s.contactDaysLastYear = yearDays[oid]?.count ?? 0
            s.typicalGapDays = typicalGap(days: contactDays[oid] ?? [])
            stats[oid] = s
        }
        Perf.end(interval, "\(stats.count) people")
        return PersonStatsIndex(byObjectID: stats, byUUID: byUUID, computedAt: now, windowDays: windowDays)
    }

    /// Median gap between distinct contact days (day ordinals). nil with fewer than three days.
    static func typicalGap(days: Set<Int>) -> Double? {
        guard days.count >= 3 else { return nil }
        let sorted = days.sorted()
        let gaps = zip(sorted.dropFirst(), sorted).map { Double($0 - $1) }.sorted()
        let mid = gaps.count / 2
        return gaps.count % 2 == 0 ? (gaps[mid - 1] + gaps[mid]) / 2 : gaps[mid]
    }

    /// Brings `Person.lastInteractionAt` in line with the interactions actually stored: the backfill for
    /// existing data, and the catch-up after CloudKit imports (which bypass `InteractionDenormalizer`).
    /// Returns how many people changed; the caller saves. Call inside `ctx.perform`.
    @discardableResult
    static func reconcileLastInteraction(in ctx: NSManagedObjectContext) -> Int {
        let latestReq = NSFetchRequest<NSDictionary>(entityName: "Interaction")
        latestReq.resultType = .dictionaryResultType
        latestReq.predicate = contactInteractionPredicate
        let maxDate = NSExpressionDescription()
        maxDate.name = "latest"
        maxDate.expression = NSExpression(forFunction: "max:", arguments: [NSExpression(forKeyPath: "date")])
        maxDate.expressionResultType = .dateAttributeType
        latestReq.propertiesToFetch = ["person", maxDate]
        latestReq.propertiesToGroupBy = ["person"]
        var latest: [NSManagedObjectID: Date] = [:]
        for row in (try? ctx.fetch(latestReq)) ?? [] {
            if let oid = row["person"] as? NSManagedObjectID, let d = row["latest"] as? Date { latest[oid] = d }
        }

        let peopleReq = NSFetchRequest<NSDictionary>(entityName: "Person")
        peopleReq.resultType = .dictionaryResultType
        peopleReq.propertiesToFetch = [objectIDExpression, "lastInteractionAt"]
        var changed = 0
        for row in (try? ctx.fetch(peopleReq)) ?? [] {
            guard let oid = row["oid"] as? NSManagedObjectID else { continue }
            let stored = row["lastInteractionAt"] as? Date
            let truth = latest[oid]
            guard !sameInstant(stored, truth), let p = try? ctx.existingObject(with: oid) as? Person else { continue }
            p.lastInteractionAt = truth
            changed += 1
        }
        return changed
    }

    static func sameInstant(_ a: Date?, _ b: Date?) -> Bool {
        switch (a, b) {
        case (nil, nil): return true
        case let (a?, b?): return abs(a.timeIntervalSince(b)) < 0.001
        default: return false
        }
    }

    static let contactInteractionPredicate = NSPredicate(
        format: "person != nil AND date != nil AND NOT (kind IN %@)", [InteractionKind.note.rawValue, InteractionKind.lifeEvent.rawValue])

    static var objectIDExpression: NSExpressionDescription {
        let d = NSExpressionDescription()
        d.name = "oid"
        d.expression = NSExpression.expressionForEvaluatedObject()
        d.expressionResultType = .objectIDAttributeType
        return d
    }
}

/// `ConnectorSource` lives with the importer (not in every target that compiles Persistence).
enum ConnectorSourceName {
    static let estimate = "estimate"
}

// MARK: - Keeping Person.lastInteractionAt current

/// Recomputes `Person.lastInteractionAt` for every person whose interactions change in a save, inside that
/// save (context-level will-save). CloudKit's own import contexts are skipped; `PersonStatsStore` reconciles
/// those after the import lands.
enum InteractionDenormalizer {
    static func apply(in ctx: NSManagedObjectContext) {
        var people: [NSManagedObjectID: Person] = [:]
        func add(_ value: Any?) {
            if let p = value as? Person { people[p.objectID] = p }
            else if let id = value as? NSManagedObjectID, let p = try? ctx.existingObject(with: id) as? Person { people[id] = p }
        }
        for o in ctx.insertedObjects { if let i = o as? Interaction { add(i.person) } }
        for o in ctx.updatedObjects {
            guard let i = o as? Interaction else { continue }
            let changed = i.changedValues()
            guard changed["date"] != nil || changed["kind"] != nil || changed["person"] != nil else { continue }
            add(i.person)
            if changed["person"] != nil { add(i.committedValues(forKeys: ["person"])["person"]) }
        }
        for o in ctx.deletedObjects {
            guard let i = o as? Interaction, !i.objectID.isTemporaryID else { continue }
            add(i.committedValues(forKeys: ["person"])["person"])
            add(i.person)
        }
        for p in people.values where !p.isDeleted {
            let latest = (p.interactions as? Set<Interaction> ?? [])
                .filter { !$0.isDeleted && $0.interactionKind != .note && $0.interactionKind != .lifeEvent }
                .compactMap(\.date).max()
            if !PersonStatsIndex.sameInstant(p.lastInteractionAt, latest) { p.lastInteractionAt = latest }
        }
    }
}

// MARK: - Change generation

/// A counter that moves whenever data that derived work depends on changes: a local save that touched
/// more than view-tracking fields, or a transaction from another process/device (CloudKit import, an
/// extension). Derived jobs (widgets, smart groups, Spotlight, notifications, stats) `claim` a generation and
/// skip their work when nothing changed since their last run.
final class DataGeneration: @unchecked Sendable {
    static let shared = DataGeneration()
    /// Posted on the main queue (coalesced) after the generation moves.
    static let didChange = Notification.Name("ContaxDataGenerationDidChange")
    /// Authors of our own local contexts; their saves are counted in will-save instead.
    static let localAuthors: Set<String> = ["app", "background", "derived"]
    /// Updates to only these keys don't count as a change (opening a person, our own denormalized field).
    static let ignoredKeys: Set<String> = ["lastViewedAt", "lastInteractionAt"]

    private let lock = NSLock()
    private var value: UInt64 = 1
    private var claimed: [String: (UInt64, Int)] = [:]
    private var postPending = false

    var current: UInt64 { lock.withLock { value } }

    func bump() {
        let shouldPost: Bool = lock.withLock {
            value &+= 1
            defer { postPending = true }
            return !postPending
        }
        guard shouldPost else { return }
        DispatchQueue.main.async {
            self.lock.withLock { self.postPending = false }
            NotificationCenter.default.post(name: Self.didChange, object: self)
        }
    }

    /// True when `job` hasn't run for the current generation (and, with `perDay`, today); records the claim.
    /// Callers that fail can `release(job)` to run again next time.
    func claim(_ job: String, perDay: Bool = true, now: Date = .now) -> Bool {
        let day = perDay ? (Calendar.current.ordinality(of: .day, in: .era, for: now) ?? 0) : 0
        return lock.withLock {
            if let c = claimed[job], c.0 == value, c.1 == day { return false }
            claimed[job] = (value, day)
            return true
        }
    }

    func release(_ job: String) { _ = lock.withLock { claimed.removeValue(forKey: job) } }

    /// Whether a pending save in `ctx` changes anything derived work depends on.
    static func isRelevant(_ ctx: NSManagedObjectContext) -> Bool {
        if !ctx.insertedObjects.isEmpty || !ctx.deletedObjects.isEmpty { return true }
        return ctx.updatedObjects.contains { o in
            !Set(o.changedValues().keys).isSubset(of: ignoredKeys)
        }
    }
}

/// Wires `InteractionDenormalizer` and `DataGeneration` to one container. Installed by `PersistenceController`.
final class DataChangeMonitor: @unchecked Sendable {
    private var tokens: [NSObjectProtocol] = []
    private weak var coordinator: NSPersistentStoreCoordinator?
    private let historyContext: NSManagedObjectContext
    private var lastToken: NSPersistentHistoryToken?
    private let entityNames: Set<String>
    private let generation: DataGeneration

    init(container: NSPersistentContainer, generation: DataGeneration = .shared) {
        coordinator = container.persistentStoreCoordinator
        self.generation = generation
        entityNames = Set(container.managedObjectModel.entitiesByName.keys)
        historyContext = container.newBackgroundContext()
        historyContext.name = "historyWatcher"
        lastToken = container.persistentStoreCoordinator.currentPersistentHistoryToken(fromStores: nil)
        let nc = NotificationCenter.default
        tokens.append(nc.addObserver(forName: .NSManagedObjectContextWillSave, object: nil, queue: nil) { [weak self] note in
            guard let self, let ctx = note.object as? NSManagedObjectContext, self.owns(ctx) else { return }
            // Delivered synchronously on the saving context's queue.
            if Self.isCloudKitContext(ctx) { return }
            InteractionDenormalizer.apply(in: ctx)
            if DataGeneration.isRelevant(ctx) { self.generation.bump() }
        })
        tokens.append(nc.addObserver(forName: .NSPersistentStoreRemoteChange, object: container.persistentStoreCoordinator, queue: nil) { [weak self] _ in
            self?.scanHistory()
        })
    }

    deinit { tokens.forEach(NotificationCenter.default.removeObserver) }

    private func owns(_ ctx: NSManagedObjectContext) -> Bool {
        guard let coordinator else { return false }
        var c: NSPersistentStoreCoordinator? = ctx.persistentStoreCoordinator
        if c == nil { c = ctx.parent?.persistentStoreCoordinator }
        return c === coordinator
    }

    static func isCloudKitContext(_ ctx: NSManagedObjectContext) -> Bool {
        (ctx.transactionAuthor ?? "").hasPrefix("NSCloudKitMirroringDelegate") || (ctx.name ?? "").hasPrefix("NSCloudKitMirroringDelegate")
    }

    /// Bumps the generation when the store changed under us: transactions from other authors (CloudKit
    /// imports, extensions) that touched our entities. Our own local saves were already counted.
    private func scanHistory() {
        historyContext.perform { [self] in
            let req = NSPersistentHistoryChangeRequest.fetchHistory(after: lastToken)
            req.resultType = .transactionsAndChanges
            guard let result = try? historyContext.execute(req) as? NSPersistentHistoryResult,
                  let transactions = result.result as? [NSPersistentHistoryTransaction] else {
                generation.bump()
                return
            }
            var relevant = false
            for t in transactions {
                lastToken = t.token
                if Self.localAuthors(t.author) { continue }
                if (t.changes ?? []).contains(where: { entityNames.contains($0.changedObjectID.entity.name ?? "") }) { relevant = true }
            }
            if relevant { generation.bump() }
        }
    }

    private static func localAuthors(_ author: String?) -> Bool {
        guard let author else { return false }
        return DataGeneration.localAuthors.contains(author)
    }
}
