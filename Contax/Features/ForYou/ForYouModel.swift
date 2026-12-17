import CoreData
import Foundation
import Observation

/// For You's daily briefing. Everything is computed on a background context (`ForYouBuilder`) and published
/// here; refreshes follow `PersonStatsStore.shared.revision` and `DataGeneration` changes, debounced.
@MainActor
@Observable
final class ForYouModel {
    static let shared = ForYouModel()

    private(set) var briefing: ForYouBriefing = .empty
    private(set) var loaded = false
    /// One-line grounded briefs for Today's meetings, by item ID.
    private(set) var briefs: [String: String] = [:]

    @ObservationIgnored private var output = ForYouBuilder.Output()
    /// Today's calendar event that reads like a conference, for "At <event>? Turn on event mode".
    @ObservationIgnored private var todaysEvent: EventModeDetector.Event?
    @ObservationIgnored private var started = false
    @ObservationIgnored private var pending: Task<Void, Never>?
    @ObservationIgnored private var running = false
    @ObservationIgnored private var rerun = false
    @ObservationIgnored private var observer: NSObjectProtocol?
    @ObservationIgnored var debounce: Duration = .milliseconds(900)

    func start() {
        guard !started else { return }
        started = true
        observer = NotificationCenter.default.addObserver(forName: DataGeneration.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleRefresh() }
        }
        ForYouActions.shared.onChange = { [weak self] in self?.reassemble() }
        observeStats()
        scheduleRefresh(after: .zero)
    }

    private func observeStats() {
        withObservationTracking { _ = PersonStatsStore.shared.revision } onChange: { [weak self] in
            Task { @MainActor in
                self?.scheduleRefresh()
                self?.observeStats()
            }
        }
    }

    func scheduleRefresh(after delay: Duration? = nil) {
        pending?.cancel()
        let wait = delay ?? debounce
        pending = Task { [weak self] in
            if wait > .zero { try? await Task.sleep(for: wait) }
            guard !Task.isCancelled else { return }
            await self?.refreshNow()
        }
    }

    func refreshNow() async {
        if running { rerun = true; return }
        running = true
        defer { running = false }
        repeat {
            rerun = false
            todaysEvent = Self.todaysEvent()
            let inputs = ForYouBuilder.Inputs(stats: PersonStatsStore.shared.index, meetings: todaysMeetings(),
                                              doneLoopKeys: OpenLoops.doneKeys, now: .now)
            let container = PersistenceController.shared.container
            output = await Task.detached(priority: .userInitiated) {
                let ctx = container.newBackgroundContext()
                ctx.name = "forYou"
                return await ctx.perform { ForYouBuilder.build(in: ctx, inputs: inputs) }
            }.value
            reassemble()
            loaded = true
        } while rerun
        await loadBriefs()
        // Travel needs geocoding on the main actor; it's throttled and lands as a low-priority item.
        await TravelMode.shared.refresh(in: PersistenceController.shared.viewContext)
        reassemble()
    }

    /// Re-applies done/snooze without recomputing.
    func reassemble() {
        let hidden = ForYouActions.shared.hiddenKeys()
        let next = output.upcomingCelebrations.first { !hidden.contains($0.id) }.map { c in
            "\(c.firstName)'s \((c.occasion ?? "day").lowercased()) · \(c.date.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated)))"
        }
        var candidates = output.candidates
        if let trip = TravelMode.shared.trip { candidates[.travel] = [Self.travelItem(trip)] }
        if let event = todaysEvent, !ConferenceMode.shared.isActive {
            candidates[.meeting, default: []].append(.eventMode(event))
        }
        let firstUse = UserDefaults.standard.object(forKey: ForYouContext.firstSeenKey) as? Date
        if let year = YearInPeopleSeason.offeredYear(firstUse: firstUse) {
            candidates[.lookBack] = [.yearInPeople(year)]
        }
        briefing = ForYouEngine.assemble(candidates, hidden: hidden, nextUp: next)
    }

    /// "You're in Mumbai · 6 people you know are here", lowest priority, at most one.
    static func travelItem(_ trip: TravelMode.Trip, now: Date = .now) -> ForYouItem {
        let source: TravelDetector.Source
        let date: Date
        switch trip.source {
        case .here: source = .here; date = now
        case .calendar(let d): source = .calendar(d); date = d
        }
        let first = trip.people.first
        // "Not now" on "You're in Mumbai" holds for this stay; each calendar trip has its own key.
        let when = trip.source == .here ? "here" : String(Int(Calendar.current.startOfDay(for: date).timeIntervalSince1970))
        var item = ForYouItem(id: "travel:\(trip.city.folded):\(when)", kind: .travel,
                              personID: first?.objectID ?? NSManagedObjectID(), personUUID: first?.uuid ?? UUID(),
                              firstName: first?.firstName ?? "", name: trip.city,
                              title: TravelDetector.headline(city: trip.city, source: source, now: now),
                              reason: TravelDetector.detail(count: trip.people.count, source: source), date: date)
        item.symbol = trip.source == .here ? "location.fill" : "airplane.departure"
        item.city = trip.city
        return item
    }

    /// Today's events (all-day ones included, which is how conferences are usually saved), if one looks like a conference.
    private static func todaysEvent() -> EventModeDetector.Event? {
        let cal = CalendarService.shared
        guard Preferences.shared.calendarEnabled, cal.hasAccess else { return nil }
        let start = Calendar.current.startOfDay(for: .now)
        guard let end = Calendar.current.date(byAdding: .day, value: 1, to: start) else { return nil }
        let events = cal.events(from: start, to: end, includingAllDay: true).compactMap { e -> EventModeDetector.Event? in
            guard let s = e.startDate, let en = e.endDate else { return nil }
            return .init(id: e.eventIdentifier ?? "\(e.title ?? "")-\(s.timeIntervalSince1970)", title: e.title ?? "", start: s, end: en)
        }
        return EventModeDetector.pick(events)
    }

    private func todaysMeetings() -> [ForYouBuilder.Meeting] {
        let cal = CalendarService.shared
        guard Preferences.shared.calendarEnabled, cal.hasAccess else { return [] }
        let start = Calendar.current.startOfDay(for: .now)
        guard let end = Calendar.current.date(byAdding: .day, value: 1, to: start) else { return [] }
        return cal.events(from: start, to: end).compactMap { e in
            let attendees = cal.attendees(of: e)
            guard !attendees.isEmpty, let s = e.startDate, let en = e.endDate else { return nil }
            return ForYouBuilder.Meeting(id: e.eventIdentifier ?? "\(e.title ?? "")-\(s.timeIntervalSince1970)", title: e.title ?? "",
                                         start: s, end: en, attendees: attendees.map { .init(name: $0.name, email: $0.email) })
        }
    }

    /// First sentence of each meeting person's relationship brief (cached by `RelationshipBrief`).
    private func loadBriefs() async {
        let ctx = PersistenceController.shared.viewContext
        for item in briefing.section(.meeting)?.items ?? [] where briefs[item.id] == nil && item.special == nil {
            guard let p = try? ctx.existingObject(with: item.personID) as? Person else { continue }
            let text = await RelationshipBrief.brief(for: p).value
            if let line = Self.firstSentence(text) { briefs[item.id] = line }
        }
    }

    nonisolated static func firstSentence(_ text: String) -> String? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return nil }
        if let r = t.range(of: #"[.!](\s|$)"#, options: .regularExpression) { return String(t[..<r.lowerBound]) + "." }
        return t
    }
}
