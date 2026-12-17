import CallKit
import Foundation

/// Runs enabled connectors: on app activation (at most every 15 minutes) and from background refresh
/// with a time budget. Each connector's failure is recorded on its own state; one failing never blocks others.
@MainActor
final class ConnectorScheduler {
    static let shared = ConnectorScheduler()

    private(set) var isRunning = false
    private var task: Task<Void, Never>?
    private let minInterval: TimeInterval = 15 * 60

    func start() {
        CalendarConnector.shared.start()
        CallTracker.shared.start()
    }

    func runIfDue() {
        let last = UserDefaults.standard.object(forKey: "connectorsRunAt") as? Date ?? .distantPast
        guard Date.now.timeIntervalSince(last) > minInterval else { return }
        run()
    }

    func run(budget: TimeInterval = 120) {
        guard !isRunning else { return }
        isRunning = true
        UserDefaults.standard.set(Date.now, forKey: "connectorsRunAt")
        task = Task {
            await runAll(budget: budget)
            isRunning = false
        }
    }

    func cancel() { task?.cancel() }

    /// Runs every enabled source within `budget` seconds. Returns touchpoints imported.
    @discardableResult
    func runAll(budget: TimeInterval) async -> Int {
        guard !ContaxSafety.blockExternalWrites else { return 0 }
        let deadline = Date.now.addingTimeInterval(budget)
        var imported = 0
        imported += await CalendarConnector.shared.importNow()
        // One-time two-year look back whenever calendar access exists (independent of the auto-log toggle).
        await HistoryBackfill.shared.runCalendarIfNeeded()
        let store = ConnectorStateStore.shared
        let jobs: [(ConnectorSource, () async throws -> [ImportedTouchpoint])] = [
            (.outlook, { try await OutlookConnector.sync() }),
            (.gmail, { try await GmailConnector.sync() }),
            (.imap, { try await IMAPConnector.sync() }),
        ]
        for (source, job) in jobs where store.state(source).enabled {
            guard Date.now < deadline, !Task.isCancelled else { break }
            do {
                let tps = try await job()
                let r = await InteractionImporter.ingest(tps)
                imported += r.total
                store.update(source) { $0.lastSync = .now; $0.lastError = nil }
            } catch is CancellationError {
                break
            } catch {
                store.update(source) { $0.lastError = error.localizedDescription }
            }
        }
        return imported
    }
}

/// Measures calls started from Contax: when the call ends, the logged call interaction gets its duration.
/// (iOS only reports call lifecycle for calls while Contax is running; it never exposes numbers or history.)
@MainActor
final class CallTracker: NSObject, CXCallObserverDelegate {
    static let shared = CallTracker()

    private let observer = CXCallObserver()
    private var pendingPersonID: UUID?
    private var pendingAt: Date?
    private var connectedAt: [UUID: Date] = [:]

    func start() { observer.setDelegate(self, queue: .main) }

    /// Called by Communicator right before opening `tel://`.
    func expectCall(to person: Person) {
        pendingPersonID = person.id
        pendingAt = .now
    }

    nonisolated func callObserver(_ callObserver: CXCallObserver, callChanged call: CXCall) {
        let uuid = call.uuid
        let outgoing = call.isOutgoing
        let connected = call.hasConnected
        let ended = call.hasEnded
        MainActor.assumeIsolated {
            guard outgoing, let pendingAt, Date.now.timeIntervalSince(pendingAt) < 15 * 60 else { return }
            if connected, connectedAt[uuid] == nil { connectedAt[uuid] = .now }
            guard ended else { return }
            defer { self.pendingPersonID = nil; self.pendingAt = nil; connectedAt[uuid] = nil }
            guard let start = connectedAt[uuid], let id = pendingPersonID,
                  let person = DataStore.person(id: id, in: PersistenceController.shared.viewContext),
                  let interaction = person.interactionList.first(where: { $0.interactionKind == .call && ($0.date ?? .distantPast) >= pendingAt.addingTimeInterval(-60) }) else { return }
            let seconds = Int(Date.now.timeIntervalSince(start))
            interaction.durationSeconds = Int32(seconds)
            interaction.summary = "Call · \(InteractionImporter.durationText(seconds))"
            person.managedObjectContext?.saveIfNeeded()
        }
    }
}
