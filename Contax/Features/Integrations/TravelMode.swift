import CoreData
import CoreLocation
import EventKit
import SwiftUI
import UserNotifications

/// Travel mode: when you're away from home — or have a trip on your calendar — Contax surfaces the
/// people you know there.
@MainActor
@Observable
final class TravelMode {
    static let shared = TravelMode()

    struct Trip: Equatable {
        enum Source: Equatable { case here, calendar(Date) }
        let city: String
        let source: Source
        let people: [Person]
    }

    var trip: Trip?
    private var lastCheck: Date?

    /// The user's home city: the Me card's city, else the most common city among their people.
    func homeCity(in ctx: NSManagedObjectContext) -> String? {
        if let me = DataStore.me(in: ctx) {
            if let c = me.city, !c.isEmpty { return c }
            if let c = me.addressList.first?.city, !c.isEmpty { return c }
        }
        let counts = Dictionary(grouping: DataStore.allPeople(in: ctx).compactMap { Self.city(of: $0) }, by: \.folded)
        return counts.max { $0.value.count < $1.value.count }?.value.first
    }

    static func city(of p: Person) -> String? {
        if let c = p.city, !c.isEmpty { return c }
        if let c = p.addressList.first(where: { !($0.city ?? "").isEmpty })?.city { return c }
        return nil
    }

    static func people(in city: String, from all: [Person]) -> [Person] {
        all.filter { TravelDetector.lives(in: city, cities: cities(of: $0)) }
            .sorted { $0.warmth > $1.warmth }
    }

    /// Every city on a person: their main city and each address's.
    static func cities(of p: Person) -> [String] {
        ([p.city] + p.addressList.map(\.city)).compactMap { $0 }.filter { !$0.isEmpty }
    }

    func refresh(in ctx: NSManagedObjectContext) async {
        if let last = lastCheck, Date.now.timeIntervalSince(last) < 600 { return }
        lastCheck = .now
        let home = homeCity(in: ctx)
        let all = DataStore.allPeople(in: ctx)
        let peopleCities = all.map(Self.cities(of:))

        // 1. Where you are now (only when location is already allowed — never prompt from a card).
        var current: String?
        let auth = LocationService.shared.authorization
        if auth == .authorizedWhenInUse || auth == .authorizedAlways,
           let (location, _) = await LocationService.shared.currentPlace() {
            current = try? await CLGeocoder().reverseGeocodeLocation(location).first?.locality
        }

        // 2. Upcoming events on the calendar (next 7 days) with a real place.
        var events: [TravelDetector.Event] = []
        let cal = CalendarService.shared
        if cal.hasAccess, let end = Calendar.current.date(byAdding: .day, value: TravelDetector.horizonDays, to: .now) {
            for e in cal.events(from: .now, to: end).prefix(12) {
                guard let start = e.startDate, let city = await Self.city(of: e) else { continue }
                events.append(.init(city: city, start: start))
            }
        }

        guard let found = TravelDetector.detect(home: home, current: current, events: events, peopleCities: peopleCities) else {
            trip = nil
            return
        }
        let source: Trip.Source = switch found.source {
        case .here: .here
        case .calendar(let d): .calendar(d)
        }
        trip = Trip(city: found.city, source: source, people: Self.people(in: found.city, from: all))
    }

    static func city(of event: EKEvent) async -> String? {
        if let geo = event.structuredLocation?.geoLocation {
            return try? await CLGeocoder().reverseGeocodeLocation(geo).first?.locality
        }
        guard let text = event.location?.trimmingCharacters(in: .whitespacesAndNewlines), text.count > 2 else { return nil }
        // Skip video-call "locations".
        if text.lowercased().contains("zoom") || text.lowercased().hasPrefix("http") || text.lowercased().contains("meet.google") { return nil }
        return try? await CLGeocoder().geocodeAddressString(text).first?.locality
    }

