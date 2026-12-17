import CoreData
import CoreSpotlight
import UniformTypeIdentifiers

/// Indexes people in Spotlight so they're findable from system search (on-device only).
enum SpotlightIndexer {
    static let viewPersonActivity = "app.contax.ios.viewPerson"
    static let domain = "app.contax.ios.people"

    /// Rebuilds the Spotlight index for everyone. Runs on a background context and is skipped when no data
    /// changed since the last run (it ran in full, on the main thread, every time the app went to the
    /// background: ~2,300 items with thumbnails and App Entity associations).
    @MainActor
    static func reindex(in ctx: NSManagedObjectContext, force: Bool = false) {
        guard force || DataGeneration.shared.claim("spotlight", perDay: false) else { return }
        guard let coordinator = ctx.persistentStoreCoordinator else { return }
        let bg = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        bg.persistentStoreCoordinator = coordinator
        bg.name = "spotlightIndexer"
        // Lets the work finish if the app is suspending right after backgrounding.
        let activity = ProcessInfo.processInfo.beginActivity(options: [.background], reason: "Spotlight reindex")
        bg.perform {
            let interval = Perf.begin("Spotlight.reindex")
            let items = makeItems(in: bg)
            let index = CSSearchableIndex.default()
            index.deleteSearchableItems(withDomainIdentifiers: [domain]) { _ in
                index.indexSearchableItems(items) { _ in
                    Perf.end(interval, "\(items.count) items")
                    ProcessInfo.processInfo.endActivity(activity)
                }
            }
        }
    }

    /// Call on `ctx`'s queue.
    static func makeItems(in ctx: NSManagedObjectContext) -> [CSSearchableItem] {
        let req = Person.fetchRequest()
        req.predicate = DataStore.activePeoplePredicate
        req.relationshipKeyPathsForPrefetching = ["phones", "emails", "groups"]
        return ((try? ctx.fetch(req)) ?? []).map { p in
            let attrs = CSSearchableItemAttributeSet(contentType: .contact)
            attrs.displayName = p.displayName
            attrs.title = p.displayName
            attrs.contentDescription = [p.subtitle, p.locationLine].filter { !$0.isEmpty }.joined(separator: " · ")
            let phones = p.phoneList.compactMap(\.value)
            let emails = p.emailList.compactMap(\.value)
            attrs.phoneNumbers = phones
            attrs.emailAddresses = emails
            attrs.thumbnailData = p.thumbnailData
            let groups = p.groupList.map(\.displayName)
            attrs.keywords = groups + [p.organization ?? "", p.metEvent ?? ""].filter { !$0.isEmpty }
            attrs.supportsPhoneCall = !phones.isEmpty ? 1 : 0
            let item = CSSearchableItem(uniqueIdentifier: p.uuid.uuidString, domainIdentifier: domain, attributeSet: attrs)
            // Ties the Spotlight item to the App Intents entity (semantic index, Siri, Shortcuts).
            #if os(iOS)
            var entity = PersonEntity(id: p.uuid, name: p.displayName, subtitle: p.subtitle, thumbnail: p.thumbnailData,
                                      phone: phones.first, email: emails.first)
            entity.keywords = groups + [p.organization ?? "", p.jobTitle ?? "", p.city ?? "", p.metEvent ?? ""].filter { !$0.isEmpty }
            item.associateAppEntity(entity, priority: p.isFavorite ? 2 : 1)
            #endif
            return item
        }
    }
}
