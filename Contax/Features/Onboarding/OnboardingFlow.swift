import AuthenticationServices
import Contacts
import CoreData
import MessageUI
import SwiftUI
import UserNotifications

/// First run, built so the app is genuinely set up — and useful — by the last screen:
/// welcome → name → contacts → live import → closest people (Core) → close friends (Circle)
/// → groups we found → the "aha": your Orbit fills in and Contax hands you one meaningful thing to do.
struct OnboardingFlow: View {
    enum Step: Int, CaseIterable { case welcome, name, contacts, importing, core, circle, groups, aha }

    @Environment(Preferences.self) private var prefs
    @Environment(\.managedObjectContext) private var ctx
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var step: Step = .welcome
    @State private var history: [Step] = []
    @State private var appleEmail = ""
    @State private var appleFamily = ""
    @State private var finished = 0

    // Selections carried across steps.
    @State private var coreSelection: Set<NSManagedObjectID> = []
    @State private var circleSelection: Set<NSManagedObjectID> = []
    @State private var groupSelection: Set<String> = []
    @State private var coreCandidates: [Person] = []
    @State private var circleCandidates: [Person] = []
    @State private var foundGroups: [FoundGroup] = []

    var body: some View {
        ZStack {
            switch step {
            case .welcome: WelcomeStep()
            case .name: NameStep(appleEmail: $appleEmail, appleFamily: $appleFamily, onApple: { go(.contacts) })
            case .contacts: ContactsStep(onImport: { go(.importing) }, onPlayground: { prepareCore(); go(.core) }, onSkip: { go(.aha) })
            case .importing: ImportingStep()
            case .core:
                PickPeopleStep(symbol: "heart.fill", tint: .pink,
                               title: "Your closest people",
                               subtitle: "We think these are the people who matter most. Tap to change.",
                               footnote: "iOS keeps your Phone favourites private, so Contax guessed from family names, photos, birthdays and who you've been in touch with.",
                               candidates: $coreCandidates, selection: $coreSelection, excluded: [])
            case .circle:
                PickPeopleStep(symbol: "star.fill", tint: .orange,
                               title: "Close friends",
                               subtitle: "Good friends and people you see often. Contax will help you keep in touch every month or so.",
                               footnote: nil,
                               candidates: $circleCandidates, selection: $circleSelection, excluded: coreSelection)
            case .groups: GroupsFoundStep(groups: foundGroups, selection: $groupSelection)
            case .aha: AhaStep(onFinish: finish)
            }
        }
        .id(step)
        .transition(reduceMotion ? .opacity : .asymmetric(insertion: .move(edge: .trailing).combined(with: .opacity),
                                                         removal: .move(edge: .leading).combined(with: .opacity)))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .safeAreaInset(edge: .top, spacing: 0) { header }
        .safeAreaInset(edge: .bottom, spacing: 0) { footer }
        .background(OnboardingBackground(step: step.rawValue).ignoresSafeArea().allowsHitTesting(false))
        .sensoryFeedback(.selection, trigger: step)
        .sensoryFeedback(.success, trigger: finished)
    }

    // MARK: Chrome

    @ViewBuilder private var header: some View {
        if step != .welcome {
            HStack(spacing: 14) {
                if let previous = history.last, step != .aha, step != .importing {
                    Button { back(to: previous) } label: {
                        Image(systemName: "chevron.left").font(.body.weight(.semibold)).frame(width: 36, height: 36)
                    }
                    .glassCircle()
                    .accessibilityLabel("Back")
                } else {
                    Color.clear.frame(width: 36, height: 36)
                }
                ProgressView(value: Double(step.rawValue), total: Double(Step.allCases.count - 1))
                    .tint(.accentColor)
                    .animation(.smooth, value: step)
                    .accessibilityLabel("Step \(step.rawValue + 1) of \(Step.allCases.count)")
                Color.clear.frame(width: 36, height: 36)
            }
            .padding(.horizontal, 20)
            .padding(.top, 6)
        }
    }

