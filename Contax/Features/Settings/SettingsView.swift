import AppIntents
import AuthenticationServices
import CloudKit
import CoreData
import SwiftUI
import UniformTypeIdentifiers

/// Slim, searchable Settings. Top level is short; everything important is at most two taps away,
/// and typing ("backup", "birthday", "calendar") jumps straight to the right place.
struct SettingsView: View {
    @Environment(AppRouter.self) private var router
    @Environment(Preferences.self) private var prefs
    @Environment(PremiumStore.self) private var premium
    @Environment(SyncCoordinator.self) private var sync
    @Environment(\.managedObjectContext) private var ctx
    @Environment(\.colorScheme) private var scheme

    @FetchRequest(sortDescriptors: [NSSortDescriptor(key: "createdAt", ascending: true)], predicate: NSPredicate(format: "isMe == YES"))
    private var mes: FetchedResults<Person>

    @FetchRequest(sortDescriptors: []) private var intros: FetchedResults<IntroTemplate>

    @FetchRequest(sortDescriptors: [], predicate: NSPredicate(format: "statusRaw == 0 AND person != nil"))
    private var pendingUpdates: FetchedResults<ProposedUpdate>

    @State private var query = ""
    @State private var restoring = false
    @State private var openSetup: IntegrationKind?
    @State private var setup = SetupCenter.shared
    @State private var travelOn = TravelMonitor.isEnabled

