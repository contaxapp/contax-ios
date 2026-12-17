import CloudKit
import CoreData
import SwiftUI

struct SharedCollectionsView: View {
    @FetchRequest(sortDescriptors: [NSSortDescriptor(key: "modifiedAt", ascending: false)])
    private var collections: FetchedResults<SharedCollection>

    private var persistence: PersistenceController { .shared }

    private var sharedWithMe: [SharedCollection] { collections.filter { persistence.isInSharedStore($0) } }
    private var mine: [SharedCollection] { collections.filter { !persistence.isInSharedStore($0) } }

    var body: some View {
        List {
            if collections.isEmpty {
                ContentUnavailableView {
                    Label("Nothing Shared Yet", systemImage: "person.3.sequence")
                } description: {
                    Text("Share people or a whole group with family or colleagues through iCloud. When someone shares with you, it appears here. Everyone sees updates automatically.")
                } actions: {
                    if !PremiumStore.shared.isPremium {
                        Button("Unlock team sharing") { AppRouter.shared.sheet = .paywall(.sharing) }
                            .prominentButtonStyle()
                    }
                }
                .listRowBackground(Color.clear)
            }

            if !sharedWithMe.isEmpty {
                Section {
                    ForEach(sharedWithMe) { c in
                        NavigationLink(value: Route.sharedCollection(c.objectID)) { SharedCollectionRow(collection: c) }
                    }
                } header: {
                    Text("Shared with me")
                }
            }

            if !mine.isEmpty {
                Section {
                    ForEach(mine) { c in
                        NavigationLink(value: Route.sharedCollection(c.objectID)) { SharedCollectionRow(collection: c) }
                    }
                } header: {
                    Text("Shared by me")
                } footer: {
                    Text("Cards update for everyone when you edit the people in them.")
                }
            }

            Section {
                LiveCardShareButton(profile: nil)
            } footer: {
                Text("Your live card keeps your details up to date for everyone you share it with. They can accept each update.")
            }
        }
        .navigationTitle("Shared")
    }
}

