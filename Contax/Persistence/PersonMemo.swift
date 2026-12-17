import CoreData
import Foundation
import ObjectiveC

/// Per-context memo for the sorted relationship lists on `Person` (`interactionList`, `allFacts`,
/// `relationshipList`, `groupList`, …).
///
/// Those accessors used to sort a relationship set on every call. List rows, For You, Orbit, the widget
/// refresher and the reconnect engine call them several times per person per render: with ~2,300 people and
/// ~9,300 interactions that was tens of thousands of sorts per frame.
///
/// Correctness rules:
/// - Never used while the context has unsaved changes (`hasChanges`): code that inserts an interaction and
///   immediately reads `lastTouch` sees exactly what it saw before (a fresh sort).
/// - Entries are dropped on `NSManagedObjectContextObjectsDidChange` for every person touched directly or
///   through a child object (interaction, fact, relationship…). That covers saves, merges from other
///   contexts and CloudKit imports (merged into the view context as refreshed/updated objects).
/// - Any change we can't attribute to one person (a deleted child whose person is already gone, a group
///   change, `reset()`, `refreshAllObjects()`) clears the whole memo for that context.
/// - The memo lives on the context, so it never crosses queues.
final class PersonMemo {
    private var entries: [NSManagedObjectID: [String: Any]] = [:]
    private var token: NSObjectProtocol?

    fileprivate init(context: NSManagedObjectContext) {
        token = NotificationCenter.default.addObserver(forName: .NSManagedObjectContextObjectsDidChange, object: context, queue: nil) { [weak self] note in
            self?.invalidate(with: note)
        }
    }

    deinit { if let token { NotificationCenter.default.removeObserver(token) } }

    func value<T>(_ key: String, for person: Person, compute: () -> T) -> T {
        let id = person.objectID
        if let cached = entries[id]?[key] as? T { return cached }
        let v = compute()
        entries[id, default: [:]][key] = v
        return v
    }

    func removeAll() { entries.removeAll() }
    func remove(_ id: NSManagedObjectID) { entries[id] = nil }
    var count: Int { entries.count }

    private func invalidate(with note: Notification) {
        guard !entries.isEmpty, let info = note.userInfo else { return }
        if info[NSInvalidatedAllObjectsKey] != nil { entries.removeAll(); return }
        let keys = [NSInsertedObjectsKey, NSUpdatedObjectsKey, NSDeletedObjectsKey, NSRefreshedObjectsKey, NSInvalidatedObjectsKey]
        for key in keys {
            guard let objects = info[key] as? Set<NSManagedObject> else { continue }
            for o in objects {
                if let p = o as? Person { entries[p.objectID] = nil; continue }
                if o is ContactGroup { entries.removeAll(); return }
                guard Self.isPersonChild(o) else { continue }
                if let owner = Self.owner(of: o) {
                    entries[owner.objectID] = nil
                } else {
                    // A child whose person we can't see (deleted, faulted by a merge): don't guess.
                    entries.removeAll(); return
                }
            }
        }
    }

    private static func isPersonChild(_ o: NSManagedObject) -> Bool {
        o.entity.relationshipsByName["person"]?.destinationEntity?.name == "Person"
    }

    private static func owner(of o: NSManagedObject) -> Person? {
        // Faulted children: reading `person` would fire the fault; fall back to "can't tell".
        guard !o.isFault else { return nil }
        return o.value(forKey: "person") as? Person
    }
}

private var personMemoKey: UInt8 = 0

extension NSManagedObjectContext {
    /// The memo for this context, created on first use. Only touch it on the context's queue.
    var personMemo: PersonMemo {
        if let m = objc_getAssociatedObject(self, &personMemoKey) as? PersonMemo { return m }
        let m = PersonMemo(context: self)
        objc_setAssociatedObject(self, &personMemoKey, m, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return m
    }
}

extension Person {
    /// Returns a memoized value when it's safe (saved context), otherwise computes it fresh.
    func memoized<T>(_ key: String, _ compute: () -> T) -> T {
        guard let ctx = managedObjectContext, !ctx.hasChanges, !objectID.isTemporaryID else { return compute() }
        return ctx.personMemo.value(key, for: self, compute: compute)
    }
}
