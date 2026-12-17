import AppIntents
import Charts
import CoreData
import MessageUI
import SwiftUI

// MARK: - Person page: "In touch" + "Up to date"

/// Embedded on the person page: how often you're in touch, and how fresh their details are.
struct FreshnessSection: View {
    @ObservedObject var person: Person
    @Environment(AppRouter.self) private var router
    @State private var showWhatsNew = false
    @State private var showAsk = false
    @State private var showWeb = false
    @State private var showGuide = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            touchpoints
            Divider()
            freshness
        }
        .card()
        .sheet(isPresented: $showWhatsNew) { WhatsNewSheet(person: person) }
        .sheet(isPresented: $showAsk) { AskForUpdateSheet(person: person) }
        .sheet(isPresented: $showWeb) { CheckWebSheet(person: person) }
        .sheet(isPresented: $showGuide) { TrackMessagesGuideSheet(person: person) }
    }

    // MARK: In touch

    private var monthly: [(month: Date, count: Int)] {
        let cal = Calendar.current
        let start = cal.date(byAdding: .month, value: -11, to: cal.date(from: cal.dateComponents([.year, .month], from: .now))!)!
        var buckets: [Date: Int] = [:]
        for i in 0..<12 { buckets[cal.date(byAdding: .month, value: i, to: start)!] = 0 }
        for i in person.contactInteractions {
            guard let d = i.date, d >= start, let m = cal.date(from: cal.dateComponents([.year, .month], from: d)) else { continue }
            buckets[m, default: 0] += 1
        }
        return buckets.map { ($0.key, $0.value) }.sorted { $0.month < $1.month }
    }

    private var touchpoints: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("In touch", systemImage: "waveform.path.ecg").font(.headline)
                Spacer()
                Button { showGuide = true } label: { Image(systemName: "bolt.badge.automatic") }
                    .accessibilityLabel("Track messages automatically")
            }
            if let rhythm = person.rhythmDescription {
                Text(rhythm).font(.subheadline)
                if person.isOffRhythm {
                    Label("Longer than usual since you last talked", systemImage: "exclamationmark.circle.fill")
                        .font(.caption.weight(.medium)).foregroundStyle(.orange)
                }
            } else {
                Text(person.contactInteractions.isEmpty ? "No touchpoints logged yet. Calls, messages and meetings show up here." : "A few more touchpoints and Contax will learn your rhythm.")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            if !person.contactInteractions.isEmpty {
                Chart(monthly, id: \.month) { item in
                    BarMark(x: .value("Month", item.month, unit: .month), y: .value("Touchpoints", item.count))
                        .foregroundStyle(Warmth.color(person.warmth).gradient)
                        .cornerRadius(3)
                }
                .chartXAxis { AxisMarks(values: .stride(by: .month, count: 3)) { _ in AxisValueLabel(format: .dateTime.month(.abbreviated)) } }
                .chartYAxis(.hidden)
                .frame(height: 70)
                .accessibilityLabel("Touchpoints per month over the last year")
                let counts = person.touchpointCounts()
                HStack(spacing: 8) {
                    ForEach([InteractionKind.call, .message, .email, .meeting, .introduction], id: \.self) { k in
                        if let n = counts[k], n > 0 {
                            Label("\(n)", systemImage: k.symbol)
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 8).padding(.vertical, 4)
                                .background(Color(.tertiarySystemFill), in: Capsule())
                                .accessibilityLabel("\(n) \(k.title.lowercased())s this year")
                        }
                    }
                }
            }
        }
    }

    // MARK: Up to date

    private var freshness: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Up to date?", systemImage: "checkmark.seal").font(.headline)
                Spacer()
                Text(person.verifiedDescription).font(.caption).foregroundStyle(person.needsVerification ? .orange : .secondary)
            }
            // Pending suggestions show as a banner at the top of the person page.
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    pill("What's new?", "text.bubble") { showWhatsNew = true }
                    pill("Ask for an update", "paperplane") { showAsk = true }
                    pill("Check the web", "globe") { showWeb = true }
                    pill("Still correct", "checkmark") {
                        UpdateEngine.markVerified(person)
                        person.managedObjectContext?.saveIfNeeded()
                        router.show(toast: "Marked \(person.firstName) as up to date")
                    }
                }
            }
        }
    }

    private func pill(_ title: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol).font(.subheadline.weight(.medium))
                .padding(.horizontal, 12).padding(.vertical, 8)
        }
        .buttonStyle(.plain)
        .background(Color.accentColor.opacity(0.12), in: Capsule())
        .foregroundStyle(.tint)
    }
}

// MARK: - What's new?

