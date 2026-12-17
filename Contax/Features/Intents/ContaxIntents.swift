import AppIntents
import CoreData
import Foundation

// App Intents are Contax's on-device automation surface (Shortcuts, Siri, Spotlight, Action button).
// They replace the server-side Zapier integration from the original roadmap.

@MainActor
private func finishWrite() {
    PersistenceController.shared.viewContext.saveIfNeeded()
    SyncCoordinator.shared.scheduleDerivedRefresh()
}

// MARK: - Open

struct OpenPersonIntent: AppIntent {
    static let title: LocalizedStringResource = "Open Person"
    static let description = IntentDescription("Opens a person in Contax.")
    static let openAppWhenRun = true

    @Parameter(title: "Person")
    var person: PersonEntity

    init() {}
    init(person: PersonEntity) { self.person = person }

    static var parameterSummary: some ParameterSummary { Summary("Open \(\.$person)") }

    @MainActor
    func perform() async throws -> some IntentResult {
        AppRouter.shared.openPerson(id: person.id)
        return .result()
    }
}

// MARK: - Add

struct AddContactIntent: AppIntent {
    static let title: LocalizedStringResource = "Add Person"
    static let description = IntentDescription("Adds a new person to Contax.")

    @Parameter(title: "Name")
    var name: String

    @Parameter(title: "Phone")
    var phone: String?

    @Parameter(title: "Email")
    var email: String?

    @Parameter(title: "Company")
    var company: String?

    @Parameter(title: "Note", inputOptions: String.IntentInputOptions(multiline: true))
    var note: String?

    static var parameterSummary: some ParameterSummary {
        Summary("Add \(\.$name) to Contax") {
            \.$phone
            \.$email
            \.$company
            \.$note
        }
    }

    @MainActor
    func perform() async throws -> some ReturnsValue<PersonEntity> & ProvidesDialog {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !(phone ?? "").isEmpty || !(email ?? "").isEmpty else { throw IntentError.missingName }
        var s = PersonSnapshot()
        let parts = trimmed.split(separator: " ").map(String.init)
        s.givenName = parts.first ?? ""
        s.familyName = parts.dropFirst().joined(separator: " ")
        if let phone, !phone.isEmpty { s.phones = [.init(label: "mobile", value: phone)] }
        if let email, !email.isEmpty { s.emails = [.init(label: "home", value: email)] }
        s.organization = company ?? ""
        if let note, !note.isEmpty { s.notes = [note] }
        let ctx = PersistenceController.shared.viewContext
        let p = DataStore.createPerson(from: s, in: ctx, source: "shortcuts")
        ConferenceMode.shared.tag(p)
        p.timeZoneID = TimeZoneResolver.timeZoneID(for: p)
        finishWrite()
        PersonEntity.index([p])
        return .result(value: PersonEntity(p), dialog: "Added \(p.displayName) to Contax.")
    }
}

struct QuickNoteContactIntent: AppIntent {
    static let title: LocalizedStringResource = "Add Person from Note"
    static let description = IntentDescription("Type rough notes about someone you just met — Contax works out their name, number, company and more.")

    @Parameter(title: "Note", description: "For example: “Sam Lee sam@acme.com met at YC dinner, PM at Acme”", inputOptions: String.IntentInputOptions(multiline: true))
    var text: String

    static var parameterSummary: some ParameterSummary { Summary("Add person from \(\.$text)") }

    @MainActor
    func perform() async throws -> some ReturnsValue<PersonEntity> & ProvidesDialog {
        let result = await ContactParser.parse(text)
        var s = result.snapshot
        guard !s.givenName.isEmpty || !s.phones.isEmpty || !s.emails.isEmpty else { throw IntentError.missingName }
        if !result.note.isEmpty { s.notes = [result.note] }
        let ctx = PersistenceController.shared.viewContext
        let p = DataStore.createPerson(from: s, in: ctx, source: "shortcuts")
        let groups = DataStore.groups(in: ctx).filter { $0.kind != .smart }
        for name in result.groupNames {
            if let g = groups.first(where: { $0.displayName.folded == name.folded }) {
                p.addToGroups(g)
            } else {
                let g = ContactGroup(context: ctx)
                g.name = name
                p.addToGroups(g)
            }
        }
        ConferenceMode.shared.tag(p)
        p.timeZoneID = TimeZoneResolver.timeZoneID(for: p)
        finishWrite()
        PersonEntity.index([p])
        return .result(value: PersonEntity(p), dialog: "Added \(p.displayName).")
    }
}

