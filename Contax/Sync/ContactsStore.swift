import Contacts
import Foundation

/// The parts of `CNContactStore` the sync engine uses, behind a protocol so tests can fake
/// unified contacts, linked cards in other accounts, read-only containers and failing saves.
protocol ContactsStore: AnyObject {
    var hasAccess: Bool { get }
    /// Every unified contact (linked cards merged the way the Contacts app shows them).
    func enumerateUnifiedContacts(keys: [CNKeyDescriptor], _ body: (CNContact) -> Void) throws
    /// One unified contact, or nil when it no longer exists.
    func unifiedContact(withIdentifier identifier: String, keys: [CNKeyDescriptor]) throws -> CNContact?
    /// Underlying (non-unified) cards matching a query, from every account.
    func cards(matching query: ContactCardQuery, keys: [CNKeyDescriptor]) throws -> [CNContact]
    /// The account (container) a card is stored in.
    func container(forContactWithIdentifier identifier: String) -> ContactContainerInfo?
    /// Runs the operations as one save request.
    func execute(_ operations: [ContactSaveOperation]) throws
    /// Changes whenever the Contacts database changes; used to recognise our own saves.
    var currentHistoryToken: Data? { get }
}

enum ContactCardQuery: Equatable {
    case phone(String)
    case email(String)
    case name(String)
    case identifiers([String])
}

enum ContactSaveOperation {
    case add(CNMutableContact, containerIdentifier: String?)
    case update(CNMutableContact)
    case delete(CNMutableContact)
}

struct ContactContainerInfo: Equatable {
    var identifier: String
    var name: String
    var type: CNContainerType

    /// Local, Exchange and CardDAV (iCloud, Google…) accounts generally accept edits; anything
    /// else (unassigned / directory-style sources) is treated as read-only and never touched.
    var isWritable: Bool { type == .local || type == .exchange || type == .cardDAV }

    /// "your Google account", "your Exchange account “Work”", "your “iCloud” account".
    var friendlyDescription: String {
        let lower = name.lowercased()
        if lower.contains("gmail") || lower.contains("google") { return "your Google account" }
        // iOS names the iCloud CardDAV container "Card".
        if type == .cardDAV && (lower == "card" || lower.contains("icloud")) { return "your iCloud contacts" }
        switch type {
        case .exchange: return name.isEmpty ? "your Exchange account" : "your Exchange account “\(name)”"
        case .local: return "this iPhone's local contacts"
        default: return name.isEmpty ? "another account" : "your “\(name)” account"
        }
    }
}

/// The real Contacts database.
final class SystemContactsStore: ContactsStore, @unchecked Sendable {
    let store = CNContactStore()

    var hasAccess: Bool { AppleContactsSync.hasAccess }

    func enumerateUnifiedContacts(keys: [CNKeyDescriptor], _ body: (CNContact) -> Void) throws {
        let request = CNContactFetchRequest(keysToFetch: keys)
        request.unifyResults = true
        // No sort: the Contacts database returns records in storage (insertion) order, which is the
        // only signal iOS gives about when pre-existing contacts were added.
        request.sortOrder = .none
        try store.enumerateContacts(with: request) { c, _ in body(c) }
    }

    func unifiedContact(withIdentifier identifier: String, keys: [CNKeyDescriptor]) throws -> CNContact? {
        do {
            return try store.unifiedContact(withIdentifier: identifier, keysToFetch: keys)
        } catch let error as CNError where error.code == .recordDoesNotExist {
            return nil
        }
    }

    func cards(matching query: ContactCardQuery, keys: [CNKeyDescriptor]) throws -> [CNContact] {
        let request = CNContactFetchRequest(keysToFetch: keys)
        request.unifyResults = false
        switch query {
        case .phone(let p): request.predicate = CNContact.predicateForContacts(matching: CNPhoneNumber(stringValue: p))
        case .email(let e): request.predicate = CNContact.predicateForContacts(matchingEmailAddress: e)
        case .name(let n): request.predicate = CNContact.predicateForContacts(matchingName: n)
        case .identifiers(let ids): request.predicate = CNContact.predicateForContacts(withIdentifiers: ids)
        }
        var out: [CNContact] = []
        try store.enumerateContacts(with: request) { c, _ in out.append(c) }
        return out
    }

    func container(forContactWithIdentifier identifier: String) -> ContactContainerInfo? {
        guard let c = try? store.containers(matching: CNContainer.predicateForContainerOfContact(withIdentifier: identifier)).first else { return nil }
        return ContactContainerInfo(identifier: c.identifier, name: c.name, type: c.type)
    }

    func execute(_ operations: [ContactSaveOperation]) throws {
        guard !operations.isEmpty else { return }
        let request = CNSaveRequest()
        request.transactionAuthor = AppleContactsSync.transactionAuthor
        for op in operations {
            switch op {
            case .add(let m, let container): request.add(m, toContainerWithIdentifier: container)
            case .update(let m): request.update(m)
            case .delete(let m): request.delete(m)
            }
        }
        try store.execute(request)
    }

    var currentHistoryToken: Data? { store.currentHistoryToken }
}
