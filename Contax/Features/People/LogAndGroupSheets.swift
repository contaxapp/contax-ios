import CoreData
import SwiftUI

// MARK: - Log interaction

struct LogInteractionSheet: View {
    @ObservedObject var person: Person
    let kind: InteractionKind?

    @Environment(\.managedObjectContext) private var ctx
    @Environment(\.dismiss) private var dismiss
    @Environment(AppRouter.self) private var router

    @State private var selected: InteractionKind
    @State private var date = Date.now
    @State private var summary = ""
    @State private var followUp = false
    @State private var followUpDays = 7
    @FocusState private var focused: Bool

    init(person: Person, kind: InteractionKind?) {
        self.person = person
        self.kind = kind
        _selected = State(initialValue: kind ?? .meeting)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack(spacing: 12) {
                        AvatarView(person: person, size: 40)
                        Text(person.displayName).font(.headline)
                    }
                }
                Section("What happened?") {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 76), spacing: 8)], spacing: 8) {
                        ForEach(InteractionKind.loggable) { k in
                            Button { selected = k } label: {
                                VStack(spacing: 4) {
                                    Image(systemName: k.symbol).font(.title3)
                                    Text(k.title).font(.caption2)
                                }
                                .frame(maxWidth: .infinity, minHeight: 56)
                                .foregroundStyle(selected == k ? Color.white : Color.accentColor)
                                .background(selected == k ? Color.accentColor : Color.accentColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(selected == k ? .isSelected : [])
                        }
                    }
                    .padding(.vertical, 4)
                    DatePicker("When", selection: $date, in: ...Date.now)
                }
                Section("Takeaways") {
                    TextField("Key points, action items, what you talked about…", text: $summary, axis: .vertical)
                        .lineLimit(3...10)
                        .focused($focused)
                }
                Section {
                    Toggle("Remind me to follow up", isOn: $followUp.animation())
                    if followUp {
                        Picker("In", selection: $followUpDays) {
                            Text("Tomorrow").tag(1)
                            Text("3 days").tag(3)
                            Text("1 week").tag(7)
                            Text("2 weeks").tag(14)
                            Text("1 month").tag(30)
                        }
                    }
                }
            }
            .navigationTitle("Log \(selected.title)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Save", action: save).fontWeight(.semibold) }
            }
            .onAppear { if kind == .call { focused = true } }
        }
        .presentationDetents([.medium, .large])
    }

    private func save() {
        DataStore.logInteraction(selected, with: person, summary: summary, date: date)
        if summary.split(separator: " ").count >= 3 {
            let p = person, text = summary
            Task { await UpdateEngine.proposeFromNotes(text, for: p) }
        }
        if followUp {
            let r = Reminder(context: ctx)
            r.title = "Follow up with \(person.firstName)" + (summary.isEmpty ? "" : ": \(summary.prefix(60))")
            var due = Calendar.current.date(byAdding: .day, value: followUpDays, to: .now) ?? .now
            due = Calendar.current.date(bySettingHour: Preferences.shared.reminderHour, minute: 0, second: 0, of: due) ?? due
            r.dueDate = due
            r.person = person
        }
        ctx.saveIfNeeded()
        NotificationScheduler.shared.cancelPostCallNudge(for: person)
        if followUp {
            Task { _ = await NotificationScheduler.shared.requestAuthorization(); NotificationScheduler.shared.reschedule(force: true) }
        }
        router.show(toast: "Logged")
        dismiss()
    }
}

// MARK: - Add to groups

struct AddToGroupsSheet: View {
    let people: [Person]

    @Environment(\.managedObjectContext) private var ctx
    @Environment(\.dismiss) private var dismiss
    @Environment(AppRouter.self) private var router
    @Environment(Preferences.self) private var prefs

    @FetchRequest(sortDescriptors: [NSSortDescriptor(key: "accessRank", ascending: true)],
                  predicate: NSPredicate(format: "kindRaw == 1"))
    private var circles: FetchedResults<ContactGroup>

    @FetchRequest(sortDescriptors: [NSSortDescriptor(key: "name", ascending: true)],
                  predicate: NSPredicate(format: "kindRaw == 0 OR kindRaw == 3"))
    private var groups: FetchedResults<ContactGroup>

