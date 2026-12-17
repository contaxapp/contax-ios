import SwiftUI

/// "Who is this to me?" — 2–3 sentence brief at the top of the person screen. With nothing real to say it
/// shrinks to a one-line "Add a note about …" instead of showing filler (or anything made up).
struct RelationshipBriefCard: View {
    @ObservedObject var person: Person
    @Environment(\.managedObjectContext) private var ctx
    @State private var brief: Intelligent<String>?
    @State private var draft = ""
    @FocusState private var focused: Bool

    var body: some View {
        Group {
            if let brief, brief.value.isEmpty {
                addNotePrompt
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Label("Brief", systemImage: "text.quote").font(.subheadline.weight(.semibold))
                        Spacer()
                        if let brief { IntelligenceBadge(source: brief.source) }
                    }
                    if let brief {
                        Text(brief.value)
                            .font(.callout)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                            .transition(.opacity)
                    } else {
                        ThinkingShimmer(lines: 3)
                    }
                    DraftMessageMenu(person: person)
                }
                .card(padding: 14, radius: 20)
                .accessibilityElement(children: .combine)
            }
        }
        .animation(.smooth, value: brief?.value)
        .task(id: person.modifiedAt) { brief = await RelationshipBrief.brief(for: person) }
    }

    private var addNotePrompt: some View {
        HStack(spacing: 8) {
            Image(systemName: "square.and.pencil").foregroundStyle(.secondary)
            TextField("Add a note about \(person.firstName)", text: $draft, axis: .vertical)
                .font(.subheadline)
                .lineLimit(1...4)
                .focused($focused)
                .submitLabel(.done)
                .onSubmit(save)
            if !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Button(action: save) { Image(systemName: "arrow.up.circle.fill").font(.title3) }
                    .accessibilityLabel("Save note")
            }
        }
        .card(padding: 12, radius: 16)
    }

    private func save() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        DataStore.addNote(text, to: person)
        ctx.saveIfNeeded()
        draft = ""
        focused = false
    }
}

/// Suggests "Things to remember" from recent notes, with one-tap add, plus a "Clean up" for the latest note.
struct NoteSuggestionsCard: View {
    @ObservedObject var person: Person
    @State private var suggestions: Intelligent<[NoteIntelligence.FactSuggestion]>?
    @State private var dismissed: Set<String> = []
    @State private var cleaning = false
    @State private var cleaned: Intelligent<String>?

    private var latestNote: Note? { person.noteList.first }
    private var visible: [NoteIntelligence.FactSuggestion] { (suggestions?.value ?? []).filter { !dismissed.contains($0.id) } }

    var body: some View {
        Group {
            if !visible.isEmpty || cleaned != nil {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Label("From your notes", systemImage: "lightbulb").font(.subheadline.weight(.semibold))
                        Spacer()
                        if let s = suggestions?.source { IntelligenceBadge(source: s) }
                    }
                    if !visible.isEmpty {
                        Text("Remember these?").font(.caption).foregroundStyle(.secondary)
                        FlowLayout(spacing: 8) {
                            ForEach(visible) { f in
                                Button {
                                    DataStore.addFact(category: f.category, label: f.label, value: f.value, to: person)
                                    person.managedObjectContext?.saveIfNeeded()
                                    withAnimation(.snappy) { _ = dismissed.insert(f.id) }
                                } label: {
                                    Chip(title: "\(f.label): \(f.value)", symbol: f.category.symbol)
                                }
                                .buttonStyle(.plain)
                                .contextMenu { Button("Dismiss", role: .destructive) { dismissed.insert(f.id) } }
                                .accessibilityHint("Adds to things to remember")
                            }
                        }
                    }
                    if let cleaned, let note = latestNote {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Tidied note").font(.caption).foregroundStyle(.secondary)
                            Text(cleaned.value).font(.callout)
                            HStack {
                                Button("Use this") {
                                    note.body = cleaned.value
                                    note.modifiedAt = .now
                                    person.managedObjectContext?.saveIfNeeded()
                                    self.cleaned = nil
                                }
                                .buttonStyle(.borderedProminent).controlSize(.small)
                                Button("Keep original") { self.cleaned = nil }.controlSize(.small)
                                Spacer()
                                IntelligenceBadge(source: cleaned.source)
                            }
                        }
                    }
                }
                .card(padding: 14, radius: 20)
                .sensoryFeedback(.success, trigger: dismissed.count)
            } else if let note = latestNote, (note.body ?? "").count > 40, needsCleanup(note.body ?? "") {
                Button {
                    cleaning = true
                    Task { cleaned = await NoteIntelligence.cleanUp(note.body ?? ""); cleaning = false }
                } label: {
                    Label(cleaning ? "Tidying…" : "Tidy up latest note", systemImage: "wand.and.stars")
                        .font(.subheadline)
                }
                .glassButtonStyle()
                .disabled(cleaning)
            }
        }
        .task(id: latestNote?.modifiedAt) {
            let text = person.noteList.prefix(3).compactMap(\.body).joined(separator: "\n")
            guard !text.isEmpty else { suggestions = nil; return }
            suggestions = await NoteIntelligence.suggestFacts(from: text, for: person)
        }
    }

    private func needsCleanup(_ s: String) -> Bool {
        s.first?.isLowercase == true || s.contains("  ") || s.contains(" i ") || !(s.last.map { ".!?".contains($0) } ?? true)
    }
}

