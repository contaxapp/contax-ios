import BackgroundTasks
import Foundation

/// Periodic background reconciliation with Apple Contacts. Besides keeping things in sync, this is
/// what makes "date added" accurate for people created in other apps: a new Apple Contacts record is
/// stamped when Contax first sees it, so seeing it within hours (not days) matters.
enum BackgroundRefresh {
    static let identifier = "app.contax.ios.refresh"

    static func register() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: nil) { task in
            guard let task = task as? BGAppRefreshTask else { return }
            handle(task)
        }
    }

    static func schedule() {
        let request = BGAppRefreshTaskRequest(identifier: identifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 3 * 3600)
        try? BGTaskScheduler.shared.submit(request)
    }

    private static func handle(_ task: BGAppRefreshTask) {
        schedule()
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: "hasOnboarded"), AppleContactsSync.hasAccess else {
            task.setTaskCompleted(success: true)
            return
        }
        let options = AppleContactsSync.Options(
            writeBack: defaults.object(forKey: "writeBackToContacts") as? Bool ?? true,
            includeNotes: defaults.bool(forKey: "syncNotesToContacts"),
            propagateDeletes: defaults.object(forKey: "propagateDeletes") as? Bool ?? true)
        let work = Task {
            let ok = (try? await AppleContactsSync.shared.sync(using: .shared, options: options)) != nil
            // Email / calendar connectors get a short budget so the whole task stays well under iOS's limit.
            await ConnectorScheduler.shared.runAll(budget: 20)
            await MainActor.run { WidgetRefresher.refresh(in: PersistenceController.shared.viewContext, force: true) }
            task.setTaskCompleted(success: ok)
        }
        task.expirationHandler = { work.cancel() }
    }
}
