import CoreData
import Foundation
import SwiftUI

/// "Ask for an update": creating requests, remembering who they were for, and handling replies.
@MainActor
enum UpdateRequests {
    private static let mapKey = "updateRequestMap"

    static func remember(_ requestID: UUID, for person: Person) {
        var map = UserDefaults.standard.dictionary(forKey: mapKey) as? [String: String] ?? [:]
        map[requestID.uuidString] = person.uuid.uuidString
        UserDefaults.standard.set(map, forKey: mapKey)
    }

    static func personID(for requestID: UUID) -> UUID? {
        let map = UserDefaults.standard.dictionary(forKey: mapKey) as? [String: String] ?? [:]
        return map[requestID.uuidString].flatMap(UUID.init(uuidString:))
    }

    static var myFirstName: String {
        let typed = Preferences.shared.userName.trimmingCharacters(in: .whitespaces)
        if let n = typed.split(separator: " ").first { return String(n) }
        return DataStore.me(in: PersistenceController.shared.viewContext)?.firstName ?? "A friend"
    }

    /// Builds the request link and the message to send with it.
    static func makeRequest(for person: Person) -> (url: URL, message: String)? {
        let request = UpdateLinkCodec.Request(requesterName: myFirstName, snapshot: UpdateLinkCodec.slim(person.snapshot(includeNotes: false)))
        guard let url = UpdateLinkCodec.requestURL(request) else { return nil }
        remember(request.requestID, for: person)
        let message = "Hey \(person.firstName)! I'm tidying up my contacts. Are these still your details? Takes 10 seconds to check: \(url.absoluteString)"
        return (url, message)
    }

    /// A reply came back: diff it against the person and file proposals for review.
    /// Returns the person when matched.
    @discardableResult
    static func handle(_ reply: UpdateLinkCodec.Reply, in ctx: NSManagedObjectContext) -> Person? {
        var person = personID(for: reply.requestID).flatMap { DataStore.person(id: $0, in: ctx) }
        if person == nil {
            person = ContactMatcher(people: DataStore.allPeople(in: ctx)).bestMatch(for: reply.snapshot)
        }
        guard let person else { return nil }
        var changes = UpdateEngine.diff(person, reply.snapshot)
        if !reply.message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            changes.append(.init(field: .lifeEvent, newValue: reply.message))
        }
        UpdateEngine.propose(changes, for: person, source: .them, detail: "Replied \(Date.now.formatted(date: .abbreviated, time: .omitted))")
        if changes.isEmpty { UpdateEngine.markVerified(person) }
        ctx.saveIfNeeded()
        return person
    }
}

extension AppRouter {
    func handleUpdateReply(_ reply: UpdateLinkCodec.Reply) {
        let ctx = PersistenceController.shared.viewContext
        if let person = UpdateRequests.handle(reply, in: ctx) {
            sheet = nil
            tab = .forYou
            forYouPath = NavigationPath()
            if person.pendingUpdates.isEmpty {
                show(toast: "\(person.firstName) confirmed their details ✓")
                forYouPath.append(Route.person(person.objectID))
            } else {
                forYouPath.append(Route.updates)
            }
        } else {
            sheet = .openLink(reply.snapshot)
        }
    }
}
