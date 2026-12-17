import AppIntents
import CoreData
import Foundation

/// Focus filter: e.g. a Work Focus that only nudges you about your Network circle, or a Personal
/// Focus that pauses reconnect nudges entirely. Read via `FocusFilterState`.
struct ContaxFocusFilter: SetFocusFilterIntent {
    static var title: LocalizedStringResource = "Set Contax Focus"
    static var description: IntentDescription? = IntentDescription("Choose which circles Contax nudges you about while this Focus is on.")

    @Parameter(title: "Circles to show")
    var circles: [FocusCircleEntity]?

    @Parameter(title: "Pause reconnect nudges", default: false)
    var pauseNudges: Bool

    var displayRepresentation: DisplayRepresentation {
        let names = (circles ?? []).map(\.name)
        let subtitle: String
        if pauseNudges { subtitle = "Nudges paused" }
        else if names.isEmpty { subtitle = "All circles" }
        else { subtitle = ListFormatter.localizedString(byJoining: names) }
        return DisplayRepresentation(title: "Contax", subtitle: "\(subtitle)")
    }

    func perform() async throws -> some IntentResult {
        let names = (circles ?? []).map(\.name)
        FocusFilterState.store(circleNames: names.isEmpty ? nil : names, pauseNudges: pauseNudges)
        await MainActor.run { NotificationScheduler.shared.reschedule(force: true) }
        return .result()
    }
}

/// An access-level circle (Core, Circle, Network, Orbit) for the Focus filter picker.
struct FocusCircleEntity: AppEntity, Identifiable {
    static var typeDisplayRepresentation: TypeDisplayRepresentation = "Circle"
    static var defaultQuery = FocusCircleQuery()

    var id: UUID
    var name: String
    var symbol: String

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)", image: .init(systemName: symbol))
    }
}

struct FocusCircleQuery: EntityQuery {
    @MainActor
    func entities(for identifiers: [UUID]) async throws -> [FocusCircleEntity] {
        try await suggestedEntities().filter { identifiers.contains($0.id) }
    }

    @MainActor
    func suggestedEntities() async throws -> [FocusCircleEntity] {
        DataStore.groups(in: PersistenceController.shared.viewContext, kind: .accessLevel).compactMap { g in
            guard let id = g.id else { return nil }
            return FocusCircleEntity(id: id, name: g.displayName, symbol: g.symbol)
        }
    }
}

