import CoreData
import Foundation

/// macOS implementations of the hooks the shared core calls.
@MainActor
enum PlatformHooks {
    static func applyPendingActions(in ctx: NSManagedObjectContext) {}
    static func derivedRefresh(in ctx: NSManagedObjectContext) {}
    static func conferenceStarted(eventName: String, startedAt: Date, peopleAdded: Int) {}
    static func conferenceUpdated(peopleAdded: Int, lastAdded: String, initials: String) {}
    static func conferenceEnded() {}
    static func newContactsDetected(_ ids: [UUID]) {}
}
