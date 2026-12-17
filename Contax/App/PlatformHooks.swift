import CoreData
import Foundation

/// iOS implementations of the platform-specific hooks the shared core calls.
/// (The macOS app provides its own `PlatformHooks` in ContaxMac/.)
@MainActor
enum PlatformHooks {
    static func applyPendingActions(in ctx: NSManagedObjectContext) {
        ExtensionBridge.applyPendingActions(in: ctx)
    }

    /// Extra work after data changes: shared cards, caller ID, Reminders, iCloud Drive backup, meeting brief.
    ///
    /// `SyncCoordinator.scheduleDerivedRefresh` runs this ~1.5 s after *every* save. Each step that only
    /// depends on Contax data is skipped unless `DataGeneration` moved since its last run (rebuilding the
    /// call directory and reloading the extension for 2,000+ people after opening a person was the worst).
    static func derivedRefresh(in ctx: NSManagedObjectContext) {
        let interval = Perf.begin("Derived.platform")
        defer { Perf.end(interval) }
        let gen = DataGeneration.shared
        if gen.claim("sharedCollections") { SharingService.refreshOwnedCollections(in: ctx) }
        if gen.claim("callDirectory") { ExtensionBridge.refreshCallDirectory(in: ctx) }
        // Reminders also changes outside Contax: run on data changes, or at most every 2 minutes otherwise.
        if gen.claim("reminders") || Date.now.timeIntervalSince(lastRemindersSync) > 120 {
            lastRemindersSync = .now
            RemindersBridge.sync(in: ctx)
        }
        ICloudBackup.runIfDue(in: ctx)
        CalendarService.shared.runSignals(in: ctx)
        if gen.claim("myCard") { MyCardSync.refreshIfEnabled(in: ctx) }
    }

    private static var lastRemindersSync = Date.distantPast

    /// New people appeared in Apple Contacts (NameDrop, AirDrop…): ask how you met.
    static func newContactsDetected(_ ids: [UUID]) {
        JustMet.record(newlyDetected: ids)
    }

    static func conferenceStarted(eventName: String, startedAt: Date, peopleAdded: Int) {
        LiveActivityController.startConference(eventName: eventName, startedAt: startedAt, peopleAdded: peopleAdded)
    }

    static func conferenceUpdated(peopleAdded: Int, lastAdded: String, initials: String) {
        LiveActivityController.updateConference(peopleAdded: peopleAdded, lastAdded: lastAdded, initials: initials)
    }

    static func conferenceEnded() {
        LiveActivityController.endConference()
    }
}
