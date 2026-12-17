import CoreData
import SwiftUI

/// For You: "N updates to review" + quick "Still at Acme?" checks for people whose details are getting old.
struct UpdatesForYouSection: View {
    @Environment(AppRouter.self) private var router
    @FetchRequest(sortDescriptors: [], predicate: NSPredicate(format: "statusRaw == 0 AND person != nil"))
    private var pending: FetchedResults<ProposedUpdate>
    @FetchRequest(sortDescriptors: [NSSortDescriptor(key: "modifiedAt", ascending: true)], predicate: DataStore.activePeoplePredicate)
    private var people: FetchedResults<Person>
    @State private var skipped: Set<NSManagedObjectID> = []

    private var toVerify: [Person] {
        people.filter { $0.needsVerification && !skipped.contains($0.objectID) && $0.pendingUpdates.isEmpty }
            .sorted { ($0.accessLevel?.accessRank ?? 99) < ($1.accessLevel?.accessRank ?? 99) }
            .prefix(2).map { $0 }
    }

    var body: some View {
        if !pending.isEmpty || !toVerify.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                SectionTitle(title: "Keep people current", symbol: "checkmark.seal")
                if !pending.isEmpty {
                    Button { router.push(.updates) } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "sparkles").font(.title2).foregroundStyle(.tint)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(pending.count) \(pending.count == 1 ? "update" : "updates") to review")
                                    .font(.headline).foregroundStyle(.primary)
                                    .contentTransition(.numericText())
                                Text("New jobs, numbers and moves, with where they came from")
                                    .font(.subheadline).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                        }
                        .card()
                    }
                    .buttonStyle(.plain)
                }
                ForEach(toVerify) { p in
                    VerificationCard(person: p) { withAnimation(.snappy) { _ = skipped.insert(p.objectID) } }
                }
            }
        }
    }
}

/// "Still at Acme?" — Yes / Changed / Ask them.
struct VerificationCard: View {
    @ObservedObject var person: Person
    var onDone: () -> Void
    @Environment(\.managedObjectContext) private var ctx
    @State private var showChange = false
    @State private var showAsk = false
    @State private var newCompany = ""
    @State private var newTitle = ""
    @State private var newCity = ""
    @State private var confirmed = 0

    private var question: String {
        if let org = person.organization, !org.isEmpty { return "Is \(person.firstName) still at \(org)?" }
        if let city = person.city, !city.isEmpty { return "Is \(person.firstName) still in \(city)?" }
        return "Are \(person.firstName)'s details still right?"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                WarmthAvatar(person: person, size: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text(question).font(.headline)
                    Text(person.verifiedDescription).font(.caption).foregroundStyle(.secondary)
                }
            }
            HStack(spacing: 8) {
                Button("Yes") {
                    UpdateEngine.markVerified(person); ctx.saveIfNeeded(); confirmed += 1; onDone()
                }
                .buttonStyle(.borderedProminent)
                Button("Changed") {
                    newCompany = person.organization ?? ""; newTitle = person.jobTitle ?? ""; newCity = person.city ?? ""
                    showChange = true
                }
                .buttonStyle(.bordered)
                Button("Ask them") { showAsk = true }.buttonStyle(.bordered)
                Spacer()
                Button { onDone() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless).foregroundStyle(.secondary)
                    .accessibilityLabel("Not now")
            }
            .controlSize(.small)
        }
        .card()
        .sensoryFeedback(.success, trigger: confirmed)
        .sheet(isPresented: $showAsk) { AskForUpdateSheet(person: person) }
        .alert("What changed?", isPresented: $showChange) {
            TextField("Company", text: $newCompany)
            TextField("Title", text: $newTitle)
            TextField("City", text: $newCity)
            Button("Save") {
                var snap = PersonSnapshot(id: person.uuid)
                snap.organization = newCompany; snap.jobTitle = newTitle; snap.city = newCity
                let changes = UpdateEngine.diff(person, snap).filter { [.organization, .jobTitle, .city].contains($0.field) }
                for u in UpdateEngine.propose(changes, for: person, source: .notes, detail: "You confirmed") { UpdateEngine.accept(u) }
                UpdateEngine.markVerified(person)
                ctx.saveIfNeeded()
                onDone()
            }
            Button("Cancel", role: .cancel) {}
        }
    }
}

