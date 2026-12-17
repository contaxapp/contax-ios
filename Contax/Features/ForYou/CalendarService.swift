import CoreData
import EventKit
import Foundation

/// EventKit wrapper: upcoming meetings with known contacts ("heads-up before a meeting")
/// and bulk import of event attendees.
@MainActor
final class CalendarService {
    static let shared = CalendarService()

    let store = EKEventStore()

    var status: EKAuthorizationStatus { EKEventStore.authorizationStatus(for: .event) }

    var hasAccess: Bool { status == .fullAccess }

    func requestAccess() async -> Bool {
        let granted = (try? await store.requestFullAccessToEvents()) ?? false
        if granted { Preferences.shared.calendarEnabled = true }
        return granted
    }

    struct Attendee: Identifiable, Hashable {
        let id: String
        let name: String
        let email: String?
        var givenName: String { name.split(separator: " ").first.map(String.init) ?? name }
        var familyName: String { name.split(separator: " ").dropFirst().joined(separator: " ") }
    }

    struct Meeting: Identifiable {
        var id: String { event.eventIdentifier ?? UUID().uuidString }
        let event: EKEvent
        let attendees: [Attendee]
        let people: [Person]
    }

    func events(from start: Date, to end: Date, includingAllDay: Bool = false) -> [EKEvent] {
        guard hasAccess else { return [] }
        let predicate = store.predicateForEvents(withStart: start, end: end, calendars: nil)
        return store.events(matching: predicate).filter { includingAllDay || !$0.isAllDay }.sorted { $0.startDate < $1.startDate }
    }

    /// Events from the past 14 days to the next 7 that have other attendees.
    func importableEvents() -> [EKEvent] {
        let cal = Calendar.current
        let start = cal.date(byAdding: .day, value: -14, to: .now)!
        let end = cal.date(byAdding: .day, value: 7, to: .now)!
        return events(from: start, to: end).filter { !attendees(of: $0).isEmpty }.reversed()
    }

    func attendees(of event: EKEvent) -> [Attendee] {
        (event.attendees ?? []).compactMap { p in
            guard !p.isCurrentUser, p.participantType != .room, p.participantType != .resource else { return nil }
            let email = Self.email(of: p)
            let name = (p.name?.isEmpty == false ? p.name! : email?.components(separatedBy: "@").first?.capitalized) ?? ""
            guard !name.isEmpty || email != nil else { return nil }
            return Attendee(id: email ?? name, name: name, email: email)
        }
    }

    static func email(of participant: EKParticipant) -> String? {
        let s = participant.url.absoluteString
        guard s.lowercased().hasPrefix("mailto:") else { return nil }
        let e = String(s.dropFirst(7)).removingPercentEncoding ?? String(s.dropFirst(7))
        return e.contains("@") ? e.lowercased() : nil
    }

    /// Finds the Contax person for an attendee by email, then by unique full name.
    func match(_ attendee: Attendee, in people: [Person]) -> Person? {
        if let email = attendee.email,
           let p = people.first(where: { $0.emailList.contains { $0.value?.lowercased() == email } }) {
            return p
        }
        let key = ContactMatcher.nameKey(attendee.givenName, attendee.familyName)
        guard key.contains(" ") else { return nil }
        let named = people.filter { ContactMatcher.nameKey($0.givenName ?? "", $0.familyName ?? "") == key }
        return named.count == 1 ? named[0] : nil
    }

    /// Meetings in the next `hours` that include at least one known person.
    func upcomingMeetings(with people: [Person], hours: Int = 36) -> [Meeting] {
        guard Preferences.shared.calendarEnabled, hasAccess else { return [] }
        let end = Calendar.current.date(byAdding: .hour, value: hours, to: .now)!
        return events(from: .now.addingTimeInterval(-15 * 60), to: end).compactMap { e in
            let a = attendees(of: e)
            let known = a.compactMap { match($0, in: people) }
            guard !known.isEmpty else { return nil }
            return Meeting(event: e, attendees: a, people: known)
        }
    }
}