/// "Draft a message" — birthday, catch-up or follow-up, written for this person.
struct DraftMessageMenu: View {
    @ObservedObject var person: Person
    @State private var kind: DraftKind?

    private var kinds: [DraftKind] {
        var k: [DraftKind] = []
        if let up = person.upcomingDates(within: 7).first {
            k.append(up.label.lowercased() == "birthday" ? .birthday : .anniversary)
        }
        k.append(.reconnect)
        if person.interactionList.contains(where: { $0.interactionKind == .call || $0.interactionKind == .meeting }) { k.append(.followUp) }
        return k
    }

    var body: some View {
        Menu {
            ForEach(kinds, id: \.title) { k in
                Button(k.title) { kind = k }
            }
        } label: {
            Label("Draft a message", systemImage: "wand.and.stars").font(.subheadline.weight(.medium))
        }
        .sheet(item: Binding(get: { kind.map(DraftBox.init) }, set: { kind = $0?.kind })) { box in
            DraftSheet(person: person, kind: box.kind)
        }
    }

    private struct DraftBox: Identifiable { let kind: DraftKind; var id: String { kind.title } }
}

struct DraftSheet: View {
    @ObservedObject var person: Person
    let kind: DraftKind
    @State private var text = ""
    @State private var source: IntelligenceSource?
    @State private var showComposer = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if text.isEmpty && source == nil {
                        ThinkingShimmer(lines: 3)
                    } else {
                        TextEditor(text: $text).frame(minHeight: 140)
                    }
                } header: {
                    HStack { Text("To \(person.firstName)"); Spacer(); if let source { IntelligenceBadge(source: source).textCase(nil) } }
                }
                Section {
                    WriteItForMeButton(kind: kind, person: person, title: "Try another version") { text = $0 }
                }
            }
            .navigationTitle(kind.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Send") {
                        if let phone = person.phoneList.first?.value {
                            if Communicator.canSendText { showComposer = true } else { Communicator.openMessages(phone, body: text); log(); dismiss() }
                        } else if let email = person.emailList.first?.value {
                            Communicator.openMail(email, subject: kind.title, body: text); log(); dismiss()
                        }
                    }
                    .disabled(text.isEmpty || (person.phoneList.isEmpty && person.emailList.isEmpty))
                }
            }
            .task {
                let r = await Drafter.draft(kind, for: person, me: DataStore.me(in: PersistenceController.shared.viewContext))
                text = r.value
                source = r.source
            }
            .sheet(isPresented: $showComposer) {
                MessageComposer(recipients: Array(person.phoneList.compactMap(\.value).prefix(1)), body: text) { result in
                    if result == .sent { log() }
                    dismiss()
                }
            }
        }
    }

    private func log() {
        DataStore.logInteraction(.message, with: person, summary: kind.title)
        person.managedObjectContext?.saveIfNeeded()
    }
}
