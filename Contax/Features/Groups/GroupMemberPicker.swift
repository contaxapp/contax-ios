import CoreData
import SwiftUI

/// Multi-select people picker used by group screens.
struct GroupMemberPicker: View {
    let title: String
    let onDone: (Set<NSManagedObjectID>) -> Void

    @Environment(\.dismiss) private var dismiss
    @FetchRequest(sortDescriptors: [NSSortDescriptor(key: "givenName", ascending: true, selector: #selector(NSString.localizedCaseInsensitiveCompare(_:)))],
                  predicate: DataStore.activePeoplePredicate)
    private var people: FetchedResults<Person>

    @State private var selection: Set<NSManagedObjectID>
    @State private var query = ""

    init(title: String, selection: Set<NSManagedObjectID>, onDone: @escaping (Set<NSManagedObjectID>) -> Void) {
        self.title = title
        self.onDone = onDone
        _selection = State(initialValue: selection)
    }

    private var filtered: [Person] {
        let q = query.folded
        guard !q.isEmpty else { return people.sorted { $0.sortKey < $1.sortKey } }
        return people.filter {
            $0.displayName.folded.contains(q) || ($0.organization ?? "").folded.contains(q) || ($0.city ?? "").folded.contains(q)
        }
        .sorted { $0.sortKey < $1.sortKey }
    }

    var body: some View {
        NavigationStack {
            List {
                if !filtered.isEmpty {
                    Section {
                        ForEach(filtered) { p in
                            Button {
                                if selection.contains(p.objectID) { selection.remove(p.objectID) } else { selection.insert(p.objectID) }
                            } label: {
                                HStack {
                                    PersonRow(person: p, showAccessLevel: false)
                                    Image(systemName: selection.contains(p.objectID) ? "checkmark.circle.fill" : "circle")
                                        .font(.title3)
                                        .foregroundStyle(selection.contains(p.objectID) ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
                                }
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(selection.contains(p.objectID) ? .isSelected : [])
                        }
                    } header: {
                        HStack {
                            Text("\(selection.count) selected")
                            Spacer()
                            if !query.isEmpty {
                                Button("Select all") { filtered.forEach { selection.insert($0.objectID) } }
                                    .font(.caption.weight(.semibold))
                                    .textCase(nil)
                            }
                        }
                    }
                } else {
                    ContentUnavailableView.search(text: query)
                }
            }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Name, company or city")
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { onDone(selection); dismiss() }.fontWeight(.semibold)
                }
            }
        }
    }
}
