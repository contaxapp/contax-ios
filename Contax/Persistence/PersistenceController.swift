import CloudKit
import CoreData
import os

let log = Logger(subsystem: "app.contax.ios", category: "app")

/// Core Data stack mirrored to CloudKit.
/// - private store: the user's own people, groups, notes (iCloud private database)
/// - shared store: collections other people shared with this user (iCloud shared database)
final class PersistenceController: @unchecked Sendable {
    static let shared = PersistenceController()
    static let cloudKitContainerID = "iCloud.app.contax"

    let container: NSPersistentCloudKitContainer

    /// One model instance shared by every container (app, previews, tests). Loading the model
    /// twice makes `Person(context:)` ambiguous between two entity descriptions.
    static let model: NSManagedObjectModel = {
        guard let url = Bundle(for: PersistenceController.self).url(forResource: "Contax", withExtension: "momd"),
              let model = NSManagedObjectModel(contentsOf: url) else { fatalError("Missing Contax data model") }
        return model
    }()
    private(set) var privateStore: NSPersistentStore?
    private(set) var sharedStore: NSPersistentStore?
    private(set) var cloudKitEnabled: Bool
    /// Keeps `Person.lastInteractionAt` current and moves `DataGeneration` on relevant changes.
    private(set) var changeMonitor: DataChangeMonitor?

    var viewContext: NSManagedObjectContext { container.viewContext }
    var ckContainer: CKContainer { CKContainer(identifier: Self.cloudKitContainerID) }

    init(inMemory: Bool = false) {
        let isTesting = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        let useCloud = !inMemory && !isTesting && !UserDefaults.standard.bool(forKey: "disableCloudSync")
        cloudKitEnabled = useCloud
        container = NSPersistentCloudKitContainer(name: "Contax", managedObjectModel: Self.model)

        let baseURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Contax", isDirectory: true)
        try? FileManager.default.createDirectory(at: baseURL, withIntermediateDirectories: true)

        // "In memory" uses a throwaway SQLite file: /dev/null stores don't support query generations,
        // so every save on them threw "Unsupported feature in this configuration".
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("contax-\(UUID().uuidString).sqlite")
        let privateDesc = NSPersistentStoreDescription(url: inMemory ? scratch : baseURL.appendingPathComponent("Contax.sqlite"))
        let sharedDesc = NSPersistentStoreDescription(url: inMemory ? URL(fileURLWithPath: "/dev/null/shared") : baseURL.appendingPathComponent("Contax-shared.sqlite"))
        for desc in [privateDesc, sharedDesc] {
            desc.setOption(true as NSNumber, forKey: NSPersistentHistoryTrackingKey)
            desc.setOption(true as NSNumber, forKey: NSPersistentStoreRemoteChangeNotificationPostOptionKey)
            desc.shouldMigrateStoreAutomatically = true
            desc.shouldInferMappingModelAutomatically = true
        }
        if useCloud {
            let privateOptions = NSPersistentCloudKitContainerOptions(containerIdentifier: Self.cloudKitContainerID)
            privateOptions.databaseScope = .private
            privateDesc.cloudKitContainerOptions = privateOptions
            let sharedOptions = NSPersistentCloudKitContainerOptions(containerIdentifier: Self.cloudKitContainerID)
            sharedOptions.databaseScope = .shared
            sharedDesc.cloudKitContainerOptions = sharedOptions
        }
        container.persistentStoreDescriptions = inMemory ? [privateDesc] : [privateDesc, sharedDesc]

        var loadError: Error?
        container.loadPersistentStores { desc, error in
            if let error { loadError = error; log.error("Store load failed: \(error.localizedDescription)") }
        }
        if loadError != nil && useCloud {
            // Most likely missing iCloud entitlements (e.g. unsigned simulator build). Fall back to local-only.
            log.warning("Falling back to local-only storage")
            cloudKitEnabled = false
            for store in container.persistentStoreCoordinator.persistentStores {
                try? container.persistentStoreCoordinator.remove(store)
            }
            privateDesc.cloudKitContainerOptions = nil
            sharedDesc.cloudKitContainerOptions = nil
            container.persistentStoreDescriptions = [privateDesc]
            container.loadPersistentStores { _, error in
                if let error { fatalError("Unable to open local store: \(error)") }
            }
        }

        for store in container.persistentStoreCoordinator.persistentStores {
            if store.url?.lastPathComponent == "Contax-shared.sqlite" { sharedStore = store } else { privateStore = store }
        }

        let ctx = container.viewContext
        ctx.automaticallyMergesChangesFromParent = true
        ctx.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
        ctx.transactionAuthor = "app"
        ctx.name = "viewContext"
        try? ctx.setQueryGenerationFrom(.current)
        changeMonitor = DataChangeMonitor(container: container)

        #if DEBUG
        if useCloud && ProcessInfo.processInfo.environment["CONTAX_INIT_SCHEMA"] == "1" {
            do { try container.initializeCloudKitSchema(options: []) } catch { log.error("Schema init: \(error.localizedDescription)") }
        }
        #endif
    }

    func newBackgroundContext() -> NSManagedObjectContext {
        let ctx = container.newBackgroundContext()
        ctx.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
        ctx.transactionAuthor = "background"
        return ctx
    }

    // MARK: Sharing helpers

    func isShared(_ object: NSManagedObject) -> Bool {
        if object.objectID.persistentStore == sharedStore { return true }
        return existingShare(for: object) != nil
    }

    func existingShare(for object: NSManagedObject) -> CKShare? {
        guard cloudKitEnabled else { return nil }
        return (try? container.fetchShares(matching: [object.objectID]))?[object.objectID]
    }

    func isInSharedStore(_ object: NSManagedObject) -> Bool {
        object.objectID.persistentStore == sharedStore
    }

    func canEdit(_ object: NSManagedObject) -> Bool {
        guard cloudKitEnabled else { return true }
        return container.canUpdateRecord(forManagedObjectWith: object.objectID)
    }

    func isOwner(_ object: NSManagedObject) -> Bool {
        guard isShared(object), let share = existingShare(for: object) else { return true }
        return share.currentUserParticipant == share.owner
    }

    func acceptShare(_ metadata: CKShare.Metadata) async throws {
        guard let sharedStore else { return }
        _ = try await container.acceptShareInvitations(from: [metadata], into: sharedStore)
    }

    // MARK: Preview / testing

    @MainActor
    static let preview: PersistenceController = {
        let pc = PersistenceController(inMemory: true)
        SampleData.populate(pc.viewContext)
        return pc
    }()
}

extension NSManagedObjectContext {
    func saveIfNeeded() {
        guard hasChanges else { return }
        do {
            try save()
        } catch {
            log.error("Save failed: \(error.localizedDescription)")
            rollback()
        }
    }
}
