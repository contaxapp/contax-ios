import CoreData
import SwiftUI

/// Aggregated stats for one calendar year.
struct YearStats {
    var year: Int
    var met: [Person] = []
    var events: [ContactGroup] = []
    var interactions = 0
    var topConnected: [(Person, Int)] = []
    var introductions = 0
    var cities: [String] = []
    var birthdaysRemembered = 0
    var warmestCircle: (String, Double)?
    var busiestMonth: String?

    @MainActor
    static func compute(year: Int, people: [Person], groups: [ContactGroup]) -> YearStats {
        var s = YearStats(year: year)
        let cal = Calendar.current
        func inYear(_ d: Date?) -> Bool { d.map { cal.component(.year, from: $0) == year } ?? false }

        s.met = people.filter { $0.isAddedDateKnown && inYear($0.createdAt) }
        s.events = groups.filter { $0.kind == .event && inYear($0.eventDate ?? $0.createdAt) }

        var perPerson: [(Person, Int)] = []
        var perMonth: [Int: Int] = [:]
        for p in people {
            let list = p.interactionList.filter { inYear($0.date) }
            s.interactions += list.count
            s.introductions += list.filter { $0.interactionKind == .introduction }.count
            if !list.isEmpty { perPerson.append((p, list.count)) }
            for i in list { perMonth[cal.component(.month, from: i.date ?? .now), default: 0] += 1 }
            if let b = p.birthday {
                let hit = list.contains { i in
                    guard let d = i.date else { return false }
                    let c = cal.dateComponents([.month, .day], from: d)
                    return c.month == b.month && abs((c.day ?? 0) - b.day) <= 1
                }
                if hit { s.birthdaysRemembered += 1 }
            }
        }
        s.topConnected = Array(perPerson.sorted { $0.1 > $1.1 }.prefix(3))
        s.introductions /= 2 // logged on both people
        if let month = perMonth.max(by: { $0.value < $1.value })?.key {
            s.busiestMonth = cal.monthSymbols[month - 1]
        }
        let cityCounts = Dictionary(grouping: s.met.compactMap { $0.city?.isEmpty == false ? $0.city : nil }, by: { $0 })
        s.cities = cityCounts.sorted { $0.value.count > $1.value.count }.map(\.key)
        let levels = groups.filter { $0.kind == .accessLevel && $0.memberCount > 0 }
        s.warmestCircle = levels.map { g in
            (g.displayName, g.memberList.map(\.warmth).reduce(0, +) / Double(max(g.memberCount, 1)))
        }.max { $0.1 < $1.1 }
        return s
    }
}

/// "Year in People": a shareable, story-style recap of your year.
struct YearInPeopleView: View {
    @Environment(\.managedObjectContext) private var ctx
    @Environment(\.displayScale) private var displayScale

    @FetchRequest(sortDescriptors: [], predicate: DataStore.activePeoplePredicate)
    private var people: FetchedResults<Person>

    /// Last year in January (the recap you came for), otherwise this one.
    @State private var year = YearInPeopleSeason.defaultYear()
    @State private var stats: YearStats?
    @State private var page = 0
    @State private var shareImage: Image?

    private var years: [Int] {
        let now = Calendar.current.component(.year, from: .now)
        return Array((now - 4)...now).reversed()
    }

