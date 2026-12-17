import CoreData
import SwiftUI
import TipKit

enum PeopleFilter: Hashable {
    case all, favorites, incomplete, recent
    case circle(NSManagedObjectID)
}

enum PeopleSort: String, CaseIterable, Identifiable {
    case firstName, lastName, dateAdded, recentlyContacted
    var id: String { rawValue }
    var title: String {
        switch self {
        case .firstName: "First name"
        case .lastName: "Last name"
        case .dateAdded: "Date added"
        case .recentlyContacted: "Recently contacted"
        }
    }
    var symbol: String {
        switch self {
        case .firstName, .lastName: "textformat"
        case .dateAdded: "calendar.badge.plus"
        case .recentlyContacted: "bubble.left.and.bubble.right"
        }
    }
}

struct PeopleListView: View {
    @Environment(\.managedObjectContext) private var ctx
    @Environment(AppRouter.self) private var router
    @Environment(Preferences.self) private var prefs
    @Environment(SyncCoordinator.self) private var sync

    @FetchRequest(sortDescriptors: [NSSortDescriptor(key: "givenName", ascending: true)],
                  predicate: DataStore.activePeoplePredicate)
    private var people: FetchedResults<Person>

    @FetchRequest(sortDescriptors: [], predicate: NSPredicate(format: "isMe == NO AND isArchived == YES"))
    private var archivedPeople: FetchedResults<Person>

    @Namespace private var zoomNS

    @FetchRequest(sortDescriptors: [NSSortDescriptor(key: "accessRank", ascending: true)],
                  predicate: NSPredicate(format: "kindRaw == 1"))
    private var circles: FetchedResults<ContactGroup>

    @State private var filter: PeopleFilter = .all
    @AppStorage("peopleSort") private var sort: PeopleSort = .firstName
    @AppStorage("peopleAddedOldestFirst") private var addedOldestFirst = false
    @State private var query = ""
    @State private var editMode: EditMode = .inactive
    @State private var selection = Set<NSManagedObjectID>()
    @State private var confirmDelete = false
    @State private var backupItem: BackupItem?
    @State private var pendingDelete: [NSManagedObjectID] = []
    @State private var archiveTick = 0
    /// People tab: List | Map.
    @AppStorage("peopleShowsMap") private var showMap = false

    struct BackupItem: Identifiable { let id = UUID(); let url: URL }

    // MARK: Data

    /// Filtered and sorted once per render (it was recomputed 5+ times per body, re-sorting 2,000+ people
    /// with string keys rebuilt on every comparison).
    private func filteredPeople() -> [Person] {
        let q = query.folded
        var list = people.filter { p in
            switch filter {
            case .all: return true
            case .favorites: return p.isFavorite
            case .incomplete: return p.isIncomplete
            case .recent: return p.isAddedDateKnown && (p.createdAt ?? .distantPast) > Calendar.current.date(byAdding: .day, value: -30, to: .now)!
            case .circle(let id): return p.accessLevel?.objectID == id
            }
        }
        if !q.isEmpty {
            let digits = q.filter(\.isNumber)
            list = list.filter { p in
                p.displayName.folded.contains(q)
                    || (p.nickname ?? "").folded.contains(q)
                    || (p.organization ?? "").folded.contains(q)
                    || p.emailList.contains { ($0.value ?? "").lowercased().contains(q) }
                    || (digits.count >= 3 && p.phoneList.contains { ($0.value ?? "").filter(\.isNumber).contains(digits) })
            }
        }
        switch sort {
        case .firstName: list = Self.sorted(list, by: \.sortKey)
        case .lastName: list = Self.sorted(list, by: lastKey)
        case .dateAdded:
            // Known dates first, "Before Contax" (estimated, order-only) always last.
            let asc = addedOldestFirst
            list.sort { a, b in
                if a.isAddedDateKnown != b.isAddedDateKnown { return a.isAddedDateKnown }
                let da = a.createdAt ?? .distantPast, db = b.createdAt ?? .distantPast
                return asc ? da < db : da > db
            }
        case .recentlyContacted:
            list = list.map { ($0, $0.lastTouch) }.sorted { $0.1 > $1.1 }.map(\.0)
        }
        return list
    }

    /// Decorate–sort–undecorate: each key is built once, not on every comparison.
    private static func sorted(_ list: [Person], by key: (Person) -> String) -> [Person] {
        list.map { ($0, key($0)) }.sorted { $0.1 < $1.1 }.map(\.0)
    }

