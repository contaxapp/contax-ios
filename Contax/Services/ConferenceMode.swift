import CoreData
import Foundation
import Observation

/// While active, every person added is tagged with the event (premium "Conference Mode").
@MainActor
@Observable
final class ConferenceMode {
    static let shared = ConferenceMode()

    var activeGroupURI: URL? {
        didSet { UserDefaults.standard.set(activeGroupURI?.absoluteString, forKey: "conferenceGroup") }
    }

    init() {
        activeGroupURI = UserDefaults.standard.string(forKey: "conferenceGroup").flatMap(URL.init(string:))
    }

    var activeGroup: ContactGroup? {
        guard let uri = activeGroupURI,
              let id = PersistenceController.shared.container.persistentStoreCoordinator.managedObjectID(forURIRepresentation: uri),
              let g = try? PersistenceController.shared.viewContext.existingObject(with: id) as? ContactGroup,
              !g.isDeleted else { return nil }
        return g
    }

    var isActive: Bool { activeGroup != nil }

    func start(eventName: String, date: Date = .now, in ctx: NSManagedObjectContext) {
        let g = ContactGroup(context: ctx)
        g.name = eventName
        g.kind = .event
        g.symbolName = "ticket.fill"
        g.colorName = "purple"
        g.eventDate = date
        g.details = "People you met at \(eventName)"
        ctx.saveIfNeeded()
        activeGroupURI = g.objectID.uriRepresentation()
        PlatformHooks.conferenceStarted(eventName: eventName, startedAt: date, peopleAdded: 0)
    }

    func resume(_ group: ContactGroup) {
        activeGroupURI = group.objectID.uriRepresentation()
        PlatformHooks.conferenceStarted(eventName: group.displayName, startedAt: group.eventDate ?? .now, peopleAdded: group.memberCount)
    }

    func stop() {
        activeGroupURI = nil
        PlatformHooks.conferenceEnded()
    }

    /// Called whenever a person is created.
    func tag(_ person: Person) {
        guard let g = activeGroup else { return }
        person.addToGroups(g)
        if (person.metEvent ?? "").isEmpty { person.metEvent = g.displayName }
        if person.metDate == nil { person.metDate = .now }
        PlatformHooks.conferenceUpdated(peopleAdded: g.memberCount, lastAdded: person.displayName, initials: person.initials)
    }
}