    var body: some View {
        List {
            if !query.trimmingCharacters(in: .whitespaces).isEmpty {
                searchResults
            } else {
                profileHeader

                Section {
                    pageLink(.you)
                    pageLink(.circlesReminders)
                    NavigationLink { IntegrationsHubView() } label: {
                        HStack {
                            SettingsRow(symbol: "square.grid.2x2.fill", tint: .indigo, title: "Connected apps")
                            Spacer()
                            if !setup.attention.isEmpty {
                                Text("\(setup.attention.count)").font(.caption.weight(.bold)).foregroundStyle(.white)
                                    .padding(.horizontal, 7).padding(.vertical, 2).background(.orange, in: Capsule())
                                    .accessibilityLabel("\(setup.attention.count) need attention")
                            }
                        }
                    }
                    pageLink(.intelligence)
                    pageLink(.premium)
                    pageLink(.privacyData)
                }

                Section {
                    pageLink(.templates)
                    Toggle(isOn: $travelOn) {
                        VStack(alignment: .leading, spacing: 2) {
                            SettingsRow(symbol: "airplane", tint: .indigo, title: "Travel alerts")
                            Text("When you land somewhere, see who you know there").font(.caption).foregroundStyle(.secondary).padding(.leading, 42)
                        }
                    }
                    .onChange(of: travelOn) { _, on in TravelMonitor.shared.setEnabled(on) }
                }

                Section {
                    Button {
                        router.tab = .forYou
                        router.forYouPath = NavigationPath()
                        TourController.shared.start()
                    } label: {
                        SettingsRow(symbol: "sparkles.tv", tint: .accentColor, title: "Take the tour")
                    }
                    .buttonStyle(.plain)
                    pageLink(.advanced)
                } footer: {
                    Text("Contax \(Self.version)").frame(maxWidth: .infinity)
                }
            }
        }
        .navigationTitle("Settings")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "Search settings")
        .sheet(item: $openSetup, onDismiss: { Task { await setup.refresh() } }) { SetupSheet(kind: $0) }
        .task { await setup.refresh() }
    }

    static var version: String {
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "–"
        let b = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "–"
        return "\(v) (\(b))"
    }

    // MARK: Search

    @ViewBuilder private var searchResults: some View {
        let hits = SettingsRegistry.search(query)
        let features = FeatureCatalog.search(query)
        if hits.isEmpty && features.isEmpty {
            ContentUnavailableView.search(text: query)
        } else {
            if !hits.isEmpty {
                Section("Settings") {
                    ForEach(hits) { entry in entryRow(entry) }
                }
            }
            if !features.isEmpty {
                Section("Features") {
                    ForEach(features) { FeatureRow(feature: $0) }
                }
            }
        }
    }

    @ViewBuilder private func entryRow(_ entry: SettingsEntry) -> some View {
        let label = VStack(alignment: .leading, spacing: 2) {
            SettingsRow(symbol: entry.symbol, tint: entry.tint, title: entry.title)
            if !entry.subtitle.isEmpty {
                Text(entry.subtitle).font(.caption).foregroundStyle(.secondary).padding(.leading, 42)
            }
        }
        switch entry.target {
        case .page(let page):
            NavigationLink { SettingsPageView(page: page) } label: { label }
        case .setup(let kind):
            Button { openSetup = kind } label: { label }.buttonStyle(.plain)
        case .route(let route):
            Button { router.push(route) } label: { label }.buttonStyle(.plain)
        case .shareCard:
            Button { router.sheet = .shareMe } label: { label }.buttonStyle(.plain)
        case .editMe:
            Button(action: editMe) { label }.buttonStyle(.plain)
        case .paywall:
            Button { router.sheet = .paywall(nil) } label: { label }.buttonStyle(.plain)
        case .showChecklist:
            Button { setup.checklistDismissed = false; router.tab = .forYou } label: { label }.buttonStyle(.plain)
        }
    }

    private func pageLink(_ page: SettingsPage) -> some View {
        NavigationLink { SettingsPageView(page: page) } label: {
            SettingsRow(symbol: page.symbol, tint: page.tint, title: page.title, detail: detail(for: page))
        }
    }

    private func detail(for page: SettingsPage) -> String? {
        switch page {
        case .circles: prefs.showAccessLevels ? nil : "Hidden"
        case .notifications: prefs.dateReminders ? "On" : "Off"
        case .layout: "\(prefs.visibleSections.count) sections"
        case .privacy: prefs.appLock ? "Locked" : nil
        case .sync: sync.statusLine
        case .intelligence: CloudAI.userEnabled ? "On device + Gemini" : "On device"
        case .premium: premium.isPremium ? "Active" : nil
        case .templates: "\(MessageTemplateStore.shared.templates.count + intros.count)"
        case .circlesReminders: prefs.dateReminders ? nil : "Reminders off"
        default: nil
        }
    }

    // MARK: Sections

    private var profileHeader: some View {
        Section {
            Button(action: editMe) {
                HStack(spacing: Spacing.m) {
                    if let me = mes.first {
                        AvatarView(person: me, size: 58)
                    } else {
                        AvatarView(initials: String(prefs.userName.prefix(1)), seed: prefs.userName, size: 58)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(mes.first?.displayName ?? (prefs.userName.isEmpty ? "Set up your card" : prefs.userName))
                            .font(.title3.weight(.semibold)).foregroundStyle(.primary)
                        Text("Your contact card").font(.subheadline).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                }
            }
            .buttonStyle(.plain)
        }
    }

    private func editMe() {
        let me = mes.first ?? {
            let p = Person(context: ctx)
            p.isMe = true
            let parts = prefs.userName.split(separator: " ").map(String.init)
            p.givenName = parts.first ?? ""
            p.familyName = parts.dropFirst().joined(separator: " ")
            ctx.saveIfNeeded()
            return p
        }()
        router.sheet = .editPerson(me.objectID)
    }

}

// MARK: - Pages

enum SettingsPage: String, Hashable, CaseIterable {
    case you, circlesReminders, premium, privacyData, advanced
    case circles, notifications, layout, intros, cardProfiles, intelligence, privacy, data, sync, appleIntegrations, updates, appearance, templates

