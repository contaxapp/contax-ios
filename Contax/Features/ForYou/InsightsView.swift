import Charts
import CoreData
import SwiftUI

struct InsightsView: View {
    @Environment(PremiumStore.self) private var premium
    @Environment(AppRouter.self) private var router

    @FetchRequest(sortDescriptors: [NSSortDescriptor(key: "createdAt", ascending: true)],
                  predicate: DataStore.activePeoplePredicate)
    private var people: FetchedResults<Person>

    @FetchRequest(sortDescriptors: [NSSortDescriptor(key: "date", ascending: true)])
    private var interactions: FetchedResults<Interaction>

    @FetchRequest(sortDescriptors: [NSSortDescriptor(key: "sortOrder", ascending: true)])
    private var groups: FetchedResults<ContactGroup>

    private struct MonthCount: Identifiable { var id: Date { month }; let month: Date; let count: Int }
    private struct Bucket: Identifiable { var id: String { label }; let label: String; let count: Int; let color: Color }
    private struct Ranked: Identifiable { var id: String { name }; let name: String; let count: Int }

    var body: some View {
        let all = Array(people)
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                totals(all)
                NarrativeCard(year: Calendar.current.component(.year, from: .now), compact: true)
                explore
                chartCard("Added per month", symbol: "calendar") { addedChart(all) }
                chartCard("Profile completeness", symbol: "checkmark.seal") { completenessChart(all) }
                chartCard("People by circle", symbol: "circle.circle") { circleChart(all) }

                HStack {
                    Text("Detailed insights").font(.title3.weight(.semibold))
                    if !premium.isPremium { PremiumBadge() }
                }
                .padding(.top, 8)

                if premium.isPremium {
                    detailed(all)
                } else {
                    lockedTeaser
                }
            }
            .padding(16)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("Insights")
        .navigationBarTitleDisplayMode(.inline)
    }

    // MARK: Explore

    private var explore: some View {
        HStack(spacing: 12) {
            exploreTile("Year in People", symbol: "sparkles", tint: .purple, route: .yearInPeople)
            exploreTile("People map", symbol: "map.fill", tint: .green, route: .peopleMap)
        }
    }

    private func exploreTile(_ title: String, symbol: String, tint: Color, route: Route) -> some View {
        Button { router.push(route) } label: {
            HStack {
                Image(systemName: symbol).foregroundStyle(tint)
                Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
            }
            .card(padding: 14)
        }
        .buttonStyle(.plain)
        .zoomSource(route)
    }

    // MARK: Basic

    private func totals(_ all: [Person]) -> some View {
        let avg = all.isEmpty ? 0 : all.map(\.completeness.score).reduce(0, +) / Double(all.count)
        return LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
            StatTile(value: "\(all.count)", label: "People", symbol: "person.2.fill", tint: .teal)
            StatTile(value: "\(groups.filter { $0.kind != .accessLevel }.count)", label: "Groups", symbol: "square.stack.3d.up.fill", tint: .blue)
            StatTile(value: "\(Int(avg * 100))%", label: "Avg. completeness", symbol: "checkmark.seal.fill", tint: .green)
            StatTile(value: "\(all.filter { $0.birthday != nil }.count)", label: "Birthdays known", symbol: "gift.fill", tint: .pink)
        }
    }

    private func chartCard<C: View>(_ title: String, symbol: String, @ViewBuilder content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(title, systemImage: symbol).font(.headline)
            content()
        }
        .card()
    }

    private func monthly(_ dates: [Date], months: Int = 12) -> [MonthCount] {
        let cal = Calendar.current
        let thisMonth = cal.dateInterval(of: .month, for: .now)!.start
        let counts = Dictionary(grouping: dates) { cal.dateInterval(of: .month, for: $0)!.start }.mapValues(\.count)
        return (0..<months).reversed().compactMap { offset in
            guard let m = cal.date(byAdding: .month, value: -offset, to: thisMonth) else { return nil }
            return MonthCount(month: m, count: counts[m] ?? 0)
        }
    }

    private func addedChart(_ all: [Person]) -> some View {
        // People imported at first sync have no real "added" date (iOS doesn't record one),
        // so they're shown as a single "Before Contax" figure rather than a fake spike.
        let data = monthly(all.filter(\.isAddedDateKnown).compactMap(\.createdAt))
        let before = all.filter { !$0.isAddedDateKnown }.count
        return VStack(alignment: .leading, spacing: 8) {
            Chart(data) { d in
                BarMark(x: .value("Month", d.month, unit: .month), y: .value("Added", d.count))
                    .foregroundStyle(Color.accentColor.gradient)
                    .cornerRadius(4)
            }
            .chartXAxis { AxisMarks(values: .stride(by: .month, count: 2)) { _ in AxisValueLabel(format: .dateTime.month(.abbreviated)) } }
            .frame(height: 170)
            if before > 0 {
                Text("Before Contax: \(before) \(before == 1 ? "person" : "people")")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func completenessChart(_ all: [Person]) -> some View {
        let scores = all.map(\.completeness.score)
        let data = [
            Bucket(label: "< 25%", count: scores.filter { $0 < 0.25 }.count, color: .red),
            Bucket(label: "25–50%", count: scores.filter { $0 >= 0.25 && $0 < 0.5 }.count, color: .orange),
            Bucket(label: "50–75%", count: scores.filter { $0 >= 0.5 && $0 < 0.75 }.count, color: .yellow),
            Bucket(label: "75%+", count: scores.filter { $0 >= 0.75 }.count, color: .green),
        ]
        return Chart(data) { b in
            BarMark(x: .value("Count", b.count), y: .value("Completeness", b.label))
                .foregroundStyle(b.color.gradient)
                .cornerRadius(4)
                .annotation(position: .trailing) { Text("\(b.count)").font(.caption2).foregroundStyle(.secondary) }
        }
        .frame(height: 150)
    }

    private func circleChart(_ all: [Person]) -> some View {
        let levels = groups.filter { $0.kind == .accessLevel }
        var data = levels.map { Bucket(label: $0.displayName, count: $0.memberCount, color: $0.color) }
        data.append(Bucket(label: "No circle", count: all.filter { $0.accessLevel == nil }.count, color: Color(.systemGray4)))
        let nonEmpty = data.filter { $0.count > 0 }
        return HStack(spacing: 16) {
            Chart(nonEmpty) { b in
                SectorMark(angle: .value("People", b.count), innerRadius: .ratio(0.62), angularInset: 2)
                    .foregroundStyle(b.color)
                    .cornerRadius(4)
            }
            .frame(width: 130, height: 130)
            VStack(alignment: .leading, spacing: 6) {
                ForEach(data) { b in
                    HStack(spacing: 6) {
                        Circle().fill(b.color).frame(width: 8, height: 8)
                        Text(b.label).font(.caption)
                        Spacer()
                        Text("\(b.count)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    // MARK: Detailed (premium)

    @ViewBuilder
    private func detailed(_ all: [Person]) -> some View {
        let interactionDates = interactions.filter { $0.interactionKind != .note }.compactMap(\.date)
        chartCard("Conversations per month", symbol: "bubble.left.and.bubble.right") {
            Chart(monthly(interactionDates)) { d in
                LineMark(x: .value("Month", d.month, unit: .month), y: .value("Interactions", d.count))
                    .interpolationMethod(.catmullRom)
                AreaMark(x: .value("Month", d.month, unit: .month), y: .value("Interactions", d.count))
                    .foregroundStyle(Color.accentColor.opacity(0.15).gradient)
                    .interpolationMethod(.catmullRom)
            }
            .frame(height: 170)
        }
        chartCard("Network growth", symbol: "chart.line.uptrend.xyaxis") {
            let known = all.filter(\.isAddedDateKnown)
            let monthlyAdds = monthly(known.compactMap(\.createdAt), months: 24)
            let before = all.filter { !$0.isAddedDateKnown }.count
                + known.filter { ($0.createdAt ?? .distantPast) < (monthlyAdds.first?.month ?? .distantPast) }.count
            let cumulative = monthlyAdds.reduce(into: [MonthCount]()) { acc, m in
                acc.append(MonthCount(month: m.month, count: (acc.last?.count ?? before) + m.count))
            }
            Chart(cumulative) { d in
                LineMark(x: .value("Month", d.month, unit: .month), y: .value("People", d.count))
                    .foregroundStyle(.teal)
                    .interpolationMethod(.monotone)
            }
            .frame(height: 170)
        }
        rankedCard("Top companies", symbol: "building.2", items: ranked(all.compactMap(\.organization)))
        rankedCard("Top cities", symbol: "mappin.and.ellipse", items: ranked(all.map { ($0.city?.isEmpty == false ? $0.city : $0.addressList.first?.city) ?? "" }))
        mostContacted(all)
        circlesBehind
    }

    private func ranked(_ values: [String]) -> [Ranked] {
        Dictionary(grouping: values.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }, by: { $0 })
            .map { Ranked(name: $0.key, count: $0.value.count) }
            .sorted { $0.count > $1.count }
            .prefix(6).map { $0 }
    }

    private func rankedCard(_ title: String, symbol: String, items: [Ranked]) -> some View {
        chartCard(title, symbol: symbol) {
            if items.isEmpty {
                Text("Not enough data yet").font(.subheadline).foregroundStyle(.secondary)
            } else {
                Chart(items) { r in
                    BarMark(x: .value("People", r.count), y: .value("Name", r.name))
                        .foregroundStyle(Color.accentColor.gradient)
                        .cornerRadius(4)
                        .annotation(position: .trailing) { Text("\(r.count)").font(.caption2).foregroundStyle(.secondary) }
                }
                .frame(height: CGFloat(items.count) * 30 + 10)
            }
        }
    }

    private func mostContacted(_ all: [Person]) -> some View {
        let since = Calendar.current.date(byAdding: .day, value: -90, to: .now)!
        let top = all.map { p in (p, p.interactionList.filter { ($0.date ?? .distantPast) > since && $0.interactionKind != .note }.count) }
            .filter { $0.1 > 0 }
            .sorted { $0.1 > $1.1 }
            .prefix(5)
        return chartCard("Most contacted · 90 days", symbol: "flame") {
            if top.isEmpty {
                Text("Log calls and messages to see who you talk to most.").font(.subheadline).foregroundStyle(.secondary)
            } else {
                ForEach(Array(top), id: \.0.objectID) { pair in
                    Button { router.push(.person(pair.0.objectID)) } label: {
                        PersonRow(person: pair.0, detail: "\(pair.1) conversations", showAccessLevel: false)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var circlesBehind: some View {
        let levels = groups.filter { $0.kind == .accessLevel && $0.reconnectDays > 0 }
        return chartCard("Circles falling behind", symbol: "exclamationmark.arrow.circlepath") {
            ForEach(levels) { g in
                let members = g.memberList
                let due = members.filter(\.isDueForReconnect).count
                let ratio = members.isEmpty ? 0 : Double(due) / Double(members.count)
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Label(g.displayName, systemImage: g.symbol).foregroundStyle(g.color).font(.subheadline.weight(.medium))
                        Spacer()
                        Text("\(due) of \(members.count) overdue").font(.caption).foregroundStyle(.secondary)
                    }
                    ProgressView(value: ratio).tint(ratio > 0.5 ? .red : ratio > 0.25 ? .orange : .green)
                }
            }
        }
    }

    private var lockedTeaser: some View {
        VStack(spacing: 14) {
            Image(systemName: "chart.xyaxis.line").font(.system(size: 36)).foregroundStyle(.tint)
            Text("See how your network grows").font(.headline)
            Text("Conversations over time, network growth, top companies and cities, who you talk to most and which circles are slipping.")
                .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Button("Unlock with Premium") { router.sheet = .paywall(.insights) }
                .prominentButtonStyle()
        }
        .frame(maxWidth: .infinity)
        .card(padding: 24)
    }
}

// MARK: - People collections

enum PeopleCollectionKind { case incomplete, upcoming, reconnect }

struct PeopleCollectionView: View {
    let kind: PeopleCollectionKind
    @Environment(AppRouter.self) private var router

    @FetchRequest(sortDescriptors: [NSSortDescriptor(key: "createdAt", ascending: false)],
                  predicate: DataStore.activePeoplePredicate)
    private var people: FetchedResults<Person>

    var body: some View {
        List {
            switch kind {
            case .incomplete: incomplete
            case .upcoming: upcoming
            case .reconnect: reconnect
            }
        }
        .navigationTitle(title)
        .overlay { if isEmpty { emptyView } }
    }

    private var title: String {
        switch kind {
        case .incomplete: "Incomplete"
        case .upcoming: "Upcoming"
        case .reconnect: "Get back in touch"
        }
    }

    private var isEmpty: Bool {
        switch kind {
        case .incomplete: !people.contains(where: \.isIncomplete)
        case .upcoming: !people.contains { !$0.upcomingDates(within: 60).isEmpty }
        case .reconnect: !people.contains(where: \.isDueForReconnect)
        }
    }

    @ViewBuilder private var emptyView: some View {
        switch kind {
        case .incomplete: ContentUnavailableView("All complete", systemImage: "checkmark.seal", description: Text("Every contact has the essentials. Nicely done."))
        case .upcoming: ContentUnavailableView("Nothing coming up", systemImage: "calendar", description: Text("Add birthdays and anniversaries to get reminders."))
        case .reconnect: ContentUnavailableView("All caught up", systemImage: "hand.thumbsup", description: Text("Put people in circles to get reminders to keep in touch."))
        }
    }

    @ViewBuilder private var incomplete: some View {
        ForEach(people.filter(\.isIncomplete)) { p in
            Button { router.push(.person(p.objectID)) } label: {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        PersonRow(person: p, showAccessLevel: false)
                        CompletenessRing(score: p.completeness.score, size: 30)
                    }
                    FlowLayout(spacing: 6) {
                        ForEach(p.completeness.missing, id: \.self) { m in
                            Chip(title: m, symbol: "plus", tint: .orange)
                        }
                    }
                    .padding(.leading, 54)
                }
            }
            .buttonStyle(.plain)
        }
    }

    @ViewBuilder private var upcoming: some View {
        let items = people.flatMap { $0.upcomingDates(within: 60) }.sorted { $0.date < $1.date }
        let byMonth = Dictionary(grouping: items) { Calendar.current.dateInterval(of: .month, for: $0.date)!.start }
        ForEach(byMonth.keys.sorted(), id: \.self) { month in
            Section(month.formatted(.dateTime.month(.wide).year())) {
                ForEach(byMonth[month]!) { item in
                    Button { router.push(.person(item.person.objectID)) } label: {
                        HStack {
                            PersonRow(person: item.person, detail: item.label + (item.turning.map { " · turns \($0)" } ?? ""), showAccessLevel: false)
                            VStack(alignment: .trailing) {
                                Text(item.date.formatted(.dateTime.day().month(.abbreviated))).font(.subheadline.weight(.medium))
                                Text(item.daysAway == 0 ? "Today" : item.daysAway == 1 ? "Tomorrow" : "in \(item.daysAway)d")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    @ViewBuilder private var reconnect: some View {
        ForEach(ReconnectEngine.suggestions(from: Array(people), limit: 500)) { s in
            Button { router.push(.person(s.person.objectID)) } label: {
                PersonRow(person: s.person, detail: s.person.recencyLine(s.reason))
            }
            .buttonStyle(.plain)
            .swipeActions {
                Button {
                    s.person.snoozedUntil = Calendar.current.date(byAdding: .day, value: 14, to: .now)
                    s.person.managedObjectContext?.saveIfNeeded()
                } label: { Label("Snooze", systemImage: "moon.zzz") }
                .tint(.indigo)
                Button {
                    DataStore.logInteraction(.meeting, with: s.person, summary: "Caught up")
                    s.person.managedObjectContext?.saveIfNeeded()
                } label: { Label("Caught up", systemImage: "checkmark") }
                .tint(.green)
            }
        }
    }
}
