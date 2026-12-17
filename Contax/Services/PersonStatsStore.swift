import CoreData
import Foundation
import Observation

/// Main-actor home of `PersonStatsIndex`: per-person contact stats for everyone, recomputed on a background
/// context when the data changes (debounced, skipped when nothing relevant changed).
///
/// ```swift
/// let stats = PersonStatsStore.shared
/// stats.start()                                    // once, after launch (ContaxApp does this)
/// stats[person]?.messagesInWindow                  // 90-day message count
/// stats[person]?.lastIncomingAt[.message]          // last message from them
/// stats[person]?.typicalGapDays                    // their usual rhythm
/// stats.index.mostContacted(limit: 8)              // ranked, value types
/// await stats.refreshNow()                         // force (e.g. pull to refresh)
/// ```
/// Views that read `index` (or the subscript) re-render once per refresh, never per save.
@MainActor
@Observable
final class PersonStatsStore {
    static let shared = PersonStatsStore()

    private(set) var index: PersonStatsIndex = .empty
    /// Increments after each completed refresh, for `.task(id:)` / `onChange`.
    private(set) var revision = 0

    @ObservationIgnored private var persistence: PersistenceController?
    @ObservationIgnored private var observer: NSObjectProtocol?
    @ObservationIgnored private var pending: Task<Void, Never>?
    @ObservationIgnored private var running = false
    @ObservationIgnored private var rerun = false
    @ObservationIgnored var debounce: Duration = .milliseconds(800)

    subscript(person: Person) -> PersonStats? { index[person.objectID] }
    subscript(id: NSManagedObjectID) -> PersonStats? { index[id] }

    func start(persistence: PersistenceController = .shared) {
        guard self.persistence == nil else { return }
        self.persistence = persistence
        observer = NotificationCenter.default.addObserver(forName: DataGeneration.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleRefresh() }
        }
        scheduleRefresh(after: .zero)
    }

    func scheduleRefresh(after delay: Duration? = nil) {
        pending?.cancel()
        let wait = delay ?? debounce
        pending = Task { [weak self] in
            if wait > .zero { try? await Task.sleep(for: wait) }
            guard !Task.isCancelled else { return }
            await self?.refreshNow()
        }
    }

    /// Recomputes now (coalesced: a call during a refresh runs once more afterwards).
    func refreshNow() async {
        guard let persistence else { return }
        if running { rerun = true; return }
        running = true
        defer { running = false }
        repeat {
            rerun = false
            let interval = Perf.begin("PersonStats.refresh")
            let result = await Self.computeAndReconcile(persistence: persistence)
            index = result
            revision += 1
            Perf.end(interval, "\(result.byObjectID.count) people")
        } while rerun
    }

    /// Background work: the index, plus fixing any stale `Person.lastInteractionAt` (first run = backfill of
    /// existing data; later runs catch interactions that arrived through CloudKit).
    nonisolated static func computeAndReconcile(persistence: PersistenceController) async -> PersonStatsIndex {
        let ctx = persistence.container.newBackgroundContext()
        ctx.name = "personStats"
        ctx.transactionAuthor = "derived"
        ctx.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
        return await ctx.perform {
            let index = PersonStatsIndex.compute(in: ctx)
            let fixed = PersonStatsIndex.reconcileLastInteraction(in: ctx)
            if fixed > 0 {
                Perf.logger.info("Reconciled lastInteractionAt for \(fixed) people")
                ctx.saveIfNeeded()
            }
            return index
        }
    }
}