    var title: String {
        switch self {
        case .you: "You"
        case .circlesReminders: "Circles & reminders"
        case .premium: "Premium"
        case .privacyData: "Privacy & data"
        case .advanced: "Advanced"
        case .circles: "Circles"
        case .notifications: "Notifications"
        case .layout: "Contact layout"
        case .intros: "Introduction templates"
        case .cardProfiles: "My card profiles"
        case .intelligence: "Intelligence"
        case .privacy: "Privacy & security"
        case .data: "Your data"
        case .sync: "iCloud & Contacts sync"
        case .appleIntegrations: "Integration details"
        case .updates: "Keeping people current"
        case .appearance: "Appearance"
        case .templates: "Templates"
        }
    }

    var symbol: String {
        switch self {
        case .you: "person.crop.circle.fill"
        case .circlesReminders: "circle.hexagongrid.fill"
        case .premium: "crown.fill"
        case .privacyData: "hand.raised.fill"
        case .advanced: "gearshape.2.fill"
        case .circles: "circle.hexagongrid.fill"
        case .notifications: "bell.badge.fill"
        case .layout: "rectangle.stack.fill"
        case .intros: "point.3.connected.trianglepath.dotted"
        case .cardProfiles: "person.crop.rectangle.stack.fill"
        case .intelligence: "sparkles"
        case .privacy: "hand.raised.fill"
        case .data: "externaldrive.fill"
        case .sync: "arrow.triangle.2.circlepath.icloud.fill"
        case .appleIntegrations: "gearshape.2.fill"
        case .updates: "sparkles"
        case .appearance: "circle.lefthalf.filled"
        case .templates: "text.badge.star"
        }
    }

    var tint: Color {
        switch self {
        case .you: .blue
        case .circlesReminders: .pink
        case .premium: .orange
        case .privacyData: .blue
        case .advanced: .gray
        case .circles: .pink
        case .notifications: .red
        case .layout: .indigo
        case .intros: .teal
        case .cardProfiles: .orange
        case .intelligence: .purple
        case .privacy: .blue
        case .data: .green
        case .sync: .blue
        case .appleIntegrations: .gray
        case .updates: .mint
        case .appearance: .gray
        case .templates: .teal
        }
    }
}

struct SettingsPageView: View {
    let page: SettingsPage

    var body: some View {
        switch page {
        case .you: YouSettingsPage()
        case .circlesReminders: CirclesRemindersPage()
        case .premium: PremiumSettingsPage()
        case .privacyData: PrivacyDataPage()
        case .advanced: AdvancedSettingsPage()
        case .circles: CirclesSettingsView()
        case .notifications: NotificationSettingsView()
        case .layout: ContactTemplateSettingsView()
        case .intros: IntroTemplatesView()
        case .cardProfiles: MeProfilesView()
        case .intelligence: Form { IntelligenceSettingsSection() }.navigationTitle("Intelligence").navigationBarTitleDisplayMode(.inline)
        case .privacy: PrivacySettingsView()
        case .data: DataSettingsPage()
        case .sync: SyncSettingsView()
        case .appleIntegrations: Form { IntegrationsSettingsSection() }.navigationTitle("Integration details")
        case .updates: UpdatesSettingsPage()
        case .appearance: AppearanceSettingsPage()
        case .templates: TemplatesSettingsPage()
        }
    }
}