    private func lastKey(_ p: Person) -> String {
        let f = p.familyName ?? "", g = p.givenName ?? ""
        return (f.isEmpty ? p.displayName : f + " " + g).lowercased()
    }

    private func letter(for p: Person) -> String {
        let source: String
        switch sort {
        case .lastName: source = (p.familyName?.isEmpty == false ? p.familyName! : p.displayName)
        default: source = (p.givenName?.isEmpty == false ? p.givenName! : p.displayName)
        }
        guard let c = source.folding(options: .diacriticInsensitive, locale: .current).uppercased().first, c.isLetter else { return "#" }
        return String(c)
    }

    private func makeSections(_ list: [Person]) -> [(String, [Person])] {
        switch sort {
        case .firstName, .lastName:
            let grouped = Dictionary(grouping: list, by: letter(for:))
            return grouped.keys.sorted { a, b in
                if a == "#" { return false }
                if b == "#" { return true }
                return a < b
            }.map { ($0, grouped[$0]!) }
        case .dateAdded:
            var order: [String] = []
            var buckets: [String: [Person]] = [:]
            for p in list {
                let t = p.addedSectionTitle
                if buckets[t] == nil { order.append(t) }
                buckets[t, default: []].append(p)
            }
            order.removeAll { $0 == Self.beforeContax }
            if buckets[Self.beforeContax] != nil { order.append(Self.beforeContax) }
            return order.map { ($0, buckets[$0]!) }
        case .recentlyContacted: return list.isEmpty ? [] : [("Recently contacted", list)]
        }
    }

    static let beforeContax = "Before Contax"

    private var isEditing: Bool { editMode.isEditing }
    private var selectedPeople: [Person] { people.filter { selection.contains($0.objectID) } }

    // MARK: Body

