import CoreData
import SwiftUI

/// "Sort everyone": reviewable circle suggestions for people who aren't in a circle yet.
/// Grouped (Family, Core, Circle, Network); accept all, untick, or move someone to another ring.
/// People you already placed are never shown or moved.
struct SortEveryoneSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.managedObjectContext) private var ctx

    @State private var suggestions: [CircleSuggester.Suggestion] = []
    @State private var included: Set<UUID> = []
    @State private var loaded = false
    @State private var appliedCount: Int?
    @State private var showAllConfident = false
    @State private var showMore = false

    /// Shown before "Show N more": hundreds of rows at once is overwhelming.
    private static let firstPage = 30

    private struct Section: Identifiable {
        let id: String
        let title: String
        let footer: String
        let items: [CircleSuggester.Suggestion]
    }

    private var confident: [CircleSuggester.Suggestion] { suggestions.filter { $0.confidence == .high } }
    private var tentative: [CircleSuggester.Suggestion] { suggestions.filter { $0.confidence < .high } }

    /// High-confidence suggestions, grouped; only the first page unless expanded.
    private var sections: [Section] {
        let shown = showAllConfident ? confident : Array(confident.prefix(Self.firstPage))
        let family = shown.filter(\.isFamily)
        let rest = shown.filter { !$0.isFamily }
        return [
            Section(id: "family", title: "Family", footer: "Parents, partners and siblings go in Core with a Family group. Parents get a weekly nudge; partners none.", items: family),
            Section(id: "core", title: "Core", footer: "The people you're in touch with most.", items: rest.filter { $0.rank == 1 }),
            Section(id: "circle", title: "Circle", footer: "Regular contact in the last few months.", items: rest.filter { $0.rank == 2 }),
            Section(id: "network", title: "Network", footer: "In touch in the last year.", items: rest.filter { $0.rank == 3 }),
        ].filter { !$0.items.isEmpty }
    }

    var body: some View {
        NavigationStack {
            Group {
                if !loaded {
                    ProgressView("Looking at everyone…").frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let appliedCount {
                    ContentUnavailableView {
                        Label("Sorted \(appliedCount) \(appliedCount == 1 ? "person" : "people")", systemImage: "checkmark.circle.fill")
                    } description: {
                        Text("You can change anyone's circle from their page.")
                    } actions: {
                        Button("Done") { dismiss() }.prominentButtonStyle()
                    }
                } else if suggestions.isEmpty {
                    ContentUnavailableView("Nothing to suggest yet", systemImage: "circle.hexagongrid",
                                           description: Text("Import past history from your calendar or WhatsApp, or answer “When did you last talk?”, and Contax will have more to go on."))
                } else {
                    list
                }
            }
            .navigationTitle("Sort everyone")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                if appliedCount == nil, !suggestions.isEmpty {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Add \(included.count)") { apply() }.fontWeight(.semibold).disabled(included.isEmpty)
                    }
                }
            }
            .task {
                guard !loaded else { return }
                suggestions = CircleSuggester.suggestions(in: ctx, userName: Preferences.shared.userName)
                // Only what Contax is sure about starts ticked.
                included = Set(suggestions.filter { $0.confidence == .high }.prefix(Self.firstPage).map(\.id))
                loaded = true
            }
        }
    }

    private var list: some View {
        List {
            SwiftUI.Section {
                Text(confident.isEmpty
                     ? "Nothing Contax is sure about yet. Tick anyone below you'd like to place. Nobody you already placed is changed."
                     : "\(confident.count) confident \(confident.count == 1 ? "suggestion" : "suggestions") are ticked. Nobody you already placed is changed.")
                    .font(.subheadline).foregroundStyle(.secondary)
                HStack {
                    Button("Select all") { included = Set((showAllConfident ? confident : Array(confident.prefix(Self.firstPage))).map(\.id)) }
                    Spacer()
                    Button("Select none") { included = [] }
                }
                .font(.subheadline.weight(.medium))
                .buttonStyle(.borderless)
            }
            ForEach(sections) { section in
                SwiftUI.Section {
                    ForEach(section.items) { s in row(s) }
                } header: {
                    Text("\(section.title) · \(section.items.count)")
                } footer: {
                    Text(section.footer)
                }
            }
            if !showAllConfident, confident.count > Self.firstPage {
                SwiftUI.Section {
                    Button("Show \(confident.count - Self.firstPage) more") { withAnimation { showAllConfident = true; included.formUnion(confident.map(\.id)) } }
                }
            }
            if !tentative.isEmpty {
                SwiftUI.Section {
                    DisclosureGroup(isExpanded: $showMore) {
                        ForEach(tentative) { s in row(s) }
                    } label: {
                        Text("More suggestions · \(tentative.count)").font(.subheadline.weight(.medium))
                    }
                } footer: {
                    Text("Likely relatives, people who share your last name, and weaker signals. Not ticked: pick the ones that fit.")
                }
            }
        }
    }

    @ViewBuilder
    private func row(_ s: CircleSuggester.Suggestion) -> some View {
        if let p = DataStore.person(id: s.id, in: ctx) {
            HStack(spacing: Spacing.s) {
                Button {
                    if included.contains(s.id) { included.remove(s.id) } else { included.insert(s.id) }
                } label: {
                    Image(systemName: included.contains(s.id) ? "checkmark.circle.fill" : "circle")
                        .font(.title3).foregroundStyle(included.contains(s.id) ? Color.accentColor : .secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(included.contains(s.id) ? "Included" : "Not included")
                AvatarView(person: p, size: 36)
                VStack(alignment: .leading, spacing: 2) {
                    Text(p.displayName).font(.subheadline.weight(.medium))
                    Text(s.reason).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer()
                Menu {
                    ForEach(DataStore.accessLevels.filter { $0.rank <= 3 }, id: \.rank) { level in
                        Button { move(s.id, to: level.rank) } label: {
                            if level.rank == s.rank { Label(level.name, systemImage: "checkmark") } else { Text(level.name) }
                        }
                    }
                } label: {
                    Text(DataStore.accessLevels.first { $0.rank == s.rank }?.name ?? "")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(Color.accentColor.opacity(0.12), in: Capsule())
                }
                .accessibilityLabel("Circle for \(p.firstName)")
            }
        }
    }

    private func move(_ id: UUID, to rank: Int16) {
        guard let i = suggestions.firstIndex(where: { $0.id == id }) else { return }
        suggestions[i].rank = rank
        included.insert(id)
    }

    private func apply() {
        let accepted = suggestions.filter { included.contains($0.id) }
        withAnimation { appliedCount = CircleSuggester.apply(accepted, in: ctx) }
    }
}