// MARK: - Log

struct LogInteractionIntent: AppIntent {
    static let title: LocalizedStringResource = "Log Interaction"
    static let description = IntentDescription("Records that you called, messaged or met someone.")

    @Parameter(title: "Person")
    var person: PersonEntity

    @Parameter(title: "Type", default: .call)
    var kind: InteractionKindAppEnum

    @Parameter(title: "Note")
    var note: String?

    static var parameterSummary: some ParameterSummary {
        Summary("Log \(\.$kind) with \(\.$person)") { \.$note }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let ctx = PersistenceController.shared.viewContext
        guard let p = DataStore.person(id: person.id, in: ctx) else { throw IntentError.personNotFound }
        DataStore.logInteraction(kind.kind, with: p, summary: note ?? "")
        finishWrite()
        return .result(dialog: "Logged \(kind.kind.title.lowercased()) with \(p.firstName).")
    }
}

// MARK: - Find

struct FindPeopleIntent: AppIntent {
    static let title: LocalizedStringResource = "Find People"
    static let description = IntentDescription("Searches Contax. Supports tokens like $Acme (company), #Boston (location), !Family (group), @conference (notes).")

    @Parameter(title: "Search")
    var query: String

    static var parameterSummary: some ParameterSummary { Summary("Find people matching \(\.$query)") }

    @MainActor
    func perform() async throws -> some ReturnsValue<[PersonEntity]> & ProvidesDialog {
        let ctx = PersistenceController.shared.viewContext
        let docs = DataStore.allPeople(in: ctx).map(SearchDocument.init)
        let results = SearchEngine.search(SearchQuery.parse(query), in: docs).prefix(25).map { PersonEntity($0.person) }
        let dialog: IntentDialog = results.isEmpty
            ? "No one matched “\(query)”."
            : "Found \(results.count) \(results.count == 1 ? "person" : "people")."
        return .result(value: Array(results), dialog: dialog)
    }
}

// MARK: - Groups

struct AddToGroupIntent: AppIntent {
    static let title: LocalizedStringResource = "Add Person to Group"
    static let description = IntentDescription("Adds a person to one of your Contax groups.")

    @Parameter(title: "Person")
    var person: PersonEntity

    @Parameter(title: "Group")
    var group: GroupEntity

    static var parameterSummary: some ParameterSummary { Summary("Add \(\.$person) to \(\.$group)") }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let ctx = PersistenceController.shared.viewContext
        guard let p = DataStore.person(id: person.id, in: ctx) else { throw IntentError.personNotFound }
        guard let g = DataStore.group(id: group.id, in: ctx) else { throw IntentError.groupNotFound }
        if g.kind == .accessLevel {
            DataStore.setAccessLevel(g, for: p)
        } else {
            p.addToGroups(g)
            p.modifiedAt = .now
        }
        finishWrite()
        return .result(dialog: "Added \(p.firstName) to \(g.displayName).")
    }
}

// MARK: - Dates

struct UpcomingBirthdaysIntent: AppIntent {
    static let title: LocalizedStringResource = "Upcoming Birthdays"
    static let description = IntentDescription("Lists birthdays and anniversaries in the next 30 days.")

    @MainActor
    func perform() async throws -> some ReturnsValue<[PersonEntity]> & ProvidesDialog {
        let ctx = PersistenceController.shared.viewContext
        let items = DataStore.allPeople(in: ctx).flatMap { $0.upcomingDates(within: 30) }.sorted { $0.date < $1.date }
        guard !items.isEmpty else {
            return .result(value: [], dialog: "No birthdays or anniversaries in the next 30 days.")
        }
        let lines = items.prefix(8).map { item -> String in
            let days = item.daysAway
            let when = days == 0 ? "today" : days == 1 ? "tomorrow" : "on \(item.date.formatted(.dateTime.month(.abbreviated).day()))"
            return "\(item.person.displayName) — \(item.label.lowercased()) \(when)"
        }
        var seen = Set<UUID>()
        let people = items.map(\.person).filter { seen.insert($0.uuid).inserted }.map(PersonEntity.init)
        return .result(value: people, dialog: IntentDialog(stringLiteral: lines.joined(separator: "\n")))
    }
}

