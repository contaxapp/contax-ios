import AppIntents
import CoreData
import SwiftUI

// MARK: - Hooks for shared (app + widget) intents

@MainActor
enum ContaxIntentHooks {
    /// Called from didFinishLaunching so Control Center intents can act inside the app process.
    static func install() {
        SharedIntentHooks.toggleConference = {
            let mode = ConferenceMode.shared
            if let g = mode.activeGroup {
                mode.stop()
                return "Stopped Conference Mode for \(g.displayName)."
            }
            guard PremiumStore.shared.isPremium else {
                AppRouter.shared.sheet = .paywall(.conferenceMode)
                return "Conference Mode is part of Contax Premium."
            }
            let name = "Event · \(Date.now.formatted(.dateTime.month(.abbreviated).day()))"
            mode.start(eventName: name, in: PersistenceController.shared.viewContext)
            AppRouter.shared.sheet = .conference
            return "Conference Mode is on. Everyone you add is tagged with “\(name)”."
        }
    }
}

// MARK: - Snippet views (shown by Siri / Shortcuts)

struct PersonSnippetView: View {
    let entity: PersonEntity
    var detail: String?

    var body: some View {
        HStack(spacing: 12) {
            AvatarView(initials: initials, seed: entity.name, imageData: entity.thumbnail, size: 48)
            VStack(alignment: .leading, spacing: 2) {
                Text(entity.name).font(.headline)
                if !entity.subtitle.isEmpty { Text(entity.subtitle).font(.subheadline).foregroundStyle(.secondary) }
                if let detail { Text(detail).font(.subheadline) }
            }
            Spacer(minLength: 0)
        }
        .padding()
    }

    private var initials: String {
        let parts = entity.name.split(separator: " ").prefix(2).compactMap(\.first)
        return parts.isEmpty ? "?" : String(parts).uppercased()
    }
}

struct PeopleSnippetView: View {
    let rows: [(PersonEntity, String)]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(rows.prefix(5).enumerated()), id: \.offset) { _, row in
                HStack(spacing: 10) {
                    AvatarView(initials: String(row.0.name.split(separator: " ").prefix(2).compactMap(\.first)).uppercased(),
                               seed: row.0.name, imageData: row.0.thumbnail, size: 34)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(row.0.name).font(.subheadline.weight(.semibold))
                        Text(row.1).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
            }
        }
        .padding()
    }
}

// MARK: - Last talked

struct LastTalkedIntent: AppIntent {
    static let title: LocalizedStringResource = "When Did I Last Talk To…"
    static let description = IntentDescription("Tells you when you last connected with someone and how.")

    @Parameter(title: "Person")
    var person: PersonEntity

    static var parameterSummary: some ParameterSummary { Summary("When did I last talk to \(\.$person)?") }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog & ShowsSnippetView {
        guard let p = DataStore.person(id: person.id, in: PersistenceController.shared.viewContext) else { throw IntentError.personNotFound }
        let answer = Self.answer(for: p)
        return .result(dialog: IntentDialog(stringLiteral: answer), view: PersonSnippetView(entity: PersonEntity(p), detail: answer))
    }

    @MainActor
    static func answer(for p: Person) -> String {
        let last = p.interactionList.first { $0.interactionKind != .note }
        let date = [p.lastContactedAt, last?.date].compactMap { $0 }.max()
        guard let date else { return "You haven't logged any contact with \(p.firstName) yet." }
        let when = date.formatted(.relative(presentation: .named))
        var line = "You last connected with \(p.firstName) \(when)"
        if let last, let d = last.date, abs(d.timeIntervalSince(date)) < 60 {
            line += " (\(last.interactionKind.title.lowercased())"
            if let s = last.summary, !s.isEmpty { line += ": \(s)" }
            line += ")"
        }
        return line + "."
    }
}

// MARK: - Remember a fact

enum FactCategoryAppEnum: String, AppEnum {
    case family, food, likes, gifts, work, health, other
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Category")
    static let caseDisplayRepresentations: [FactCategoryAppEnum: DisplayRepresentation] = [
        .family: "Family", .food: "Food & drink", .likes: "Likes & interests", .gifts: "Gift ideas",
        .work: "Work", .health: "Health", .other: "Other",
    ]
    var category: FactCategory { FactCategory(rawValue: rawValue) ?? .other }
}