    var body: some View {
        ZStack {
            if let stats {
                TabView(selection: $page) {
                    ForEach(Array(pages(stats).enumerated()), id: \.offset) { i, p in
                        YearPage(page: p, year: stats.year)
                            .tag(i)
                            .padding(.horizontal, 16)
                            .padding(.bottom, 44)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: .always))
                .indexViewStyle(.page(backgroundDisplayMode: .always))
            } else {
                ProgressView()
            }
        }
        .background(Color(.systemGroupedBackground))
        .safeAreaInset(edge: .top) {
            NarrativeCard(year: year, compact: true).padding(.horizontal, 16).padding(.top, 4)
        }
        .navigationTitle("Year in People")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Menu {
                    Picker("Year", selection: $year) { ForEach(years, id: \.self) { Text(String($0)).tag($0) } }
                } label: { Label(String(year), systemImage: "calendar") }
            }
            ToolbarItem(placement: .topBarTrailing) {
                if let shareImage {
                    ShareLink(item: shareImage, preview: SharePreview("My \(String(year)) in people", image: shareImage)) {
                        Image(systemName: "square.and.arrow.up")
                    }
                }
            }
        }
        .task(id: year) {
            stats = YearStats.compute(year: year, people: Array(people), groups: DataStore.groups(in: ctx))
            page = 0
            renderShare()
        }
        .onChange(of: page) { _, _ in renderShare() }
    }

    private func renderShare() {
        guard let stats else { return }
        let all = pages(stats)
        guard all.indices.contains(page) else { return }
        let renderer = ImageRenderer(content: YearPage(page: all[page], year: stats.year).frame(width: 390, height: 690).environment(\.colorScheme, .dark))
        renderer.scale = displayScale
        if let ui = renderer.uiImage { shareImage = Image(uiImage: ui) }
    }

    func pages(_ s: YearStats) -> [YearPage.Content] {
        var out: [YearPage.Content] = []
        out.append(.init(colors: [.indigo, .purple, .pink], kicker: "Your \(String(s.year))", big: "in people", body: "A look back at the relationships that shaped your year.", symbol: "sparkles"))
        out.append(.init(colors: [.teal, .blue, .indigo], kicker: "You met", big: "\(s.met.count)", body: s.met.count == 1 ? "new person this year." : "new people this year.",
                         symbol: "person.badge.plus", avatars: Array(s.met.prefix(8))))
        if !s.events.isEmpty {
            out.append(.init(colors: [.purple, .indigo, .blue], kicker: "Across", big: "\(s.events.count) event\(s.events.count == 1 ? "" : "s")",
                             body: s.events.prefix(3).map(\.displayName).joined(separator: " · "), symbol: "ticket.fill"))
        }
        out.append(.init(colors: [.orange, .pink, .red], kicker: "You checked in", big: "\(s.interactions)×",
                         body: s.busiestMonth.map { "Your most social month was \($0)." } ?? "Every call and message counts.", symbol: "bubble.left.and.bubble.right.fill"))
        if !s.topConnected.isEmpty {
            out.append(.init(colors: [.pink, .orange, .yellow], kicker: "Your people", big: s.topConnected[0].0.firstName,
                             body: "You connected most with " + s.topConnected.map { "\($0.0.firstName) (\($0.1))" }.joined(separator: ", ") + ".",
                             symbol: "heart.fill", avatars: s.topConnected.map(\.0)))
        }
        if s.introductions > 0 {
            out.append(.init(colors: [.green, .teal, .blue], kicker: "Superconnector", big: "\(s.introductions)",
                             body: "introduction\(s.introductions == 1 ? "" : "s") you made between people you know.", symbol: "point.3.connected.trianglepath.dotted"))
        }
        if !s.cities.isEmpty {
            out.append(.init(colors: [.blue, .cyan, .mint], kicker: "Your world grew to", big: "\(s.cities.count) cit\(s.cities.count == 1 ? "y" : "ies")",
                             body: s.cities.prefix(4).joined(separator: " · "), symbol: "globe.americas.fill"))
        }
        if s.birthdaysRemembered > 0 {
            out.append(.init(colors: [.yellow, .orange, .pink], kicker: "You remembered", big: "\(s.birthdaysRemembered) birthday\(s.birthdaysRemembered == 1 ? "" : "s")",
                             body: "on the day. That's the stuff people notice.", symbol: "gift.fill"))
        }
        if let w = s.warmestCircle {
            out.append(.init(colors: [.red, .orange, .yellow], kicker: "Warmest circle", big: w.0,
                             body: "Your \(w.0) people feel \(Int(w.1 * 100))% warm on average.", symbol: "flame.fill"))
        }
        out.append(.init(colors: [.indigo, .teal, .purple], kicker: "Here's to \(String(s.year + 1))", big: "Stay close.",
                         body: "Contax will keep nudging you toward the people who matter.", symbol: "infinity"))
        return out
    }
}

struct YearPage: View {
    struct Content {
        var colors: [Color]
        var kicker: String
        var big: String
        var body: String
        var symbol: String
        var avatars: [Person] = []
    }

    let page: Content
    let year: Int

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            SignatureStyle.mesh(page.colors)
            LinearGradient(colors: [.clear, .black.opacity(0.35)], startPoint: .center, endPoint: .bottom)
            VStack(alignment: .leading, spacing: 14) {
                Image(systemName: page.symbol)
                    .font(.system(size: 40, weight: .bold))
                    .symbolRenderingMode(.hierarchical)
                Spacer()
                Text(page.kicker.uppercased()).font(.subheadline.weight(.bold)).tracking(2).opacity(0.85)
                Text(page.big)
                    .font(.system(size: 64, weight: .heavy, design: .rounded))
                    .minimumScaleFactor(0.4)
                    .lineLimit(2)
                Text(page.body).font(.title3.weight(.medium)).opacity(0.92)
                if !page.avatars.isEmpty {
                    HStack(spacing: -10) {
                        ForEach(page.avatars.prefix(8)) { p in
                            AvatarView(person: p, size: 44).overlay(Circle().stroke(.white.opacity(0.9), lineWidth: 2))
                        }
                    }
                    .padding(.top, 4)
                }
                HStack {
                    Text("Contax · \(String(year))").font(.caption.weight(.semibold)).opacity(0.7)
                    Spacer()
                }
                .padding(.top, 10)
            }
            .foregroundStyle(.white)
            .padding(28)
        }
        .clipShape(RoundedRectangle(cornerRadius: 32, style: .continuous))
        .accessibilityElement(children: .combine)
    }
}