/// Settings: web updates (Exa), calendar touchpoints and message tracking.
struct UpdatesSettingsSection: View {
    @Environment(\.managedObjectContext) private var ctx
    @Environment(PremiumStore.self) private var premium
    @Environment(AppRouter.self) private var router
    @State private var enrichment = EnrichmentService.shared
    @State private var autoLog = CalendarService.autoLogMeetings
    @State private var confirmBulk = false
    @State private var showGuide = false
    @State private var workerURL = UserDefaults.standard.string(forKey: "contaxWorkerURL") ?? ""
    @State private var useOwnKey = UserDefaults.standard.bool(forKey: "enrichmentUseOwnKey")
    @State private var ownKey = Keychain.read("exaAPIKey") ?? ""
    @FetchRequest(sortDescriptors: [], predicate: NSPredicate(format: "statusRaw == 0 AND person != nil"))
    private var pending: FetchedResults<ProposedUpdate>

    var body: some View {
        Section {
            Button { router.push(.updates) } label: {
                HStack {
                    Label("Updates to review", systemImage: "sparkles")
                    Spacer()
                    if !pending.isEmpty {
                        Text("\(pending.count)").font(.caption.weight(.bold)).foregroundStyle(.white)
                            .padding(.horizontal, 7).padding(.vertical, 2)
                            .background(Color.accentColor, in: Capsule())
                    }
                }
            }
            Toggle(isOn: $autoLog) {
                Label("Log meetings from Calendar", systemImage: "calendar.badge.checkmark")
            }
            .onChange(of: autoLog) { _, v in CalendarService.autoLogMeetings = v; if v { CalendarService.shared.runSignals(in: ctx, force: true) } }
            Button { showGuide = true } label: { Label("Track messages automatically", systemImage: "bolt.badge.automatic") }
        } header: {
            Text("Keeping people current")
        } footer: {
            Text("Meetings with people you know count as touchpoints, and invites from a new work address suggest a job change.")
        }
        .sheet(isPresented: $showGuide) { TrackMessagesGuideSheet() }

        Section {
            if premium.isPremium {
                if enrichment.isRunning {
                    HStack {
                        ProgressView(value: Double(enrichment.progress), total: Double(max(enrichment.total, 1)))
                        Text("\(enrichment.progress)/\(enrichment.total)").font(.caption.monospacedDigit())
                        Button("Stop") { enrichment.cancel() }.buttonStyle(.borderless)
                    }
                } else {
                    Button { confirmBulk = true } label: { Label("Refresh Core & Circle from the web", systemImage: "arrow.triangle.2.circlepath") }
                }
                if let e = enrichment.lastError { Text(e.friendlyMessage).font(.caption).foregroundStyle(.orange) }
                if EnrichmentService.hasConsent {
                    Button("Turn off web lookups", role: .destructive) { EnrichmentService.hasConsent = false }
                }
            } else {
                Button { router.sheet = .paywall(.enrichment) } label: {
                    HStack { Label("Web updates", systemImage: "globe"); Spacer(); PremiumBadge() }
                }
            }
            DisclosureGroup("Advanced") {
                TextField("Lookup service URL (default)", text: $workerURL)
                    .textInputAutocapitalization(.never).keyboardType(.URL).font(.footnote)
                    .onSubmit {
                        let v = workerURL.trimmingCharacters(in: .whitespaces)
                        if v.isEmpty { UserDefaults.standard.removeObject(forKey: "contaxWorkerURL") } else { UserDefaults.standard.set(v, forKey: "contaxWorkerURL") }
                    }
                #if DEBUG
                Toggle("Use my own Exa key (developer)", isOn: $useOwnKey)
                    .onChange(of: useOwnKey) { _, v in UserDefaults.standard.set(v, forKey: "enrichmentUseOwnKey") }
                if useOwnKey {
                    SecureField("Exa API key", text: $ownKey)
                        .onSubmit { Keychain.save(ownKey, for: "exaAPIKey") }
                }
                #endif
            }
        } header: {
            Text("Web updates")
        } footer: {
            Text("Looks up people's public profiles with Exa to spot new jobs, titles and moves. Only name, company and city are sent. You approve every change.")
        }
        .confirmationDialog("Check \(EnrichmentService.bulkCandidates(in: ctx).count) people?", isPresented: $confirmBulk, titleVisibility: .visible) {
            Button("Check now") {
                EnrichmentService.hasConsent = true
                enrichment.refreshClosestCircles(in: ctx)
            }
        } message: {
            Text("Contax looks up everyone in your Core and Circle, about one per second. Each lookup counts toward today's limit. Results arrive as suggestions in Updates.")
        }
    }
}
