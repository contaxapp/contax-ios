import CoreData
import SwiftUI

// Signature cards on For You: Orbit, expiring, name practice, Year in People, tidy-up, people map.

/// Hero preview of Orbit: people placed on rings by warmth; drifting people float outward.
struct OrbitHeroCard: View {
    let people: [Person]
    @Environment(AppRouter.self) private var router
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var tracked: [Person] {
        people.filter { $0.effectiveReconnectDays > 0 || $0.accessLevel != nil }
    }
    private var drifting: [Person] {
        tracked.filter { $0.warmth < 0.45 }.sorted { $0.warmth < $1.warmth }
    }

    var body: some View {
        let drifting = drifting
        let sample = Array((drifting + tracked.filter { $0.warmth >= 0.45 }).prefix(9))
        Button { router.push(.orbit) } label: {
            HStack(spacing: 16) {
                OrbitMiniature(people: sample, animate: !reduceMotion)
                    .frame(width: 120, height: 120)
                VStack(alignment: .leading, spacing: 6) {
                    Label("Orbit", systemImage: "circle.hexagongrid.circle").font(.caption.weight(.semibold)).foregroundStyle(.tint)
                    if tracked.isEmpty {
                        Text("See your relationships in motion").font(.headline).foregroundStyle(.primary)
                        Text("Put people in circles and Orbit shows who's close and who's drifting.").font(.caption).foregroundStyle(.secondary)
                    } else if drifting.isEmpty {
                        Text("Everyone's in orbit").font(.headline).foregroundStyle(.primary)
                        Text("Your circles are warm. Nice work keeping up.").font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text("\(drifting.count) \(drifting.count == 1 ? "person is" : "people are") drifting away")
                            .font(.headline).foregroundStyle(.primary)
                            .contentTransition(.numericText())
                        Text(ListFormatter.localizedString(byJoining: drifting.prefix(3).map(\.firstName)) + (drifting.count > 3 ? " and others" : ""))
                            .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                    HStack(spacing: 4) {
                        Text("Open Orbit")
                        Image(systemName: "arrow.right")
                    }
                    .font(.caption.weight(.semibold)).foregroundStyle(.tint).padding(.top, 2)
                }
                Spacer(minLength: 0)
            }
            .card(padding: 16)
        }
        .buttonStyle(.plain)
        .zoomSource(Route.orbit)
        .accessibilityElement(children: .combine)
        .accessibilityHint("Opens Orbit")
    }
}

/// Concentric rings with avatars; warmer people sit closer to the centre.
struct OrbitMiniature: View {
    let people: [Person]
    var animate = true

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: !animate)) { tl in
            let t = animate ? tl.date.timeIntervalSinceReferenceDate : 0
            GeometryReader { geo in
                let side = min(geo.size.width, geo.size.height)
                let c = CGPoint(x: geo.size.width / 2, y: geo.size.height / 2)
                ZStack {
                    ForEach(1...3, id: \.self) { r in
                        Circle()
                            .stroke(Color.accentColor.opacity(0.18 - Double(r) * 0.03), style: StrokeStyle(lineWidth: 1, dash: r == 3 ? [3, 4] : []))
                            .frame(width: side * CGFloat(r) / 3, height: side * CGFloat(r) / 3)
                    }
                    Circle().fill(Color.accentColor.gradient).frame(width: side * 0.12, height: side * 0.12)
                    ForEach(Array(people.enumerated()), id: \.element.objectID) { i, p in
                        let ring = 0.2 + (1 - p.warmth) * 0.3
                        let speed = 0.08 + p.warmth * 0.12
                        let angle = Double(i) / Double(max(people.count, 1)) * .pi * 2 + t * speed
                        AvatarView(person: p, size: side * 0.2)
                            .overlay(Circle().stroke(Warmth.color(p.warmth), lineWidth: 1.5))
                            .position(x: c.x + cos(angle) * side * ring, y: c.y + sin(angle) * side * ring)
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height)
            }
        }
        .accessibilityHidden(true)
    }
}

/// People whose temporary contact expires within a week.
struct ExpiringSoonCard: View {
    let people: [Person]
    @Environment(AppRouter.self) private var router

