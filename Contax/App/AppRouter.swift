import CoreData
import Observation
import SwiftUI

enum AppTab: String, Hashable, CaseIterable {
    case forYou, people, groups, search
}

/// Navigation destinations pushed onto a tab's NavigationStack.
enum Route: Hashable {
    case person(NSManagedObjectID)
    case group(NSManagedObjectID)
    case settings
    case insights
    case duplicates
    case sharedCollections
    case sharedCollection(NSManagedObjectID)
    case incomplete
    case upcoming
    case reconnect
    case history(NSManagedObjectID)
    case orbit
    case yearInPeople
    case namePractice
    /// Name practice for one event, group or person.
    case namePracticeFrom(NamePracticeSource)
    case cleanup
    case archived
    case updates
    case peopleMap
    case integrations
}

/// Modal sheets the whole app can present.
enum Sheet: Identifiable {
    case quickAdd(prefill: String?)
    case newPerson(prefill: PersonSnapshot?)
    case editPerson(NSManagedObjectID)
    case newGroup(kind: GroupKind, prefillMembers: [NSManagedObjectID])
    case editGroup(NSManagedObjectID)
    case scanCards
    case conference
    case paywall(PremiumFeature?)
    case introduce(NSManagedObjectID)
    case groupMessage(NSManagedObjectID)
    case addToGroups([NSManagedObjectID])
    case logInteraction(NSManagedObjectID, InteractionKind?)
    case calendarImport
    case shareMe
    case importVCard(URL)
    case openLink(PersonSnapshot)
    case speakToAdd
    case inbox(InboxItem)
    case nearbySwap
    case respondToUpdate(UpdateLinkCodec.Request)
    case nfcScan
    case nfcWrite

    var id: String {
        switch self {
        case .quickAdd: "quickAdd"
        case .newPerson: "newPerson"
        case .editPerson(let id): "edit-\(id.uriRepresentation())"
        case .newGroup: "newGroup"
        case .editGroup(let id): "editGroup-\(id.uriRepresentation())"
        case .scanCards: "scan"
        case .conference: "conference"
        case .paywall: "paywall"
        case .introduce(let id): "intro-\(id.uriRepresentation())"
        case .groupMessage(let id): "gmsg-\(id.uriRepresentation())"
        case .addToGroups: "addToGroups"
        case .logInteraction(let id, _): "log-\(id.uriRepresentation())"
        case .calendarImport: "calendar"
        case .shareMe: "shareMe"
        case .importVCard(let u): "vcard-\(u.absoluteString)"
        case .openLink(let s): "link-\(s.id)"
        case .speakToAdd: "speak"
        case .inbox(let i): "inbox-\(i.id)"
        case .nearbySwap: "nearby"
        case .respondToUpdate(let r): "respond-\(r.requestID)"
        case .nfcScan: "nfcScan"
        case .nfcWrite: "nfcWrite"
        }
    }
}

@MainActor
@Observable
final class AppRouter {
    static let shared = AppRouter()

    var tab: AppTab = .forYou
    var forYouPath = NavigationPath()
    var peoplePath = NavigationPath()
    var groupsPath = NavigationPath()
    var searchPath = NavigationPath()
    var sheet: Sheet?
    var searchText = ""
    var toast: String?

    func push(_ route: Route) {
        switch tab {
        case .forYou: forYouPath.append(route)
        case .people: peoplePath.append(route)
        case .groups: groupsPath.append(route)
        case .search: searchPath.append(route)
        }
    }

    func open(person: Person) {
        push(.person(person.objectID))
    }

    /// Opens a person from outside the app (widget, notification, Spotlight, intent).
    func openPerson(id: UUID) {
        let ctx = PersistenceController.shared.viewContext
        guard let p = DataStore.person(id: id, in: ctx) else { return }
        sheet = nil
        tab = .people
        peoplePath = NavigationPath()
        peoplePath.append(Route.person(p.objectID))
    }

    /// Present a premium feature or the paywall.
    func requirePremium(_ feature: PremiumFeature, then action: () -> Void) {
        if PremiumStore.shared.isPremium { action() } else { sheet = .paywall(feature) }
    }

    func show(toast message: String) {
        toast = message
        Task {
            try? await Task.sleep(for: .seconds(2.2))
            if toast == message { toast = nil }
        }
    }

    func handle(url: URL) {
        if url.scheme == DeepLink.scheme {
            switch url.host {
            case "person":
                if let id = UUID(uuidString: url.lastPathComponent) { openPerson(id: id) }
            case "quickadd": sheet = .quickAdd(prefill: nil)
            case "scan": requirePremium(.cardScanning) { sheet = .scanCards }
            case "search": tab = .search
            case "speak": sheet = .speakToAdd
            case "conference": requirePremium(.conferenceMode) { sheet = .conference }
            case "nearby": sheet = .nearbySwap
            #if DEBUG
            case "route":
                // Debug-only shortcuts for testing: contax://route/orbit, /updates, /integrations, /settings, /insights …
                let map: [String: Route] = ["orbit": .orbit, "updates": .updates, "integrations": .integrations, "settings": .settings,
                                            "insights": .insights, "cleanup": .cleanup, "yearInPeople": .yearInPeople, "namePractice": .namePractice,
                                            "map": .peopleMap, "archived": .archived, "duplicates": .duplicates]
                if let r = map[url.lastPathComponent] { sheet = nil; tab = .forYou; forYouPath = NavigationPath(); forYouPath.append(r) }
            #endif
            case "foryou": tab = .forYou
            default: break
            }
        } else if let kind = UpdateLinkCodec.decode(url) {
            switch kind {
            case .request(let r): sheet = .respondToUpdate(r)
            case .reply(let r): handleUpdateReply(r)
            }
        } else if url.host == ContactLinkCodec.host, !UpdateLinkCodec.isUpdateLink(url), let snap = ContactLinkCodec.snapshot(from: url) {
            sheet = .openLink(snap)
        } else if url.isFileURL, ["vcf", "vcard"].contains(url.pathExtension.lowercased()) {
            sheet = .importVCard(url)
        }
    }
}