    @ViewBuilder private var footer: some View {
        if let primary = primaryTitle {
            VStack(spacing: 10) {
                Button(action: primaryAction) {
                    Text(primary).font(.headline).frame(maxWidth: .infinity).padding(.vertical, 6).contentShape(Rectangle())
                }
                .prominentButtonStyle()
                .controlSize(.large)
                .disabled(primaryDisabled)
                if let skip = skipTitle {
                    Button(skip, action: skipAction).font(.subheadline).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, 14)
            .padding(.bottom, 20)
            .background {
                Rectangle().fill(.regularMaterial)
                    .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.28)], startPoint: .top, endPoint: .bottom))
                    .ignoresSafeArea(edges: .bottom)
            }
        }
    }

    private var primaryTitle: String? {
        switch step {
        case .welcome: "Get started"
        case .name: "Continue"
        case .contacts, .aha: nil
        case .importing: "Continue"
        case .core: coreSelection.isEmpty ? "Continue" : "Add \(coreSelection.count) to Core"
        case .circle: circleSelection.isEmpty ? "Continue" : "Add \(circleSelection.count) to Circle"
        case .groups: groupSelection.isEmpty ? "Continue" : "Create \(groupSelection.count) \(groupSelection.count == 1 ? "group" : "groups")"
        }
    }

    private var primaryDisabled: Bool {
        step == .name && prefs.userName.trimmingCharacters(in: .whitespaces).isEmpty
    }

    private var skipTitle: String? {
        switch step {
        case .name, .core, .circle, .groups: "Skip"
        default: nil
        }
    }

    private func primaryAction() {
        switch step {
        case .welcome: go(.name)
        case .name: go(.contacts)
        case .importing: prepareCore(); go(.core)
        case .core: apply(coreSelection, rank: 1); prepareCircle(); go(.circle)
        case .circle: apply(circleSelection, rank: 2); prepareGroups()
        case .groups: createGroups(); go(.aha)
        default: break
        }
    }

    private func skipAction() {
        switch step {
        case .name: go(.contacts)
        case .core: prepareCircle(); go(.circle)
        case .circle: prepareGroups()
        case .groups: go(.aha)
        default: break
        }
    }

    // MARK: Navigation

    private func go(_ next: Step) {
        history.append(step)
        withAnimation(reduceMotion ? .easeInOut(duration: 0.2) : .spring(duration: 0.5, bounce: 0.2)) { step = next }
    }

    private func back(to previous: Step) {
        history.removeLast()
        withAnimation(reduceMotion ? .easeInOut(duration: 0.2) : .spring(duration: 0.5, bounce: 0.2)) { step = previous }
    }

    // MARK: Preparing each step

    private var people: [Person] { DataStore.allPeople(in: ctx) }

    private func level(rank: Int16) -> ContactGroup? {
        DataStore.seedDefaults(in: ctx)
        return DataStore.groups(in: ctx, kind: .accessLevel).first { $0.accessRank == rank }
    }

    private func prepareCore() {
        let core = level(rank: 1)
        coreCandidates = FavouriteScorer.candidates(from: people, alreadyIn: core, limit: 9, userName: prefs.userName, in: ctx)
        coreSelection = Set(coreCandidates.prefix(8).map(\.objectID))
    }

    private func prepareCircle() {
        let circle = level(rank: 2)
        circleCandidates = FavouriteScorer.candidates(from: people, excluding: coreSelection, alreadyIn: circle, limit: 12, minimumScore: 1.5,
                                                      userName: prefs.userName, in: ctx)
        circleSelection = Set(circleCandidates.filter { $0.accessLevel == circle }.map(\.objectID))
    }

    private func prepareGroups() {
        foundGroups = GroupFinder.find(people: people, in: ctx)
        groupSelection = Set(foundGroups.prefix(3).map(\.id))
        go(foundGroups.isEmpty ? .aha : .groups)
    }

    private func apply(_ selection: Set<NSManagedObjectID>, rank: Int16) {
        guard let lvl = level(rank: rank) else { return }
        for p in people {
            if selection.contains(p.objectID) {
                if p.accessLevel != lvl { DataStore.setAccessLevel(lvl, for: p) }
            } else if p.accessLevel == lvl {
                DataStore.setAccessLevel(nil, for: p)
            }
        }
        ctx.saveIfNeeded()
    }

    private func createGroups() {
        for g in foundGroups where groupSelection.contains(g.id) { GroupFinder.create(g, in: ctx) }
        ctx.saveIfNeeded()
        SmartGroupEngine.refreshAll(in: ctx, force: true)
    }

    private func finish(startTour: Bool) {
        DataStore.seedDefaults(in: ctx)
        let me = DataStore.me(in: ctx) ?? {
            let p = Person(context: ctx)
            p.isMe = true
            return p
        }()
        let parts = prefs.userName.trimmingCharacters(in: .whitespaces).split(separator: " ").map(String.init)
        if (me.givenName ?? "").isEmpty, let first = parts.first { me.givenName = first }
        if (me.familyName ?? "").isEmpty {
            let rest = parts.dropFirst().joined(separator: " ")
            me.familyName = rest.isEmpty ? appleFamily : rest
        }
        if !appleEmail.isEmpty, !me.emailList.contains(where: { $0.value == appleEmail }) {
            let e = EmailAddress(context: ctx)
            e.label = "home"; e.value = appleEmail; e.person = me
        }
        ctx.saveIfNeeded()
        finished += 1
        prefs.hasOnboarded = true
        SyncCoordinator.shared.start(persistence: .shared)
        if startTour {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(0.9))
                TourController.shared.start()
            }
        }
    }
}

