#if canImport(ActivityKit) && os(iOS)
import ActivityKit
import Foundation

/// Live Activity shown on the Lock Screen and in the Dynamic Island while Conference Mode is on.
public struct ConferenceActivityAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable {
        public var peopleAdded: Int
        public var lastAddedName: String
        public var lastAddedInitials: String
        public init(peopleAdded: Int, lastAddedName: String = "", lastAddedInitials: String = "") {
            self.peopleAdded = peopleAdded; self.lastAddedName = lastAddedName; self.lastAddedInitials = lastAddedInitials
        }
    }

    public var eventName: String
    public var startedAt: Date

    public init(eventName: String, startedAt: Date) {
        self.eventName = eventName; self.startedAt = startedAt
    }
}
#endif
