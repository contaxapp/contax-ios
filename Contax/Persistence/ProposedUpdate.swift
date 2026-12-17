import CoreData
import Foundation

enum ProposedUpdateStatus: Int16 {
    case pending = 0, accepted = 1, dismissed = 2
}

/// A suggested change to a person (new job, new number, moved city…) waiting for the user's review.
/// Contax never changes a contact on its own: every source (the person themselves, your notes,
/// calendar, scanned cards, web profiles) lands here first.
@objc(ProposedUpdate)
public final class ProposedUpdate: NSManagedObject, Identifiable {
    @NSManaged public var id: UUID?
    @NSManaged public var field: String?
    @NSManaged public var label: String?
    // Not `newValue`: Objective-C treats `new…` getters as returning +1 retained objects, which
    // over-releases Core Data's dynamic accessor result and crashes.
    @NSManaged public var previousValue: String?
    @NSManaged public var suggestedValue: String?
    @NSManaged public var source: String?
    @NSManaged public var sourceDetail: String?
    @NSManaged public var statusRaw: Int16
    @NSManaged public var createdAt: Date?
    @NSManaged public var person: Person?

    @nonobjc public class func fetchRequest() -> NSFetchRequest<ProposedUpdate> {
        NSFetchRequest<ProposedUpdate>(entityName: "ProposedUpdate")
    }

    public override func awakeFromInsert() {
        super.awakeFromInsert()
        if id == nil { id = UUID() }
        if createdAt == nil { createdAt = .now }
    }

    var status: ProposedUpdateStatus {
        get { ProposedUpdateStatus(rawValue: statusRaw) ?? .pending }
        set { statusRaw = newValue.rawValue }
    }

    var updateField: UpdateField { UpdateField(rawValue: field ?? "") ?? .lifeEvent }
    var updateSource: UpdateSource { UpdateSource(rawValue: source ?? "") ?? .notes }
}

extension Person {
    var pendingUpdates: [ProposedUpdate] {
        ((proposedUpdates as? Set<ProposedUpdate>) ?? [])
            .filter { $0.status == .pending }
            .sorted { ($0.createdAt ?? .distantPast) > ($1.createdAt ?? .distantPast) }
    }
}