    var body: some View {
        Group {
            if showMap {
                PeopleMapView(embedded: true)
            } else {
                listBody
            }
        }
        .navigationTitle("People")
        .toolbar {
            if !isEditing {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        PeopleMapTip().invalidate(reason: .actionPerformed)
                        withAnimation(.smooth) { showMap.toggle() }
                    } label: {
                        Image(systemName: showMap ? "list.bullet" : "map")
                    }
                    .accessibilityLabel(showMap ? "Show list" : "Show map")
                    .popoverTip(PeopleMapTip())
                }
            }
        }
    }

    @ViewBuilder private var listBody: some View {
        let interval = Perf.begin("People.body")
        let filtered = filteredPeople()
        let sections = makeSections(filtered)
        let _ = Perf.end(interval, "\(filtered.count) of \(people.count)")
        ScrollViewReader { proxy in
            // A real binding: iOS only selects rows in edit mode, so normal taps still open people.
            // (A constant binding outside edit mode swallowed every tap.)
            List(selection: $selection) {
                Section {
                    ContactAccessBanner()
                    if query.isEmpty, !isEditing { PeopleAttentionRows(peopleCount: people.count) }
                    filterChips.tourAnchor(.peopleTab)
                    if query.isEmpty, !isEditing { MostContactedRow() }
                }
                .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)

                ForEach(sections, id: \.0) { title, members in
                    Section {
                        ForEach(members) { p in
                            row(p).tag(p.objectID)
                        }
                    } header: {
                        Text(title).id(title)
                    } footer: {
                        if sort == .dateAdded && title == Self.beforeContax {
                            Text("iOS doesn't record when contacts were added. These were in Contacts before you installed Contax; their order comes from your Contacts database.")
                        }
                    }
                }

                if !filtered.isEmpty {
                    Section {
                        Text("\(filtered.count) \(filtered.count == 1 ? "person" : "people")")
                            .font(.footnote).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                        if !archivedPeople.isEmpty {
                            NavigationLink(value: Route.archived) {
                                Label("Archived (\(archivedPeople.count))", systemImage: "archivebox")
                                    .font(.subheadline)
                            }
                        }
                    }
                    .listRowBackground(Color.clear)
                }
            }
            .listStyle(.insetGrouped)
            .overlay(alignment: .trailing) {
                if !isEditing, sort == .firstName || sort == .lastName, sections.count > 4 {
                    LetterScrubber(letters: sections.map(\.0)) { l in
                        proxy.scrollTo(l, anchor: .top)
                    }
                    .padding(.trailing, 2)
                }
            }
            .overlay {
                if people.isEmpty { emptyState }
                else if filtered.isEmpty { ContentUnavailableView.search(text: query) }
            }
        }
        .environment(\.editMode, $editMode)
        .sensoryFeedback(.success, trigger: archiveTick)
        .navigationTitle("People")
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "Filter people")
        .refreshable { await sync.syncContacts() }
        .toolbar { toolbar }
        .confirmationDialog(deleteTitle, isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Back up as vCard, then delete") { backupThenDelete() }
            Button("Delete \(pendingDelete.count)", role: .destructive) { performDelete() }
            Button("Cancel", role: .cancel) { pendingDelete = [] }
        } message: {
            Text("Deleted people are removed from Contax on all your devices\(prefs.writeBackToContacts && prefs.propagateDeletes ? " and from Apple Contacts" : ""). A backup keeps a copy you can re-import.")
        }
        .sheet(item: $backupItem, onDismiss: performDelete) { item in
            ActivityView(items: [item.url]).presentationDetents([.medium, .large])
        }
    }

    private var deleteTitle: String {
        pendingDelete.count == 1 ? "Delete this person?" : "Delete \(pendingDelete.count) people?"
    }

    // MARK: Rows

    @ViewBuilder
    private func row(_ p: Person) -> some View {
        let content = PersonRow(person: p, detail: detail(for: p))
        Group {
            if isEditing {
                content
            } else {
                NavigationLink(value: Route.person(p.objectID)) { content }
                    .modifier(PeopleZoomSource(id: p.objectID, namespace: zoomNS))
            }
        }
        .accessibilityActions {
            if let number = p.phoneList.first?.value {
                Button("Call") { Communicator.call(number, person: p) }
                Button("Message") { PeopleActions.message(p) }
            }
            Button(p.isFavorite ? "Unfavorite" : "Favorite") { PeopleActions.toggleFavorite(p) }
            Button("Archive") { archive(p) }
            Button("Delete") { askDelete([p]) }
        }
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            if let number = p.phoneList.first?.value {
                Button { Communicator.call(number, person: p) } label: { Label("Call", systemImage: "phone.fill") }
                    .tint(.green)
                Button { PeopleActions.message(p) } label: { Label("Message", systemImage: "message.fill") }
                    .tint(.blue)
            }
        }
        .swipeActions(edge: .trailing) {
            Button(role: .destructive) { askDelete([p]) } label: { Label("Delete", systemImage: "trash") }
            Button { archive(p) } label: { Label("Archive", systemImage: "archivebox") }
                .tint(.gray)
            Button { PeopleActions.toggleFavorite(p) } label: {
                Label(p.isFavorite ? "Unfavorite" : "Favorite", systemImage: p.isFavorite ? "star.slash" : "star.fill")
            }
            .tint(.yellow)
        }
        .contextMenu {
            if let number = p.phoneList.first?.value {
                Button { Communicator.call(number, person: p) } label: { Label("Call", systemImage: "phone") }
                Button { PeopleActions.message(p) } label: { Label("Message", systemImage: "message") }
            }
            if let email = p.emailList.first?.value {
                Button { Communicator.openMail(email) } label: { Label("Email", systemImage: "envelope") }
            }
            Button { PeopleActions.toggleFavorite(p) } label: {
                Label(p.isFavorite ? "Remove from Favorites" : "Add to Favorites", systemImage: p.isFavorite ? "star.slash" : "star")
            }
            Button { router.sheet = .addToGroups([p.objectID]) } label: { Label("Add to Groups", systemImage: "square.stack.3d.up") }
            Button { router.sheet = .introduce(p.objectID) } label: { Label("Introduce", systemImage: "point.3.connected.trianglepath.dotted") }
            Divider()
            Button(role: .destructive) { askDelete([p]) } label: { Label("Delete", systemImage: "trash") }
        }
    }

    private func detail(for p: Person) -> String? {
        switch sort {
        case .dateAdded:
            guard p.isAddedDateKnown, let d = p.createdAt else { return nil }
            return "Added \(d.formatted(.relative(presentation: .named)))"
        case .recentlyContacted:
            return p.lastTouch == .distantPast ? nil : "Last contact \(p.lastTouch.formatted(.relative(presentation: .named)))"
        default:
            if filter == .incomplete {
                return "Missing " + p.completeness.missing.prefix(3).joined(separator: ", ").lowercased()
            }
            return nil
        }
    }

    // MARK: Filter chips

    private var filterChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                chip("All", symbol: nil, .all)
                chip("Favorites", symbol: "star.fill", .favorites, tint: .yellow)
                chip("Incomplete", symbol: "circle.dashed", .incomplete, tint: .orange)
                chip("New", symbol: "sparkles", .recent, tint: .teal)
                if prefs.showAccessLevels {
                    ForEach(circles) { c in
                        chip(c.displayName, symbol: c.symbol, .circle(c.objectID), tint: c.color)
                    }
                }
            }
            .padding(.horizontal, 16)
        }
        .scrollClipDisabled()
    }

    private func chip(_ title: String, symbol: String?, _ value: PeopleFilter, tint: Color = .accentColor) -> some View {
        Button {
            withAnimation(.snappy) { filter = (filter == value && value != .all) ? .all : value }
        } label: {
            Chip(title: title, symbol: symbol, tint: tint, selected: filter == value)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(filter == value ? .isSelected : [])
    }

    // MARK: Toolbar

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            if isEditing {
                Button("Done") { withAnimation { editMode = .inactive; selection = [] } }
            } else {
                Menu {
                    Picker("Sort by", selection: $sort) {
                        ForEach(PeopleSort.allCases) { s in Label(s.title, systemImage: s.symbol).tag(s) }
                    }
                    if sort == .dateAdded {
                        Picker("Order", selection: $addedOldestFirst) {
                            Label("Newest First", systemImage: "arrow.down").tag(false)
                            Label("Oldest First", systemImage: "arrow.up").tag(true)
                        }
                    }
                    Divider()
                    Button { withAnimation { editMode = .active } } label: { Label("Select", systemImage: "checkmark.circle") }
                    Button { router.push(.insights) } label: { Label("Insights", systemImage: "chart.bar") }
                    Button { router.push(.upcoming) } label: { Label("Upcoming Birthdays", systemImage: "gift") }
                    Section("Clean Up") {
                        Button { router.requirePremium(.duplicates) { router.push(.duplicates) } } label: {
                            Label("Duplicates", systemImage: "person.2.badge.gearshape")
                        }
                        Button { withAnimation(.snappy) { filter = .incomplete } } label: {
                            Label("Incomplete", systemImage: "circle.dashed")
                        }
                        Button { router.push(.cleanup) } label: { Label("Fix Formatting", systemImage: "wand.and.stars") }
                        Button { router.push(.archived) } label: {
                            Label(archivedPeople.isEmpty ? "Archived" : "Archived (\(archivedPeople.count))", systemImage: "archivebox")
                        }
                    }
                } label: {
                    Image(systemName: "line.3.horizontal.decrease.circle")
                }
                .accessibilityLabel("Sort, filter and clean up")
            }
        }
        ToolbarItem(placement: .topBarTrailing) {
            if !isEditing {
                Menu {
                    Button { router.sheet = .quickAdd(prefill: nil) } label: { Label("Quick Add", systemImage: "bolt.fill") }
                    Button { router.sheet = .newPerson(prefill: nil) } label: { Label("Full Contact", systemImage: "person.crop.circle.badge.plus") }
                    Button {
                        router.requirePremium(.cardScanning) { router.sheet = .scanCards }
                    } label: { Label("Scan Business Card", systemImage: "camera.viewfinder") }
                    Button { router.sheet = .speakToAdd } label: { Label("Speak to Add", systemImage: "waveform") }
                    Button { router.sheet = .nearbySwap } label: { Label("Swap Cards Nearby", systemImage: "iphone.radiowaves.left.and.right") }
                    Button { router.sheet = .nfcScan } label: { Label("Tap an NFC Card", systemImage: "wave.3.right") }
                    Button { router.sheet = .calendarImport } label: { Label("From Calendar Event", systemImage: "calendar.badge.plus") }
                    Divider()
                    Button {
                        router.requirePremium(.conferenceMode) { router.sheet = .conference }
                    } label: { Label("Conference Mode", systemImage: "ticket.fill") }
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("Add person")
                .tourAnchor(.addButton)
            }
        }
        if isEditing {
            ToolbarItemGroup(placement: .bottomBar) {
                Button { router.sheet = .addToGroups(Array(selection)) } label: { Image(systemName: "square.stack.3d.up.badge.automatic") }
                    .accessibilityLabel("Add to groups")
                    .disabled(selection.isEmpty)
                Spacer()
                if !selection.isEmpty {
                    ShareToTeamButton(people: selectedPeople, title: "\(selection.count) people")
                    Spacer()
                    if let url = ExportService.vCardFile(for: selectedPeople, name: "Contax Export") {
                        ShareLink(item: url) { Image(systemName: "square.and.arrow.up") }
                            .accessibilityLabel("Export vCard")
                    }
                } else {
                    Text("Select people").font(.footnote).foregroundStyle(.secondary)
                }
                Spacer()
                Button(role: .destructive) { askDelete(selectedPeople) } label: { Image(systemName: "trash") }
                    .accessibilityLabel("Delete selected")
                    .disabled(selection.isEmpty)
            }
        }
    }

    // MARK: Delete flow

    private func archive(_ p: Person) {
        withAnimation(.spring(duration: 0.35)) {
            p.isArchived = true
            ctx.saveIfNeeded()
        }
        archiveTick += 1
        router.show(toast: "Archived \(p.firstName) — find them under Archived")
    }

    private func askDelete(_ list: [Person]) {
        pendingDelete = list.map(\.objectID)
        confirmDelete = true
    }

    private func backupThenDelete() {
        let list = pendingDelete.compactMap { try? ctx.existingObject(with: $0) as? Person }
        let name = "Contax Backup \(Date.now.formatted(.dateTime.year().month().day()))"
        let url = ExportService.vCardFile(for: list, name: name) ?? fallbackBackup(list, name: name)
        if let url { backupItem = BackupItem(url: url) } else { performDelete() }
    }

    private func fallbackBackup(_ list: [Person], name: String) -> URL? {
        let text = list.map { VCardCodec.encode($0.snapshot(), photoJPEG: $0.thumbnailData) }.joined()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name + ".vcf")
        do { try text.write(to: url, atomically: true, encoding: .utf8); return url } catch { return nil }
    }

    private func performDelete() {
        guard !pendingDelete.isEmpty else { return }
        let list = pendingDelete.compactMap { try? ctx.existingObject(with: $0) as? Person }.filter { !$0.isDeleted }
        pendingDelete = []
        guard !list.isEmpty else { return }
        withAnimation {
            PeopleActions.delete(list, in: ctx)
            selection.subtract(list.map(\.objectID))
        }
        router.show(toast: list.count == 1 ? "Deleted" : "Deleted \(list.count) people")
    }

    // MARK: Empty state

    private var emptyState: some View {
        ContentUnavailableView {
            Label("Your people live here", systemImage: "person.2.crop.square.stack")
        } description: {
            Text(AppleContactsSync.hasAccess
                 ? "Just met someone? Type, speak or scan — Contax fills in the rest."
                 : "Allow access to Contacts to bring in everyone you already know. Your contacts stay on your devices and in your iCloud.")
        } actions: {
            if !AppleContactsSync.hasAccess {
                Button("Allow Contacts Access") {
                    Task {
                        if await AppleContactsSync.shared.requestAccess() { await sync.syncContacts() }
                    }
                }
                .prominentButtonStyle()
            }
            Button("Quick Add") { router.sheet = .quickAdd(prefill: nil) }
                .glassButtonStyle()
        }
    }
}

