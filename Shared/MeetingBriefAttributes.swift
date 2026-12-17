#if canImport(ActivityKit) && os(iOS)
import ActivityKit
import Foundation

/// Live Activity shown shortly before a meeting with someone you know: who they are, how you
/// met, when you last talked and one opener — the "heads-up before a meeting" from the roadmap.
public struct MeetingBriefAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable {
        /// "upcoming" until the meeting starts, then "now".
        public var phase: String
        public init(phase: String = "upcoming") { self.phase = phase }
    }

    public var eventID: String
    public var meetingTitle: String
    public var startsAt: Date
    public var personID: UUID
    public var personName: String
    public var initials: String
    public var subtitle: String
    public var howMet: String
    public var lastTalked: String
    public var opener: String
    public var othersCount: Int

    public init(eventID: String, meetingTitle: String, startsAt: Date, personID: UUID, personName: String, initials: String,
                subtitle: String, howMet: String, lastTalked: String, opener: String, othersCount: Int) {
        self.eventID = eventID; self.meetingTitle = meetingTitle; self.startsAt = startsAt; self.personID = personID
        self.personName = personName; self.initials = initials; self.subtitle = subtitle; self.howMet = howMet
        self.lastTalked = lastTalked; self.opener = opener; self.othersCount = othersCount
    }
}
#endif
