import CoreData
import SwiftUI
import TipKit

/// The interactive tour: a handful of spotlighted stops across the app, started at the end of
/// onboarding ("Show me around") or any time from Settings via `TourController.shared.start()`.
@MainActor
@Observable
final class TourController {
    static let shared = TourController()

    struct Step: Identifiable {
        let id: TourStop
        let tab: AppTab
        let title: String
        let message: String
        var opensPerson = false
        var stop: TourStop { id }
    }

    let steps: [Step] = [
        .init(id: .forYouToday, tab: .forYou, title: "Your day, at a glance",
              message: "A short briefing each day: who's waiting on a reply, today's meetings, promises, and birthdays you'd actually want to remember."),
        .init(id: .addButton, tab: .people, title: "Add anyone in seconds",
              message: "Type a rough note, say it out loud or scan a card. Contax fills in the details."),
        .init(id: .peopleTab, tab: .people, title: "Everyone, organised",
              message: "Filter by circle, favourites or who's new. Sort by when you added them."),
        .init(id: .personCircle, tab: .people, title: "Circles set the rhythm",
              message: "Put someone in Core, Circle or Network and Contax nudges you before you drift apart.", opensPerson: true),
        .init(id: .personActions, tab: .people, title: "One tap to reach out",
              message: "Call, message, introduce or log a catch-up. Every touch keeps the relationship warm.", opensPerson: true),
        .init(id: .groupsTab, tab: .groups, title: "Circles and groups",
              message: "Your circles live here, with groups that keep themselves up to date by company, city or event."),
        .init(id: .searchTab, tab: .search, title: "Search, or just ask",
              message: "Type a name, a company, or a question like “who do I know at Stripe?”"),
        .init(id: .orbitEntry, tab: .forYou, title: "Your Orbit",
              message: "Your whole network at once. People you lose touch with drift outward."),
    ]

    private(set) var isActive = false
    private(set) var index = 0

    var current: Step? { isActive && steps.indices.contains(index) ? steps[index] : nil }
    var isLast: Bool { index == steps.count - 1 }

    static let completedKey = "tourCompleted"
    var hasCompleted: Bool { UserDefaults.standard.bool(forKey: Self.completedKey) }

    func start() {
        // The tour covers what these tips teach, so retire them instead of stacking popovers on top.
        QuickAddTip().invalidate(reason: .actionPerformed)
        SpeakToAddTip().invalidate(reason: .actionPerformed)
        CirclesTip().invalidate(reason: .actionPerformed)
        SearchTokensTip().invalidate(reason: .actionPerformed)
        OrbitTip().invalidate(reason: .actionPerformed)
        index = 0
        isActive = true
        TourAnchorRegistry.shared.setPublishing(true)
        prepare()
    }

    func next() {
        if index + 1 < steps.count {
            index += 1
            prepare()
        } else {
            finish()
        }
    }

    func back() {
        guard index > 0 else { return }
        index -= 1
        prepare()
    }

    func finish() {
        isActive = false
        TourAnchorRegistry.shared.setPublishing(false)
        UserDefaults.standard.set(true, forKey: Self.completedKey)
        let router = AppRouter.shared
        router.peoplePath = NavigationPath()
        router.tab = .forYou
    }

    private var tourPersonID: NSManagedObjectID?

    private func prepare() {
        guard let step = current else { return }
        let router = AppRouter.shared
        router.sheet = nil
        router.tab = step.tab
        if step.opensPerson {
            if tourPersonID == nil || router.peoplePath.isEmpty {
                let people = DataStore.allPeople(in: PersistenceController.shared.viewContext)
                let pick = people.first { $0.accessLevel?.accessRank == 1 && !$0.phoneList.isEmpty }
                    ?? people.first { $0.accessLevel != nil } ?? people.first
                if let pick {
                    tourPersonID = pick.objectID
                    router.peoplePath = NavigationPath()
                    router.peoplePath.append(Route.person(pick.objectID))
                }
            }
        } else if step.tab == .people {
            router.peoplePath = NavigationPath()
            tourPersonID = nil
        } else if step.tab == .forYou {
            router.forYouPath = NavigationPath()
        }
    }
}