struct SharedCollectionRow: View {
    @ObservedObject var collection: SharedCollection
    @State private var share: CKShare?

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(LinearGradient(colors: collection.kind == .meCard ? [.teal, .blue] : [.indigo, .purple], startPoint: .topLeading, endPoint: .bottomTrailing))
                Image(systemName: collection.kind == .meCard ? "person.crop.rectangle.fill" : "person.3.sequence.fill")
                    .foregroundStyle(.white)
                    .font(.system(size: 17, weight: .semibold))
            }
            .frame(width: 42, height: 42)

            VStack(alignment: .leading, spacing: 2) {
                Text(collection.title?.isEmpty == false ? collection.title! : "Shared contacts")
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                Text(detail).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .task(id: collection.objectID) {
            share = PersistenceController.shared.existingShare(for: collection)
        }
    }

    private var detail: String {
        let count = collection.cards?.count ?? 0
        var parts = [collection.kind == .meCard ? "Live card" : "\(count) \(count == 1 ? "person" : "people")"]
        if PersistenceController.shared.isInSharedStore(collection) {
            let owner = share?.owner.userIdentity.nameComponents.map { PersonNameComponentsFormatter().string(from: $0) } ?? collection.ownerName ?? ""
            if !owner.isEmpty { parts.append("from \(owner)") }
        } else if let share {
            let others = share.participants.filter { $0.role != .owner }.count
            parts.append(others == 0 ? "Not accepted yet" : "\(others) \(others == 1 ? "person" : "people")")
        } else {
            parts.append("Not shared")
        }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Detail

struct SharedCollectionDetailView: View {
    @ObservedObject var collection: SharedCollection
    @Environment(\.managedObjectContext) private var ctx
    @Environment(\.dismiss) private var dismiss

    @State private var previewCard: SharedCard?
    @State private var showPicker = false
    @State private var confirmStop = false
    @State private var working = false
    @State private var share: CKShare?

    private var persistence: PersistenceController { .shared }
    private var isIncoming: Bool { persistence.isInSharedStore(collection) }
    private var canEdit: Bool { persistence.canEdit(collection) }

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Text(collection.kind == .meCard ? "Live card" : "Shared collection")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .textCase(.uppercase)
                    if let share {
                        let participants = share.participants.filter { $0.role != .owner }
                        Text(isIncoming ? "Shared by \(ownerName)" : participants.isEmpty ? "Waiting for people to accept" : "Shared with \(participants.count) \(participants.count == 1 ? "person" : "people")")
                            .font(.subheadline)
                    }
                    if let date = collection.modifiedAt {
                        Text("Updated \(date.formatted(.relative(presentation: .named)))").font(.footnote).foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)
            }

            Section("People") {
                ForEach(collection.cardList) { card in
                    SharedCardRow(card: card) { previewCard = card }
                        .swipeActions {
                            if canEdit && (!isIncoming || collection.kind == .people) {
                                Button(role: .destructive) {
                                    ctx.delete(card)
                                    collection.modifiedAt = .now
                                    ctx.saveIfNeeded()
                                } label: { Label("Remove", systemImage: "trash") }
                            }
                        }
                }
                if collection.cardList.isEmpty {
                    Text("No people in this collection").foregroundStyle(.secondary)
                }
            }

            if isIncoming {
                let unsaved = collection.cardList.filter {
                    if case .notSaved = SharingService.status(of: $0, in: ctx) { return true }
                    if case .updateAvailable = SharingService.status(of: $0, in: ctx) { return true }
                    return false
                }
                if !unsaved.isEmpty {
                    Section {
                        Button {
                            unsaved.forEach { SharingService.saveToMyContacts($0, in: ctx) }
                            AppRouter.shared.show(toast: "Saved \(unsaved.count) to your contacts")
                        } label: {
                            Label("Save all to my contacts", systemImage: "square.and.arrow.down.on.square")
                        }
                    }
                }
            }
        }
        .navigationTitle(collection.title?.isEmpty == false ? collection.title! : "Shared")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button { manageSharing() } label: { Label(isIncoming ? "Sharing options" : "Manage people", systemImage: "person.crop.circle.badge.plus") }
                    if !isIncoming && collection.kind == .people {
                        Button { showPicker = true } label: { Label("Add people", systemImage: "plus") }
                    }
                    if !isIncoming, let url = ExportService.vCardFile(for: collection.cardList.compactMap { $0.sourcePersonID.flatMap { DataStore.person(id: $0, in: ctx) } }, name: collection.title ?? "Shared") {
                        ShareLink(item: url) { Label("Export vCards", systemImage: "square.and.arrow.up") }
                    }
                    Divider()
                    Button(role: .destructive) { confirmStop = true } label: {
                        Label(isIncoming ? "Remove from my account" : "Stop sharing & delete", systemImage: isIncoming ? "rectangle.portrait.and.arrow.right" : "trash")
                    }
                } label: {
                    if working { ProgressView() } else { Image(systemName: "ellipsis.circle") }
                }
            }
        }
        .task(id: collection.objectID) { share = persistence.existingShare(for: collection) }
        .sheet(item: $previewCard) { card in
            SharedCardPreview(card: card, canEdit: canEdit)
        }
        .sheet(isPresented: $showPicker) {
            SharingPeoplePicker(excluding: Set(collection.cardList.compactMap(\.sourcePersonID))) { people in
                people.forEach { SharingService.addCard(for: $0, to: collection) }
                ctx.saveIfNeeded()
            }
        }
        .confirmationDialog(isIncoming ? "Remove this shared collection?" : "Stop sharing and delete this collection?", isPresented: $confirmStop, titleVisibility: .visible) {
            Button(isIncoming ? "Remove" : "Stop Sharing", role: .destructive) { stop() }
        } message: {
            Text(isIncoming ? "People you already saved to your contacts stay. You'll stop receiving updates." : "Everyone you shared with will lose access. Your own contacts aren't affected.")
        }
    }

    private var ownerName: String {
        share?.owner.userIdentity.nameComponents.map { PersonNameComponentsFormatter().string(from: $0) }
            ?? (collection.ownerName?.isEmpty == false ? collection.ownerName! : "someone")
    }

    private func manageSharing() {
        working = true
        Task { @MainActor in
            defer { working = false }
            do {
                let s: CKShare
                if let existing = persistence.existingShare(for: collection) {
                    s = existing
                } else if isIncoming {
                    return
                } else {
                    s = try await SharingService.share(collection)
                }
                share = s
                CloudSharingPresenter.shared.present(share: s, title: collection.title ?? "Contax", thumbnail: SharingService.thumbnail(for: collection), isParticipant: isIncoming)
            } catch {
                UIKitPresenter.alert("Can't Share", message: error.localizedDescription)
            }
        }
    }

    private func stop() {
        working = true
        Task { @MainActor in
            defer { working = false }
            if isIncoming {
                do { try await SharingService.leave(collection) } catch {
                    UIKitPresenter.alert("Couldn't Remove", message: error.localizedDescription)
                    return
                }
            } else {
                SharingService.deleteCollection(collection)
            }
            dismiss()
        }
    }
}

struct SharedCardRow: View {
    @ObservedObject var card: SharedCard
    var onTap: () -> Void
    @Environment(\.managedObjectContext) private var ctx

    var body: some View {
        let snap = card.decoded ?? PersonSnapshot()
        HStack(spacing: 12) {
            Button(action: onTap) {
                HStack(spacing: 12) {
                    AvatarView(snapshot: snap, imageData: card.photoData, size: 42)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(snap.displayName).font(.body.weight(.medium)).foregroundStyle(.primary).lineLimit(1)
                        if !snap.subtitle.isEmpty {
                            Text(snap.subtitle).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                        }
                        if let comment = card.comment, !comment.isEmpty {
                            Label(comment, systemImage: "text.bubble").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                }
            }
            .buttonStyle(.plain)
            Spacer(minLength: 0)
            statusButton
        }
    }

    @ViewBuilder
    private var statusButton: some View {
        if PersistenceController.shared.isInSharedStore(card) {
            switch SharingService.status(of: card, in: ctx) {
            case .notSaved:
                Button("Save") {
                    SharingService.saveToMyContacts(card, in: ctx)
                    AppRouter.shared.show(toast: "Saved to your contacts")
                }
                .glassButtonStyle()
                .controlSize(.small)
            case .updateAvailable(let p):
                Button("Update") {
                    SharingService.applyUpdate(card, to: p)
                    AppRouter.shared.show(toast: "\(p.firstName) updated")
                }
                .prominentButtonStyle()
                .controlSize(.small)
            case .saved:
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityLabel("In your contacts")
            }
        }
    }
}

struct SharedCardPreview: View {
    @ObservedObject var card: SharedCard
    let canEdit: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.managedObjectContext) private var ctx
    @State private var comment = ""

