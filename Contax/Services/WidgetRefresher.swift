import CoreData
import Foundation
import WidgetKit

enum WidgetRefresher {
    /// Rebuilds the widget snapshot on a background context. Without `force` (the derived-refresh path,
    /// which runs after every save) it's skipped when no data changed since the last build.
    @MainActor
    static func refresh(in ctx: NSManagedObjectContext, force: Bool = false) {
        let focus = "\(FocusFilterState.activeCircleNames ?? [])|\(FocusFilterState.pauseNudges)"
        guard force || DataGeneration.shared.claim("widgets|\(focus)") else { return }
        guard let coordinator = ctx.persistentStoreCoordinator else { return }
        let bg = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        bg.persistentStoreCoordinator = coordinator
        bg.name = "widgetRefresher"
        bg.perform {
            let interval = Perf.begin("Derived.widgets")
            let snapshot = makeSnapshot(in: bg)
            Perf.end(interval)
            snapshot.save()
            WidgetCenter.shared.reloadAllTimelines()
        }
    }

    /// Pure read; call on `ctx`'s queue.
    static func makeSnapshot(in ctx: NSManagedObjectContext) -> WidgetSnapshot {
        let req = Person.fetchRequest()
        req.predicate = DataStore.activePeoplePredicate
        // One batched fetch per relationship instead of a fault per person.
        req.relationshipKeyPathsForPrefetching = ["dates", "groups", "interactions", "relationships", "phones", "emails"]
        let people = (try? ctx.fetch(req)) ?? []
        let upcoming = people.flatMap { $0.upcomingDates(within: 30) }
            .sorted { $0.date < $1.date }
            .prefix(8)
            .map { item -> WidgetSnapshot.Item in
                let days = item.daysAway
                let when = days == 0 ? "Today" : days == 1 ? "Tomorrow" : "in \(days) days"
                let turning = item.turning.map { " · turns \($0)" } ?? ""
                return .init(id: item.person.uuid, name: item.person.displayName, initials: item.person.initials,
                             detail: "\(item.label) · \(when)\(turning)", date: item.date, symbol: item.symbol)
            }
        let reconnect = ReconnectEngine.suggestions(from: people, limit: 6).map { s in
            WidgetSnapshot.Item(id: s.person.uuid, name: s.person.displayName, initials: s.person.initials,
                                detail: s.reason, symbol: "arrow.triangle.2.circlepath")
        }
        return WidgetSnapshot(
            upcoming: Array(upcoming),
            reconnect: reconnect,
            peopleCount: people.count,
            groupCount: DataStore.groups(in: ctx).filter { $0.kind != .accessLevel }.count,
            incompleteCount: people.filter(\.isIncomplete).count)
    }
}