struct AppearanceSettingsPage: View {
    @Environment(Preferences.self) private var prefs
    var body: some View {
        @Bindable var prefs = prefs
        Form {
            Picker("Appearance", selection: $prefs.appearance) {
                ForEach(AppearanceMode.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        }
        .navigationTitle("Appearance")
    }
}

struct UpdatesSettingsPage: View {
    var body: some View {
        Form { UpdatesSettingsSection() }
            .navigationTitle("Keeping people current")
    }
}

/// Export, import, duplicates, archive, cleanup and shared collections.
struct DataSettingsPage: View {
    @Environment(AppRouter.self) private var router
    @Environment(PremiumStore.self) private var premium
    @FetchRequest(sortDescriptors: [], predicate: DataStore.activePeoplePredicate)
    private var people: FetchedResults<Person>
    @State private var showImporter = false
    @State private var exportItem: SettingsExportItem?

    var body: some View {
        List {
            Section("Export & import") {
                Button {
                    if let url = ExportService.vCardFile(for: Array(people), name: "Contax Contacts") { exportItem = SettingsExportItem(url: url) }
                } label: { SettingsRow(symbol: "square.and.arrow.up", tint: .green, title: "Export all as vCard") }
                Button {
                    if let url = ExportService.csvFile(for: Array(people), name: "Contax Contacts") { exportItem = SettingsExportItem(url: url) }
                } label: { SettingsRow(symbol: "tablecells", tint: .green, title: "Export all as CSV") }
                Button { showImporter = true } label: {
                    SettingsRow(symbol: "square.and.arrow.down", tint: .blue, title: "Import vCard file")
                }
            }
            Section("Tidy up") {
                Button { router.requirePremium(.duplicates) { router.push(.duplicates) } } label: {
                    HStack { SettingsRow(symbol: "person.2.badge.gearshape.fill", tint: .purple, title: "Find duplicates"); if !premium.isPremium { PremiumBadge() } }
                }
                Button { router.push(.cleanup) } label: {
                    SettingsRow(symbol: "sparkles.rectangle.stack.fill", tint: .mint, title: "Clean up")
                }
                Button { router.push(.archived) } label: {
                    SettingsRow(symbol: "archivebox.fill", tint: .brown, title: "Archived people")
                }
                Button { router.push(.sharedCollections) } label: {
                    SettingsRow(symbol: "person.3.sequence.fill", tint: .teal, title: "Shared with me")
                }
            }
        }
        .buttonStyle(.plain)
        .navigationTitle("Your data")
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.vCard]) { result in
            guard case .success(let url) = result else { return }
            let copy = FileManager.default.temporaryDirectory.appendingPathComponent(url.lastPathComponent)
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            try? FileManager.default.removeItem(at: copy)
            if (try? FileManager.default.copyItem(at: url, to: copy)) != nil {
                router.sheet = .importVCard(copy)
            }
        }
        .sheet(item: $exportItem) { item in
            SettingsActivitySheet(items: [item.url])
        }
    }
}

// MARK: - Search registry

struct SettingsEntry: Identifiable {
    enum Target {
        case page(SettingsPage)
        case setup(IntegrationKind)
        case route(Route)
        case shareCard, editMe, paywall, showChecklist
    }

    var id: String { title }
    let title: String
    var subtitle: String = ""
    let keywords: [String]
    let symbol: String
    let tint: Color
    let target: Target
}

