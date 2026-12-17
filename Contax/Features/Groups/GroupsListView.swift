import CoreData
import SwiftUI

struct GroupsListView: View {
    @Environment(\.managedObjectContext) private var ctx
    @Environment(AppRouter.self) private var router
    @Environment(Preferences.self) private var prefs

    @FetchRequest(sortDescriptors: [NSSortDescriptor(key: "sortOrder", ascending: true), NSSortDescriptor(key: "name", ascending: true)], animation: .default)
    private var groups: FetchedResults<ContactGroup>

    @FetchRequest(sortDescriptors: [NSSortDescriptor(key: "givenName", ascending: true)], predicate: DataStore.activePeoplePredicate)
    private var people: FetchedResults<Person>

    @FetchRequest(sortDescriptors: [NSSortDescriptor(key: "createdAt", ascending: false)])
    private var sharedCollections: FetchedResults<SharedCollection>

    @AppStorage("dismissedGroupSuggestions") private var dismissedRaw = ""
    @State private var query = ""
    @State private var suggestions: [GroupSuggester.Suggestion] = []
    @State private var groupToDelete: ContactGroup?
    @State private var createdCount = 0
    @Namespace private var zoom

    private let columns = [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)]

    private var dismissed: Set<String> { Set(dismissedRaw.split(separator: "\n").map(String.init)) }

    private var filtered: [ContactGroup] {
        let q = query.folded
        guard !q.isEmpty else { return Array(groups) }
        return groups.filter { $0.displayName.folded.contains(q) || ($0.details ?? "").folded.contains(q) }
    }

    private var circles: [ContactGroup] { filtered.filter { $0.kind == .accessLevel }.sorted { $0.accessRank < $1.accessRank } }
    private var pinned: [ContactGroup] { filtered.filter { $0.isPinned && $0.kind != .accessLevel } }
    private var custom: [ContactGroup] { filtered.filter { $0.kind == .custom && !$0.isPinned } }
    private var smart: [ContactGroup] { filtered.filter { $0.kind == .smart && !$0.isPinned } }
    private var events: [ContactGroup] {
        filtered.filter { $0.kind == .event && !$0.isPinned }
            .sorted { ($0.eventDate ?? $0.createdAt ?? .distantPast) > ($1.eventDate ?? $1.createdAt ?? .distantPast) }
    }
    private var visibleSuggestions: [GroupSuggester.Suggestion] { suggestions.filter { !dismissed.contains($0.id) }.prefix(4).map { $0 } }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 26) {
                if prefs.showAccessLevels, !circles.isEmpty {
                    circlesSection.tourAnchor(.groupsTab)
                }
                if !pinned.isEmpty { gridSection("Pinned", symbol: "pin.fill", groups: pinned) }
                if !custom.isEmpty { gridSection("Groups", symbol: nil, groups: custom) }
                if !smart.isEmpty { gridSection("Smart groups", symbol: "wand.and.stars", groups: smart) }
                if !events.isEmpty { eventsSection }
                if query.isEmpty, !visibleSuggestions.isEmpty { suggestionsSection }
                if query.isEmpty, !sharedCollections.isEmpty { sharedSection }
                if custom.isEmpty && smart.isEmpty && events.isEmpty && pinned.isEmpty && query.isEmpty {
                    emptyState
                }
                if !query.isEmpty && filtered.isEmpty {
                    ContentUnavailableView.search(text: query)
                        .frame(maxWidth: .infinity)
                }
            }
            .padding(.horizontal)
            .padding(.bottom, 24)
        }
        .background(Color(.systemGroupedBackground))
        .sensoryFeedback(.success, trigger: createdCount)
        .navigationTitle("Groups")
        .searchable(text: $query, prompt: "Search groups")
        .toolbar {
            ToolbarItem(placement: .primaryAction) { addMenu }
        }
        .task(id: "\(people.count)-\(groups.count)") {
            suggestions = GroupSuggester.suggestions(people: Array(people), existing: Array(groups))
        }
        .confirmationDialog("Delete \(groupToDelete?.displayName ?? "group")?",
                            isPresented: Binding(get: { groupToDelete != nil }, set: { if !$0 { groupToDelete = nil } }),
                            titleVisibility: .visible) {
            Button("Delete Group", role: .destructive) {
                if let g = groupToDelete { ctx.delete(g); ctx.saveIfNeeded() }
                groupToDelete = nil
            }
        } message: {
            Text("The people in it won't be deleted.")
        }
    }

    // MARK: Sections

    private var circlesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionTitle(title: "Circles", symbol: "circle.hexagongrid.fill", actionTitle: "Orbit") { router.push(.orbit) }
                .tourAnchor(.orbitEntry)
            Text("How close you are, and how often you'd like to check in.")
                .font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 4)
            CircleSuggestionsBanner()
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    ForEach(circles) { g in
                        ZoomLink(id: g.objectID, namespace: zoom) {
                            GroupDetailView(group: g)
                        } label: {
                            CircleSummaryCard(group: g)
                        }
                        .buttonStyle(.plain)
                        .contextMenu { menuItems(for: g) }
                    }
                }
                .padding(.horizontal, 2)
                .padding(.vertical, 2)
            }
        }
    }

    private func gridSection(_ title: String, symbol: String?, groups: [ContactGroup]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionTitle(title: title, symbol: symbol)
            LazyVGrid(columns: columns, spacing: 12) {
                ForEach(groups) { g in
                    ZoomLink(id: g.objectID, namespace: zoom) {
                        GroupDetailView(group: g)
                    } label: {
                        GroupGridCard(group: g)
                    }
                    .buttonStyle(.plain)
                    .contextMenu { menuItems(for: g) }
                }
            }
        }
    }

    private var eventsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionTitle(title: "Events", symbol: "ticket.fill")
            if query.isEmpty { PracticeNamesCard(groups: events) }
            VStack(spacing: 0) {
                ForEach(Array(events.enumerated()), id: \.element.objectID) { idx, g in
                    NavigationLink(value: Route.group(g.objectID)) {
                        HStack(spacing: 12) {
                            GroupIcon(group: g, size: 40)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(g.displayName).font(.body.weight(.medium)).foregroundStyle(.primary)
                                Text(eventSubtitle(g)).font(.subheadline).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if ConferenceMode.shared.activeGroup == g {
                                Text("Live").font(.caption.weight(.bold)).foregroundStyle(.white)
                                    .padding(.horizontal, 8).padding(.vertical, 3)
                                    .background(.purple, in: Capsule())
                            }
                            AvatarStack(people: g.memberList, size: 24, max: 3)
                            Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                        }
                        .padding(.vertical, 10)
                        .padding(.horizontal, 14)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .contextMenu { menuItems(for: g) }
                    if idx < events.count - 1 { Divider().padding(.leading, 66) }
                }
            }
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        }
    }

    private var suggestionsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionTitle(title: "Suggested", symbol: "sparkles")
            ForEach(visibleSuggestions) { s in
                HStack(spacing: 12) {
                    Image(systemName: s.symbol)
                        .font(.title3)
                        .foregroundStyle(.tint)
                        .frame(width: 40, height: 40)
                        .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                    VStack(alignment: .leading, spacing: 4) {
                        Text(s.title).font(.body.weight(.medium))
                        HStack(spacing: 6) {
                            AvatarStack(people: s.people, size: 20, max: 4)
                            Text("\(s.people.count) people").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 4)
                    Button("Create") { create(from: s) }
                        .font(.subheadline.weight(.semibold))
                        .glassButtonStyle()
                        .controlSize(.small)
                    Button {
                        dismissedRaw = (dismissed.union([s.id])).joined(separator: "\n")
                    } label: {
                        Image(systemName: "xmark").font(.caption.weight(.bold)).foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Dismiss suggestion")
                }
                .card(padding: 14, radius: 20)
            }
        }
    }

    /// Collections shared through iCloud: only when there are any. Sharing a group starts from its ⋯ menu.
    private var sharedSection: some View {
        let withMe = sharedCollections.filter { PersistenceController.shared.isInSharedStore($0) }
        let shown = withMe.isEmpty ? Array(sharedCollections) : withMe
        return VStack(alignment: .leading, spacing: 10) {
            SectionTitle(title: withMe.isEmpty ? "Shared by you" : "Shared with you", symbol: "person.3.sequence.fill",
                         actionTitle: sharedCollections.count > 3 ? "See all" : nil) { router.push(.sharedCollections) }
            VStack(spacing: 0) {
                ForEach(Array(shown.prefix(3).enumerated()), id: \.element.objectID) { idx, c in
                    NavigationLink(value: Route.sharedCollection(c.objectID)) {
                        HStack {
                            SharedCollectionRow(collection: c)
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                        }
                        .padding(.vertical, 10)
                        .padding(.horizontal, 14)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    if idx < min(shown.count, 3) - 1 { Divider().padding(.leading, 66) }
                }
            }
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        }
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            Image(systemName: "square.stack.3d.up.fill").font(.system(size: 40)).foregroundStyle(.tint)
                .symbolEffect(.bounce, value: groups.count)
            Text("Bring your people together").font(.title3.weight(.semibold))
            Text("A team, a trip, the dinner club, the friends you'd call at 2am. Smart groups even fill themselves in.")
                .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Button("New Group") { router.sheet = .newGroup(kind: .custom, prefillMembers: []) }
                .prominentButtonStyle()
        }
        .frame(maxWidth: .infinity)
        .card(padding: 24)
    }

    private var addMenu: some View {
        Menu {
            Button("New Group", systemImage: "square.stack.3d.up") { router.sheet = .newGroup(kind: .custom, prefillMembers: []) }
            Button("New Smart Group", systemImage: "wand.and.stars") { router.sheet = .newGroup(kind: .smart, prefillMembers: []) }
            Button("New Event", systemImage: "ticket") { router.sheet = .newGroup(kind: .event, prefillMembers: []) }
            Divider()
            Button("Conference Mode", systemImage: "person.badge.plus") {
                router.requirePremium(.conferenceMode) { router.sheet = .conference }
            }
        } label: {
            Image(systemName: "plus")
        }
        .accessibilityLabel("New group")
    }

    @ViewBuilder
    private func menuItems(for g: ContactGroup) -> some View {
        if g.kind != .accessLevel {
            Button(g.isPinned ? "Unpin" : "Pin", systemImage: g.isPinned ? "pin.slash" : "pin") {
                g.isPinned.toggle()
                ctx.saveIfNeeded()
            }
        }
        if g.kind == .accessLevel {
            CircleCadencePicker(group: g)
        }
        Button("Edit", systemImage: "pencil") { router.sheet = .editGroup(g.objectID) }
        if g.memberCount > 0 {
            Button("Message Everyone", systemImage: "message") { router.sheet = .groupMessage(g.objectID) }
        }
        if g.kind == .event, g.memberCount > 1 {
            Button("Practice Names", systemImage: "brain.head.profile") { router.push(.namePracticeFrom(.group(g.objectID))) }
        }
        if g.kind != .accessLevel {
            Button("Delete", systemImage: "trash", role: .destructive) { groupToDelete = g }
        }
    }

    // MARK: Actions

    private func eventSubtitle(_ g: ContactGroup) -> String {
        let date = (g.eventDate ?? g.createdAt).map { $0.formatted(date: .abbreviated, time: .omitted) } ?? ""
        return [date, "\(g.memberCount) people"].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private func create(from s: GroupSuggester.Suggestion) {
        let g = ContactGroup(context: ctx)
        g.name = s.title
        g.kind = .smart
        g.symbolName = s.symbol
        g.colorName = Palette.names[abs(s.value.hashValue) % Palette.names.count]
        g.details = "Everyone whose \(s.field.title.lowercased()) is \(s.value)."
        g.smartRules = SmartRuleSet(matchAll: true, rules: [SmartRule(field: s.field, op: .equals, value: s.value)]).encoded
        g.sortOrder = Int16(min(Int((groups.map(\.sortOrder).max() ?? 0)) + 1, Int(Int16.max)))
        ctx.saveIfNeeded()
        SmartGroupEngine.refreshAll(in: ctx, force: true)
        createdCount += 1
        router.show(toast: "Created \(s.title) ✨")
    }
}

