import CoreData
import SwiftUI

// MARK: - Ask Contax answer

struct AskContaxCard: View {
    let question: String
    let answer: Intelligent<AskContax.Answer>?
    var onDismiss: (() -> Void)? = nil
    @Environment(\.managedObjectContext) private var ctx
    @Environment(AppRouter.self) private var router
    @State private var showConsent = false

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label(answer == nil ? "Answering…" : "Ask Contax", systemImage: "sparkles").font(.subheadline.weight(.semibold)).foregroundStyle(.tint)
                    Spacer()
                    if let answer { IntelligenceBadge(source: answer.source) }
                    if let onDismiss {
                        Button(action: onDismiss) { Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary) }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Dismiss answer")
                    }
                }
                if let answer {
                    Text(answer.value.text).font(.callout).fixedSize(horizontal: false, vertical: true)
                    let people = answer.value.personIDs.compactMap { DataStore.person(id: $0, in: ctx) }
                    if !people.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 10) {
                                ForEach(people) { p in
                                    Button { router.push(.person(p.objectID)) } label: {
                                        VStack(spacing: 4) {
                                            WarmthAvatar(person: p, size: 44)
                                            Text(p.firstName).font(.caption).lineLimit(1)
                                        }
                                        .frame(width: 64)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                    if answer.source == .rules && !Intelligence.onDeviceModelAvailable && !CloudAI.userEnabled && ContaxCloud.firebaseConfigured {
                        Button("Get smarter answers with Advanced AI") { showConsent = true }.font(.caption)
                    }
                } else {
                    ThinkingShimmer(lines: 3)
                }
            }
            .padding(.vertical, 4)
            .animation(.smooth, value: answer?.value)
        }
        .sheet(isPresented: $showConsent) { GeminiConsentSheet(task: .askContax) }
    }
}

// MARK: - Semantic "Related" results

struct RelatedPeopleSection: View {
    let query: String
    let excluding: Set<NSManagedObjectID>
    @Environment(\.managedObjectContext) private var ctx
    @Environment(AppRouter.self) private var router
    @State private var hits: [(Person, String)] = []

    var body: some View {
        Group {
            if !hits.isEmpty {
                Section {
                    ForEach(hits, id: \.0.objectID) { p, snippet in
                        Button { router.push(.person(p.objectID)) } label: {
                            HStack(spacing: 12) {
                                WarmthAvatar(person: p, size: 38)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(p.displayName).font(.body.weight(.medium)).foregroundStyle(.primary)
                                    Text("“\(snippet)”").font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                }
                            }
                        }
                    }
                } header: {
                    HStack {
                        Text("Related")
                        Spacer()
                        IntelligenceBadge(source: .rules).textCase(nil)
                    }
                } footer: {
                    Text("Matched by meaning in your notes and things to remember.")
                }
            }
        }
        .task(id: query) {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, query.count >= 3 else { hits = []; return }
            hits = SemanticIndex.shared.search(query, limit: 8).compactMap { h in
                guard let p = DataStore.person(id: h.personID, in: ctx), !excluding.contains(p.objectID) else { return nil }
                return (p, h.snippet)
            }
        }
    }
}

// MARK: - People on the web (Exa)

struct WebPeopleSection: View {
    let query: String
    @Environment(\.managedObjectContext) private var ctx
    @Environment(AppRouter.self) private var router
    @State private var web = WebPeopleSearch.shared
    @State private var showConsent = false
    /// Mirrors the stored consent so the view re-renders the moment the user agrees.
    @State private var consented = WebPeopleSearch.hasConsent
    @FetchRequest(sortDescriptors: [], predicate: DataStore.activePeoplePredicate) private var people: FetchedResults<Person>

    var body: some View {
        Section {
            if !consented {
                VStack(alignment: .leading, spacing: 8) {
                    Label("Search people on the web", systemImage: "globe").font(.headline)
                    Text("Your search text is sent to Exa through Contax's server to find public profiles. Results aren't saved unless you add someone.")
                        .font(.subheadline).foregroundStyle(.secondary)
                    Button("Search the web") {
                        WebPeopleSearch.hasConsent = true
                        consented = true
                        Task { await web.search(query) }
                    }
                    .prominentButtonStyle()
                    .disabled(query.count < 3)
                }
                .padding(.vertical, 4)
            } else if web.isSearching {
                HStack(spacing: 10) { ProgressView(); Text("Looking for “\(query)” on the web…").foregroundStyle(.secondary) }
            } else if let err = web.errorMessage {
                VStack(alignment: .leading, spacing: 8) {
                    Label(err, systemImage: web.needsPremium ? "crown.fill" : "exclamationmark.triangle").foregroundStyle(.secondary)
                    if web.needsPremium {
                        Button("See Premium") { router.sheet = .paywall(.enrichment) }.prominentButtonStyle()
                    } else {
                        Button("Try again") { Task { await web.search(query) } }
                    }
                }
            } else if web.results.isEmpty {
                Button { Task { await web.search(query) } } label: {
                    Label("Search the web for “\(query)”", systemImage: "globe")
                }
                .disabled(query.count < 3)
            } else {
                ForEach(web.results) { r in
                    WebResultCard(result: r, people: Array(people))
                }
            }
        } header: {
            HStack {
                Text("People on the web")
                Spacer()
                if let n = web.remainingToday { Text("\(n) lookups left today").textCase(nil) }
            }
        }
        .task(id: query) {
            guard WebPeopleSearch.hasConsent, query.count >= 3, query != web.query else { return }
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            await web.search(query)
        }
    }
}