    enum CircleChoice: Hashable { case unchanged, none, level(NSManagedObjectID) }
    enum MemberState { case on, off, mixed }

    @State private var circleChoice: CircleChoice = .unchanged
    @State private var states: [NSManagedObjectID: MemberState] = [:]
    @State private var newName = ""
    @State private var initialized = false

    var body: some View {
        NavigationStack {
            List {
                if people.count == 1, let p = people.first {
                    Section { PersonRow(person: p, showAccessLevel: false) }
                } else {
                    Section { Text("\(people.count) people selected").foregroundStyle(.secondary) }
                }
                if prefs.showAccessLevels {
                    Section {
                        Picker("Circle", selection: $circleChoice) {
                            if people.count > 1 { Text("Keep as is").tag(CircleChoice.unchanged) }
                            Text("None").tag(CircleChoice.none)
                            ForEach(circles) { c in Label(c.displayName, systemImage: c.symbol).tag(CircleChoice.level(c.objectID)) }
                        }
                        .pickerStyle(.inline)
                        .labelsHidden()
                    } header: {
                        Text("Circle")
                    } footer: {
                        Text("Circles decide how often you're nudged to reconnect.")
                    }
                }
                Section("Groups") {
                    HStack {
                        Image(systemName: "plus.circle.fill").foregroundStyle(.tint)
                        TextField("New group", text: $newName).onSubmit(createGroup)
                        if !newName.isEmpty { Button("Create", action: createGroup) }
                    }
                    ForEach(groups) { g in
                        Button { toggle(g) } label: {
                            HStack(spacing: 12) {
                                GroupIcon(group: g, size: 32)
                                VStack(alignment: .leading) {
                                    Text(g.displayName).foregroundStyle(.primary)
                                    Text("\(g.memberCount) people").font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                switch states[g.objectID] ?? .off {
                                case .on: Image(systemName: "checkmark.circle.fill").foregroundStyle(.tint).font(.title3)
                                case .mixed: Image(systemName: "minus.circle.fill").foregroundStyle(.secondary).font(.title3)
                                case .off: Image(systemName: "circle").foregroundStyle(.tertiary).font(.title3)
                                }
                            }
                        }
                        .accessibilityValue(stateLabel(states[g.objectID] ?? .off))
                    }
                }
            }
            .navigationTitle("Organize")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Done", action: save).fontWeight(.semibold) }
            }
            .onAppear(perform: setup)
        }
    }

    private func stateLabel(_ s: MemberState) -> String {
        switch s { case .on: "in group"; case .off: "not in group"; case .mixed: "some selected people" }
    }

    private func setup() {
        guard !initialized else { return }
        initialized = true
        for g in groups {
            let count = people.filter { $0.groupList.contains(g) }.count
            states[g.objectID] = count == 0 ? .off : count == people.count ? .on : .mixed
        }
        let levels = Set(people.map { $0.accessLevel?.objectID })
        if levels.count == 1, let only = levels.first {
            circleChoice = only.map { .level($0) } ?? .none
        } else {
            circleChoice = .unchanged
        }
    }

    private func toggle(_ g: ContactGroup) {
        let cur = states[g.objectID] ?? .off
        states[g.objectID] = cur == .on ? .off : .on
    }

    private func createGroup() {
        let name = newName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        let g = PeopleActions.group(named: name, in: ctx)
        ctx.saveIfNeeded()
        states[g.objectID] = .on
        newName = ""
    }

    private func save() {
        for p in people {
            switch circleChoice {
            case .unchanged: break
            case .none: if p.accessLevel != nil { DataStore.setAccessLevel(nil, for: p) }
            case .level(let id):
                if p.accessLevel?.objectID != id, let c = circles.first(where: { $0.objectID == id }) { DataStore.setAccessLevel(c, for: p) }
            }
            for g in groups {
                switch states[g.objectID] ?? .off {
                case .on: p.addToGroups(g)
                case .off: p.removeFromGroups(g)
                case .mixed: break
                }
            }
            p.modifiedAt = .now
        }
        ctx.saveIfNeeded()
        router.show(toast: people.count == 1 ? "Updated groups" : "Updated \(people.count) people")
        dismiss()
    }
}