enum SettingsRegistry {
    static let entries: [SettingsEntry] = {
        var e: [SettingsEntry] = [
            .init(title: "Your card", subtitle: "Name, photo and details about you", keywords: ["me", "profile", "my contact", "name", "photo"], symbol: "person.crop.circle.fill", tint: .blue, target: .editMe),
            .init(title: "Share my card", subtitle: "QR code, link or vCard", keywords: ["qr", "share", "vcard", "business card"], symbol: "qrcode", tint: .blue, target: .shareCard),
            .init(title: "NameDrop & my iPhone card", subtitle: "Share your Contax card with NameDrop and AirDrop", keywords: ["namedrop", "airdrop", "my card", "my info", "iphone card", "tap", "nearby"], symbol: "iphone.radiowaves.left.and.right", tint: .teal, target: .shareCard),
            .init(title: "NFC business card", subtitle: "Write your card to an NFC tag, or read one", keywords: ["nfc", "tag", "sticker", "popl", "linq", "blinq", "tap"], symbol: "wave.3.right", tint: .teal, target: .shareCard),
            .init(title: "Ask how we met", subtitle: "A nudge when someone new lands in your contacts", keywords: ["how we met", "new contact", "namedrop", "just met"], symbol: "sparkles", tint: .orange, target: .shareCard),
            .init(title: "Premium", subtitle: "Subscription and restore purchases", keywords: ["subscribe", "upgrade", "restore", "purchase", "pro"], symbol: "crown.fill", tint: .orange, target: .paywall),
            .init(title: "Circles", subtitle: "Rename circles and how often to check in", keywords: ["access level", "core", "orbit", "network", "cadence", "rhythm", "check in", "reconnect"], symbol: "circle.hexagongrid.fill", tint: .pink, target: .page(.circles)),
            .init(title: "Birthday & anniversary reminders", subtitle: "When and how far ahead", keywords: ["birthday", "anniversary", "dates", "remind", "notification", "alert"], symbol: "gift.fill", tint: .red, target: .page(.notifications)),
            .init(title: "After-call takeaways", subtitle: "A nudge to jot notes after calls", keywords: ["call", "takeaway", "follow up", "notes"], symbol: "phone.arrow.up.right.fill", tint: .green, target: .page(.notifications)),
            .init(title: "Contact layout", subtitle: "Reorder or hide sections on a person", keywords: ["template", "sections", "fields", "layout", "customise", "customize", "order"], symbol: "rectangle.stack.fill", tint: .indigo, target: .page(.layout)),
            .init(title: "Introduction templates", subtitle: "Your intro email wording", keywords: ["intro", "introduce", "template", "email"], symbol: "point.3.connected.trianglepath.dotted", tint: .teal, target: .page(.intros)),
            .init(title: "Templates", subtitle: "Message and introduction templates, contact layout", keywords: ["template", "message", "canned", "reply", "snippet", "layout"], symbol: "text.badge.star", tint: .teal, target: .page(.templates)),
            .init(title: "Travel alerts", subtitle: "See who you know when you land somewhere", keywords: ["travel", "trip", "city", "abroad", "nearby", "location", "alert"], symbol: "airplane", tint: .indigo, target: .page(.appleIntegrations)),
            .init(title: "My card profiles", subtitle: "Personal and professional versions of you", keywords: ["personal", "professional", "profile", "share"], symbol: "person.crop.rectangle.stack.fill", tint: .orange, target: .page(.cardProfiles)),
            .init(title: "Appearance", subtitle: "Light, dark or automatic", keywords: ["dark mode", "light mode", "theme", "appearance"], symbol: "circle.lefthalf.filled", tint: .gray, target: .page(.appearance)),
            .init(title: "Face ID lock", subtitle: "Require Face ID to open Contax", keywords: ["lock", "face id", "passcode", "security", "privacy"], symbol: "faceid", tint: .blue, target: .page(.privacy)),
            .init(title: "Remember where I met people", subtitle: "Save the place when you add someone", keywords: ["location", "where", "met", "place", "gps"], symbol: "mappin.and.ellipse", tint: .blue, target: .page(.privacy)),
            .init(title: "Export contacts", subtitle: "vCard or CSV", keywords: ["export", "backup", "vcard", "csv", "download"], symbol: "square.and.arrow.up", tint: .green, target: .page(.data)),
            .init(title: "Import a vCard", keywords: ["import", "vcf", "vcard", "file"], symbol: "square.and.arrow.down", tint: .blue, target: .page(.data)),
            .init(title: "Find duplicates", keywords: ["duplicate", "merge", "clean"], symbol: "person.2.badge.gearshape.fill", tint: .purple, target: .page(.data)),
            .init(title: "Clean up contacts", subtitle: "Fix formatting and empty contacts", keywords: ["cleanup", "clean up", "tidy", "fix", "format"], symbol: "sparkles.rectangle.stack.fill", tint: .mint, target: .route(.cleanup)),
            .init(title: "Archived people", keywords: ["archive", "expired", "temporary", "restore"], symbol: "archivebox.fill", tint: .brown, target: .route(.archived)),
            .init(title: "Shared with me", keywords: ["shared", "team", "family", "collection"], symbol: "person.3.sequence.fill", tint: .teal, target: .route(.sharedCollections)),
            .init(title: "Updates to review", subtitle: "Job and detail changes waiting for you", keywords: ["updates", "changes", "job", "title", "review"], symbol: "sparkles", tint: .mint, target: .route(.updates)),
            .init(title: "Keeping people current", subtitle: "Web updates, calendar signals, message tracking", keywords: ["exa", "enrich", "web", "linkedin", "fresh", "stale", "messages", "track", "automation"], symbol: "arrow.triangle.2.circlepath", tint: .mint, target: .page(.updates)),
            .init(title: "Intelligence", subtitle: "On-device AI and the Gemini fallback", keywords: ["ai", "gemini", "apple intelligence", "smart", "model", "llm"], symbol: "sparkles", tint: .purple, target: .page(.intelligence)),
            .init(title: "Connected apps", subtitle: "Everything Contax connects to", keywords: ["integrations", "connections", "apps", "hub"], symbol: "square.grid.3x3.fill", tint: .indigo, target: .route(.integrations)),
            .init(title: "iCloud & Contacts sync", subtitle: "Status, write-back, notes and links", keywords: ["sync", "icloud", "cloudkit", "contacts app", "write back", "notes", "reset", "links", "advanced"], symbol: "arrow.triangle.2.circlepath.icloud.fill", tint: .blue, target: .page(.sync)),
            .init(title: "Setup checklist", keywords: ["setup", "getting started", "checklist", "onboarding"], symbol: "checklist", tint: .accentColor, target: .showChecklist),
        ]
        for kind in IntegrationKind.allCases {
            e.append(.init(title: kind.title, subtitle: kind.blurb, keywords: keywords(for: kind), symbol: kind.symbol, tint: kind.tint, target: .setup(kind)))
        }
        return e
    }()

