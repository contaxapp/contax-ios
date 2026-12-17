import CoreData
import Foundation

enum CompanionSinkError: LocalizedError {
    /// The Mac's copy of the Contax store has no people yet (first iCloud sync still running).
    case waitingForPeople

    var errorDescription: String? {
        switch self {
        case .waitingForPeople: "Waiting for your people to arrive from iCloud"
        }
    }
}

/// Writes touchpoints into the Contax Core Data store, which NSPersistentCloudKitContainer mirrors to the
/// user's private iCloud database, so they reach the iPhone. Matching, keys and de-duplication are the
/// app's own (`PersonResolver`, `InteractionImporter`).
struct CloudKitSink: CompanionSink {
    var persistence: PersistenceController = .shared
    var syncsToICloud: Bool { persistence.cloudKitEnabled }

    func store(_ touchpoints: [CompanionTouchpoint], from source: CompanionSource) async throws -> SinkResult {
        let ctx = persistence.newBackgroundContext()
        let outcome: (InteractionImporter.Result, Int)? = await ctx.perform {
            let people = DataStore.fetchPeople(in: ctx, predicate: NSPredicate(format: "isArchived == NO"))
            guard !people.isEmpty else { return nil }
            let mapped = MacTouchpointMapper.map(touchpoints, resolver: PersonResolver(people: people))
            let r = mapped.touchpoints.isEmpty ? InteractionImporter.Result() : InteractionImporter.ingest(mapped.touchpoints, in: ctx)
            return (r, mapped.unmatched)
        }
        guard let (result, unmatched) = outcome else { throw CompanionSinkError.waitingForPeople }
        await MainActor.run {
            ConnectorStateStore.shared.update(MacTouchpointMapper.connectorSource(source)) {
                $0.enabled = true
                $0.importedCount += result.total
                $0.lastSync = .now
            }
        }
        return SinkResult(stored: result.total, unmatched: unmatched)
    }

    func deleteAll(from source: CompanionSource) async -> Int {
        await MainActor.run {
            InteractionImporter.deleteImported(from: MacTouchpointMapper.connectorSource(source), in: persistence.viewContext)
        }
    }

    func matchedPeople(from source: CompanionSource) async -> Int? {
        let ctx = persistence.newBackgroundContext()
        let raw = MacTouchpointMapper.connectorSource(source).rawValue
        return await ctx.perform {
            let req = NSFetchRequest<NSDictionary>(entityName: "Interaction")
            req.predicate = NSPredicate(format: "source == %@ AND person != nil", raw)
            req.resultType = .dictionaryResultType
            req.propertiesToFetch = ["person"]
            req.returnsDistinctResults = true
            return (try? ctx.fetch(req))?.count ?? 0
        }
    }

    func importedCount(from source: CompanionSource) async -> Int? {
        let ctx = persistence.newBackgroundContext()
        let raw = MacTouchpointMapper.connectorSource(source).rawValue
        return await ctx.perform {
            let req = NSFetchRequest<Interaction>(entityName: "Interaction")
            req.predicate = NSPredicate(format: "source == %@", raw)
            return (try? ctx.count(for: req)) ?? 0
        }
    }

    /// Changes when people are added or gain a phone/email, so earlier unmatched history can be re-read.
    func peopleFingerprint() async -> String? {
        let ctx = persistence.newBackgroundContext()
        return await ctx.perform {
            let lines = DataStore.fetchPeople(in: ctx, predicate: NSPredicate(format: "isArchived == NO")).map { p in
                ([p.uuid.uuidString] + p.emailList.compactMap(\.value).sorted() + p.phoneList.compactMap(\.value).sorted())
                    .joined(separator: "|")
            }
            return CompanionIDs.token(lines.sorted().joined(separator: "\n"))
        }
    }

    func didFinishScan() { Self.markSynced() }

    /// Tells iPhones (via the shared iCloud key-value store) that a Mac scanned successfully.
    static func markSynced(now: Date = .now) {
        let kvs = NSUbiquitousKeyValueStore.default
        kvs.set(now, forKey: "macCompanion.lastSync")
        kvs.synchronize()
    }
}
