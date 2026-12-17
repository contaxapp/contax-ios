import SwiftUI

/// Premium: edit history for a person with field-by-field comparison and restore.
struct HistoryView: View {
    @ObservedObject var person: Person
    @Environment(PremiumStore.self) private var premium
    @Environment(AppRouter.self) private var router

    var body: some View {
        Group {
            if premium.isPremium {
                List {
                    Section { PersonMessagesLink(person: person) }
                    if person.revisionList.isEmpty {
                        ContentUnavailableView("No history yet", systemImage: "clock.arrow.circlepath",
                                               description: Text("Changes you make in Contax or Apple Contacts will appear here."))
                    }
                    ForEach(person.revisionList) { r in
                        NavigationLink {
                            RevisionDetailView(revision: r, person: person)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: r.source == "contacts" ? "person.crop.circle" : "pencil.circle.fill")
                                    .font(.title2)
                                    .foregroundStyle(r.source == "contacts" ? Color.secondary : Color.accentColor)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(r.summary ?? "Updated").font(.body)
                                    Text("\((r.date ?? .now).formatted(date: .abbreviated, time: .shortened)) · \(r.source == "contacts" ? "Apple Contacts" : "Contax")")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            } else {
                ScrollView {
                    VStack(spacing: 18) {
                        PersonMessagesLink(person: person).buttonStyle(.bordered)
                        Image(systemName: PremiumFeature.history.symbol).font(.system(size: 48)).foregroundStyle(.orange)
                        Text(PremiumFeature.history.title).font(.title2.weight(.bold))
                        Text(PremiumFeature.history.blurb).multilineTextAlignment(.center).foregroundStyle(.secondary)
                        Button("Unlock with Premium") { router.sheet = .paywall(.history) }
                            .prominentButtonStyle().controlSize(.large)
                    }
                    .padding(32)
                }
            }
        }
        .navigationTitle("History")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct RevisionDetailView: View {
    let revision: Revision
    @ObservedObject var person: Person
    @Environment(\.managedObjectContext) private var ctx
    @Environment(\.dismiss) private var dismiss
    @Environment(AppRouter.self) private var router
    @State private var confirm = false

    struct Row: Identifiable {
        var id: String { field }
        let field: String
        let then: String
        let now: String
        var changed: Bool { then != now }
    }

    static func rows(old: PersonSnapshot, new: PersonSnapshot) -> [Row] {
        func bday(_ b: PersonSnapshot.DayMonth?) -> String {
            guard let b else { return "" }
            return "\(Calendar.current.monthSymbols[max(0, min(11, b.month - 1))]) \(b.day)\(b.year > 0 ? ", \(b.year)" : "")"
        }
        return [
            Row(field: "Name", then: old.displayName, now: new.displayName),
            Row(field: "Nickname", then: old.nickname, now: new.nickname),
            Row(field: "Company", then: old.organization, now: new.organization),
            Row(field: "Title", then: old.jobTitle, now: new.jobTitle),
            Row(field: "Phones", then: old.phones.map(\.value).joined(separator: "\n"), now: new.phones.map(\.value).joined(separator: "\n")),
            Row(field: "Emails", then: old.emails.map(\.value).joined(separator: "\n"), now: new.emails.map(\.value).joined(separator: "\n")),
            Row(field: "Addresses", then: old.addresses.map(\.singleLine).joined(separator: "\n"), now: new.addresses.map(\.singleLine).joined(separator: "\n")),
            Row(field: "Location", then: [old.city, old.country].filter { !$0.isEmpty }.joined(separator: ", "), now: [new.city, new.country].filter { !$0.isEmpty }.joined(separator: ", ")),
            Row(field: "Birthday", then: bday(old.birthday), now: bday(new.birthday)),
            Row(field: "Social", then: old.socials.map(\.url).joined(separator: "\n"), now: new.socials.map(\.url).joined(separator: "\n")),
            Row(field: "How you met", then: [old.metEvent, old.metAt].filter { !$0.isEmpty }.joined(separator: " · "), now: [new.metEvent, new.metAt].filter { !$0.isEmpty }.joined(separator: " · ")),
            Row(field: "Groups", then: old.groups.joined(separator: ", "), now: new.groups.joined(separator: ", ")),
        ].filter { !$0.then.isEmpty || !$0.now.isEmpty }
    }

    var body: some View {
        List {
            if let snap = revision.decodedSnapshot {
                let rows = Self.rows(old: snap, new: person.snapshot())
                Section {
                    Text("Comparing this version with the current one. Changed fields are highlighted.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                ForEach(rows) { row in
                    Section(row.field) {
                        if row.changed {
                            LabeledValue(title: "Then", value: row.then.isEmpty ? "—" : row.then, tint: .orange)
                            LabeledValue(title: "Now", value: row.now.isEmpty ? "—" : row.now, tint: .accentColor)
                        } else {
                            Text(row.now).foregroundStyle(.secondary)
                        }
                    }
                }
                Section {
                    Button("Restore This Version") { confirm = true }
                        .disabled(!rows.contains(where: \.changed))
                }
            } else {
                ContentUnavailableView("Snapshot unavailable", systemImage: "exclamationmark.triangle")
            }
        }
        .navigationTitle((revision.date ?? .now).formatted(date: .abbreviated, time: .shortened))
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Restore this version?", isPresented: $confirm, titleVisibility: .visible) {
            Button("Restore") { restore() }
        } message: {
            Text("Your current details are kept in history, so you can undo this.")
        }
    }

    private func restore() {
        guard let snap = revision.decodedSnapshot else { return }
        let previous = person.snapshot()
        var s = snap
        s.notes = []
        person.apply(s)
        person.city = s.city
        person.country = s.country
        person.metAt = s.metAt
        person.metEvent = s.metEvent
        DataStore.recordRevision(for: person, previous: previous, summary: "Restored version from \((revision.date ?? .now).formatted(date: .abbreviated, time: .omitted))")
        ctx.saveIfNeeded()
        router.show(toast: "Restored")
        dismiss()
    }

    struct LabeledValue: View {
        let title: String
        let value: String
        let tint: Color
        var body: some View {
            HStack(alignment: .top) {
                Text(title).font(.caption.weight(.semibold)).foregroundStyle(tint).frame(width: 40, alignment: .leading)
                Text(value).textSelection(.enabled)
            }
        }
    }
}