    /// A smart group "Friends in <city>" (reused if it exists) so the user can message everyone there.
    func meetupGroup(for city: String, in ctx: NSManagedObjectContext) -> ContactGroup {
        let rules = SmartRuleSet(matchAll: true, rules: [SmartRule(field: .city, op: .equals, value: city)])
        if let existing = DataStore.groups(in: ctx, kind: .smart).first(where: { SmartRuleSet.decode($0.smartRules) == rules || $0.displayName == "Friends in \(city)" }) {
            return existing
        }
        let g = ContactGroup(context: ctx)
        g.name = "Friends in \(city)"
        g.details = "Everyone you know in \(city)"
        g.kind = .smart
        g.symbolName = "airplane"
        g.colorName = "indigo"
        g.smartRules = rules.encoded
        ctx.saveIfNeeded()
        SmartGroupEngine.refreshAll(in: ctx, force: true)
        return g
    }
}

/// Pure travel detection: is a city away from home, how many people you know live there, and which
/// trip (where you are now, else the next calendar event in another city) is worth surfacing.
enum TravelDetector {
    struct Event: Equatable, Sendable {
        var city: String?
        var start: Date
    }

    enum Source: Equatable, Sendable { case here, calendar(Date) }

    struct Result: Equatable, Sendable {
        var city: String
        var source: Source
        var count: Int
    }

    /// How far ahead calendar trips count.
    static let horizonDays = 7

    private static func key(_ s: String?) -> String { (s ?? "").folded }

    /// A known city that isn't home. With no home city known, any city counts as away.
    static func isAway(_ city: String?, home: String?) -> Bool {
        let c = key(city)
        return !c.isEmpty && c != key(home)
    }

    static func lives(in city: String, cities: [String]) -> Bool {
        let k = key(city)
        return !k.isEmpty && cities.contains { key($0) == k }
    }

    /// People (each given as their list of cities) who live in `city`.
    static func count(in city: String, peopleCities: [[String]]) -> Int {
        peopleCities.filter { lives(in: city, cities: $0) }.count
    }

    /// Where you are wins over a calendar trip; trips must start within `horizonDays` and have someone you know there.
    static func detect(home: String?, current: String?, events: [Event], peopleCities: [[String]],
                       now: Date = .now, horizonDays: Int = horizonDays) -> Result? {
        if let current, isAway(current, home: home) {
            let n = count(in: current, peopleCities: peopleCities)
            if n > 0 { return Result(city: current, source: .here, count: n) }
        }
        let limit = now.addingTimeInterval(Double(horizonDays) * 86_400)
        for e in events.sorted(by: { $0.start < $1.start }) where e.start >= now.addingTimeInterval(-3600) && e.start <= limit {
            guard let city = e.city, isAway(city, home: home) else { continue }
            let n = count(in: city, peopleCities: peopleCities)
            if n > 0 { return Result(city: city, source: .calendar(e.start), count: n) }
        }
        return nil
    }

    /// "You're in Mumbai" / "Trip to Delhi in 5 days".
    static func headline(city: String, source: Source, now: Date = .now) -> String {
        switch source {
        case .here: return "You're in \(city)"
        case .calendar(let d):
            let days = Calendar.current.dateComponents([.day], from: Calendar.current.startOfDay(for: now),
                                                       to: Calendar.current.startOfDay(for: d)).day ?? 0
            let when = switch days {
            case ...0: "today"
            case 1: "tomorrow"
            default: "in \(days) days"
            }
            return "Trip to \(city) \(when)"
        }
    }

    /// "6 people you know are here" / "4 people you know there".
    static func detail(count: Int, source: Source) -> String {
        let who = count == 1 ? "1 person you know" : "\(count) people you know"
        switch source {
        case .here: return "\(who) \(count == 1 ? "is" : "are") here"
        case .calendar: return "\(who) \(count == 1 ? "lives" : "live") there"
        }
    }
}

/// For You card: "You're in London · 6 people you know live here".
struct TravelSuggestionsCard: View {
    @Environment(\.managedObjectContext) private var ctx
    @Environment(AppRouter.self) private var router
    @State private var travel = TravelMode.shared

