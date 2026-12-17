import CloudKit
import Contacts
import CoreData
import Foundation
import Observation

/// Orchestrates CloudKit mirroring status and Apple Contacts reconciliation.
@MainActor
@Observable
final class SyncCoordinator {
    static let shared = SyncCoordinator()

    enum Phase: Equatable { case idle, syncing, failed(String) }

    var phase: Phase = .idle
    var lastContactsSync: Date?
    var lastReport: AppleContactsSync.Report?
    var accountStatus: CKAccountStatus = .couldNotDetermine
    var lastCloudImport: Date?
    var lastCloudExport: Date?
    var cloudError: String?
    var contactsAccess: CNAuthorizationStatus = AppleContactsSync.authorizationStatus

    private var persistence: PersistenceController!
    private var observers: [NSObjectProtocol] = []
    private var contactsTask: Task<Void, Never>?
    private var remoteTask: Task<Void, Never>?
    private var initialImportDone: Bool {
        get { UserDefaults.standard.bool(forKey: "initialCloudImportDone") }
        set { UserDefaults.standard.set(newValue, forKey: "initialCloudImportDone") }
    }

    var iCloudAvailable: Bool { accountStatus == .available && persistence?.cloudKitEnabled == true }

    var statusLine: String {
        switch phase {
        case .syncing: return "Syncing…"
        case .failed(let m): return m
        case .idle:
            if persistence?.cloudKitEnabled == false { return "iCloud sync is off on this device" }
            switch accountStatus {
            case .available:
                if let d = [lastCloudImport, lastCloudExport, lastContactsSync].compactMap({ $0 }).max() {
                    return "Up to date · \(d.formatted(.relative(presentation: .named)))"
                }
                return "iCloud sync on"
            case .noAccount: return "Sign in to iCloud to sync across devices"
            case .restricted: return "iCloud is restricted on this device"
            case .temporarilyUnavailable: return "iCloud is temporarily unavailable"
            default: return "Checking iCloud…"
            }
        }
    }

