import AppIntents
import CoreData
import Foundation

/// For Shortcuts automations ("When I get a message from Priya → Log Message in Contax").
/// iOS doesn't let apps read Messages; this is the user-controlled way to count conversations.
/// Accepts a Contax person, or the raw phone/email/name that the Message trigger provides.
struct LogMessageFromContactIntent: AppIntent {
    static let title: LocalizedStringResource = "Log Message in Contax"
    static let description = IntentDescription("Counts a message as a touchpoint with someone. Use it in a Shortcuts automation that runs when you get a message or email.")

    @Parameter(title: "Person")
    var person: PersonEntity?

    @Parameter(title: "Sender (phone, email or name)")
    var sender: String?

    @Parameter(title: "Channel", default: .message)
    var channel: Channel

    enum Channel: String, AppEnum {
        case message, email, whatsapp
        static let typeDisplayRepresentation: TypeDisplayRepresentation = "Channel"
        static let caseDisplayRepresentations: [Channel: DisplayRepresentation] = [
            .message: "Message", .email: "Email", .whatsapp: "WhatsApp",
        ]
    }

    static var parameterSummary: some ParameterSummary {
        Summary("Log \(\.$channel) from \(\.$person)") { \.$sender }
    }

    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let ctx = PersistenceController.shared.viewContext
        var resolved: Person?
        if let person { resolved = DataStore.person(id: person.id, in: ctx) }
        if resolved == nil, let sender, !sender.isEmpty { resolved = Self.resolve(sender: sender, in: ctx) }
        guard let p = resolved else {
            return .result(dialog: "Couldn't find that person in Contax.")
        }
        // One touchpoint per channel per hour is plenty (a conversation, not every message).
        let recent = p.interactionList.contains { ($0.date ?? .distantPast) > Date.now.addingTimeInterval(-3600) && $0.interactionKind == (channel == .email ? .email : .message) }
        if !recent {
            DataStore.logInteraction(channel == .email ? .email : .message, with: p, summary: channel == .whatsapp ? "WhatsApp" : "")
            ctx.saveIfNeeded()
            SyncCoordinator.shared.scheduleDerivedRefresh()
        }
        return .result(dialog: "Logged a \(channel.rawValue) with \(p.firstName).")
    }

    /// Phone → email → unique full name.
    @MainActor
    static func resolve(sender: String, in ctx: NSManagedObjectContext) -> Person? {
        let people = DataStore.allPeople(in: ctx)
        let trimmed = sender.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.contains("@") {
            return people.first { $0.emailList.contains { $0.value?.lowercased() == trimmed.lowercased() } }
        }
        let digits = PhoneNormalizer.normalize(trimmed)
        if digits.count >= 6, let p = people.first(where: { $0.phoneList.contains { PhoneNormalizer.normalize($0.value ?? "") == digits } }) {
            return p
        }
        var snap = PersonSnapshot()
        let parts = trimmed.split(separator: " ").map(String.init)
        snap.givenName = parts.first ?? ""
        snap.familyName = parts.dropFirst().joined(separator: " ")
        return ContactMatcher(people: people).bestMatch(for: snap)
    }
}
