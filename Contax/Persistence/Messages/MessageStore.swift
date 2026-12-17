import CloudKit
import CoreData
import CryptoKit
import Foundation
import Security

// Full message content ("Full content" data level on the Mac companion).
//
// It lives in its own store (`Contax-messages.sqlite`, model `ContaxMessages`, entity `MessageRecord`) that is
// never part of the contacts store, mirrored to its own CloudKit container (`iCloud.app.contax.messages`) so it
// can be synced, stopped and purged without touching your contacts. Text only: no attachments, file names or paths.
// Every message body is sealed with AES-GCM (256-bit key in the Keychain, shared with your iPhone through
// iCloud Keychain), so the SQLite file and the CloudKit records only ever hold ciphertext.

// MARK: - Encryption

enum MessageCryptoError: Error, Equatable { case noKey, keychain(OSStatus), badCiphertext }

/// Where the message key lives. The Mac creates it; the iPhone only reads the synced copy.
protocol MessageKeyProvider: AnyObject, Sendable {
    func key(createIfMissing: Bool) throws -> SymmetricKey
    func deleteKey()
}

/// AES-GCM sealing of message bodies.
struct MessageCrypto: Sendable {
    let key: SymmetricKey

    func seal(_ text: String) throws -> Data {
        guard let combined = try AES.GCM.seal(Data(text.utf8), using: key).combined else { throw MessageCryptoError.badCiphertext }
        return combined
    }

    func open(_ data: Data) throws -> String {
        let box = try AES.GCM.SealedBox(combined: data)
        let plain = try AES.GCM.open(box, using: key)
        guard let s = String(data: plain, encoding: .utf8) else { throw MessageCryptoError.badCiphertext }
        return s
    }
}

/// For tests and previews.
final class InMemoryMessageKeyProvider: MessageKeyProvider, @unchecked Sendable {
    private var stored: SymmetricKey?
    init(_ key: SymmetricKey? = nil) { stored = key }
    func key(createIfMissing: Bool) throws -> SymmetricKey {
        if let stored { return stored }
        guard createIfMissing else { throw MessageCryptoError.noKey }
        let k = SymmetricKey(size: .bits256)
        stored = k
        return k
    }
    func deleteKey() { stored = nil }
}

/// A 256-bit key in the Keychain. Stored synchronizable in a keychain group shared by Contax on iPhone and
/// Contax Companion on Mac, so iCloud Keychain (end-to-end encrypted) carries it to the iPhone. If the shared
/// group isn't available to this build, the Mac falls back to a local-only key (then the iPhone can't read).
final class KeychainMessageKeyProvider: MessageKeyProvider, @unchecked Sendable {
    static let shared = KeychainMessageKeyProvider()
    static let accessGroup = "53V77FW565.app.contax.shared"
    static let service = "app.contax.messages"
    static let account = "message-key-v1"

    private let lock = NSLock()
    private var cached: SymmetricKey?
    /// True when the key had to be stored outside the shared, synced group.
    private(set) var isLocalOnly = false

    private func baseQuery(shared: Bool) -> [String: Any] {
        var q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: Self.account,
        ]
        if shared {
            q[kSecAttrAccessGroup as String] = Self.accessGroup
            q[kSecUseDataProtectionKeychain as String] = true
        }
        return q
    }

    private func read(shared: Bool) -> (Data?, OSStatus) {
        var q = baseQuery(shared: shared)
        q[kSecAttrSynchronizable as String] = kSecAttrSynchronizableAny
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        return (out as? Data, status)
    }

    private func write(_ data: Data, shared: Bool) -> OSStatus {
        var q = baseQuery(shared: shared)
        q[kSecValueData as String] = data
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        q[kSecAttrSynchronizable as String] = shared
        q[kSecAttrLabel as String] = "Contax message key"
        return SecItemAdd(q as CFDictionary, nil)
    }

    func key(createIfMissing: Bool) throws -> SymmetricKey {
        lock.lock(); defer { lock.unlock() }
        if let cached { return cached }
        let (shared, sharedStatus) = read(shared: true)
        if let shared, shared.count == 32 { cached = SymmetricKey(data: shared); return cached! }
        #if os(macOS)
        let (local, _) = read(shared: false)
        if let local, local.count == 32 { isLocalOnly = true; cached = SymmetricKey(data: local); return cached! }
        #endif
        guard createIfMissing else {
            throw sharedStatus == errSecItemNotFound ? MessageCryptoError.noKey : MessageCryptoError.keychain(sharedStatus)
        }
        let fresh = SymmetricKey(size: .bits256)
        let data = fresh.withUnsafeBytes { Data($0) }
        var status = write(data, shared: true)
        #if os(macOS)
        if status == errSecMissingEntitlement || status == -34018 {
            status = write(data, shared: false)
            isLocalOnly = status == errSecSuccess
        }
        #endif
        guard status == errSecSuccess else { throw MessageCryptoError.keychain(status) }
        cached = fresh
        return fresh
    }

    func deleteKey() {
        lock.lock(); defer { lock.unlock() }
        for shared in [true, false] {
            var q = baseQuery(shared: shared)
            q[kSecAttrSynchronizable as String] = kSecAttrSynchronizableAny
            SecItemDelete(q as CFDictionary)
        }
        cached = nil
    }
}