struct WebResultCard: View {
    let result: WebPeopleSearch.WebPerson
    let people: [Person]
    @Environment(AppRouter.self) private var router
    @Environment(\.openURL) private var openURL
    @State private var draftFor: Person?

    var body: some View {
        let existing = WebPeopleSearch.existingMatch(for: result, in: people)
        let paths = existing == nil ? WebPeopleSearch.introPaths(for: result, in: people) : []
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                AsyncImage(url: result.imageURL) { phase in
                    if let img = phase.image { img.resizable().scaledToFill() }
                    else { AvatarView(initials: initials, seed: result.name, size: 48) }
                }
                .frame(width: 48, height: 48)
                .clipShape(Circle())
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(result.name).font(.body.weight(.semibold))
                        Text("Web").font(.caption2.weight(.bold)).padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Color.blue.opacity(0.14), in: Capsule()).foregroundStyle(.blue)
                    }
                    let role = [result.title, result.company].filter { !$0.isEmpty }.joined(separator: " at ")
                    Text(role.isEmpty ? result.headline : role).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                    Text([result.city, result.domain].filter { !$0.isEmpty }.joined(separator: " · ")).font(.caption).foregroundStyle(.tertiary)
                }
            }
            if let existing {
                Button { router.push(.person(existing.objectID)) } label: {
                    Label("Already in your contacts — \(existing.displayName)", systemImage: "person.crop.circle.badge.checkmark").font(.subheadline)
                }
            } else {
                HStack(spacing: 8) {
                    Button {
                        router.sheet = .newPerson(prefill: WebPeopleSearch.snapshot(for: result))
                    } label: { Label("Add to Contax", systemImage: "person.badge.plus") }
                    .prominentButtonStyle().controlSize(.small)
                    Button { if let u = URL(string: result.url) { openURL(u) } } label: { Label("Profile", systemImage: "safari") }
                        .glassButtonStyle().controlSize(.small)
                }
                if !paths.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(introHeadline(paths)).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        ForEach(paths) { path in
                            Button { draftFor = path.person } label: {
                                HStack(spacing: 8) {
                                    WarmthAvatar(person: path.person, size: 26)
                                    Text("Ask \(path.person.firstName) for an intro").font(.subheadline)
                                    Text("· \(path.label)").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
        .padding(.vertical, 4)
        .sheet(item: $draftFor) { p in IntroRequestSheet(connector: p, targetName: result.name) }
    }

    private var initials: String {
        result.name.split(separator: " ").prefix(2).compactMap(\.first).map(String.init).joined().uppercased()
    }

    private func introHeadline(_ paths: [WebPeopleSearch.IntroPath]) -> String {
        let atCompany = paths.filter { $0.reason == .sameCompany }.count
        if atCompany > 0, !result.company.isEmpty { return "You know \(atCompany) \(atCompany == 1 ? "person" : "people") at \(result.company)" }
        return "Warm intro paths"
    }
}

/// Drafts "Would you be open to introducing me to <name>?" to someone you know.
struct IntroRequestSheet: View {
    let connector: Person
    let targetName: String
    @State private var text = ""
    @State private var showComposer = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextEditor(text: $text).frame(minHeight: 140)
                    WriteItForMeButton(kind: .introRequest(targetName: targetName), person: connector) { text = $0 }
                } header: { Text("To \(connector.displayName)") }
            }
            .navigationTitle("Ask for an intro")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Send") {
                        if let phone = connector.phoneList.first?.value {
                            if Communicator.canSendText { showComposer = true } else { Communicator.openMessages(phone, body: text); dismiss() }
                        } else if let email = connector.emailList.first?.value {
                            Communicator.openMail(email, subject: "Intro to \(targetName)?", body: text); dismiss()
                        }
                    }
                    .disabled(text.isEmpty || (connector.phoneList.isEmpty && connector.emailList.isEmpty))
                }
            }
            .onAppear { if text.isEmpty { text = Drafter.template(.introRequest(targetName: targetName), for: connector, myName: "") } }
            .sheet(isPresented: $showComposer) {
                MessageComposer(recipients: connector.phoneList.compactMap(\.value).prefix(1).map { $0 }, body: text) { result in
                    if result == .sent {
                        DataStore.logInteraction(.message, with: connector, summary: "Asked for an intro to \(targetName)")
                        connector.managedObjectContext?.saveIfNeeded()
                    }
                    dismiss()
                }
            }
        }
    }
}