    func start(persistence: PersistenceController) {
        guard self.persistence == nil else { return }
        self.persistence = persistence
        let nc = NotificationCenter.default

        observers.append(nc.addObserver(forName: .CNContactStoreDidChange, object: nil, queue: .main) { [weak self] _ in
            // Our own saves post this too; when the database token is still the one our save left,
            // it's just the echo and there's nothing to pull.
            guard !AppleContactsSync.shared.isOwnChange() else { return }
            MainActor.assumeIsolated { self?.scheduleContactsSync(after: 0.5) }
        })
        // What a viewContext save changes is only knowable before it lands (afterwards `changedValues()` is
        // empty), so it's read in will-save (delivered synchronously on the main queue) and acted on in did-save.
        observers.append(nc.addObserver(forName: .NSManagedObjectContextWillSave, object: persistence.viewContext, queue: nil) { [weak self] note in
            guard let ctx = note.object as? NSManagedObjectContext else { return }
            let changes = Self.contactChanges(in: ctx)
            MainActor.assumeIsolated { self?.pendingSaveChanges = changes }
        })
        observers.append(nc.addObserver(forName: .NSManagedObjectContextDidSave, object: persistence.viewContext, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let changes = self.pendingSaveChanges else { return }
                self.pendingSaveChanges = nil
                if !changes.edited.isEmpty { self.schedulePush(changes.edited) }
                if changes.deletedPerson { self.scheduleContactsSync(after: 0.5) }
            }
        })
        // Derived work follows data generations (not every save: opening a person no longer triggers it).
        observers.append(nc.addObserver(forName: DataGeneration.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleDerivedRefresh() }
        })
        historyContext = persistence.container.newBackgroundContext()
        historyContext?.name = "syncHistory"
        historyToken = persistence.container.persistentStoreCoordinator.currentPersistentHistoryToken(fromStores: nil)
        observers.append(nc.addObserver(forName: .NSPersistentStoreRemoteChange, object: persistence.container.persistentStoreCoordinator, queue: .main) { [weak self] _ in
            // Only CloudKit imports need dedupe and a contacts pass; our own background saves post this too.
            MainActor.assumeIsolated { self?.handleRemoteNotification() }
        })
        observers.append(nc.addObserver(forName: NSPersistentCloudKitContainer.eventChangedNotification, object: persistence.container, queue: .main) { [weak self] note in
            guard let event = note.userInfo?[NSPersistentCloudKitContainer.eventNotificationUserInfoKey] as? NSPersistentCloudKitContainer.Event,
                  event.endDate != nil else { return }
            let type = event.type
            let succeeded = event.succeeded
            let message = event.error?.localizedDescription
            MainActor.assumeIsolated {
                guard let self else { return }
                if type == .import {
                    if succeeded { self.lastCloudImport = .now; self.initialImportDone = true }
                } else if type == .export, succeeded {
                    self.lastCloudExport = .now
                }
                self.cloudError = succeeded ? nil : message
            }
        })
        observers.append(nc.addObserver(forName: .CKAccountChanged, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in await self?.refreshAccountStatus() }
        })

        Task {
            await refreshAccountStatus()
            let ctx = persistence.viewContext
            DataStore.seedDefaults(in: ctx)
            scheduleDerivedRefresh()
            await syncContacts(waitForCloud: true)
        }
    }

    func refreshAccountStatus() async {
        guard persistence.cloudKitEnabled else { accountStatus = .noAccount; return }
        accountStatus = (try? await persistence.ckContainer.accountStatus()) ?? .couldNotDetermine
    }

    func scheduleContactsSync(after delay: Double) {
        contactsTask?.cancel()
        contactsTask = Task {
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            await syncContacts(waitForCloud: false)
        }
    }

    @ObservationIgnored private var pendingSaveChanges: (edited: Set<UUID>, deletedPerson: Bool)?
    @ObservationIgnored private var historyContext: NSManagedObjectContext?
    @ObservationIgnored private var historyToken: NSPersistentHistoryToken?

    /// Person keys that are written to Apple Contacts (what `Person.snapshot()` reads). Changes to anything
    /// else (`lastViewedAt`, `lastInteractionAt`, `modifiedAt`, snoozes, insights, interactions…) never
    /// trigger a contacts write.
    nonisolated static let contactKeys: Set<String> = [
        "givenName", "middleName", "familyName", "nickname", "jobTitle", "department", "organization", "photoData", "thumbnailData",
        "birthdayDay", "birthdayMonth", "birthdayYear", "city", "region", "country", "metAt", "metEvent", "importedNote",
        "phoneticGivenName", "phoneticFamilyName", "phones", "emails", "addresses", "socials", "dates", "notes", "groups", "relationships",
    ]

    /// Whether these changed Person keys touch Apple Contacts fields.
    nonisolated static func isContactChange(_ keys: Set<String>) -> Bool { !keys.isDisjoint(with: contactKeys) }

    /// People whose synced fields a pending save changes, and whether a person is deleted. Call before the
    /// save lands (will-save, on the context's queue).
    nonisolated static func contactChanges(in ctx: NSManagedObjectContext) -> (edited: Set<UUID>, deletedPerson: Bool) {
        var ids = Set<UUID>()
        // Your own card is included: once it's linked to your Apple card, edits sync to it (unlinked, the push skips it).
        func add(_ p: Person?) { if let p, let id = p.id { ids.insert(id) } }
        func isChild(_ o: NSManagedObject) -> Bool {
            o is PhoneNumber || o is EmailAddress || o is PostalAddress || o is SocialProfile || o is SignificantDate || o is Note
        }
        for o in ctx.insertedObjects {
            if let p = o as? Person { add(p) } else if isChild(o) { add(o.value(forKey: "person") as? Person) }
        }
        for o in ctx.updatedObjects {
            if let p = o as? Person {
                if isContactChange(Set(p.changedValues().keys)) { add(p) }
            } else if isChild(o), !o.changedValues().isEmpty {
                add(o.value(forKey: "person") as? Person)
                if o.changedValues()["person"] != nil { add(o.committedValues(forKeys: ["person"])["person"] as? Person) }
            }
        }
        for o in ctx.deletedObjects where isChild(o) {
            add((o.value(forKey: "person") as? Person) ?? (o.committedValues(forKeys: ["person"])["person"] as? Person))
        }
        return (ids, ctx.deletedObjects.contains { $0 is Person })
    }

    /// Whether any of these transaction authors is a CloudKit import (`NSCloudKitMirroringDelegate.import`).
    nonisolated static func includesCloudKitImport(_ authors: [String?]) -> Bool {
        authors.contains { a in
            guard let a, a.hasPrefix("NSCloudKitMirroringDelegate") else { return false }
            return !a.localizedCaseInsensitiveContains("export") && !a.localizedCaseInsensitiveContains("setup")
        }
    }

    /// Reads persistent history since the last remote-change notification and calls `handleRemoteChange` only
    /// when a CloudKit import landed (the author filtering `DataChangeMonitor.scanHistory` uses). In-process
    /// background saves (stats, imports, derived jobs) post the same notification and are ignored.
    private func handleRemoteNotification() {
        guard let historyContext else { handleRemoteChange(); return }
        let token = historyToken
        historyContext.perform { [weak self] in
            let req = NSPersistentHistoryChangeRequest.fetchHistory(after: token)
            req.resultType = .transactionsOnly
            let transactions = (try? historyContext.execute(req) as? NSPersistentHistoryResult)?.result as? [NSPersistentHistoryTransaction]
            let newToken = transactions?.last?.token
            // Unreadable history: err on the side of reacting.
            let imported = transactions.map { Self.includesCloudKitImport($0.map(\.author)) } ?? true
            Task { @MainActor in
                if let newToken { self?.historyToken = newToken }
                if imported { self?.handleRemoteChange() }
            }
        }
    }

    private var pushTask: Task<Void, Never>?
    private var pendingPushIDs = Set<UUID>()
    private var retryTask: Task<Void, Never>?

    /// Bumped whenever write issues may have changed, so views showing them refresh.
    var contactsWriteIssuesVersion = 0

    /// Writes people edited in Contax to Apple Contacts almost immediately (targeted, per person).
    func schedulePush(_ ids: Set<UUID>, after delay: Double = 0.3) {
        pendingPushIDs.formUnion(ids)
        pushTask?.cancel()
        pushTask = Task {
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            let batch = pendingPushIDs
            pendingPushIDs = []
            await pushContacts(batch)
        }
    }

    func pushContacts(_ ids: Set<UUID>) async {
        contactsAccess = AppleContactsSync.authorizationStatus
        guard !ids.isEmpty, AppleContactsSync.hasAccess, persistence != nil else { return }
        guard !UserDefaults.standard.bool(forKey: "playgroundMode") else { return }
        let report = await AppleContactsSync.shared.push(ids, using: persistence, options: Preferences.shared.syncOptions)
        await handle(report)
    }

    /// Why a Contax edit to this person isn't in Apple Contacts, if it isn't.
    func contactsWriteIssue(for personID: UUID) -> String? {
        _ = contactsWriteIssuesVersion
        return AppleContactsSync.shared.writeIssue(for: personID)
    }

    /// Tries a failed Apple Contacts write again now.
    func retryContactsWrite(for personID: UUID) {
        AppleContactsSync.shared.resetRetries(for: personID)
        schedulePush([personID], after: 0)
    }

    private func handle(_ report: AppleContactsSync.Report) async {
        if !report.isEmpty || report.verifiedWrites > 0 { lastContactsSync = .now }
        contactsWriteIssuesVersion += 1
        if report.linkedMeCard, !MeCardStore.shared.toastShown {
            MeCardStore.shared.toastShown = true
            AppRouter.shared.show(toast: "Linked your own contact card")
        }
        if report.imported > 0 { await autoMergeExactDuplicates() }
        if !report.importedIDs.isEmpty { PlatformHooks.newContactsDetected(report.importedIDs) }
        scheduleWriteRetry()
    }

    /// Failed writes are retried with backoff (a few attempts, then they wait for Retry or a new edit).
    private func scheduleWriteRetry() {
        guard let next = AppleContactsSync.shared.nextRetry() else { return }
        retryTask?.cancel()
        retryTask = Task {
            let wait = max(0.1, next.date.timeIntervalSinceNow + 0.1)
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled else { return }
            schedulePush(next.ids, after: 0)
        }
    }

    /// Runs a two-way reconciliation with Apple Contacts.
    func syncContacts(waitForCloud: Bool = false) async {
        contactsAccess = AppleContactsSync.authorizationStatus
        guard AppleContactsSync.hasAccess, persistence != nil else { return }
        // Playground mode: exploring with sample people, never touch the real Contacts.
        guard !UserDefaults.standard.bool(forKey: "playgroundMode") else { return }
        if waitForCloud, persistence.cloudKitEnabled, accountStatus == .available, !initialImportDone {
            // On a new device, let CloudKit deliver existing people first so we link instead of duplicating.
            for _ in 0..<30 where !initialImportDone {
                try? await Task.sleep(for: .seconds(1))
            }
        }
        phase = .syncing
        do {
            // Every write is verified by re-reading Apple Contacts and the link stores the re-read
            // hash, so no follow-up "re-hash" pass is needed (that pass used to copy a stale Apple
            // record back over Contax and resurrect deleted values).
            let report = try await AppleContactsSync.shared.sync(using: persistence, options: Preferences.shared.syncOptions)
            lastReport = report
            lastContactsSync = .now
            phase = .idle
            await handle(report)
        } catch {
            phase = .failed("Contacts sync failed")
            log.error("Contacts sync error: \(error.localizedDescription)")
        }
        scheduleDerivedRefresh()
    }

    private func handleRemoteChange() {
        remoteTask?.cancel()
        remoteTask = Task {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            DataStore.dedupeSeededObjects(in: persistence.viewContext)
            // The import moved `DataGeneration` (DataChangeMonitor), which schedules the derived refresh.
            scheduleContactsSync(after: 1)
        }
    }

    private var derivedTask: Task<Void, Never>?

    /// Widgets, notifications and smart groups are derived from the data; refresh them lazily. Called on every
    /// `DataGeneration` change (and at launch); the heavy part runs once per generation (and day), off the main
    /// thread where it can.
    func scheduleDerivedRefresh() {
        derivedTask?.cancel()
        derivedTask = Task {
            try? await Task.sleep(for: .seconds(1.5))
            // Not started yet (e.g. unit tests, or before onboarding): nothing to refresh.
            guard !Task.isCancelled, let persistence = self.persistence else { return }
            let ctx = persistence.viewContext
            // Cheap, and not tied to Core Data changes (widget taps queue actions in the app group).
            PlatformHooks.applyPendingActions(in: ctx)
            ExpiringContacts.process(in: ctx)
            guard DataGeneration.shared.claim("derivedRefresh") else {
                // Reminders, backups and calendar signals throttle themselves.
                PlatformHooks.derivedRefresh(in: ctx)
                return
            }
            let interval = Perf.begin("Derived.refresh")
            let bg = persistence.newBackgroundContext()
            bg.name = "derivedRefresh"
            bg.transactionAuthor = "derived"
            await bg.perform { SmartGroupEngine.refreshAll(in: bg) }
            WidgetRefresher.refresh(in: ctx)
            NotificationScheduler.shared.reschedule()
            PlatformHooks.derivedRefresh(in: ctx)
            Perf.end(interval)
        }
    }

    /// People imported on a fresh device that exactly match an existing person
    /// (same name and a shared phone or email) are merged automatically.
    func autoMergeExactDuplicates() async {
        let ctx = persistence.viewContext
        let groups = DuplicateDetector.findDuplicates(in: DataStore.allPeople(in: ctx)).filter { $0.confidence >= 0.95 }
        guard !groups.isEmpty else { return }
        for g in groups {
            let sorted = g.people.sorted { ($0.createdAt ?? .now) < ($1.createdAt ?? .now) }
            for extra in sorted.dropFirst() { DataStore.merge(extra, into: sorted[0], in: ctx) }
        }
        ctx.saveIfNeeded()
    }
}