// MARK: - Records

/// One message, decrypted, as the store's callers see it.
struct StoredMessage: Sendable, Equatable, Hashable {
    enum Source: String, Sendable { case imessage, whatsapp
        var title: String { self == .imessage ? "iMessage" : "WhatsApp" }
    }
    /// Deterministic across Macs: a hash of the message's own global ID.
    var externalKey: String
    /// The other person in a one-to-one chat, or the sender of an incoming group message. nil for your own group posts.
    var personID: UUID?
    /// Hashed chat identity (same for every message in a chat).
    var chatKey: String
    var date: Date
    var fromMe: Bool
    /// Hashed sender handle (never the number or email itself).
    var senderHash: String
    var text: String
    var source: Source
    var isGroup: Bool
    var editedAt: Date? = nil
}

final class MessageStore: @unchecked Sendable {
    static let cloudContainerID = "iCloud.app.contax.messages"
    static let entityName = "MessageRecord"

    /// One model instance per process (loading it twice makes entity lookups ambiguous).
    static let model: NSManagedObjectModel = {
        let m = NSManagedObjectModel()
        let e = NSEntityDescription()
        e.name = entityName
        e.managedObjectClassName = NSStringFromClass(NSManagedObject.self)
        func attr(_ name: String, _ type: NSAttributeType) -> NSAttributeDescription {
            let a = NSAttributeDescription()
            a.name = name
            a.attributeType = type
            a.isOptional = true   // CloudKit: everything optional, no unique constraints.
            return a
        }
        let body = attr("body", .binaryDataAttributeType)
        e.properties = [
            attr("externalKey", .stringAttributeType), attr("personID", .UUIDAttributeType), attr("chatKey", .stringAttributeType),
            attr("date", .dateAttributeType), attr("fromMe", .booleanAttributeType), attr("senderHash", .stringAttributeType),
            body, attr("source", .stringAttributeType), attr("isGroup", .booleanAttributeType), attr("editedAt", .dateAttributeType),
        ]
        m.entities = [e]
        return m
    }()