    var body: some View {
        Group {
            if let trip = travel.trip {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 10) {
                        Image(systemName: trip.source == .here ? "location.fill" : "airplane.departure")
                            .font(.title3)
                            .foregroundStyle(.indigo)
                            .symbolEffect(.bounce, value: trip.city)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(headline(trip)).font(.headline)
                            Text("\(trip.people.count) \(trip.people.count == 1 ? "person" : "people") you know \(trip.people.count == 1 ? "lives" : "live") there")
                                .font(.subheadline).foregroundStyle(.secondary)
                                .contentTransition(.numericText())
                        }
                    }
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 12) {
                            ForEach(trip.people.prefix(10)) { p in
                                Button { router.open(person: p) } label: {
                                    VStack(spacing: 4) {
                                        WarmthAvatar(person: p, size: 50)
                                        Text(p.firstName).font(.caption).lineLimit(1).frame(width: 60)
                                    }
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    GlassGroup {
                        HStack(spacing: 10) {
                            Button("Plan a meetup", systemImage: "person.3.fill") {
                                let g = travel.meetupGroup(for: trip.city, in: ctx)
                                router.sheet = .groupMessage(g.objectID)
                            }
                            .prominentButtonStyle()
                            Button("See all", systemImage: "list.bullet") {
                                let g = travel.meetupGroup(for: trip.city, in: ctx)
                                router.push(.group(g.objectID))
                            }
                            .glassButtonStyle()
                        }
                        .font(.subheadline.weight(.semibold))
                    }
                }
                .card()
                .transition(.opacity.combined(with: .scale(scale: 0.97)))
            }
        }
        .animation(.spring(duration: 0.4), value: travel.trip)
        .task { await travel.refresh(in: ctx) }
    }

    private func headline(_ trip: TravelMode.Trip) -> String {
        switch trip.source {
        case .here: "You're in \(trip.city)"
        case .calendar(let d): "Heading to \(trip.city) \(d.formatted(.relative(presentation: .named)))"
        }
    }
}

/// Optional "notify me when I arrive somewhere" using significant-change location monitoring.
@MainActor
final class TravelMonitor: NSObject, CLLocationManagerDelegate {
    static let shared = TravelMonitor()
    private let manager = CLLocationManager()

    static var isEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: "travelNotifications") }
        set { UserDefaults.standard.set(newValue, forKey: "travelNotifications") }
    }

    override init() {
        super.init()
        manager.delegate = self
    }

    /// Call at launch so iOS can relaunch Contax on significant location changes.
    func resumeIfEnabled() {
        guard Self.isEnabled, manager.authorizationStatus == .authorizedAlways,
              CLLocationManager.significantLocationChangeMonitoringAvailable() else { return }
        manager.startMonitoringSignificantLocationChanges()
    }

    func setEnabled(_ on: Bool) {
        Self.isEnabled = on
        if on {
            if manager.authorizationStatus != .authorizedAlways { manager.requestAlwaysAuthorization() }
            resumeIfEnabled()
        } else {
            manager.stopMonitoringSignificantLocationChanges()
        }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor in self.resumeIfEnabled() }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let loc = locations.last else { return }
        Task { @MainActor in await self.handle(loc) }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {}

    private func handle(_ location: CLLocation) async {
        guard let city = try? await CLGeocoder().reverseGeocodeLocation(location).first?.locality else { return }
        let last = UserDefaults.standard.string(forKey: "travelLastCity")
        guard city.folded != last?.folded else { return }
        UserDefaults.standard.set(city, forKey: "travelLastCity")
        let ctx = PersistenceController.shared.viewContext
        guard city.folded != TravelMode.shared.homeCity(in: ctx)?.folded else { return }
        let people = TravelMode.people(in: city, from: DataStore.allPeople(in: ctx))
        guard !people.isEmpty else { return }
        let content = UNMutableNotificationContent()
        content.title = "Welcome to \(city)"
        let names = people.prefix(3).map(\.firstName)
        let rest = people.count - names.count
        content.body = ListFormatter.localizedString(byJoining: names) + (rest > 0 ? " and \(rest) more" : "")
            + " \(people.count == 1 ? "lives" : "live") here. Say hi?"
        content.sound = .default
        content.threadIdentifier = "travel"
        try? await UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: "contax.travel.\(city)", content: content, trigger: nil))
    }
}
