import CoreData
import EventKit
import Foundation

/// Logs meetings you actually attended as touchpoints, in near real time (`EKEventStoreChanged`).
/// Skips declined events, rooms/resources and events that haven't ended; marks video calls.
@MainActor
final class CalendarConnector {
    static let shared = CalendarConnector()

    private var observer: NSObjectProtocol?
    private var pending: Task<Void, Never>?

    var isEnabled: Bool { CalendarService.autoLogMeetings && Preferences.shared.calendarEnabled && CalendarService.shared.hasAccess }

    func start() {
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: CalendarService.shared.store, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.schedule(after: 3) }
        }
    }

    func schedule(after seconds: Double) {
        pending?.cancel()
        pending = Task {
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            await importNow()
        }
    }

    /// Imports attended meetings since the last run (first run: 90 days). Returns how many were logged.
    @discardableResult
    func importNow() async -> Int {
        guard isEnabled else { return 0 }
        let store = ConnectorStateStore.shared
        let iso = ISO8601DateFormatter()
        let since = store.state(.calendar).cursors["through"].flatMap(iso.date(from:))
            ?? Calendar.current.date(byAdding: .day, value: -90, to: .now)!
        let now = Date.now
        // Re-scan a day of overlap so events edited after they ended are still caught (dedupe makes it safe).
        let start = since.addingTimeInterval(-86_400)
        let events = CalendarService.shared.events(from: start, to: now)
        let touchpoints = events.flatMap { Self.touchpoints(for: $0, now: now) }
        let result = await InteractionImporter.ingest(touchpoints)
        store.update(.calendar) {
            $0.enabled = true
            $0.cursors["through"] = iso.string(from: now)
            $0.lastSync = now
            $0.lastError = nil
        }
        return result.created
    }

    static func touchpoints(for event: EKEvent, now: Date = .now) -> [ImportedTouchpoint] {
        guard (event.endDate ?? event.startDate) <= now, attended(event) else { return [] }
        let others = CalendarService.shared.attendees(of: event)
        guard !others.isEmpty else { return [] }
        let video = isVideoCall(texts: [event.location, event.notes, event.url?.absoluteString])
        let base = event.calendarItemExternalIdentifier ?? event.eventIdentifier ?? UUID().uuidString
        let id = "\(base)@\(Int(event.startDate.timeIntervalSince1970))"
        return others.map { a in
            ImportedTouchpoint(handles: a.email.map { [$0] } ?? [], names: [a.name], date: event.startDate,
                               channel: video ? .video : .meeting, direction: .both, source: .calendar,
                               externalID: "\(id)#\(a.id)", title: event.title ?? "",
                               durationSeconds: Int((event.endDate ?? event.startDate).timeIntervalSince(event.startDate)))
        }
    }

    /// You organised it, or accepted it (tentative counts; declined and unanswered don't).
    static func attended(_ event: EKEvent) -> Bool {
        if event.organizer?.isCurrentUser == true { return true }
        guard let me = event.attendees?.first(where: \.isCurrentUser) else {
            // No attendee entry for you: your own event with guests.
            return event.organizer == nil || event.organizer?.isCurrentUser == true
        }
        switch me.participantStatus {
        case .accepted, .tentative, .delegated, .completed, .inProcess: return true
        default: return false
        }
    }

    nonisolated static let videoHosts = ["zoom.us", "zoom.com", "meet.google.com", "teams.microsoft.com", "teams.live.com", "facetime.apple.com",
                             "webex.com", "whereby.com", "around.co", "chime.aws", "gotomeeting.com", "meet.jit.si", "discord.gg", "skype.com", "slack.com/huddle"]

    nonisolated static func isVideoCall(texts: [String?]) -> Bool {
        let blob = texts.compactMap { $0?.lowercased() }.joined(separator: " ")
        return videoHosts.contains { blob.contains($0) }
    }
}