    static var defaultURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Contax", isDirectory: true)
            .appendingPathComponent("Contax-messages.sqlite")
    }

    let url: URL
    let cloudSync: Bool
    let container: NSPersistentCloudKitContainer
    /// nil on an iPhone whose key hasn't arrived through iCloud Keychain yet: records still sync, reads return nothing.
    var crypto: MessageCrypto?

    /// - Parameters:
    ///   - cloudSync: mirror to `iCloud.app.contax.messages` (private database).
    init(url: URL = MessageStore.defaultURL, cloudSync: Bool, crypto: MessageCrypto?) throws {
        self.url = url
        self.cloudSync = cloudSync
        self.crypto = crypto
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        container = NSPersistentCloudKitContainer(name: "ContaxMessages", managedObjectModel: Self.model)
        let desc = NSPersistentStoreDescription(url: url)
        desc.setOption(true as NSNumber, forKey: NSPersistentHistoryTrackingKey)
        desc.setOption(true as NSNumber, forKey: NSPersistentStoreRemoteChangeNotificationPostOptionKey)
        #if os(iOS)
        desc.setOption(FileProtectionType.completeUntilFirstUserAuthentication as NSObject, forKey: NSPersistentStoreFileProtectionKey)
        #endif
        if cloudSync {
            desc.cloudKitContainerOptions = NSPersistentCloudKitContainerOptions(containerIdentifier: Self.cloudContainerID)
        }
        container.persistentStoreDescriptions = [desc]
        var loadError: Error?
        container.loadPersistentStores { _, error in loadError = error }
        if let loadError { throw loadError }
        container.viewContext.automaticallyMergesChangesFromParent = true
        container.viewContext.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
    }

    private func context() -> NSManagedObjectContext {
        let ctx = container.newBackgroundContext()
        ctx.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
        return ctx
    }

    // MARK: Write

    struct UpsertResult: Equatable { var inserted = 0; var updated = 0 }

    /// Inserts new messages and updates edited ones; keys already stored with the same text are left alone.
    @discardableResult
    func upsert(_ messages: [StoredMessage]) throws -> UpsertResult {
        guard !messages.isEmpty else { return .init() }
        guard let crypto else { throw MessageCryptoError.noKey }
        let ctx = context()
        var result = UpsertResult()
        var thrown: Error?
        ctx.performAndWait {
            do {
                // Last write per key wins within a batch.
                var byKey: [String: StoredMessage] = [:]
                for m in messages { byKey[m.externalKey] = m }
                let keys = Array(byKey.keys)
                var existing: [String: NSManagedObject] = [:]
                for chunk in stride(from: 0, to: keys.count, by: 500) {
                    let req = NSFetchRequest<NSManagedObject>(entityName: Self.entityName)
                    req.predicate = NSPredicate(format: "externalKey IN %@", Array(keys[chunk..<min(chunk + 500, keys.count)]))
                    for o in try ctx.fetch(req) { if let k = o.value(forKey: "externalKey") as? String { existing[k] = o } }
                }
                for (key, m) in byKey {
                    if let o = existing[key] {
                        let current = (o.value(forKey: "body") as? Data).flatMap { try? crypto.open($0) }
                        guard current != m.text else { continue }
                        o.setValue(try crypto.seal(m.text), forKey: "body")
                        o.setValue(m.editedAt ?? .now, forKey: "editedAt")
                        result.updated += 1
                    } else {
                        let o = NSManagedObject(entity: Self.model.entitiesByName[Self.entityName]!, insertInto: ctx)
                        o.setValue(key, forKey: "externalKey")
                        o.setValue(m.personID, forKey: "personID")
                        o.setValue(m.chatKey, forKey: "chatKey")
                        o.setValue(m.date, forKey: "date")
                        o.setValue(m.fromMe, forKey: "fromMe")
                        o.setValue(m.senderHash, forKey: "senderHash")
                        o.setValue(try crypto.seal(m.text), forKey: "body")
                        o.setValue(m.source.rawValue, forKey: "source")
                        o.setValue(m.isGroup, forKey: "isGroup")
                        o.setValue(m.editedAt, forKey: "editedAt")
                        result.inserted += 1
                    }
                }
                if ctx.hasChanges { try ctx.save() }
            } catch { thrown = error; ctx.rollback() }
        }
        if let thrown { throw thrown }
        return result
    }

    /// Unsent / deleted messages (best effort).
    func remove(keys: [String]) {
        guard !keys.isEmpty else { return }
        let ctx = context()
        ctx.performAndWait {
            let req = NSFetchRequest<NSManagedObject>(entityName: Self.entityName)
            req.predicate = NSPredicate(format: "externalKey IN %@", keys)
            for o in (try? ctx.fetch(req)) ?? [] { ctx.delete(o) }
            try? ctx.save()
        }
    }

    // MARK: Read

    /// A person's messages: their one-to-one chat plus what they wrote in groups, newest first.
    func messages(personID: UUID, since: Date? = nil, limit: Int = 500) -> [StoredMessage] {
        var preds = [NSPredicate(format: "personID == %@", personID as CVarArg)]
        if let since { preds.append(NSPredicate(format: "date >= %@", since as NSDate)) }
        return fetch(NSCompoundPredicate(andPredicateWithSubpredicates: preds), limit: limit)
    }

    func allMessages(limit: Int = 0) -> [StoredMessage] { fetch(nil, limit: limit) }

    private func fetch(_ predicate: NSPredicate?, limit: Int) -> [StoredMessage] {
        guard let crypto else { return [] }
        let ctx = context()
        var out: [StoredMessage] = []
        ctx.performAndWait {
            let req = NSFetchRequest<NSManagedObject>(entityName: Self.entityName)
            req.predicate = predicate
            req.sortDescriptors = [NSSortDescriptor(key: "date", ascending: false)]
            if limit > 0 { req.fetchLimit = limit }
            for o in (try? ctx.fetch(req)) ?? [] {
                guard let body = o.value(forKey: "body") as? Data, let text = try? crypto.open(body) else { continue }
                out.append(StoredMessage(
                    externalKey: o.value(forKey: "externalKey") as? String ?? "",
                    personID: o.value(forKey: "personID") as? UUID,
                    chatKey: o.value(forKey: "chatKey") as? String ?? "",
                    date: o.value(forKey: "date") as? Date ?? .distantPast,
                    fromMe: o.value(forKey: "fromMe") as? Bool ?? false,
                    senderHash: o.value(forKey: "senderHash") as? String ?? "",
                    text: text,
                    source: StoredMessage.Source(rawValue: o.value(forKey: "source") as? String ?? "") ?? .imessage,
                    isGroup: o.value(forKey: "isGroup") as? Bool ?? false,
                    editedAt: o.value(forKey: "editedAt") as? Date))
            }
        }
        return out
    }

    func count(personID: UUID? = nil) -> Int {
        let ctx = context()
        var n = 0
        ctx.performAndWait {
            let req = NSFetchRequest<NSManagedObject>(entityName: Self.entityName)
            if let personID { req.predicate = NSPredicate(format: "personID == %@", personID as CVarArg) }
            n = (try? ctx.count(for: req)) ?? 0
        }
        return n
    }

    /// People with at least one stored message.
    func personIDs() -> Set<UUID> {
        let ctx = context()
        var out = Set<UUID>()
        ctx.performAndWait {
            let req = NSFetchRequest<NSDictionary>(entityName: Self.entityName)
            req.resultType = .dictionaryResultType
            req.propertiesToFetch = ["personID"]
            req.returnsDistinctResults = true
            for d in (try? ctx.fetch(req)) ?? [] { if let id = d["personID"] as? UUID { out.insert(id) } }
        }
        return out
    }

    // MARK: Delete

    /// Deletes every stored message. With sync on, the deletions are exported so the iCloud copy goes too;
    /// without it the local files are removed as well.
    func deleteAll() -> Int {
        let ctx = context()
        var n = 0
        ctx.performAndWait {
            while true {
                let req = NSFetchRequest<NSManagedObject>(entityName: Self.entityName)
                req.fetchLimit = 1000
                req.includesPropertyValues = false
                guard let batch = try? ctx.fetch(req), !batch.isEmpty else { break }
                batch.forEach(ctx.delete)
                n += batch.count
                do { try ctx.save() } catch { ctx.rollback(); break }
                ctx.reset()
            }
        }
        return n
    }

    /// Removes the iCloud copy (its own container, so contacts are never affected).
    func purgeCloudCopy() async {
        guard cloudSync, let store = container.persistentStoreCoordinator.persistentStores.first else { return }
        let zone = CKRecordZone.ID(zoneName: "com.apple.coredata.cloudkit.zone", ownerName: CKCurrentUserDefaultName)
        _ = try? await container.purgeObjectsAndRecordsInZone(with: zone, in: store)
    }

    /// Closes and deletes the SQLite files.
    func destroy() {
        let psc = container.persistentStoreCoordinator
        for s in psc.persistentStores { try? psc.remove(s) }
        Self.destroyFiles(at: url)
    }

    static func destroyFiles(at url: URL) {
        let fm = FileManager.default
        for suffix in ["", "-wal", "-shm"] { try? fm.removeItem(atPath: url.path + suffix) }
    }

    /// Bytes on disk (SQLite + WAL).
    var fileSize: Int64 {
        ["", "-wal"].reduce(0) { sum, s in
            sum + ((try? FileManager.default.attributesOfItem(atPath: url.path + s)[.size] as? NSNumber)?.int64Value ?? 0)
        }
    }

    /// Roughly what `count` messages averaging `averageTextBytes` take in iCloud (ciphertext + record overhead).
    static func estimatedCloudBytes(count: Int, totalTextBytes: Int64) -> Int64 {
        Int64(count) * 420 + totalTextBytes + Int64(count) * 28
    }
}