/// "Tell Contax what's new": your words become suggested updates (and a note).
struct WhatsNewSheet: View {
    @ObservedObject var person: Person
    @Environment(\.dismiss) private var dismiss
    @Environment(\.managedObjectContext) private var ctx
    @State private var text = ""
    @State private var working = false
    @State private var found: [ProposedUpdate]?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("e.g. “She moved to London and joined Stripe as a PM. Had a baby in May!”", text: $text, axis: .vertical)
                        .lineLimit(3...8)
                } footer: {
                    Text(ContactParser.isModelAvailable ? "Contax reads this on your device and suggests updates for you to approve." : "Contax looks for new jobs, titles, cities, numbers and life events, and suggests them for you to approve.")
                }
                if let found {
                    Section(found.isEmpty ? "No changes spotted, saved as a note" : "Suggested updates") {
                        ForEach(found) { u in
                            UpdateRow(update: u,
                                      onAccept: { UpdateEngine.accept(u); ctx.saveIfNeeded() },
                                      onEdit: { UpdateEngine.accept(u); ctx.saveIfNeeded() },
                                      onDismiss: { UpdateEngine.dismiss(u); ctx.saveIfNeeded() })
                            .disabled(u.status != .pending)
                            .opacity(u.status == .pending ? 1 : 0.45)
                        }
                    }
                }
            }
            .navigationTitle("What's new with \(person.firstName)?")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if working { ProgressView() } else {
                        Button("Find updates") { Task { await run() } }
                            .disabled(text.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func run() async {
        working = true
        defer { working = false }
        DataStore.addNote(text, to: person)
        let before = Set(person.pendingUpdates.map(\.objectID))
        await UpdateEngine.proposeFromNotes(text, for: person)
        found = person.pendingUpdates.filter { !before.contains($0.objectID) }
        ctx.saveIfNeeded()
    }
}

// MARK: - Ask for an update

struct AskForUpdateSheet: View {
    @ObservedObject var person: Person
    @Environment(\.dismiss) private var dismiss
    @State private var payload: (url: URL, message: String)?
    @State private var composer: Composer?

    enum Composer: Identifiable { case message, mail; var id: Int { hashValue } }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 18) {
                Text("Ask \(person.firstName) to check their details")
                    .font(.title2.weight(.semibold))
                Text("They get a private link that opens instantly (no app needed), shows what you have, and lets them fix anything that changed. Their reply comes back to you for approval.")
                    .foregroundStyle(.secondary)
                if let payload {
                    Text(payload.message)
                        .font(.callout)
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
                Spacer()
                VStack(spacing: 10) {
                    if let phone = person.phoneList.first?.value, Communicator.canSendText {
                        Button { composer = .message } label: { Label("Send in Messages", systemImage: "message.fill").frame(maxWidth: .infinity) }
                            .prominentButtonStyle().controlSize(.large)
                            .accessibilityHint("To \(phone)")
                    }
                    if person.emailList.first != nil, Communicator.canSendMail {
                        Button { composer = .mail } label: { Label("Send by email", systemImage: "envelope.fill").frame(maxWidth: .infinity) }
                            .glassButtonStyle().controlSize(.large)
                    }
                    if let payload {
                        ShareLink(item: payload.url, message: Text(payload.message)) {
                            Label("Share another way", systemImage: "square.and.arrow.up").frame(maxWidth: .infinity)
                        }
                        .glassButtonStyle().controlSize(.large)
                    }
                }
            }
            .padding(20)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .onAppear { if payload == nil { payload = UpdateRequests.makeRequest(for: person) } }
        .sheet(item: $composer) { c in
            if let payload {
                switch c {
                case .message:
                    MessageComposer(recipients: [person.phoneList.first?.value ?? ""], body: payload.message) { r in
                        if r == .sent { DataStore.logInteraction(.message, with: person, summary: "Asked for an update"); person.managedObjectContext?.saveIfNeeded(); dismiss() }
                    }
                    .ignoresSafeArea()
                case .mail:
                    MailComposer(to: [person.emailList.first?.value ?? ""], subject: "Quick check: are these your latest details?", body: payload.message) { r in
                        if r == .sent { DataStore.logInteraction(.email, with: person, summary: "Asked for an update"); person.managedObjectContext?.saveIfNeeded(); dismiss() }
                    }
                    .ignoresSafeArea()
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

/// Someone asked *you* for an update and you have the full app.
struct RespondToUpdateSheet: View {
    let request: UpdateLinkCodec.Request
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            UpdateResponseForm(request: request)
                .navigationTitle("Update your details")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}

// MARK: - Check the web (Exa)

struct CheckWebSheet: View {
    @ObservedObject var person: Person
    @Environment(\.dismiss) private var dismiss
    @Environment(\.managedObjectContext) private var ctx
    @Environment(PremiumStore.self) private var premium
    @State private var consent = EnrichmentService.hasConsent
    @State private var state: Phase = .idle

    enum Phase {
        case idle, searching
        case done(Int)
        case choose([EnrichmentCandidate])
        case none
        case failed(String)
    }

    var body: some View {
        NavigationStack {
            Group {
                if !premium.isPremium {
                    PaywallView(feature: .enrichment)
                } else if !consent {
                    consentView
                } else {
                    content
                }
            }
            .navigationTitle("Check the web")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .task(id: consent) { if consent && premium.isPremium, case .idle = state { await run() } }
    }

    private var consentView: some View {
        VStack(alignment: .leading, spacing: 16) {
            Image(systemName: "globe").font(.largeTitle).foregroundStyle(.tint)
            Text("Find public profile updates").font(.title2.weight(.semibold))
            Text("Contax sends this person's name, company and city to Exa, a people-search service, to find public profiles like LinkedIn or a personal site. Nothing else leaves your device, and every change is a suggestion you approve.")
                .foregroundStyle(.secondary)
            Spacer()
            Button { EnrichmentService.hasConsent = true; consent = true } label: {
                Text("Continue").frame(maxWidth: .infinity)
            }
            .prominentButtonStyle().controlSize(.large)
        }
        .padding(20)
    }

    @ViewBuilder
    private var content: some View {
        switch state {
        case .idle, .searching:
            VStack(spacing: 14) {
                ProgressView()
                Text("Looking for \(person.firstName)'s public profile…").foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .done(let n):
            List {
                Section {
                    Label(n == 0 ? "Everything matches what you have." : "Found \(n) possible \(n == 1 ? "change" : "changes").",
                          systemImage: n == 0 ? "checkmark.seal.fill" : "sparkles")
                }
                Section {
                    ForEach(person.pendingUpdates.filter { $0.updateSource == .exa }) { u in
                        UpdateRow(update: u, onAccept: { UpdateEngine.accept(u); ctx.saveIfNeeded() },
                                  onEdit: { UpdateEngine.accept(u); ctx.saveIfNeeded() },
                                  onDismiss: { UpdateEngine.dismiss(u); ctx.saveIfNeeded() })
                    }
                }
            }
        case .choose(let candidates):
            List {
                Section {
                    ForEach(candidates) { c in
                        Button {
                            Task {
                                state = .searching
                                let n = await EnrichmentService.shared.apply(c, to: person)
                                state = .done(n)
                            }
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(c.title.isEmpty ? c.url : c.title).font(.body.weight(.semibold)).foregroundStyle(.primary)
                                Text(URL(string: c.url)?.host ?? c.url).font(.caption).foregroundStyle(.tint)
                                if let h = c.highlights.first ?? c.text.split(separator: "\n").first.map(String.init) {
                                    Text(h).font(.caption).foregroundStyle(.secondary).lineLimit(3)
                                }
                            }
                        }
                    }
                } header: {
                    Text("Which one is \(person.displayName)?")
                } footer: {
                    Text("Contax never guesses who someone is. Pick the right profile, or close if none match.")
                }
            }
        case .none:
            ContentUnavailableView("No public profile found", systemImage: "person.crop.circle.badge.questionmark",
                                   description: Text("Try adding their company or city, then check again."))
        case .failed(let message):
            ContentUnavailableView("Couldn't check right now", systemImage: "exclamationmark.triangle", description: Text(message))
        }
    }

    private func run() async {
        state = .searching
        do {
            switch try await EnrichmentService.shared.checkForUpdates(person) {
            case .proposed(let n, _): state = .done(n)
            case .needsConfirmation(let c): state = .choose(c)
            case .noMatch: state = .none
            }
        } catch let e as EnrichmentError {
            state = .failed(e.friendlyMessage)
        } catch {
            state = .failed(error.localizedDescription)
        }
    }
}

// MARK: - Track messages with Shortcuts

/// iOS doesn't let apps read Messages, but Shortcuts automations can tell Contax when you talk.
struct TrackMessagesGuideSheet: View {
    var person: Person? = nil
    @Environment(\.dismiss) private var dismiss

    private var steps: [String] {
        let who = person?.firstName ?? "someone"
        return [
            "Open the Shortcuts app and tap Automation.",
            "Tap + and choose Message.",
            "Under Sender, choose \(who). Turn on Run Immediately.",
            "Add the action “Log Message in Contax” and pick \(who) (or pass the Sender).",
            "Done. Each message from \(who) now counts as a touchpoint.",
        ]
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("iOS keeps your Messages private from every app, including Contax. A Shortcuts automation is the Apple-approved way to log conversations automatically, and you stay in control.")
                        .foregroundStyle(.secondary)
                }
                Section("Set it up once") {
                    ForEach(Array(steps.enumerated()), id: \.offset) { i, step in
                        HStack(alignment: .firstTextBaseline, spacing: 12) {
                            Text("\(i + 1)").font(.headline.monospacedDigit()).foregroundStyle(.tint)
                            Text(step)
                        }
                    }
                }
                Section {
                    ShortcutsLink()
                        .shortcutsLinkStyle(.automaticOutline)
                        .frame(maxWidth: .infinity)
                        .listRowBackground(Color.clear)
                } footer: {
                    Text("Works the same for Mail (“When I get an email from…”). Calls you start from Contax and calendar meetings are logged automatically.")
                }
            }
            .navigationTitle("Track messages automatically")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}