// MARK: - Cards

struct GroupGridCard: View {
    @ObservedObject var group: ContactGroup

    private var subtitle: String {
        switch group.kind {
        case .smart: "\(group.memberCount) people · auto"
        case .event: (group.eventDate ?? group.createdAt).map { $0.formatted(.dateTime.month(.abbreviated).day()) + " · \(group.memberCount) people" } ?? "\(group.memberCount) people"
        default: group.memberCount == 1 ? "1 person" : "\(group.memberCount) people"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top) {
                GroupIcon(group: group, size: 44)
                Spacer()
                if group.isPinned { Image(systemName: "pin.fill").font(.caption).foregroundStyle(.secondary) }
                if group.kind == .smart { Image(systemName: "wand.and.stars").font(.caption).foregroundStyle(.secondary) }
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(group.displayName).font(.headline).foregroundStyle(.primary).lineLimit(1)
                Text(subtitle).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
            }
            if group.memberCount > 0 {
                AvatarStack(people: group.memberList, size: 24, max: 4)
                    .frame(height: 24)
            } else {
                Text("No one yet").font(.caption).foregroundStyle(.tertiary).frame(height: 24)
            }
        }
        .card(padding: 14, radius: 20)
        .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .accessibilityElement(children: .combine)
    }
}

struct CircleSummaryCard: View {
    @ObservedObject var group: ContactGroup

