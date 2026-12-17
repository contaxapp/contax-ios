import Contacts
import CoreData
import SwiftUI

// MARK: - vCard import

struct VCardImportSheet: View {
    let url: URL

    @Environment(\.managedObjectContext) private var ctx
    @Environment(\.dismiss) private var dismiss
    @Environment(AppRouter.self) private var router

    struct Candidate: Identifiable {
        let id = UUID()
        var snapshot: PersonSnapshot
        var photo: Data?
        var existing: Bool
    }

    @State private var candidates: [Candidate] = []
    @State private var selected = Set<UUID>()
    @State private var loading = true
    @State private var failed = false

    var body: some View {
        NavigationStack {
            List {
                if !candidates.isEmpty {
                    Section {
                        Button(selected.count == candidates.count ? "Deselect All" : "Select All") {
                            selected = selected.count == candidates.count ? [] : Set(candidates.map(\.id))
                        }
                    }
                    Section("\(candidates.count) contact\(candidates.count == 1 ? "" : "s") in file") {
                        ForEach(candidates) { c in
                            Button {
                                if selected.contains(c.id) { selected.remove(c.id) } else { selected.insert(c.id) }
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: selected.contains(c.id) ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(selected.contains(c.id) ? Color.accentColor : Color.secondary)
                                        .font(.title3)
                                    AvatarView(snapshot: c.snapshot, imageData: c.photo, size: 38)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(c.snapshot.displayName).foregroundStyle(.primary)
                                        Text(c.existing ? "Already in Contax" : (c.snapshot.subtitle.isEmpty ? (c.snapshot.phones.first?.value ?? c.snapshot.emails.first?.value ?? "") : c.snapshot.subtitle))
                                            .font(.caption).foregroundStyle(c.existing ? Color.orange : Color.secondary)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .overlay {
                if loading { ProgressView("Reading file…") }
                else if failed || candidates.isEmpty {
                    ContentUnavailableView("No contacts found", systemImage: "person.crop.circle.badge.questionmark",
                                           description: Text("This file doesn't contain any readable vCards."))
                }
            }
            .navigationTitle("Import vCard")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Import \(selected.count)") { importSelected() }.fontWeight(.semibold).disabled(selected.isEmpty)
                }
            }
            .task { load() }
        }
    }

    private func load() {
        defer { loading = false }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else { failed = true; return }
        var found: [(PersonSnapshot, Data?)] = []
        if let contacts = try? CNContactVCardSerialization.contacts(with: data), !contacts.isEmpty {
            let keys = CNKeys.keys(includeNotes: false)
            for c in contacts {
                if c.areKeysAvailable(keys) {
                    var s = PersonSnapshot(cn: c, includeNotes: c.isKeyAvailable(CNContactNoteKey))
                    if s.notes.first?.isEmpty == true { s.notes = [] }
                    found.append((s, c.isKeyAvailable(CNContactImageDataKey) ? c.imageData : nil))
                } else {
                    found = []
                    break
                }
            }
        }
        if found.isEmpty, let text = String(data: data, encoding: .utf8) {
            found = VCardCodec.decode(text).map { ($0, nil) }
        }
        let matcher = ContactMatcher(people: DataStore.allPeople(in: ctx))
        candidates = found.map { Candidate(snapshot: $0.0, photo: $0.1, existing: matcher.bestMatch(for: $0.0) != nil) }
        selected = Set(candidates.filter { !$0.existing }.map(\.id))
    }

    private func importSelected() {
        var count = 0
        for c in candidates where selected.contains(c.id) {
            var s = c.snapshot
            s.id = UUID()
            let p = DataStore.createPerson(from: s, in: ctx, source: "import")
            if let photo = c.photo {
                p.photoData = photo
                p.thumbnailData = ImageTools.thumbnail(from: photo)
            }
            PeopleActions.resolveTimeZone(for: p, geocode: false)
            count += 1
        }
        ctx.saveIfNeeded()
        router.show(toast: "Imported \(count) \(count == 1 ? "person" : "people")")
        dismiss()
    }
}

// MARK: - Shared link import

/// Opened when someone shares a Contax card link (the same payload the App Clip shows).
struct ImportLinkSheet: View {
    let snapshot: PersonSnapshot

    @Environment(\.managedObjectContext) private var ctx
    @Environment(\.dismiss) private var dismiss
    @Environment(AppRouter.self) private var router
    @State private var match: Person?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    AvatarView(snapshot: snapshot, size: 96).padding(.top, 12)
                    VStack(spacing: 4) {
                        Text(snapshot.displayName).font(.title2.weight(.bold))
                        if !snapshot.subtitle.isEmpty { Text(snapshot.subtitle).foregroundStyle(.secondary) }
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(snapshot.phones, id: \.self) { FieldRow(label: $0.label, value: $0.value) }
                        ForEach(snapshot.emails, id: \.self) { FieldRow(label: $0.label, value: $0.value) }
                        ForEach(snapshot.socials, id: \.self) { FieldRow(label: LabelOptions.socialTitle($0.service), value: $0.username.isEmpty ? $0.url : $0.username) }
                        if !snapshot.city.isEmpty || !snapshot.country.isEmpty {
                            FieldRow(label: "location", value: [snapshot.city, snapshot.country].filter { !$0.isEmpty }.joined(separator: ", "))
                        }
                    }
                    .card()

                    if let match {
                        VStack(spacing: 10) {
                            Label("Looks like \(match.displayName) is already in Contax", systemImage: "person.crop.circle.badge.checkmark")
                                .font(.subheadline).foregroundStyle(.secondary)
                            Button { update(match) } label: { Text("Update \(match.firstName)").frame(maxWidth: .infinity) }
                                .prominentButtonStyle().controlSize(.large)
                            Button { addNew() } label: { Text("Add as New Person").frame(maxWidth: .infinity) }
                                .glassButtonStyle().controlSize(.large)
                        }
                    } else {
                        Button { addNew() } label: { Text("Add to Contax").frame(maxWidth: .infinity) }
                            .prominentButtonStyle().controlSize(.large)
                    }
                }
                .padding()
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Shared Contact")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .onAppear {
                match = ContactMatcher(people: DataStore.allPeople(in: ctx)).bestMatch(for: snapshot)
            }
        }
    }

    private func update(_ p: Person) {
        let before = p.snapshot()
        var merged = before
        AppleContactsSync.fillGaps(&merged, from: snapshot)
        if (merged.city.isEmpty) { merged.city = snapshot.city }
        if (merged.country.isEmpty) { merged.country = snapshot.country }
        p.apply(merged)
        DataStore.recordRevision(for: p, previous: before, summary: "Updated from a shared card")
        ctx.saveIfNeeded()
        dismiss()
        router.openPerson(id: p.uuid)
        router.show(toast: "Updated \(p.firstName)")
    }

    private func addNew() {
        var s = snapshot
        s.id = UUID()
        let p = DataStore.createPerson(from: s, in: ctx, source: "link")
        ConferenceMode.shared.tag(p)
        PeopleActions.resolveTimeZone(for: p, geocode: !s.city.isEmpty)
        ctx.saveIfNeeded()
        dismiss()
        router.openPerson(id: p.uuid)
        router.show(toast: "Added \(p.displayName)")
    }
}