struct RememberFactIntent: AppIntent {
    static let title: LocalizedStringResource = "Remember Something About…"
    static let description = IntentDescription("Saves a detail like a coffee order, kids' names or a gift idea to someone's “Things to remember”.")

    @Parameter(title: "Person")
    var person: PersonEntity

    @Parameter(title: "What", description: "For example “Coffee order”")
    var label: String

    @Parameter(title: "Detail", description: "For example “Oat flat white”")
    var value: String

    @Parameter(title: "Category")
    var category: FactCategoryAppEnum?

    static var parameterSummary: some ParameterSummary {
        Summary("Remember \(\.$person)'s \(\.$label) is \(\.$value)") { \.$category }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let ctx = PersistenceController.shared.viewContext
        guard let p = DataStore.person(id: person.id, in: ctx) else { throw IntentError.personNotFound }
        let cat = category?.category ?? Self.inferCategory(label)
        DataStore.addFact(category: cat, label: label.trimmingCharacters(in: .whitespaces), value: value, to: p)
        ctx.saveIfNeeded()
        SyncCoordinator.shared.scheduleDerivedRefresh()
        return .result(dialog: "Got it — \(p.firstName)'s \(label.lowercased()): \(value).")
    }

    /// Picks the category whose suggested labels match ("coffee order" → Food & drink).
    static func inferCategory(_ label: String) -> FactCategory {
        let l = label.folded
        for c in FactCategory.allCases where c.suggestions.contains(where: { l.contains($0.folded) || $0.folded.contains(l) }) {
            return c
        }
        let hints: [(String, FactCategory)] = [("coffee", .food), ("drink", .food), ("food", .food), ("allerg", .health),
                                               ("kid", .family), ("wife", .family), ("husband", .family), ("partner", .family),
                                               ("dog", .family), ("cat", .family), ("gift", .gifts), ("size", .gifts),
                                               ("team", .likes), ("hobby", .likes), ("music", .likes), ("project", .work)]
        return hints.first { l.contains($0.0) }?.1 ?? .other
    }
}

// MARK: - Introduce

struct IntroducePeopleIntent: AppIntent {
    static let title: LocalizedStringResource = "Introduce Someone"
    static let description = IntentDescription("Opens Contax to write an introduction email or message.")
    static let openAppWhenRun = true

    @Parameter(title: "Person")
    var person: PersonEntity

    static var parameterSummary: some ParameterSummary { Summary("Introduce \(\.$person)") }

    @MainActor
    func perform() async throws -> some IntentResult {
        guard let p = DataStore.person(id: person.id, in: PersistenceController.shared.viewContext) else { throw IntentError.personNotFound }
        AppRouter.shared.openPerson(id: p.uuid)
        AppRouter.shared.sheet = .introduce(p.objectID)
        return .result()
    }
}

// MARK: - Reconnect suggestions

struct ReconnectSuggestionsIntent: AppIntent {
    static let title: LocalizedStringResource = "Who Should I Reach Out To?"
    static let description = IntentDescription("Lists people it's time to get back in touch with.")

    @MainActor
    func perform() async throws -> some ReturnsValue<[PersonEntity]> & ProvidesDialog & ShowsSnippetView {
        let people = DataStore.allPeople(in: PersistenceController.shared.viewContext)
        var suggestions = ReconnectEngine.suggestions(from: people, limit: 5)
        if suggestions.isEmpty { suggestions = ReconnectEngine.rediscover(from: people, count: 3) }
        let rows = suggestions.map { (PersonEntity($0.person), $0.reason) }
        let dialog: IntentDialog
        if rows.isEmpty {
            dialog = "You're all caught up. Nobody's overdue for a check-in."
        } else {
            let names = ListFormatter.localizedString(byJoining: suggestions.prefix(3).map(\.person.firstName))
            dialog = IntentDialog(stringLiteral: "It's a good time to reach out to \(names).")
        }
        return .result(value: rows.map(\.0), dialog: dialog, view: PeopleSnippetView(rows: rows))
    }
}
