import CoreData
import SwiftUI

/// Duplicate cleanup (premium).
struct DuplicatesView: View {
    var body: some View {
        if PremiumStore.shared.isPremium {
            DuplicatesList()
        } else {
            PremiumFeatureLockView(feature: .duplicates)
                .navigationTitle("Duplicates")
        }
    }
}

/// Duplicate clusters you said aren't duplicates (People's "possible duplicates" row skips them too).
enum IgnoredDuplicates {
    static let key = "ignoredDuplicateClusters"
    static func key(for group: DuplicateDetector.Group) -> String {
        group.people.map(\.uuid.uuidString).sorted().joined(separator: "|")
    }
    static var all: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: key) ?? []) }
        set { UserDefaults.standard.set(Array(newValue), forKey: key) }
    }
}

private struct DuplicatesList: View {
    @Environment(\.managedObjectContext) private var ctx
    @State private var groups: [DuplicateDetector.Group] = []
    @State private var loading = true
    @State private var merging: DuplicateDetector.Group?
    @State private var confirmMergeAll = false

    private var highConfidence: [DuplicateDetector.Group] { groups.filter { $0.confidence >= 0.95 } }

    var body: some View {
        List {
            if loading {
                HStack { Spacer(); ProgressView("Looking for duplicates…"); Spacer() }
                    .listRowBackground(Color.clear)
            } else if groups.isEmpty {
                ContentUnavailableView("No Duplicates", systemImage: "checkmark.seal", description: Text("Your contacts look clean. Contax checks names, phone numbers and emails across every source."))
                    .listRowBackground(Color.clear)
            } else {
                if !highConfidence.isEmpty {
                    Section {
                        Button {
                            confirmMergeAll = true
                        } label: {
                            Label("Merge \(highConfidence.count) exact \(highConfidence.count == 1 ? "match" : "matches")", systemImage: "wand.and.stars")
                        }
                    } footer: {
                        Text("Exact matches share a name and a phone number or email.")
                    }
                }
                Section("\(groups.count) possible \(groups.count == 1 ? "duplicate" : "duplicates")") {
                    ForEach(groups) { g in
                        Button { merging = g } label: { DuplicateRow(group: g) }
                            .buttonStyle(.plain)
                            .swipeActions {
                                Button {
                                    IgnoredDuplicates.all.insert(IgnoredDuplicates.key(for: g))
                                    withAnimation { groups.removeAll { $0.id == g.id } }
                                } label: { Label("Not duplicates", systemImage: "hand.raised") }
                                .tint(.gray)
                            }
                    }
                }
            }
        }
        .navigationTitle("Duplicates")
        .task { reload() }
        .refreshable { reload() }
        .sheet(item: $merging) { g in
            MergeView(group: g) { reload() }
        }
        .confirmationDialog("Merge \(highConfidence.count) exact \(highConfidence.count == 1 ? "match" : "matches")?", isPresented: $confirmMergeAll, titleVisibility: .visible) {
            Button("Merge") { mergeAllHighConfidence() }
        } message: {
            Text("Details are combined into the most complete contact. You can see what changed in each contact's history.")
        }
    }

    private func reload() {
        let ignored = IgnoredDuplicates.all
        groups = DuplicateDetector.findDuplicates(in: DataStore.allPeople(in: ctx))
            .filter { !ignored.contains(IgnoredDuplicates.key(for: $0)) }
        loading = false
    }

    private func mergeAllHighConfidence() {
        var count = 0
        for g in highConfidence {
            guard let primary = g.people.first else { continue }
            for other in g.people.dropFirst() {
                DataStore.merge(other, into: primary, in: ctx)
                count += 1
            }
        }
        ctx.saveIfNeeded()
        AppRouter.shared.show(toast: "Merged \(count) \(count == 1 ? "duplicate" : "duplicates")")
        reload()
    }
}

private struct DuplicateRow: View {
    let group: DuplicateDetector.Group

    var body: some View {
        HStack(spacing: 12) {
            AvatarStack(people: group.people, size: 34, max: 3)
            VStack(alignment: .leading, spacing: 4) {
                Text(Array(Set(group.people.map(\.displayName))).sorted().joined(separator: " / "))
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                HStack(spacing: 6) {
                    ForEach(group.reasons, id: \.self) { r in
                        Text(r).font(.caption2.weight(.medium))
                            .padding(.horizontal, 7).padding(.vertical, 3)
                            .background(Color(.tertiarySystemFill), in: Capsule())
                    }
                }
            }
            Spacer(minLength: 0)
            Text("\(Int(group.confidence * 100))%")
                .font(.subheadline.weight(.semibold)).monospacedDigit()
                .foregroundStyle(group.confidence >= 0.95 ? .green : group.confidence >= 0.7 ? .orange : .secondary)
                .accessibilityLabel("\(Int(group.confidence * 100)) percent confidence")
        }
        .contentShape(Rectangle())
    }
}

private struct MergeView: View {
    let group: DuplicateDetector.Group
    var onDone: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.managedObjectContext) private var ctx
    @State private var primaryID: NSManagedObjectID?

    private var primary: Person? { group.people.first { $0.objectID == primaryID } ?? group.people.first }
    private var others: [Person] { group.people.filter { $0.objectID != primary?.objectID } }

    private var preview: PersonSnapshot {
        guard let primary else { return PersonSnapshot() }
        var merged = primary.snapshot(includeNotes: false)
        for o in others { AppleContactsSync.fillGaps(&merged, from: o.snapshot(includeNotes: false)) }
        return merged
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(group.people) { p in
                        Button { primaryID = p.objectID } label: {
                            HStack {
                                Image(systemName: p.objectID == primary?.objectID ? "largecircle.fill.circle" : "circle")
                                    .foregroundStyle(p.objectID == primary?.objectID ? Color.accentColor : Color.secondary)
                                    .font(.title3)
                                PersonRow(person: p, detail: personDetail(p), showAccessLevel: false)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                } header: {
                    Text("Keep")
                } footer: {
                    Text("The others are merged into this contact: missing fields are filled in, and phones, emails, notes, groups and history are combined.")
                }

                let m = preview
                Section("Result") {
                    LabeledContent("Name", value: m.displayName)
                    if !m.subtitle.isEmpty { LabeledContent("Work", value: m.subtitle) }
                    ForEach(m.phones, id: \.self) { LabeledContent($0.label.capitalized, value: $0.value) }
                    ForEach(m.emails, id: \.self) { LabeledContent($0.label.capitalized, value: $0.value) }
                    if let b = m.birthday { LabeledContent("Birthday", value: "\(b.day)/\(b.month)\(b.year > 0 ? "/\(b.year)" : "")") }
                    if !m.addresses.isEmpty { LabeledContent("Address", value: m.addresses[0].singleLine) }
                }
            }
            .navigationTitle("Merge")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Merge") { merge() }.fontWeight(.semibold)
                }
            }
            .onAppear { if primaryID == nil { primaryID = group.people.first?.objectID } }
        }
    }

    private func personDetail(_ p: Person) -> String {
        let points = p.phoneList.count + p.emailList.count
        return "\(Int(p.completeness.score * 100))% complete · \(points) contact \(points == 1 ? "point" : "points")"
    }

    private func merge() {
        guard let primary else { return }
        let name = primary.displayName
        for o in others { DataStore.merge(o, into: primary, in: ctx) }
        ctx.saveIfNeeded()
        AppRouter.shared.show(toast: "Merged into \(name)")
        onDone()
        dismiss()
    }
}