    private var dueCount: Int { group.memberList.filter(\.isDueForReconnect).count }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: group.symbol)
                    .font(.headline)
                    .foregroundStyle(.white)
                    .frame(width: 34, height: 34)
                    .background(group.color.gradient, in: Circle())
                Spacer()
                Text("\(group.memberCount)")
                    .font(.title2.weight(.bold))
                    .monospacedDigit()
                    .foregroundStyle(.primary)
            }
            Text(group.displayName).font(.headline).foregroundStyle(.primary)
            Text(GroupCadence.description(Int(group.reconnectDays)))
                .font(.caption).foregroundStyle(.secondary).lineLimit(2)
            if dueCount > 0 {
                Label("\(dueCount) due", systemImage: "bell.badge.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(group.color)
            }
        }
        .frame(width: 168, alignment: .leading)
        .frame(minHeight: 130, alignment: .top)
        .card(padding: 14, radius: 20)
        .accessibilityElement(children: .combine)
    }
}

enum GroupCadence {
    static let options: [Int] = [0, 7, 14, 30, 60, 90, 180, 365]

    static func label(_ days: Int) -> String {
        switch days {
        case 0: "No reminders"
        case 7: "Every week"
        case 14: "Every 2 weeks"
        case 30: "Every month"
        case 60: "Every 2 months"
        case 90: "Every 3 months"
        case 180: "Every 6 months"
        case 365: "Every year"
        default: "Every \(days) days"
        }
    }

    static func description(_ days: Int) -> String {
        days == 0 ? "No check-in reminders" : "Check in \(label(days).lowercased())"
    }
}