// MARK: - Shared step layout

private struct StepScaffold<Content: View>: View {
    let symbol: String
    var tint: Color = .accentColor
    let title: String
    let subtitle: String
    @ViewBuilder var content: Content
    @State private var appeared = false

    var body: some View {
        ScrollView {
            VStack(spacing: 22) {
                Image(systemName: symbol)
                    .font(.system(size: 38, weight: .semibold))
                    .foregroundStyle(.white)
                    .symbolEffect(.bounce, value: appeared)
                    .frame(width: 80, height: 80)
                    .background(tint.gradient, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                    .shadow(color: tint.opacity(0.35), radius: 14, y: 6)
                    .padding(.top, 20)
                    .accessibilityHidden(true)
                VStack(spacing: 10) {
                    Text(title)
                        .font(.system(.largeTitle, design: .rounded, weight: .heavy))
                        .multilineTextAlignment(.center)
                        .minimumScaleFactor(0.7)
                    Text(subtitle).font(.body).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                content
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 24)
            .frame(maxWidth: 560)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .onAppear { appeared = true }
    }
}

// MARK: - Welcome

private struct WelcomeStep: View {
    @State private var appear = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ScrollView {
            VStack(spacing: 30) {
                ZStack {
                    ForEach(0..<6) { i in
                        let names = ["MS", "GR", "WA", "PS", "KC", "AK"]
                        AvatarView(initials: names[i], seed: names[i] + "x", size: 54)
                            .offset(x: cos(Double(i) / 6 * .pi * 2) * 110, y: sin(Double(i) / 6 * .pi * 2) * 110)
                            .scaleEffect(appear ? 1 : 0.4)
                            .opacity(appear ? 1 : 0)
                            .animation(reduceMotion ? nil : .spring(duration: 0.7, bounce: 0.35).delay(Double(i) * 0.06), value: appear)
                    }
                    Image(systemName: "person.2.wave.2.fill")
                        .font(.system(size: 50, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 108, height: 108)
                        .background(Color.accentColor.gradient, in: Circle())
                        .shadow(color: .accentColor.opacity(0.4), radius: 20, y: 8)
                }
                .frame(height: 300)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                VStack(spacing: 12) {
                    Text("Stay close to the people who matter.")
                        .font(.system(size: 36, weight: .heavy, design: .rounded))
                        .multilineTextAlignment(.center)
                        .minimumScaleFactor(0.6)
                    Text("Set up in a minute. Private by design.")
                        .font(.title3).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                .padding(.horizontal, 28)
            }
            .padding(.top, 50)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .onAppear { appear = true }
    }
}

// MARK: - Name

private struct NameStep: View {
    @Binding var appleEmail: String
    @Binding var appleFamily: String
    let onApple: () -> Void
    @Environment(Preferences.self) private var prefs
    @Environment(\.colorScheme) private var scheme
    @FocusState private var focused: Bool
    @State private var appleError: String?
    @State private var signedInWithApple = false

    var body: some View {
        @Bindable var prefs = prefs
        StepScaffold(symbol: "hand.wave.fill", title: "What should we call you?", subtitle: "It personalises Contax and your own contact card.") {
            VStack(spacing: 18) {
                SignInWithAppleButton(.continue) { request in
                    request.requestedScopes = [.fullName, .email]
                } onCompletion: { result in
                    switch AppleSignIn.handle(result) {
                    case .cancelled:
                        break
                    case .failed(let message):
                        appleError = message
                    case .signedIn(let profile):
                        appleError = nil
                        signedInWithApple = true
                        prefs.appleUserID = profile.userID
                        appleFamily = profile.familyName
                        appleEmail = profile.email
                        if !profile.fullName.isEmpty { prefs.userName = profile.fullName }
                        if prefs.userName.trimmingCharacters(in: .whitespaces).isEmpty {
                            focused = true // Apple only shares the name the first time — ask for it.
                        } else {
                            onApple()
                        }
                    }
                }
                .signInWithAppleButtonStyle(scheme == .dark ? .white : .black)
                .frame(height: 50)
                .clipShape(Capsule())
                if signedInWithApple {
                    Label(prefs.userName.isEmpty ? "Signed in with Apple. What should we call you?" : "Signed in with Apple",
                          systemImage: "checkmark.circle.fill")
                        .font(.subheadline.weight(.medium)).foregroundStyle(.green)
                } else if let appleError {
                    Label(appleError, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote).foregroundStyle(.orange).multilineTextAlignment(.leading)
                }
                HStack {
                    Rectangle().frame(height: 0.5).foregroundStyle(.tertiary)
                    Text("or type your name").font(.caption).foregroundStyle(.secondary).fixedSize()
                    Rectangle().frame(height: 0.5).foregroundStyle(.tertiary)
                }
                // Not focused on appear: the keyboard only comes up if the user chooses to type.
                TextField("Your name", text: $prefs.userName)
                    .textContentType(.name)
                    .font(.title3)
                    .padding(16)
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .focused($focused)
                    .submitLabel(.done)
                    .onSubmit { focused = false }
                Text("Your name and email stay on your devices and in your iCloud.")
                    .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
        }
        .scrollDismissesKeyboard(.interactively)
    }
}

// MARK: - Contacts permission

private struct ContactsStep: View {
    let onImport: () -> Void
    let onPlayground: () -> Void
    let onSkip: () -> Void
    @State private var status = AppleContactsSync.authorizationStatus
    @State private var requesting = false

    var body: some View {
        StepScaffold(symbol: "lock.shield.fill", title: "Bring in your people", subtitle: "Contax works with the Contacts already on your iPhone and keeps both in sync.") {
            VStack(alignment: .leading, spacing: 14) {
                bullet("icloud.fill", "Yours alone", "Stored in your iCloud. Contax has no servers.")
                bullet("arrow.left.arrow.right", "Always in sync", "Edits flow both ways with the Contacts app.")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            VStack(spacing: 12) {
                switch status {
                case .authorized, .limited:
                    Button { start() } label: { Text("Continue").font(.headline).frame(maxWidth: .infinity).padding(.vertical, 6) }
                        .prominentButtonStyle().controlSize(.large)
                case .denied, .restricted:
                    Text("Contacts access is off. Turn it on in Settings, or explore with sample people.")
                        .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    Button("Open Settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                    }
                    .glassButtonStyle()
                    playgroundButton
                    Button("Continue without contacts", action: onSkip).font(.subheadline).foregroundStyle(.secondary)
                default:
                    Button {
                        requesting = true
                        Task {
                            let granted = await AppleContactsSync.shared.requestAccess()
                            status = AppleContactsSync.authorizationStatus
                            requesting = false
                            if granted { start() }
                        }
                    } label: {
                        HStack {
                            if requesting { ProgressView().tint(.white) }
                            Text("Import my contacts").font(.headline)
                        }
                        .frame(maxWidth: .infinity).padding(.vertical, 6)
                    }
                    .prominentButtonStyle().controlSize(.large)
                    playgroundButton
                    Button("Not now", action: onSkip).font(.subheadline).foregroundStyle(.secondary)
                }
            }
            .padding(.top, 8)
        }
    }

    private var playgroundButton: some View {
        Button {
            Playground.start(in: PersistenceController.shared.viewContext)
            onPlayground()
        } label: {
            Label("Try it with sample people first", systemImage: "sparkles").frame(maxWidth: .infinity)
        }
        .glassButtonStyle()
    }

    private func start() {
        SyncCoordinator.shared.start(persistence: .shared)
        onImport()
    }

    private func bullet(_ symbol: String, _ title: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol).font(.title3).foregroundStyle(.tint).frame(width: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(text).font(.subheadline).foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Live import

private struct ImportingStep: View {
    @FetchRequest(sortDescriptors: [], predicate: DataStore.activePeoplePredicate)
    private var people: FetchedResults<Person>
    @Environment(SyncCoordinator.self) private var sync
    @State private var done = false

    var body: some View {
        let count = people.count
        StepScaffold(symbol: "person.2.fill", title: done ? "You're all set up" : "Bringing in your people",
                     subtitle: done ? "Next, let's find the people who matter most." : "This only takes a moment.") {
            VStack(spacing: 6) {
                Text("\(count)")
                    .font(.system(size: 72, weight: .heavy, design: .rounded))
                    .monospacedDigit()
                    .contentTransition(.numericText(value: Double(count)))
                    .animation(.smooth, value: count)
                Text(count == 1 ? "person found" : "people found").font(.title3).foregroundStyle(.secondary)
                if !done {
                    ProgressView()
                        .padding(.top, 10)
                    if count == 0 {
                        Text("Checking iCloud for people from your other devices…")
                            .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center).padding(.top, 4)
                    }
                }
            }
            .padding(.vertical, 20)
            .frame(maxWidth: .infinity)
            .card(padding: 20, radius: 26)
            if AppleContactsSync.authorizationStatus == .limited {
                VStack(alignment: .leading, spacing: 8) {
                    Text("You shared only some contacts. Add more any time.").font(.subheadline).foregroundStyle(.secondary)
                    ContactAccessBanner()
                }
            }
        }
        .task {
            await SyncCoordinator.shared.syncContacts(waitForCloud: true)
            withAnimation { done = true }
        }
    }
}

// MARK: - Pick people (Core / Circle)

private struct PickPeopleStep: View {
    let symbol: String
    let tint: Color
    let title: String
    let subtitle: String
    let footnote: String?
    @Binding var candidates: [Person]
    @Binding var selection: Set<NSManagedObjectID>
    let excluded: Set<NSManagedObjectID>
    @State private var showingAll = false

    private let columns = [GridItem(.adaptive(minimum: 92), spacing: 14)]

    var body: some View {
        StepScaffold(symbol: symbol, tint: tint, title: title, subtitle: subtitle) {
            LazyVGrid(columns: columns, spacing: 18) {
                ForEach(candidates) { p in
                    let on = selection.contains(p.objectID)
                    Button {
                        if on { selection.remove(p.objectID) } else { selection.insert(p.objectID) }
                    } label: {
                        VStack(spacing: 8) {
                            AvatarView(person: p, size: 72)
                                .overlay(Circle().stroke(on ? tint : .clear, lineWidth: 3).padding(-4))
                                .overlay(alignment: .bottomTrailing) {
                                    Image(systemName: on ? "checkmark.circle.fill" : "circle")
                                        .font(.title3)
                                        .foregroundStyle(on ? tint : .secondary)
                                        .background(Circle().fill(Color(.systemBackground)))
                                        .offset(x: 4, y: 4)
                                }
                                .opacity(on ? 1 : 0.55)
                            Text(p.firstName).font(.subheadline.weight(.medium)).lineLimit(1)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(p.displayName)
                    .accessibilityAddTraits(on ? .isSelected : [])
                }
                Button { showingAll = true } label: {
                    VStack(spacing: 8) {
                        Image(systemName: "plus")
                            .font(.title2.weight(.semibold))
                            .frame(width: 72, height: 72)
                            .background(Color(.tertiarySystemFill), in: Circle())
                        Text("Add someone").font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.plain)
            }
            .sensoryFeedback(.selection, trigger: selection)
            if candidates.isEmpty {
                Text("Tap “Add someone” to pick them yourself.").font(.subheadline).foregroundStyle(.secondary)
            }
            if let footnote {
                Text(footnote).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
        }
        .sheet(isPresented: $showingAll) {
            AllPeoplePicker(selection: $selection, excluded: excluded) { added in
                for p in added where !candidates.contains(p) { candidates.append(p) }
            }
        }
    }
}

private struct AllPeoplePicker: View {
    @Binding var selection: Set<NSManagedObjectID>
    let excluded: Set<NSManagedObjectID>
    let onDone: ([Person]) -> Void
    @Environment(\.dismiss) private var dismiss
    @FetchRequest(sortDescriptors: [NSSortDescriptor(key: "givenName", ascending: true)], predicate: DataStore.activePeoplePredicate)
    private var people: FetchedResults<Person>
    @State private var query = ""

    var body: some View {
        NavigationStack {
            List(filtered) { p in
                Button {
                    if selection.contains(p.objectID) { selection.remove(p.objectID) } else { selection.insert(p.objectID) }
                } label: {
                    HStack {
                        PersonRow(person: p, showAccessLevel: false)
                        Image(systemName: selection.contains(p.objectID) ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(selection.contains(p.objectID) ? Color.accentColor : .secondary)
                    }
                }
                .buttonStyle(.plain)
            }
            .searchable(text: $query, prompt: "Search people")
            .navigationTitle("Add people")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        onDone(people.filter { selection.contains($0.objectID) })
                        dismiss()
                    }
                }
            }
        }
    }

    private var filtered: [Person] {
        let base = people.filter { !excluded.contains($0.objectID) }
        guard !query.isEmpty else { return Array(base) }
        return base.filter { $0.displayName.localizedCaseInsensitiveContains(query) || ($0.organization ?? "").localizedCaseInsensitiveContains(query) }
    }
}

// MARK: - Groups we found

private struct GroupsFoundStep: View {
    let groups: [FoundGroup]
    @Binding var selection: Set<String>

    var body: some View {
        StepScaffold(symbol: "square.stack.3d.up.fill", tint: .indigo, title: "Groups we found",
                     subtitle: "Pick the ones you'd like. Company and city groups keep themselves up to date.") {
            VStack(spacing: 12) {
                ForEach(groups) { g in
                    let on = selection.contains(g.id)
                    Button {
                        if on { selection.remove(g.id) } else { selection.insert(g.id) }
                    } label: {
                        HStack(spacing: 14) {
                            Image(systemName: g.symbol)
                                .font(.title3).foregroundStyle(.white)
                                .frame(width: 44, height: 44)
                                .background(Palette.color(g.colorName).gradient, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                            VStack(alignment: .leading, spacing: 4) {
                                Text(g.title).font(.headline).lineLimit(1)
                                Text(g.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                AvatarStack(people: g.people, size: 24, max: 5)
                            }
                            Spacer(minLength: 8)
                            Image(systemName: on ? "checkmark.circle.fill" : "circle")
                                .font(.title2)
                                .foregroundStyle(on ? Color.accentColor : .secondary)
                        }
                        .card(padding: 14, radius: 20)
                        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(on ? Color.accentColor.opacity(0.6) : .clear, lineWidth: 2))
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(on ? .isSelected : [])
                }
            }
            .sensoryFeedback(.selection, trigger: selection)
        }
    }
}

// MARK: - The aha moment

private struct AhaStep: View {
    let onFinish: (_ startTour: Bool) -> Void
    @Environment(\.managedObjectContext) private var ctx
    @State private var moment: FirstMoment?
    @State private var opener: String?
    @State private var composing = false
    @State private var acted = false
    @State private var askNotifications = false
    @State private var notificationsOn = false
    @State private var people: [Person] = []
    @State private var showCatchUp = false
    @State private var showSort = false
    @State private var smartMessage: String?
    @State private var scanning = false

    var body: some View {
        ScrollView {
            VStack(spacing: 22) {
                OrbitReveal(people: people)
                    .frame(height: 260)
                    .padding(.top, 8)
                Text(people.isEmpty ? "Your Orbit is ready" : "This is your Orbit")
                    .font(.system(.title, design: .rounded, weight: .heavy))
                Text(people.isEmpty ? "Add someone you met recently and Contax takes it from there."
                                    : "Closest people at the centre. Anyone you lose touch with drifts outward, and Contax tells you before they do.")
                    .font(.body).foregroundStyle(.secondary).multilineTextAlignment(.center)
                if let moment { momentCard(moment) }
                if askNotifications { notificationCard }
                if !people.isEmpty { smartStartCard }
                VStack(spacing: 10) {
                    Button { onFinish(true) } label: {
                        Text("Show me around").font(.headline).frame(maxWidth: .infinity).padding(.vertical, 6)
                    }
                    .prominentButtonStyle().controlSize(.large)
                    Button("I'll explore on my own") { onFinish(false) }
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                .padding(.top, 6)
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 24)
            .frame(maxWidth: 560)
            .frame(maxWidth: .infinity)
        }
        .task {
            people = DataStore.allPeople(in: ctx)
            moment = FirstMoment.pick(from: people)
            if let m = moment { opener = await ConversationStarters.starters(for: m.person, count: 1).first }
        }
        .sheet(isPresented: $showCatchUp) { CatchMeUpSheet() }
        .sheet(isPresented: $showSort) { SortEveryoneSheet() }
        .sheet(isPresented: $composing) {
            if let m = moment, let number = m.person.phoneList.first?.value {
                MessageComposer(recipients: [number], body: opener ?? "") { result in
                    composing = false
                    if result == .sent {
                        DataStore.logInteraction(.message, with: m.person, summary: "Messaged from Contax")
                        ctx.saveIfNeeded()
                    }
                    didAct()
                }
                .ignoresSafeArea()
            }
        }
    }

    private func momentCard(_ m: FirstMoment) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Your first moment", systemImage: "sparkles").font(.caption.weight(.semibold)).foregroundStyle(.tint)
            HStack(spacing: 14) {
                WarmthAvatar(person: m.person, size: 56)
                VStack(alignment: .leading, spacing: 4) {
                    Text(m.headline).font(.headline).fixedSize(horizontal: false, vertical: true)
                    Text(m.subline).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            if let opener {
                Text("“\(opener)”").font(.callout).italic().foregroundStyle(.secondary)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            if acted {
                Label("Nice. Contax will keep track from here.", systemImage: "checkmark.circle.fill")
                    .font(.subheadline.weight(.medium)).foregroundStyle(.green)
            } else {
                HStack(spacing: 10) {
                    Button {
                        if Communicator.canSendText, !m.person.phoneList.isEmpty {
                            composing = true
                        } else if let number = m.person.phoneList.first?.value {
                            Communicator.openMessages(number, body: opener)
                            didAct()
                        } else if let email = m.person.emailList.first?.value {
                            Communicator.openMail(email, subject: "Hi \(m.person.firstName)", body: opener ?? "")
                            didAct()
                        }
                    } label: {
                        Label("Message now", systemImage: "paperplane.fill").frame(maxWidth: .infinity)
                    }
                    .prominentButtonStyle()
                    .disabled(m.person.phoneList.isEmpty && m.person.emailList.isEmpty)
                    Button("Later") { didAct() }.glassButtonStyle()
                }
            }
        }
        .card(padding: 18, radius: 24)
        .transition(.scale(scale: 0.95).combined(with: .opacity))
    }

    /// Teach Contax your history: look back through the calendar, then sort everyone; or answer quickly.
    private var smartStartCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Make Contax smarter", systemImage: "wand.and.stars").font(.caption.weight(.semibold)).foregroundStyle(.tint)
            Text("Contax can't see your messages or calls. Let it look back through your calendar, then suggest circles for everyone.")
                .font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let smartMessage {
                Text(smartMessage).font(.subheadline.weight(.medium)).fixedSize(horizontal: false, vertical: true)
            }
            HistoryPrivacyNote(compact: true)
            HStack(spacing: 10) {
                Button {
                    Task {
                        scanning = true
                        if let r = await HistoryBackfill.shared.runCalendar(requestAccess: true) {
                            smartMessage = r.created == 0 ? "No past meetups found in your calendar." : HistoryBackfillSummary.load()?.text
                        }
                        scanning = false
                        showSort = true
                    }
                } label: {
                    HStack { if scanning { ProgressView() }; Text("Look back & sort") }.frame(maxWidth: .infinity)
                }
                .prominentButtonStyle()
                .disabled(scanning)
                Button("Catch me up") { showCatchUp = true }.glassButtonStyle()
            }
        }
        .card(padding: 18, radius: 24)
    }

    private var notificationCard: some View {
        HStack(spacing: 14) {
            Image(systemName: "gift.fill").foregroundStyle(.white)
                .frame(width: 40, height: 40)
                .background(Color.pink.gradient, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text("Want a nudge before birthdays?").font(.headline)
                Text("A reminder the day before, every year.").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if notificationsOn {
                Image(systemName: "checkmark.circle.fill").font(.title2).foregroundStyle(.green)
            } else {
                Button("Allow") {
                    Task { notificationsOn = await NotificationScheduler.shared.requestAuthorization() }
                }
                .glassButtonStyle().font(.subheadline.weight(.semibold))
            }
        }
        .card(padding: 14, radius: 18)
    }

    private func didAct() {
        withAnimation(.spring) { acted = true }
        guard moment?.isBirthday == true else { return }
        Task {
            let settings = await UNUserNotificationCenter.current().notificationSettings()
            if settings.authorizationStatus == .notDetermined { withAnimation { askNotifications = true } }
        }
    }
}

/// Lightweight animated Orbit: Core on the inner ring, Circle next, everyone else drifting outside.
private struct OrbitReveal: View {
    let people: [Person]
    @State private var shown = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geo in
            let side = min(geo.size.width, geo.size.height)
            let c = CGPoint(x: geo.size.width / 2, y: geo.size.height / 2)
            let rings: [[Person]] = [
                people.filter { $0.accessLevel?.accessRank == 1 },
                people.filter { $0.accessLevel?.accessRank == 2 },
                Array(people.filter { ($0.accessLevel?.accessRank ?? 9) > 2 }.prefix(14)),
            ]
            ZStack {
                ForEach(0..<3, id: \.self) { i in
                    Circle()
                        .stroke(Color.secondary.opacity(0.25), style: StrokeStyle(lineWidth: 1, dash: i == 2 ? [3, 5] : []))
                        .frame(width: side * radius(i) * 2, height: side * radius(i) * 2)
                        .position(c)
                }
                ForEach(Array(rings.enumerated()), id: \.offset) { ring, members in
                    let limit = ring == 2 ? 14 : 8
                    ForEach(Array(members.prefix(limit).enumerated()), id: \.offset) { j, p in
                        OrbitDot(person: p, ring: ring, index: j, count: min(members.count, limit),
                                 radius: side * radius(ring), center: c, shown: shown, animate: !reduceMotion)
                    }
                }
                Image(systemName: "person.fill")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 46, height: 46)
                    .background(Color.accentColor.gradient, in: Circle())
                    .shadow(color: .accentColor.opacity(0.4), radius: 12)
                    .position(c)
            }
        }
        .onAppear { shown = true }
        .accessibilityElement()
        .accessibilityLabel("Your Orbit: \(people.filter { $0.accessLevel?.accessRank == 1 }.count) people in Core, \(people.filter { $0.accessLevel?.accessRank == 2 }.count) in Circle.")
    }

    private func radius(_ ring: Int) -> CGFloat { [0.19, 0.31, 0.45][ring] }
}

private struct OrbitDot: View {
    let person: Person
    let ring: Int
    let index: Int
    let count: Int
    let radius: CGFloat
    let center: CGPoint
    let shown: Bool
    let animate: Bool

    var body: some View {
        let angle: Double = Double(index) / Double(max(count, 1)) * .pi * 2 + Double(ring) * 0.6
        let x: CGFloat = center.x + CGFloat(cos(angle)) * radius
        let y: CGFloat = center.y + CGFloat(sin(angle)) * radius
        let delay: Double = 0.15 + Double(ring) * 0.25 + Double(index) * 0.05
        return dot
            .position(x: x, y: y)
            .scaleEffect(shown ? 1 : 0.2)
            .opacity(shown ? 1 : 0)
            .animation(animate ? .spring(duration: 0.7, bounce: 0.3).delay(delay) : nil, value: shown)
    }

    @ViewBuilder private var dot: some View {
        if ring == 2 {
            Circle().fill(Palette.avatarGradient(for: person.displayName)).frame(width: 12, height: 12)
        } else {
            AvatarView(person: person, size: ring == 0 ? 40 : 30)
                .overlay(Circle().stroke(Color(.systemBackground), lineWidth: 2))
        }
    }
}

// MARK: - Background

/// Slowly drifting mesh gradient (iOS 18). Static when Reduce Motion is on.
private struct OnboardingBackground: View {
    let step: Int
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 20, paused: reduceMotion)) { tl in
            let t = reduceMotion ? 0 : Float(tl.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1000))
            let shift = Float(step) * 0.35
            let base = Color(.systemGroupedBackground)
            let accent = Color.accentColor.opacity(scheme == .dark ? 0.4 : 0.28)
            let second = Color.indigo.opacity(scheme == .dark ? 0.3 : 0.16)
            let third = Color.mint.opacity(scheme == .dark ? 0.25 : 0.2)
            MeshGradient(
                width: 3, height: 3,
                points: [
                    [0, 0], [0.5 + 0.2 * sin(t * 0.3 + shift), 0], [1, 0],
                    [0, 0.5 + 0.15 * cos(t * 0.25)], [0.5 + 0.15 * cos(t * 0.35 + shift), 0.45 + 0.15 * sin(t * 0.3)], [1, 0.5 + 0.15 * sin(t * 0.2 + shift)],
                    [0, 1], [0.5 + 0.2 * cos(t * 0.28), 1], [1, 1],
                ],
                colors: [
                    accent, second, third,
                    base, accent.opacity(0.5), base,
                    base, base, base,
                ]
            )
            .background(base)
        }
    }
}
