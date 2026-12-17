import Contacts
import CoreData
import SwiftUI

/// Reviews things shared into Contax from other apps ("Share to Contax"): text, vCards,
/// business-card photos and profile links. Each item is removed from the inbox once handled.
struct InboxReviewSheet: View {
    let item: InboxItem

    @Environment(\.dismiss) private var dismiss
    @Environment(\.managedObjectContext) private var ctx
    @Environment(PremiumStore.self) private var premium

    @State private var drafts: [Draft] = []
    @State private var loading = true
    @State private var saved = false
    @State private var usedModel = false

    struct Draft: Identifiable {
        let id = UUID()
        var snapshot: PersonSnapshot
        var image: UIImage?
        var photo: Data?
        var include = true
        var match: Person?
        var note: String = ""
    }

    private var remaining: Int { max(0, ShareInbox.items().count - 1) }

    var body: some View {
        NavigationStack {
            Group {
                if loading {
                    VStack(spacing: 14) {
                        ProgressView()
                        Text(loadingText).font(.subheadline).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if item.kind == .image && !premium.isPremium {
                    PremiumFeatureLockView(feature: .cardScanning)
                } else if drafts.isEmpty {
                    ContentUnavailableView("Nothing to add", systemImage: "tray",
                                           description: Text("Contax couldn't find contact details in what you shared."))
                } else {
                    list
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Menu {
                        Button("Review later", systemImage: "clock") { dismiss() }
                        Button("Discard", systemImage: "trash", role: .destructive) { finish() }
                    } label: { Text("Close") }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(saveTitle) { save() }
                        .disabled(loading || drafts.filter(\.include).isEmpty || (item.kind == .image && !premium.isPremium))
                        .fontWeight(.semibold)
                }
            }
            .safeAreaInset(edge: .bottom) {
                if remaining > 0 {
                    Text("\(remaining) more shared item\(remaining == 1 ? "" : "s") waiting")
                        .font(.footnote).foregroundStyle(.secondary)
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .glassCapsule(interactive: false)
                        .padding(.bottom, 6)
                }
            }
            .sensoryFeedback(.success, trigger: saved)
            .task { await load() }
        }
    }

    private var title: String {
        switch item.kind {
        case .text: "Shared Note"
        case .vcard: "Shared Contacts"
        case .image: "Shared Card"
        case .url: "Shared Profile"
        case .whatsapp: "WhatsApp Chat"
        }
    }

    private var loadingText: String {
        item.kind == .image ? "Reading the card…" : "Reading what you shared…"
    }

    private var saveTitle: String {
        let n = drafts.filter(\.include).count
        return n > 1 ? "Add \(n)" : (drafts.first?.match != nil ? "Update" : "Add")
    }

    private var list: some View {
        List {
            if !item.note.isEmpty {
                Section("Your note") { Text(item.note) }
            }
            ForEach($drafts) { $d in
                Section {
                    HStack(alignment: .top, spacing: 12) {
                        if let img = d.image {
                            Image(uiImage: img).resizable().scaledToFill()
                                .frame(width: 92, height: 56)
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        } else {
                            AvatarView(snapshot: d.snapshot, imageData: d.photo, size: 48)
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            TextField("Name", text: Binding(
                                get: { [d.snapshot.givenName, d.snapshot.familyName].filter { !$0.isEmpty }.joined(separator: " ") },
                                set: { v in
                                    let parts = v.split(separator: " ").map(String.init)
                                    d.snapshot.givenName = parts.first ?? ""
                                    d.snapshot.familyName = parts.dropFirst().joined(separator: " ")
                                }))
                                .font(.headline)
                            if !d.snapshot.subtitle.isEmpty {
                                Text(d.snapshot.subtitle).font(.subheadline).foregroundStyle(.secondary)
                            }
                        }
                        Spacer(minLength: 0)
                        if drafts.count > 1 {
                            Toggle("", isOn: $d.include).labelsHidden()
                        }
                    }
                    ForEach(d.snapshot.phones, id: \.self) { p in
                        Label(p.value, systemImage: "phone").font(.subheadline)
                    }
                    ForEach(d.snapshot.emails, id: \.self) { e in
                        Label(e.value, systemImage: "envelope").font(.subheadline)
                    }
                    ForEach(d.snapshot.socials, id: \.self) { s in
                        Label(s.username.isEmpty ? s.url : "\(s.service.capitalized) · \(s.username)", systemImage: "link").font(.subheadline)
                    }
                    if !d.note.isEmpty {
                        Label(d.note, systemImage: "note.text").font(.subheadline).foregroundStyle(.secondary)
                    }
                    if let m = d.match {
                        Label("Updates \(m.displayName) — fills in what's missing", systemImage: "arrow.triangle.merge")
                            .font(.footnote).foregroundStyle(.tint)
                    }
                    if drafts.count == 1, d.match == nil {
                        Button("Edit all details…", systemImage: "square.and.pencil") {
                            let snap = d.snapshot
                            ShareInbox.remove(item)
                            AppRouter.shared.sheet = .newPerson(prefill: snap)
                        }
                    }
                } footer: {
                    if usedModel && drafts.count == 1 {
                        Label("Understood on your iPhone with Apple Intelligence", systemImage: "sparkles").font(.caption)
                    }
                }
            }
        }
    }

    // MARK: Loading

    private func load() async {
        defer { loading = false }
        let people = DataStore.allPeople(in: ctx)
        let matcher = ContactMatcher(people: people)
        switch item.kind {
        case .text:
            let r = await ContactParser.parse(item.payload)
            usedModel = r.usedModel
            var note = r.note
            if !item.note.isEmpty { note = [note, item.note].filter { !$0.isEmpty }.joined(separator: "\n") }
            if !r.snapshot.givenName.isEmpty || !r.snapshot.phones.isEmpty || !r.snapshot.emails.isEmpty {
                drafts = [Draft(snapshot: r.snapshot, match: matcher.bestMatch(for: r.snapshot), note: note)]
            }
        case .url:
            guard let url = URL(string: item.payload) else { return }
            let social = ContactParser.socialProfile(for: url)
            var s = PersonSnapshot()
            s.socials = [social]
            if !social.username.isEmpty {
                let words = social.username.replacingOccurrences(of: "-", with: " ").replacingOccurrences(of: "_", with: " ")
                    .split(separator: " ").filter { $0.allSatisfy(\.isLetter) }.map { String($0).capitalizedFirst }
                s.givenName = words.first ?? ""
                s.familyName = words.dropFirst().joined(separator: " ")
            }
            drafts = [Draft(snapshot: s, match: nil, note: item.note)]
        case .vcard:
            let url = ShareInbox.fileURL(for: item)
            guard let data = try? Data(contentsOf: url) else { return }
            if let contacts = try? CNContactVCardSerialization.contacts(with: data), !contacts.isEmpty {
                drafts = contacts.map { c in
                    let s = PersonSnapshot(cn: c, includeNotes: false)
                    return Draft(snapshot: s, photo: c.imageData, match: matcher.bestMatch(for: s), note: item.note)
                }
            } else if let text = String(data: data, encoding: .utf8) {
                drafts = VCardCodec.decode(text).map { Draft(snapshot: $0, match: matcher.bestMatch(for: $0), note: item.note) }
            }
        case .image:
            guard premium.isPremium,
                  let data = try? Data(contentsOf: ShareInbox.fileURL(for: item)),
                  let image = UIImage(data: data) else { return }
            let found = await PhotoCardExtractor.extract(from: image)
            var out: [Draft] = []
            for card in found {
                let (snap, model) = await CardOCR.parse(card.lines)
                usedModel = usedModel || model
                guard !snap.givenName.isEmpty || !snap.phones.isEmpty || !snap.emails.isEmpty else { continue }
                out.append(Draft(snapshot: snap, image: card.image, match: matcher.bestMatch(for: snap), note: item.note))
            }
            drafts = out
        case .whatsapp:
            break // Handled by WhatsAppImportSheet.
        }
    }

    // MARK: Saving

    private func save() {
        for d in drafts where d.include {
            if let existing = d.match {
                let before = existing.snapshot()
                var merged = before
                AppleContactsSync.fillGaps(&merged, from: d.snapshot)
                existing.apply(merged)
                if existing.cardFrontData == nil, let img = d.image { existing.cardFrontData = ImageTools.normalized(img) }
                if !d.note.isEmpty { DataStore.addNote(d.note, to: existing) }
                DataStore.recordRevision(for: existing, previous: before, summary: "Updated from a shared item")
                UpdateEngine.propose(UpdateEngine.diff(existing, d.snapshot).filter { !$0.field.isAdditive }, for: existing, source: .share, detail: "Shared to Contax")
            } else {
                let p = DataStore.createPerson(from: d.snapshot, in: ctx)
                if let img = d.image { p.cardFrontData = ImageTools.normalized(img) }
                if let photo = d.photo { p.photoData = photo; p.thumbnailData = ImageTools.thumbnail(from: photo) }
                if !d.note.isEmpty { DataStore.addNote(d.note, to: p) }
                p.timeZoneID = TimeZoneResolver.timeZoneID(for: p)
                ConferenceMode.shared.tag(p)
            }
        }
        ctx.saveIfNeeded()
        saved.toggle()
        let n = drafts.filter(\.include).count
        AppRouter.shared.show(toast: n == 1 ? "Added from Share" : "Added \(n) people")
        finish()
    }

    private func finish() {
        ShareInbox.remove(item)
        if let next = ShareInbox.items().first {
            AppRouter.shared.sheet = .inbox(next)
        } else {
            dismiss()
        }
    }
}
