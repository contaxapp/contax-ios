import AppIntents
import Foundation
import WidgetKit

// Compiled into the app AND the widget extension. Only Shared/ types are available here.
// Data changes go through PendingActionQueue; the app applies them next time it runs.

private func removeFromReconnect(_ id: UUID) {
    guard var snapshot = WidgetSnapshot.load() else { return }
    snapshot.reconnect.removeAll { $0.id == id }
    snapshot.save()
}

/// ✓ on a "Get back in touch" widget row.
struct MarkContactedIntent: AppIntent {
    static let title: LocalizedStringResource = "Mark as Contacted"
    static let description = IntentDescription("Records that you checked in with someone.")
    static let isDiscoverable = false

    @Parameter(title: "Person ID")
    var personID: String

    init() {}
    init(personID: UUID) { self.personID = personID.uuidString }

    func perform() async throws -> some IntentResult {
        guard let id = UUID(uuidString: personID) else { return .result() }
        PendingActionQueue.enqueue(PendingAction(kind: .markContacted, personID: id))
        removeFromReconnect(id)
        WidgetCenter.shared.reloadAllTimelines()
        return .result()
    }
}

/// Snooze button on a "Get back in touch" widget row.
struct SnoozePersonIntent: AppIntent {
    static let title: LocalizedStringResource = "Snooze Reminder"
    static let description = IntentDescription("Hides a reconnect suggestion for a while.")
    static let isDiscoverable = false

    @Parameter(title: "Person ID")
    var personID: String

    @Parameter(title: "Days", default: 14)
    var days: Int

    init() {}
    init(personID: UUID, days: Int = 14) { self.personID = personID.uuidString; self.days = days }

    func perform() async throws -> some IntentResult {
        guard let id = UUID(uuidString: personID) else { return .result() }
        PendingActionQueue.enqueue(PendingAction(kind: .snooze, personID: id, days: days))
        removeFromReconnect(id)
        WidgetCenter.shared.reloadAllTimelines()
        return .result()
    }
}

/// Opens a contax:// deep link in the app. Used by Control Center / Lock Screen / Action button controls.
struct OpenContaxLinkIntent: AppIntent {
    static let title: LocalizedStringResource = "Open in Contax"
    static let isDiscoverable = false
    static let openAppWhenRun = true

    @Parameter(title: "Link")
    var link: String

    init() {}
    init(_ url: URL) { link = url.absoluteString }

    func perform() async throws -> some IntentResult & OpensIntent {
        let url = URL(string: link) ?? DeepLink.forYou
        return .result(opensIntent: OpenURLIntent(url))
    }
}

/// Hooks the app installs at launch so shared intents can act directly when they run in the app process.
@MainActor
enum SharedIntentHooks {
    /// Toggles Conference Mode and returns a short status message.
    static var toggleConference: (() -> String)?
}

/// Control Center / Action button: start or stop Conference Mode.
struct ToggleConferenceModeIntent: AppIntent {
    static let title: LocalizedStringResource = "Toggle Conference Mode"
    static let description = IntentDescription("Starts or stops Conference Mode. Everyone you add while it's on is tagged with the event.")
    static let openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        // The app installs the hook in didFinishLaunching, which runs before an openAppWhenRun intent.
        if let toggle = SharedIntentHooks.toggleConference {
            return .result(dialog: IntentDialog(stringLiteral: toggle()))
        }
        return .result(dialog: "Open Contax to use Conference Mode.")
    }
}