// MARK: - Conference mode

struct StartConferenceModeIntent: AppIntent {
    static let title: LocalizedStringResource = "Start Conference Mode"
    static let description = IntentDescription("Everyone you add is tagged with the event until you stop. Contax Premium.")

    @Parameter(title: "Event name")
    var eventName: String

    static var parameterSummary: some ParameterSummary { Summary("Start Conference Mode for \(\.$eventName)") }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard PremiumStore.shared.isPremium else {
            return .result(dialog: "Conference Mode is part of Contax Premium. Open Contax to upgrade.")
        }
        let name = eventName.trimmingCharacters(in: .whitespacesAndNewlines)
        ConferenceMode.shared.start(eventName: name.isEmpty ? "Event" : name, in: PersistenceController.shared.viewContext)
        SyncCoordinator.shared.scheduleDerivedRefresh()
        return .result(dialog: "Conference Mode is on for \(name). Everyone you add will be tagged.")
    }
}

struct StopConferenceModeIntent: AppIntent {
    static let title: LocalizedStringResource = "Stop Conference Mode"

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let name = ConferenceMode.shared.activeGroup?.displayName
        ConferenceMode.shared.stop()
        return .result(dialog: name.map { "Stopped Conference Mode for \($0)." } ?? "Conference Mode wasn't on.")
    }
}

// MARK: - Shortcuts (max 10)

struct ContaxShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: QuickNoteContactIntent(),
            phrases: ["Add someone to \(.applicationName)", "New \(.applicationName) contact from a note", "I just met someone in \(.applicationName)"],
            shortTitle: "Add from Note",
            systemImageName: "person.badge.plus")
        AppShortcut(
            intent: LastTalkedIntent(),
            phrases: ["When did I last talk to \(\.$person) in \(.applicationName)", "When did I last see \(\.$person) in \(.applicationName)"],
            shortTitle: "Last Talked",
            systemImageName: "clock.arrow.circlepath")
        AppShortcut(
            intent: ReconnectSuggestionsIntent(),
            phrases: ["Who should I reach out to in \(.applicationName)", "Who should I catch up with in \(.applicationName)"],
            shortTitle: "Reach Out",
            systemImageName: "arrow.triangle.2.circlepath")
        AppShortcut(
            intent: RememberFactIntent(),
            phrases: ["Remember something about \(\.$person) in \(.applicationName)", "Save a detail about \(\.$person) in \(.applicationName)"],
            shortTitle: "Remember",
            systemImageName: "lightbulb")
        AppShortcut(
            intent: OpenPersonIntent(),
            phrases: ["Open \(\.$person) in \(.applicationName)", "Show \(\.$person) in \(.applicationName)"],
            shortTitle: "Open Person",
            systemImageName: "person.crop.circle")
        AppShortcut(
            intent: LogInteractionIntent(),
            phrases: ["Log a call with \(\.$person) in \(.applicationName)", "Log an interaction in \(.applicationName)"],
            shortTitle: "Log Interaction",
            systemImageName: "phone.arrow.up.right")
        AppShortcut(
            intent: IntroducePeopleIntent(),
            phrases: ["Introduce \(\.$person) in \(.applicationName)"],
            shortTitle: "Introduce",
            systemImageName: "point.3.connected.trianglepath.dotted")
        AppShortcut(
            intent: FindPeopleIntent(),
            phrases: ["Search \(.applicationName)", "Find people in \(.applicationName)"],
            shortTitle: "Find People",
            systemImageName: "magnifyingglass")
        AppShortcut(
            intent: UpcomingBirthdaysIntent(),
            phrases: ["Upcoming birthdays in \(.applicationName)", "Who has a birthday soon in \(.applicationName)"],
            shortTitle: "Upcoming Birthdays",
            systemImageName: "gift")
        AppShortcut(
            intent: ToggleConferenceModeIntent(),
            phrases: ["Toggle conference mode in \(.applicationName)", "Start conference mode in \(.applicationName)"],
            shortTitle: "Conference Mode",
            systemImageName: "ticket")
    }
}
