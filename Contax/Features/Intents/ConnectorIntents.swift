import AppIntents
import Foundation

/// For a Shortcuts **Email** automation ("When I get an email from …" → Log Email in Contax).
/// Takes the raw sender string the trigger provides ("Priya Shah <priya@stripe.com>").
struct LogEmailFromContactIntent: AppIntent {
    static let title: LocalizedStringResource = "Log Email in Contax"
    static let description = IntentDescription("Counts an email as a touchpoint with whoever sent it. Use it in a Shortcuts Email automation. Only the sender and time are recorded.")
    static let openAppWhenRun = false

    @Parameter(title: "Sender")
    var sender: String

    static var parameterSummary: some ParameterSummary { Summary("Log email from \(\.$sender)") }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let name = await LogInteractionFromSenderIntent.log(sender: sender, channel: .email, direction: .incoming)
        return .result(dialog: name.map { "Logged an email from \($0)." } ?? "No one in Contax matches that sender.")
    }
}

/// Generic version for any trigger: Messages, Mail, WhatsApp notifications, phone calls…
struct LogInteractionFromSenderIntent: AppIntent {
    static let title: LocalizedStringResource = "Log Interaction from Sender"
    static let description = IntentDescription("Records a touchpoint with the person matching a phone number, email address or name. Designed for Shortcuts automations.")
    static let openAppWhenRun = false

    @Parameter(title: "Sender (phone, email or name)")
    var sender: String

    @Parameter(title: "Channel", default: .message)
    var channel: ChannelOption

    @Parameter(title: "I sent it", default: false)
    var outgoing: Bool

    enum ChannelOption: String, AppEnum {
        case message, email, call
        static let typeDisplayRepresentation: TypeDisplayRepresentation = "Channel"
        static let caseDisplayRepresentations: [ChannelOption: DisplayRepresentation] = [
            .message: "Message", .email: "Email", .call: "Call",
        ]
        var channel: ImportedTouchpoint.Channel {
            switch self {
            case .message: .message
            case .email: .email
            case .call: .call
            }
        }
    }

    static var parameterSummary: some ParameterSummary {
        Summary("Log \(\.$channel) with \(\.$sender)") { \.$outgoing }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let name = await Self.log(sender: sender, channel: channel.channel, direction: outgoing ? .outgoing : .incoming)
        return .result(dialog: name.map { "Logged with \($0)." } ?? "No one in Contax matches that sender.")
    }

    /// Resolves the sender and records the touchpoint (collapsed per person, channel and day). Returns the first name.
    @MainActor
    static func log(sender: String, channel: ImportedTouchpoint.Channel, direction: ImportedTouchpoint.Direction) async -> String? {
        let ctx = PersistenceController.shared.viewContext
        let resolver = PersonResolver(people: DataStore.fetchPeople(in: ctx, predicate: NSPredicate(format: "isMe == NO AND isArchived == NO")))
        guard let person = resolver.resolve(sender: sender) else { return nil }
        let handle = person.emailList.first?.value ?? person.phoneList.first?.value ?? ""
        let tp = ImportedTouchpoint(handles: handle.isEmpty ? [] : [handle], names: [person.displayName], date: .now,
                                    channel: channel, direction: direction, source: .shortcuts, externalID: UUID().uuidString)
        await InteractionImporter.ingest([tp])
        ConnectorStateStore.shared.update(.shortcuts) { $0.enabled = true }
        return person.firstName
    }
}
