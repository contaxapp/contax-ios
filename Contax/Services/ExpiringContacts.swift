import CoreData
import Foundation

/// Roadmap: "Expiring contacts". Temporary people (a contractor, an Airbnb host) get an expiry
/// date; once it passes they're archived — hidden from lists but kept, restorable from Settings.
enum ExpiringContacts {
    @MainActor
    static func process(in ctx: NSManagedObjectContext) {
        let req = Person.fetchRequest()
        req.predicate = NSPredicate(format: "isArchived == NO AND expiresAt != nil AND expiresAt < %@", Date.now as NSDate)
        let expired = (try? ctx.fetch(req)) ?? []
        guard !expired.isEmpty else { return }
        for p in expired {
            p.isArchived = true
            DataStore.recordRevision(for: p, summary: "Archived (expired)")
        }
        ctx.saveIfNeeded()
    }

    static func expiringSoon(_ people: [Person], within days: Int = 7) -> [Person] {
        let limit = Calendar.current.date(byAdding: .day, value: days, to: .now)!
        return people.filter { ($0.expiresAt ?? .distantFuture) <= limit && !$0.isArchived }
    }
}