// MARK: - Letter scrubber

/// Right-edge index you can drag along, like a photo-library scrubber.
struct LetterScrubber: View {
    let letters: [String]
    let onSelect: (String) -> Void
    @State private var active: String?

    var body: some View {
        GeometryReader { geo in
            VStack(spacing: 0) {
                ForEach(letters, id: \.self) { l in
                    Text(l)
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .foregroundStyle(active == l ? Color.white : Color.accentColor)
                        .frame(width: 18, height: max(12, min(18, geo.size.height / CGFloat(max(letters.count, 1)))))
                        .background(active == l ? Circle().fill(Color.accentColor) : nil)
                }
            }
            .padding(.vertical, 6)
            .glassCapsule(interactive: false)
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let rowHeight = geo.size.height / CGFloat(max(letters.count, 1))
                        let totalHeight = CGFloat(letters.count) * max(12, min(18, rowHeight)) + 12
                        let top = (geo.size.height - totalHeight) / 2
                        let idx = Int((value.location.y - top - 6) / max(12, min(18, rowHeight)))
                        let clamped = min(max(idx, 0), letters.count - 1)
                        let l = letters[clamped]
                        if l != active {
                            active = l
                            onSelect(l)
                            UISelectionFeedbackGenerator().selectionChanged()
                        }
                    }
                    .onEnded { _ in withAnimation { active = nil } }
            )
        }
        .frame(width: 24)
        .padding(.vertical, 80)
        .accessibilityHidden(true)
    }
}
