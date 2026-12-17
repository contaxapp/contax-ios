import SwiftUI

/// "Describe it": builds smart-group rules from a sentence ("everyone I met at conferences this year").
struct DescribeSmartGroupSection: View {
    @Binding var ruleSet: SmartRuleSet
    let people: [Person]
    @State private var sentence = ""
    @State private var working = false
    @State private var source: IntelligenceSource?

    var body: some View {
        Section {
            TextField("e.g. founders I met in San Francisco this year", text: $sentence, axis: .vertical)
                .lineLimit(1...3)
                .submitLabel(.done)
                .onSubmit(build)
            HStack {
                Button(action: build) {
                    if working { HStack { ProgressView().controlSize(.small); Text("Building rules…") } }
                    else { Label("Make rules", systemImage: "wand.and.stars") }
                }
                .disabled(sentence.trimmingCharacters(in: .whitespaces).count < 4 || working)
                Spacer()
                if let source { IntelligenceBadge(source: source) }
            }
        } header: {
            Text("Describe it")
        } footer: {
            Text("Contax turns your sentence into rules below — tweak them as you like.")
        }
        .sensoryFeedback(.success, trigger: source)
    }

    private func build() {
        let s = sentence.trimmingCharacters(in: .whitespaces)
        guard s.count >= 4 else { return }
        working = true
        Task {
            let r = await SmartOrganizer.smartRules(from: s, vocabulary: MemoryVocabulary(people: people))
            withAnimation(.smooth) {
                if !r.value.rules.isEmpty { ruleSet = r.value }
                source = r.source
                working = false
            }
        }
    }
}

/// Suggests circles for people who don't have one, based on how often you talk.
struct CircleSuggestionsBanner: View {
    @FetchRequest(sortDescriptors: [], predicate: DataStore.activePeoplePredicate) private var people: FetchedResults<Person>
    @State private var showSheet = false

    var body: some View {
        let count = people.filter { $0.accessLevel == nil }.count
        if count > 0 {
            Button { showSheet = true } label: {
                HStack(spacing: 10) {
                    Image(systemName: "wand.and.stars").foregroundStyle(.tint)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("\(count) \(count == 1 ? "person isn't" : "people aren't") in a circle yet").font(.subheadline.weight(.medium))
                        Text("Get suggestions based on how often you talk").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                }
                .card(padding: 12, radius: 16)
            }
            .buttonStyle(.plain)
            .sheet(isPresented: $showSheet) { CircleSuggestionsSheet(people: Array(people)) }
        }
    }
}

struct CircleSuggestionsSheet: View {
    let people: [Person]
    @Environment(\.dismiss) private var dismiss
    @Environment(\.managedObjectContext) private var ctx
    @State private var suggestions: [SmartOrganizer.CircleSuggestion] = []
    @State private var accepted: Set<ObjectIdentifier> = []

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(suggestions) { s in
                        HStack(spacing: 12) {
                            WarmthAvatar(person: s.person, size: 38)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(s.person.displayName).font(.body.weight(.medium))
                                Text("\(s.circleName) · \(s.reason)").font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button {
                                apply(s)
                            } label: {
                                Image(systemName: accepted.contains(s.id) ? "checkmark.circle.fill" : "plus.circle")
                                    .font(.title3)
                                    .symbolEffect(.bounce, value: accepted.contains(s.id))
                            }
                            .buttonStyle(.plain)
                            .disabled(accepted.contains(s.id))
                            .accessibilityLabel("Add \(s.person.firstName) to \(s.circleName)")
                        }
                    }
                } footer: {
                    Text("Based on calls, messages and meetings in the last 3 months. Made on this iPhone.")
                }
            }
            .navigationTitle("Suggested circles")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add all") { suggestions.forEach(apply) }.disabled(suggestions.allSatisfy { accepted.contains($0.id) })
                }
            }
            .onAppear { suggestions = SmartOrganizer.circleSuggestions(people: people) }
            .sensoryFeedback(.success, trigger: accepted.count)
        }
    }

    private func apply(_ s: SmartOrganizer.CircleSuggestion) {
        guard !accepted.contains(s.id), let level = DataStore.groups(in: ctx, kind: .accessLevel).first(where: { $0.name == s.circleName }) else { return }
        DataStore.setAccessLevel(level, for: s.person)
        ctx.saveIfNeeded()
        accepted.insert(s.id)
    }
}

/// A short story about your year in relationships (Year in People + Insights).
struct NarrativeCard: View {
    let year: Int
    var compact = false
    @Environment(\.managedObjectContext) private var ctx
    @State private var story: Intelligent<String>?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Your \(String(year)) story", systemImage: "book.pages").font(.subheadline.weight(.semibold))
                Spacer()
                if let story { IntelligenceBadge(source: story.source) }
            }
            if let story {
                Text(story.value).font(compact ? .callout : .body).fixedSize(horizontal: false, vertical: true)
            } else {
                ThinkingShimmer(lines: 3)
            }
        }
        .card(padding: 14, radius: 20)
        .task(id: year) {
            story = nil
            let stats = Narratives.stats(year: year, people: DataStore.allPeople(in: ctx), groups: DataStore.groups(in: ctx))
            story = await Narratives.story(for: stats)
        }
    }
}
