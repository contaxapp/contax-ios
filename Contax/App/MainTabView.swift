import CoreData
import SwiftUI

struct MainTabView: View {
    @Environment(AppRouter.self) private var router
    @Environment(ConferenceMode.self) private var conference
    @Environment(\.managedObjectContext) private var ctx

    var body: some View {
        @Bindable var router = router
        TabView(selection: $router.tab) {
            Tab("For You", systemImage: "sparkles", value: AppTab.forYou) {
                NavigationStack(path: $router.forYouPath) {
                    ForYouView().routeDestinations()
                }
                .providesZoomNamespace()
            }
            Tab("People", systemImage: "person.2.fill", value: AppTab.people) {
                NavigationStack(path: $router.peoplePath) {
                    PeopleListView().routeDestinations()
                }
                .providesZoomNamespace()
            }
            Tab("Groups", systemImage: "square.stack.3d.up.fill", value: AppTab.groups) {
                NavigationStack(path: $router.groupsPath) {
                    GroupsListView().routeDestinations()
                }
                .providesZoomNamespace()
            }
            Tab(value: AppTab.search, role: .search) {
                NavigationStack(path: $router.searchPath) {
                    SearchView().routeDestinations()
                }
                .providesZoomNamespace()
            }
        }
        .modifier(TabChrome(conferenceActive: conference.isActive, conferenceName: conference.activeGroup?.displayName))
        .sheet(item: $router.sheet) { sheet in
            SheetHost(sheet: sheet)
                .environment(\.managedObjectContext, ctx)
        }
    }
}

/// iOS 26: minimise the tab bar on scroll and show Conference Mode as a bottom accessory.
private struct TabChrome: ViewModifier {
    let conferenceActive: Bool
    let conferenceName: String?

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            if conferenceActive {
                content
                    .tabBarMinimizeBehavior(.onScrollDown)
                    .tabViewBottomAccessory { ConferenceAccessory(name: conferenceName ?? "Event") }
            } else {
                content.tabBarMinimizeBehavior(.onScrollDown)
            }
        } else {
            content.safeAreaInset(edge: .bottom) {
                if conferenceActive {
                    ConferenceAccessory(name: conferenceName ?? "Event")
                        .padding(.horizontal)
                        .padding(.bottom, 4)
                        .glassCapsule()
                        .padding(.horizontal)
                }
            }
        }
    }
}

struct ConferenceAccessory: View {
    let name: String
    @Environment(AppRouter.self) private var router

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "ticket.fill").foregroundStyle(.purple)
            VStack(alignment: .leading, spacing: 0) {
                Text("Conference Mode").font(.caption2).foregroundStyle(.secondary)
                Text(name).font(.subheadline.weight(.semibold)).lineLimit(1)
            }
            Spacer()
            Button { router.sheet = .quickAdd(prefill: nil) } label: { Image(systemName: "plus") }
                .accessibilityLabel("Add person to \(name)")
            Button { router.sheet = .scanCards } label: { Image(systemName: "camera.viewfinder") }
                .accessibilityLabel("Scan card")
            Button { router.sheet = .conference } label: { Image(systemName: "ellipsis") }
                .accessibilityLabel("Conference options")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
    }
}

// MARK: - Route destinations

extension View {
    func routeDestinations() -> some View {
        navigationDestination(for: Route.self) { route in
            RouteDestination(route: route)
        }
    }
}

struct RouteDestination: View {
    let route: Route
    @Environment(\.managedObjectContext) private var ctx

    var body: some View {
        content
            .navigationBarTitleDisplayMode(.inline) // large titles only on tab roots
            .zoomDestination(route)
    }

    @ViewBuilder
    private var content: some View {
        switch route {
        case .person(let id):
            if let p = try? ctx.existingObject(with: id) as? Person, !p.isDeleted { PersonDetailView(person: p) } else { missing }
        case .group(let id):
            if let g = try? ctx.existingObject(with: id) as? ContactGroup, !g.isDeleted { GroupDetailView(group: g) } else { missing }
        case .settings: SettingsView()
        case .insights: InsightsView()
        case .duplicates: DuplicatesView()
        case .sharedCollections: SharedCollectionsView()
        case .sharedCollection(let id):
            if let c = try? ctx.existingObject(with: id) as? SharedCollection { SharedCollectionDetailView(collection: c) } else { missing }
        case .incomplete: PeopleCollectionView(kind: .incomplete)
        case .upcoming: AllBirthdaysView()
        case .reconnect: PeopleCollectionView(kind: .reconnect)
        case .history(let id):
            if let p = try? ctx.existingObject(with: id) as? Person { HistoryView(person: p) } else { missing }
        case .orbit: OrbitView()
        case .yearInPeople: YearInPeopleView()
        case .namePractice: NamePracticeView()
        case .namePracticeFrom(let source): NamePracticeView(source: source)
        case .cleanup: CleanupView()
        case .archived: ArchivedPeopleView()
        case .updates: UpdatesView()
        case .peopleMap: PeopleMapView()
        case .integrations: IntegrationsHubView()
        }
    }

    private var missing: some View {
        ContentUnavailableView("Not Found", systemImage: "questionmark.circle", description: Text("This item was deleted or moved."))
    }
}

// MARK: - Sheets

struct SheetHost: View {
    let sheet: Sheet
    @Environment(\.managedObjectContext) private var ctx

    private func object<T: NSManagedObject>(_ id: NSManagedObjectID, as: T.Type) -> T? {
        try? ctx.existingObject(with: id) as? T
    }

    var body: some View {
        switch sheet {
        case .quickAdd(let prefill):
            QuickAddSheet(prefill: prefill)
        case .newPerson(let prefill):
            NavigationStack { PersonEditorView(person: nil, prefill: prefill) }
        case .editPerson(let id):
            if let p = object(id, as: Person.self) { NavigationStack { PersonEditorView(person: p, prefill: nil) } }
        case .newGroup(let kind, let members):
            NavigationStack { GroupEditorView(group: nil, kind: kind, prefillMembers: members.compactMap { object($0, as: Person.self) }) }
        case .editGroup(let id):
            if let g = object(id, as: ContactGroup.self) { NavigationStack { GroupEditorView(group: g, kind: g.kind, prefillMembers: []) } }
        case .scanCards:
            CardScannerSheet()
        case .conference:
            ConferenceSheet()
        case .paywall(let feature):
            PaywallView(feature: feature)
        case .introduce(let id):
            if let p = object(id, as: Person.self) { IntroduceSheet(person: p) }
        case .groupMessage(let id):
            if let g = object(id, as: ContactGroup.self) { GroupMessageSheet(group: g) }
        case .addToGroups(let ids):
            AddToGroupsSheet(people: ids.compactMap { object($0, as: Person.self) })
        case .logInteraction(let id, let kind):
            if let p = object(id, as: Person.self) { LogInteractionSheet(person: p, kind: kind) }
        case .calendarImport:
            CalendarImportSheet()
        case .shareMe:
            ShareMeSheet()
        case .importVCard(let url):
            VCardImportSheet(url: url)
        case .openLink(let snapshot):
            ImportLinkSheet(snapshot: snapshot)
        case .speakToAdd:
            SpeakToAddSheet()
        case .inbox(let item):
            if item.kind == .whatsapp {
                WhatsAppImportSheet(source: .inbox(item))
            } else {
                InboxReviewSheet(item: item)
            }
        case .nearbySwap:
            NearbySwapSheet()
        case .respondToUpdate(let request):
            RespondToUpdateSheet(request: request)
        case .nfcScan:
            NFCScanSheet()
        case .nfcWrite:
            NFCWriteSheet()
        }
    }
}
