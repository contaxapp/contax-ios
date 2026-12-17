import ActivityKit
import AppIntents
import Foundation

/// Ends Conference Mode from the Lock Screen / Dynamic Island. Compiled into both the app and the
/// widget extension; the data change is queued for the app (PendingActionQueue).
struct EndConferenceIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "End Conference Mode"
    static var description = IntentDescription("Stops tagging new people with the current event.")
    static var isDiscoverable: Bool = false

    init() {}

    func perform() async throws -> some IntentResult {
        PendingActionQueue.enqueue(PendingAction(kind: .endConference))
        for activity in Activity<ConferenceActivityAttributes>.activities {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
        return .result()
    }
}

/// Dismisses the pre-meeting brief.
struct DismissMeetingBriefIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "Dismiss Meeting Brief"
    static var isDiscoverable: Bool = false

    init() {}

    func perform() async throws -> some IntentResult {
        for activity in Activity<MeetingBriefAttributes>.activities {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
        return .result()
    }
}