    static func keywords(for kind: IntegrationKind) -> [String] {
        switch kind {
        case .contacts: ["contacts", "address book", "permission", "access"]
        case .icloud: ["icloud", "sync", "devices", "account"]
        case .circles: ["circles", "sort", "close"]
        case .notifications: ["notifications", "alerts", "birthday", "push"]
        case .calendar: ["calendar", "meetings", "events", "up next", "touchpoints"]
        case .reminders: ["reminders", "follow up", "todo", "tasks"]
        case .callerID: ["caller id", "phone", "incoming call", "identification"]
        case .widgets: ["widget", "home screen", "lock screen"]
        case .shortcuts: ["shortcuts", "siri", "automation", "voice"]
        case .focus: ["focus", "work", "do not disturb", "filter"]
        case .liveActivities: ["live activity", "dynamic island", "lock screen", "meeting brief"]
        case .backup: ["backup", "icloud drive", "files", "restore"]
        case .webUpdates: ["exa", "web", "linkedin", "job change", "enrich"]
        case .advancedAI: ["ai", "gemini", "cloud", "advanced"]
        }
    }

    static func search(_ query: String) -> [SettingsEntry] {
        let words = query.folded.split(separator: " ").map(String.init).filter { !$0.isEmpty }
        guard !words.isEmpty else { return [] }
        return entries.filter { entry in
            let hay = ([entry.title, entry.subtitle] + entry.keywords).joined(separator: " ").folded
            return words.allSatisfy { hay.contains($0) }
        }
    }
}

struct SettingsExportItem: Identifiable { let id = UUID(); let url: URL }

/// Settings list row with a coloured icon tile.
struct SettingsRow: View {
    let symbol: String
    let tint: Color
    let title: String
    var detail: String? = nil

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .background(tint.gradient, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            Text(title).foregroundStyle(.primary)
            if let detail {
                Spacer()
                Text(detail).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .contentShape(Rectangle())
    }
}

struct SettingsActivitySheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}