    var body: some View {
        let soon = ExpiringContacts.expiringSoon(people)
        if !soon.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                SectionTitle(title: "Expiring soon", symbol: "hourglass", actionTitle: "Archived") { router.push(.archived) }
                VStack(spacing: 10) {
                    ForEach(soon.prefix(3)) { p in
                        Button { router.push(.person(p.objectID)) } label: {
                            HStack(spacing: 12) {
                                AvatarView(person: p, size: 36).personZoomSource(p)
                                Text(p.displayName).font(.subheadline.weight(.medium)).foregroundStyle(.primary)
                                Spacer()
                                if let d = p.expiresAt {
                                    Text(d < .now ? "Expired" : "in " + ReconnectEngine.humanDuration(days: max(1, Calendar.current.dateComponents([.day], from: .now, to: d).day ?? 1)).lowercased())
                                        .font(.caption).foregroundStyle(.orange)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                    Text("They'll move to Archived — kept, just out of the way. Extend them from their page.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .card(padding: 14)
            }
        }
    }
}

/// "Practice names from <event>" after meeting several people at an event this week (Groups › Events).
struct PracticeNamesCard: View {
    let groups: [ContactGroup]
    @Environment(AppRouter.self) private var router

    var body: some View {
        let weekAgo = Calendar.current.date(byAdding: .day, value: -7, to: .now)!
        let recentEvent = groups
            .filter { $0.kind == .event }
            .map { g in (g, g.memberList.filter { $0.isAddedDateKnown && ($0.createdAt ?? .distantPast) > weekAgo }) }
            .filter { $0.1.count >= 2 }
            .max { $0.1.count < $1.1.count }
        if let match = recentEvent {
            let group = match.0
            let newPeople = match.1
            Button { router.push(.namePracticeFrom(.group(group.objectID))) } label: {
                HStack(spacing: 14) {
                    AvatarStack(people: newPeople, size: 30, max: 3)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Practice names from \(group.displayName)").font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                        Text("A 60-second quiz so \(newPeople.count) new faces stick.").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "brain.head.profile").font(.title2).foregroundStyle(.purple)
                        .symbolEffect(.pulse, options: .repeating.speed(0.4))
                }
                .card(padding: 14)
            }
            .buttonStyle(.plain)
            .zoomSource(Route.namePracticeFrom(.group(group.objectID)))
        }
    }
}

/// Year in People — shown in December and January.
struct YearInPeopleCard: View {
    @Environment(AppRouter.self) private var router

    var body: some View {
        let cal = Calendar.current
        let month = cal.component(.month, from: .now)
        if month == 12 || month == 1 {
            let year = cal.component(.year, from: .now) - (month == 1 ? 1 : 0)
            Button { router.push(.yearInPeople) } label: {
                ZStack(alignment: .bottomLeading) {
                    LinearGradient(colors: [.indigo, .purple, .pink], startPoint: .topLeading, endPoint: .bottomTrailing)
                    Image(systemName: "sparkles")
                        .font(.system(size: 90))
                        .foregroundStyle(.white.opacity(0.18))
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                        .padding(12)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Your \(String(year)) in people").font(.title3.weight(.bold))
                        Text("Who you met, who you kept close, and the moments in between.").font(.subheadline).opacity(0.9)
                    }
                    .foregroundStyle(.white)
                    .padding(18)
                }
                .frame(height: 150)
                .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            }
            .buttonStyle(.plain)
            .zoomSource(Route.yearInPeople)
            .accessibilityLabel("Your \(String(year)) in people")
        }
    }
}

/// Shown when there's something to clean up (duplicates, empty records).
struct TidyUpCard: View {
    let people: [Person]
    @Environment(AppRouter.self) private var router
    @State private var issues = 0

    var body: some View {
        Group {
            if issues > 0 {
                Button { router.push(.cleanup) } label: {
                    HStack(spacing: 14) {
                        Image(systemName: "sparkles.rectangle.stack.fill").font(.title2).foregroundStyle(.mint)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("\(issues) \(issues == 1 ? "thing" : "things") to tidy up").font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                                .contentTransition(.numericText())
                            Text("Duplicates and empty contacts. A couple of minutes, a much cleaner address book.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                    }
                    .card(padding: 14)
                }
                .buttonStyle(.plain)
                .zoomSource(Route.cleanup)
            }
        }
        .task(id: people.count) {
            let dupes = DuplicateDetector.findDuplicates(in: people).count
            let empty = people.filter { $0.phoneList.isEmpty && $0.emailList.isEmpty && ($0.givenName ?? "").isEmpty && ($0.familyName ?? "").isEmpty }.count
            withAnimation { issues = dupes + empty }
        }
    }
}

/// Entry to the people map.
struct PeopleMapEntryCard: View {
    let people: [Person]
    @Environment(AppRouter.self) private var router

    var body: some View {
        let cities = Set(people.compactMap { p -> String? in
            let c = (p.city?.isEmpty == false ? p.city : p.addressList.first?.city) ?? ""
            return c.isEmpty ? nil : c.folded
        })
        if cities.count >= 2 {
            Button { router.push(.peopleMap) } label: {
                HStack(spacing: 14) {
                    Image(systemName: "map.fill").font(.title2).foregroundStyle(.green)
                        .frame(width: 44, height: 44)
                        .background(.green.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Your people, on a map").font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                        Text("\(cities.count) cities — see who's around before your next trip.").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                }
                .card(padding: 14)
            }
            .buttonStyle(.plain)
            .zoomSource(Route.peopleMap)
        }
    }
}

// MARK: - Recency text

extension Person {
    /// True when nothing has been logged and the added date is unknown — durations would be meaningless.
    var hasNoKnownTouch: Bool { lastTouch == .distantPast || lastTouch < Date(timeIntervalSince1970: 0) }

    /// "6 months since you last connected"-style line, or a truthful fallback when nothing is logged.
    func recencyLine(_ reason: String) -> String {
        guard hasNoKnownTouch else { return reason }
        if let e = metEvent, !e.isEmpty { return "You met at \(e) · no conversations logged yet" }
        if let m = metAt, !m.isEmpty { return "Met at \(m) · no conversations logged yet" }
        return "No conversations logged yet"
    }

    /// "3 months ago", or nil when there's no real date to measure from.
    var timeSinceTouchText: String? {
        guard !hasNoKnownTouch else { return nil }
        let d = daysSinceTouch
        return d < 1 ? "Today" : ReconnectEngine.humanDuration(days: d) + " ago"
    }
}