    var body: some View {
        let s = card.decoded ?? PersonSnapshot()
        NavigationStack {
            List {
                Section {
                    VStack(spacing: 10) {
                        AvatarView(snapshot: s, imageData: card.photoData, size: 88)
                        Text(s.displayName).font(.title2.weight(.semibold))
                        if !s.subtitle.isEmpty { Text(s.subtitle).foregroundStyle(.secondary) }
                    }
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.clear)
                }
                if !s.phones.isEmpty {
                    Section("Phone") { ForEach(s.phones, id: \.self) { LabeledContent($0.label.capitalized, value: $0.value) } }
                }
                if !s.emails.isEmpty {
                    Section("Email") { ForEach(s.emails, id: \.self) { LabeledContent($0.label.capitalized, value: $0.value) } }
                }
                if !s.addresses.isEmpty {
                    Section("Address") { ForEach(s.addresses, id: \.self) { LabeledContent($0.label.capitalized, value: $0.singleLine) } }
                }
                if !s.socials.isEmpty {
                    Section("Profiles") { ForEach(s.socials, id: \.self) { LabeledContent($0.service.capitalized, value: $0.username.isEmpty ? $0.url : $0.username) } }
                }
                if let b = s.birthday {
                    Section("Birthday") {
                        Text(b.year > 0 ? "\(b.day)/\(b.month)/\(b.year)" : "\(b.day)/\(b.month)")
                    }
                }
                Section {
                    if canEdit {
                        TextField("Add a note for everyone…", text: $comment, axis: .vertical)
                            .lineLimit(2...6)
                    } else {
                        Text(card.comment?.isEmpty == false ? card.comment! : "No shared note").foregroundStyle(.secondary)
                    }
                } header: {
                    Text("Shared note")
                } footer: {
                    Text("Everyone with access to this collection sees this note.")
                }
                if PersistenceController.shared.isInSharedStore(card) {
                    Section {
                        switch SharingService.status(of: card, in: ctx) {
                        case .notSaved:
                            Button { SharingService.saveToMyContacts(card, in: ctx); dismiss() } label: { Label("Save to my contacts", systemImage: "person.crop.circle.badge.plus") }
                        case .updateAvailable(let p):
                            Button { SharingService.applyUpdate(card, to: p); dismiss() } label: { Label("Apply update to \(p.firstName)", systemImage: "arrow.triangle.2.circlepath") }
                        case .saved(let p):
                            Button {
                                dismiss()
                                AppRouter.shared.push(.person(p.objectID))
                            } label: { Label("Open \(p.firstName) in Contax", systemImage: "person.crop.circle") }
                        }
                    }
                }
            }
            .navigationTitle("Card")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        if canEdit, comment != (card.comment ?? "") {
                            card.comment = comment
                            card.modifiedAt = .now
                            ctx.saveIfNeeded()
                        }
                        dismiss()
                    }
                }
            }
            .onAppear { comment = card.comment ?? "" }
        }
        .presentationDetents([.medium, .large])
    }
}

/// Multi-select picker for adding people to a shared collection.
struct SharingPeoplePicker: View {
    let excluding: Set<UUID>
    let onDone: ([Person]) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.managedObjectContext) private var ctx
    @State private var query = ""
    @State private var selected = Set<NSManagedObjectID>()

    var body: some View {
        let people = DataStore.allPeople(in: ctx).filter { p in
            !excluding.contains(p.uuid) && (query.isEmpty || p.displayName.folded.contains(query.folded) || (p.organization ?? "").folded.contains(query.folded))
        }
        NavigationStack {
            List(people) { p in
                Button {
                    if selected.contains(p.objectID) { selected.remove(p.objectID) } else { selected.insert(p.objectID) }
                } label: {
                    HStack {
                        PersonRow(person: p, showAccessLevel: false)
                        Image(systemName: selected.contains(p.objectID) ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(selected.contains(p.objectID) ? Color.accentColor : Color.secondary)
                    }
                }
                .buttonStyle(.plain)
            }
            .searchable(text: $query)
            .navigationTitle("Add People")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add \(selected.isEmpty ? "" : "\(selected.count)")") {
                        onDone(people.filter { selected.contains($0.objectID) })
                        dismiss()
                    }
                    .disabled(selected.isEmpty)
                }
            }
        }
    }
}
