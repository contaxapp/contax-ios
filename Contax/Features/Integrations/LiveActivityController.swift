import CoreData
import Foundation
#if canImport(ActivityKit) && os(iOS)
import ActivityKit
#endif

/// Starts, updates and ends Contax's Live Activities:
/// - Conference Mode (event, people met so far, last person added, Add/Scan/End buttons)
/// - Meeting brief (shown within an hour of a calendar meeting with someone you know)
@MainActor
enum LiveActivityController {
    static var meetingBriefsEnabled: Bool {
        get { UserDefaults.standard.object(forKey: "meetingBriefsEnabled") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "meetingBriefsEnabled") }
    }

    #if canImport(ActivityKit) && os(iOS)
    static var areActivitiesEnabled: Bool { ActivityAuthorizationInfo().areActivitiesEnabled }

    // MARK: Conference Mode

    static func startConference(eventName: String, startedAt: Date, peopleAdded: Int = 0) {
        guard areActivitiesEnabled else { return }
        Task { @MainActor in
            for a in Activity<ConferenceActivityAttributes>.activities { await a.end(nil, dismissalPolicy: .immediate) }
            let attributes = ConferenceActivityAttributes(eventName: eventName, startedAt: startedAt)
            let state = ConferenceActivityAttributes.ContentState(peopleAdded: peopleAdded)
            do {
                _ = try Activity.request(attributes: attributes,
                                         content: .init(state: state, staleDate: Date.now.addingTimeInterval(12 * 3600)),
                                         pushType: nil)
            } catch {
                log.debug("Conference Live Activity failed: \(error.localizedDescription)")
            }
        }
    }

    static func updateConference(peopleAdded: Int, lastAdded: String, initials: String) {
        let state = ConferenceActivityAttributes.ContentState(peopleAdded: peopleAdded, lastAddedName: lastAdded, lastAddedInitials: initials)
        Task { @MainActor in
            for a in Activity<ConferenceActivityAttributes>.activities {
                await a.update(.init(state: state, staleDate: Date.now.addingTimeInterval(12 * 3600)),
                               alertConfiguration: nil)
            }
        }
    }

    static func endConference() {
        Task { @MainActor in
            for a in Activity<ConferenceActivityAttributes>.activities { await a.end(nil, dismissalPolicy: .immediate) }
        }
    }

    // MARK: Meeting brief

    static func startMeetingBrief(eventID: String, title: String, startsAt: Date, person: Person, othersCount: Int, opener: String, brief: String? = nil) {
        guard areActivitiesEnabled, meetingBriefsEnabled else { return }
        if Activity<MeetingBriefAttributes>.activities.contains(where: { $0.attributes.eventID == eventID }) { return }
        let how: String = {
            if let brief, !brief.isEmpty { return brief }
            if let e = person.metEvent, !e.isEmpty { return "Met at \(e)" }
            if let a = person.metAt, !a.isEmpty { return "Met at \(a)" }
            if let level = person.accessLevel { return "In your \(level.displayName) circle" }
            return person.addedDescription
        }()
        let last: String = person.lastTouch == .distantPast || (person.lastContactedAt == nil && person.interactionList.isEmpty)
            ? "No conversations logged yet"
            : "Last talked \(person.lastTouch.formatted(.relative(presentation: .named)))"
        let attributes = MeetingBriefAttributes(
            eventID: eventID, meetingTitle: title, startsAt: startsAt, personID: person.uuid,
            personName: person.displayName, initials: person.initials, subtitle: person.subtitle,
            howMet: how, lastTalked: last, opener: opener, othersCount: othersCount)
        let state = MeetingBriefAttributes.ContentState(phase: startsAt <= .now ? "now" : "upcoming")
        do {
            _ = try Activity.request(attributes: attributes,
                                     content: .init(state: state, staleDate: startsAt.addingTimeInterval(20 * 60)),
                                     pushType: nil)
        } catch {
            log.debug("Meeting brief failed: \(error.localizedDescription)")
        }
    }

    static func endMeetingBrief(eventID: String? = nil) {
        Task { @MainActor in
            for a in Activity<MeetingBriefAttributes>.activities where eventID == nil || a.attributes.eventID == eventID {
                await a.end(nil, dismissalPolicy: .immediate)
            }
        }
    }

    /// Call when the app becomes active / after calendar changes. Starts a brief for the next
    /// meeting (within 60 min) that includes someone you know, and ends briefs for past meetings.
    static func refreshMeetingBrief(in ctx: NSManagedObjectContext) {
        Task { @MainActor in
            // End briefs whose meeting started more than 15 minutes ago.
            for a in Activity<MeetingBriefAttributes>.activities where a.attributes.startsAt < Date.now.addingTimeInterval(-15 * 60) {
                await a.end(nil, dismissalPolicy: .immediate)
            }
            for a in Activity<MeetingBriefAttributes>.activities where a.attributes.startsAt <= .now && a.content.state.phase != "now" {
                await a.update(.init(state: .init(phase: "now"), staleDate: a.attributes.startsAt.addingTimeInterval(20 * 60)))
            }
            guard meetingBriefsEnabled, areActivitiesEnabled else { return }
            let meetings = CalendarService.shared.upcomingMeetings(with: DataStore.allPeople(in: ctx), hours: 1)
            guard let next = meetings
                .filter({ ($0.event.startDate ?? .distantPast) > Date.now.addingTimeInterval(-5 * 60)
                    && ($0.event.startDate ?? .distantFuture) < Date.now.addingTimeInterval(60 * 60) })
                .sorted(by: { ($0.event.startDate ?? .now) < ($1.event.startDate ?? .now) })
                .first,
                let person = next.people.first,
                let start = next.event.startDate else { return }
            let id = next.event.eventIdentifier ?? "\(next.event.title ?? "")-\(start.timeIntervalSince1970)"
            let opener = await ConversationStarters.starters(for: person, count: 1).first ?? ""
            // First sentence of the relationship brief keeps the Live Activity glanceable.
            let briefText = await RelationshipBrief.brief(for: person).value
            let firstSentence = briefText.isEmpty ? "" : (briefText.split(separator: ".", maxSplits: 1).first.map { String($0) + "." } ?? "")
            startMeetingBrief(eventID: id, title: next.event.title ?? "Meeting", startsAt: start, person: person,
                              othersCount: max(0, next.people.count - 1), opener: opener,
                              brief: !firstSentence.isEmpty && firstSentence.count <= 110 ? firstSentence : nil)
        }
    }
    #else
    static var areActivitiesEnabled: Bool { false }
    static func startConference(eventName: String, startedAt: Date, peopleAdded: Int = 0) {}
    static func updateConference(peopleAdded: Int, lastAdded: String, initials: String) {}
    static func endConference() {}
    static func endMeetingBrief(eventID: String? = nil) {}
    static func refreshMeetingBrief(in ctx: NSManagedObjectContext) {}
    #endif
}
