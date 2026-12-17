import Contacts
import CoreData
import CryptoKit
import Foundation

/// Two-way reconciliation between Contax (CloudKit-synced) and the device's Apple Contacts.
///
/// For each linked person the link (ContactLinkStore) keeps the hashes of both sides and the
/// snapshot they last agreed on. A pass compares the current records with that:
///   - nothing changed            → skip (cheap hash check)
///   - otherwise                  → field-level three-way merge (SyncMerge): fields only Apple
///                                  changed flow into Contax, fields Contax changed go out.
/// Every write to Apple Contacts is verified by re-reading the unified contact. Values that
/// linger because they live on a linked card (iCloud + Google + Exchange…) are removed from those
/// cards when they belong to the same person and their account is writable. A write that still
/// doesn't stick is kept pending (Contax keeps winning), retried with backoff, and then surfaced
/// via `writeIssue(for:)`. Apple Contacts never overwrites a field with a pending Contax edit.
///
/// Passes are serialised. A request that arrives while a pass runs is queued (never dropped) and
/// runs right after. Contax edits use a targeted per-person pass (`push`); launch, Apple-side
/// changes and CloudKit changes use the full reconciliation (`sync`).
final class AppleContactsSync: @unchecked Sendable {
    static let shared = AppleContactsSync()

    /// Marks our saves in the Contacts database.
    static let transactionAuthor = "app.contax.ios"
    /// Automatic attempts before a failed write waits for the user (Retry) or a new edit.
    static let maxAttempts = 3
    static let retryDelays: [TimeInterval] = [2, 10, 30]

    struct Options {
        var writeBack: Bool
        var includeNotes: Bool
        var propagateDeletes: Bool
    }

    struct Report: CustomStringConvertible {
        var imported = 0
        var updatedFromContacts = 0
        var exported = 0
        var updatedInContacts = 0
        var linked = 0
        var deletedInContacts = 0
        var unlinked = 0
        /// Writes that were re-read and matched what Contax intended.
        var verifiedWrites = 0
        /// Writes that didn't stick (kept pending for retry).
        var failedWrites = 0
        /// People that newly appeared in Apple Contacts after the baseline (NameDrop, AirDrop, Contacts app…).
        var importedIDs: [UUID] = []
        /// Your own Apple card was linked to your Contax card in this pass.
        var linkedMeCard = false
        var description: String {
            "imported \(imported), updated \(updatedFromContacts) from Contacts, exported \(exported), pushed \(updatedInContacts), linked \(linked), deleted \(deletedInContacts), failed \(failedWrites)"
        }
        var isEmpty: Bool { imported + updatedFromContacts + exported + updatedInContacts + linked + deletedInContacts + failedWrites == 0 }

        mutating func merge(_ o: Report) {
            imported += o.imported; updatedFromContacts += o.updatedFromContacts; exported += o.exported
            updatedInContacts += o.updatedInContacts; linked += o.linked; deletedInContacts += o.deletedInContacts
            unlinked += o.unlinked; verifiedWrites += o.verifiedWrites; failedWrites += o.failedWrites
            importedIDs += o.importedIDs
            linkedMeCard = linkedMeCard || o.linkedMeCard
        }
    }

    let contacts: ContactsStore
    private let links: ContactLinkStore
    private let defaults: UserDefaults
    /// Your own card's link (MeCardLink.swift).
    let meCard: MeCardStore

    private let lock = NSLock()
    private var running = false
    private var needsFull = false
    private var queued = Set<UUID>()
    private var ownSaveToken: Data?
    private var ownSaveAt: Date?

    /// Called after every pass (tests use it to land an edit while a sync is running).
    var passDidFinish: (() -> Void)?
    var now: () -> Date = Date.init

    init(contacts: ContactsStore = SystemContactsStore(), links: ContactLinkStore = .shared, defaults: UserDefaults = .standard,
         meCard: MeCardStore? = nil) {
        self.contacts = contacts
        self.links = links
        self.defaults = defaults
        self.meCard = meCard ?? (defaults === UserDefaults.standard ? .shared : MeCardStore(defaults: defaults, cloud: nil))
    }

    static var authorizationStatus: CNAuthorizationStatus { CNContactStore.authorizationStatus(for: .contacts) }

    static var hasAccess: Bool {
        switch authorizationStatus {
        case .authorized: return true
        #if os(iOS)
        case .limited: return true
        #endif
        default: return false
        }
    }

    func requestAccess() async -> Bool {
        (try? await CNContactStore().requestAccess(for: .contacts)) ?? false
    }

    // MARK: Entry points

    /// Full two-way reconciliation of every contact.
    func sync(using persistence: PersistenceController, options: Options) async throws -> Report {
        try await run(full: true, ids: [], persistence, options)
    }

    /// Targeted write-back for people just edited in Contax: fetches only their linked contacts.
    @discardableResult
    func push(_ personIDs: Set<UUID>, using persistence: PersistenceController, options: Options) async -> Report {
        guard !personIDs.isEmpty else { return Report() }
        do { return try await run(full: false, ids: personIDs, persistence, options) } catch {
            log.error("Contacts push failed: \(error.localizedDescription)")
            return Report()
        }
    }

    /// Queues people for the running pass. Returns false when nothing is running.
    @discardableResult
    func enqueue(_ personIDs: Set<UUID>) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard running else { return false }
        queued.formUnion(personIDs)
        return true
    }

    var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return running }

    /// The reason a Contax edit couldn't be written to Apple Contacts, if any.
    func writeIssue(for personID: UUID) -> String? {
        guard let l = links.link(for: personID), l.pendingContax else { return nil }
        return l.lastError
    }

    /// Clears the backoff for a failed write and tries again now.
    @discardableResult
    func retryWrite(for personID: UUID, using persistence: PersistenceController, options: Options) async -> Report {
        resetRetries(for: personID)
        return await push([personID], using: persistence, options: options)
    }

    func resetRetries(for personID: UUID) {
        links.update(personID) { $0.failedAttempts = 0; $0.nextRetryAt = nil }
        links.persist()
    }

    /// The earliest automatic retry still due, and who it is for.
    func nextRetry() -> (date: Date, ids: Set<UUID>)? {
        let due = links.all.filter { $0.value.pendingContax && $0.value.failedAttempts < Self.maxAttempts && $0.value.nextRetryAt != nil }
        guard let earliest = due.compactMap({ $0.value.nextRetryAt }).min() else { return nil }
        return (earliest, Set(due.keys))
    }

    /// True when the Contacts database hasn't changed since our own last save, i.e. a
    /// CNContactStoreDidChange notification is just the echo of our write.
    func isOwnChange() -> Bool {
        let current = contacts.currentHistoryToken
        lock.lock(); defer { lock.unlock() }
        if let mine = ownSaveToken, let current { return mine == current }
        if let at = ownSaveAt { return now().timeIntervalSince(at) < 1 }
        return false
    }

    private func noteOwnSave() {
        let token = contacts.currentHistoryToken
        lock.lock()
        ownSaveToken = token
        ownSaveAt = now()
        lock.unlock()
    }

    private func requestFullRerun() {
        lock.lock(); needsFull = true; lock.unlock()
    }

    /// Serialises passes. Requests that arrive while one runs are folded into the loop.
    private func run(full: Bool, ids: Set<UUID>, _ persistence: PersistenceController, _ options: Options) async throws -> Report {
        guard contacts.hasAccess, !ContaxSafety.blockExternalWrites else { return Report() }
        lock.lock()
        if full { needsFull = true }
        queued.formUnion(ids)
        if running { lock.unlock(); return Report() }
        running = true
        lock.unlock()

        var total = Report()
        var firstError: Error?
        while true {
            lock.lock()
            let doFull = needsFull
            let batch = queued
            needsFull = false
            queued = []
            if !doFull && batch.isEmpty { running = false; lock.unlock(); break }
            lock.unlock()
            guard !ContaxSafety.blockExternalWrites else { continue }
            do {
                // A full pass also covers everyone queued for a targeted one.
                let r = doFull ? try await fullPass(persistence, options) : await targetedPass(batch, persistence, options)
                total.merge(r)
            } catch {
                if firstError == nil { firstError = error }
                log.error("Contacts sync pass failed: \(error.localizedDescription)")
            }
            passDidFinish?()
        }
        if let firstError { throw firstError }
        if !total.isEmpty { log.info("Contacts sync: \(total.description)") }
        return total
    }

    // MARK: Passes

    private func fullPass(_ persistence: PersistenceController, _ options: Options) async throws -> Report {
        let keys = CNKeys.keys(includeNotes: options.includeNotes)
        var cnContacts: [String: CNContact] = [:]
        var storageOrder: [String: Int] = [:]
        try contacts.enumerateUnifiedContacts(keys: keys) { c in
            if c.contactType == .person || !c.organizationName.isEmpty {
                cnContacts[c.identifier] = c
                storageOrder[c.identifier] = storageOrder.count
            }
        }
        // Cards an older Contax wrote for NameDrop (MyCardSync) are never imported and left untouched.
        // Your real Apple card, once linked, is reconciled with your Contax card through its link instead.
        for mine in meCard.legacyCNIdentifiers {
            cnContacts.removeValue(forKey: mine)
            storageOrder.removeValue(forKey: mine)
        }
        // The first completed sync on this device is the baseline: anything already in Apple Contacts
        // then predates Contax (estimated); anything that appears later was added since (detected).
        let baseline = self.baseline
        let isBaselineImport = baseline == nil
        let baselineDate = baseline ?? now()
        let totalCount = storageOrder.count

        let ctx = persistence.newBackgroundContext()
        return await ctx.perform { () -> Report in
            var report = Report()
            var writes: [PendingWrite] = []
            var people: [Person] = []
            var peopleByID: [UUID: Person] = [:]
            var sharedIDs = Set<UUID>()
            var me: Person?
            for p in DataStore.fetchPeople(in: ctx) {
                if let shared = persistence.sharedStore, p.objectID.persistentStore == shared {
                    if let id = p.id { sharedIDs.insert(id) }
                    continue
                }
                if p.isMe {
                    if me == nil { me = p }
                    continue
                }
                people.append(p)
                if let id = p.id { peopleByID[id] = p }
            }
            var linkedCN = Set<String>()

            // 0. Your own card: find (or keep) the Apple card that is you and link it to your Contax card.
            var askCN: String?
            if let me {
                peopleByID[me.uuid] = me
                askCN = self.linkMeCard(me, cnContacts: cnContacts, people: &people, peopleByID: &peopleByID, sharedIDs: sharedIDs,
                                        linkedCN: &linkedCN, ctx: ctx, options: options, writes: &writes, report: &report)
            }
            let identity = me.map { self.meCard.identity(me: $0, in: ctx) }

            // 1. Existing links.
            for (personID, link) in self.links.all where !sharedIDs.contains(personID) {
                guard let person = peopleByID[personID] else {
                    // Person deleted in Contax (possibly on another device). Your own Apple card is never deleted:
                    // a person merged into your card on another device leaves it behind.
                    let isMine = link.cnIdentifier == self.meCard.linkedCNIdentifier || self.meCard.mergedPeople.contains(personID)
                        || (identity != nil && cnContacts[link.cnIdentifier].map {
                            MeCardDetector.score(.init(cnIdentifier: link.cnIdentifier, snapshot: PersonSnapshot(cn: $0, includeNotes: false)), identity!).isStrong
                        } == true)
                    if !isMine, options.writeBack && options.propagateDeletes, let cn = cnContacts[link.cnIdentifier] {
                        if self.deleteVerified(cn) { report.deletedInContacts += 1 }
                        cnContacts.removeValue(forKey: link.cnIdentifier)
                    }
                    self.links.remove(personID)
                    continue
                }
                guard let cn = cnContacts[link.cnIdentifier] else {
                    // Deleted in Apple Contacts. Keep the Contax person (it may have rich data) but unlink.
                    self.links.remove(personID)
                    report.unlinked += 1
                    continue
                }
                linkedCN.insert(cn.identifier)
                if let w = self.reconcile(person, cn, link, options, report: &report) { writes.append(w) }
            }

            // 2. Unlinked Apple contacts → match or import.
            let linkedPersonIDs = Set(self.links.all.keys)
            var unlinkedPeople = people.filter { !linkedPersonIDs.contains($0.uuid) }
            let matcher = ContactMatcher(people: unlinkedPeople)
            for (cnID, cn) in cnContacts where !linkedCN.contains(cnID) {
                let cnSnap = PersonSnapshot(cn: cn, includeNotes: options.includeNotes)
                if let match = matcher.bestMatch(for: cnSnap), unlinkedPeople.contains(match) {
                    unlinkedPeople.removeAll { $0 == match }
                    matcher.remove(match)
                    self.firstLink(match, cn, options: options, applePhotoWins: false, writes: &writes)
                    report.linked += 1
                } else {
                    var importSnap = cnSnap
                    importSnap.notes = []
                    let person = DataStore.createPerson(from: importSnap, in: ctx, source: "contacts")
                    if isBaselineImport {
                        // Order-preserving synthetic dates just before the baseline, oldest first.
                        let order = storageOrder[cnID] ?? 0
                        person.addedSource = .estimated
                        person.importOrder = Int32(order)
                        person.createdAt = baselineDate.addingTimeInterval(-Double(totalCount - order))
                    } else {
                        person.addedSource = .detected
                        person.createdAt = self.now()
                        report.importedIDs.append(person.uuid)
                    }
                    if options.includeNotes { person.importedNote = cn.isKeyAvailable(CNContactNoteKey) ? cn.note : "" }
                    if let img = cn.imageData {
                        person.photoData = img
                        person.thumbnailData = cn.thumbnailImageData ?? ImageTools.thumbnail(from: img)
                    }
                    if let first = cnSnap.addresses.first, !first.isoCountryCode.isEmpty { person.countryCode = first.isoCountryCode.uppercased() }
                    person.timeZoneID = TimeZoneResolver.timeZoneID(for: person)
                    self.links.set(.init(cnIdentifier: cnID, cnHash: self.appleHash(cn, id: person.uuid, options),
                                         contaxHash: self.contaxHash(person, options),
                                         agreed: SyncMerge.syncView(person.snapshot(includeNotes: false)),
                                         contaxPhotoSig: Self.sig(person.photoData), applePhotoSig: Self.sig(cn.imageData),
                                         contaxNoteSig: options.includeNotes ? Self.sig(Self.composedNote(for: person)) : nil,
                                         appleNoteSig: self.appleNote(cn, options).map(Self.sig)),
                                   for: person.uuid)
                    report.imported += 1
                }
            }

            // 3. Contax people with no Apple record on this device → export.
            if options.writeBack {
                for person in unlinkedPeople where !person.isAnonymous || !person.phoneList.isEmpty {
                    let m = CNMutableContact()
                    self.writeContax(person, to: m, options: options)
                    writes.append(PendingWrite(personID: person.uuid, mutable: m, isNew: true,
                                               intended: SyncMerge.syncView(person.snapshot(includeNotes: false)),
                                               contaxHash: self.contaxHash(person, options), contaxPhotoSig: Self.sig(person.photoData),
                                               contaxNoteSig: options.includeNotes ? Self.sig(Self.composedNote(for: person)) : nil,
                                               before: nil, previous: nil))
                }
            }

            ctx.saveIfNeeded()
            self.commit(writes, options, report: &report)
            if let askCN {
                // "Is this you?" points at the person the card is (now) imported as.
                let pid = self.links.all.first { $0.value.cnIdentifier == askCN }?.key
                self.meCard.suggest(cn: askCN, personID: pid)
            }
            self.links.persist()
            if isBaselineImport { self.baseline = baselineDate }
            return report
        }
    }

    private func targetedPass(_ ids: Set<UUID>, _ persistence: PersistenceController, _ options: Options) async -> Report {
        let keys = CNKeys.keys(includeNotes: options.includeNotes)
        let ctx = persistence.newBackgroundContext()
        return await ctx.perform { () -> Report in
            var report = Report()
            var writes: [PendingWrite] = []
            var needFull = false
            for id in ids {
                guard let person = DataStore.person(id: id, in: ctx) else {
                    // Deleted in Contax: the full pass propagates (or the explicit delete already did).
                    if self.links.link(for: id) != nil { needFull = true }
                    continue
                }
                // Your own card syncs once it's linked to your Apple card.
                if person.isMe, self.links.link(for: id) == nil { continue }
                if let shared = persistence.sharedStore, person.objectID.persistentStore == shared { continue }
                guard let link = self.links.link(for: id) else {
                    // New in Contax: matching against existing Apple contacts needs the full pass.
                    if options.writeBack { needFull = true }
                    continue
                }
                guard let cn = (try? self.contacts.unifiedContact(withIdentifier: link.cnIdentifier, keys: keys)) ?? nil else {
                    needFull = true
                    continue
                }
                if let w = self.reconcile(person, cn, link, options, report: &report) { writes.append(w) }
            }
            ctx.saveIfNeeded()
            self.commit(writes, options, report: &report)
            self.links.persist()
            if needFull { self.requestFullRerun() }
            return report
        }
    }

    // MARK: First link

    /// First link on this device: fill gaps from Apple (Apple's photo wins for your own card), then push the
    /// merged record back. Runs on the person's context queue.
    private func firstLink(_ match: Person, _ cn: CNContact, options: Options, applePhotoWins: Bool, writes: inout [PendingWrite]) {
        let cnID = cn.identifier
        let cnSnap = PersonSnapshot(cn: cn, includeNotes: options.includeNotes)
        let before = match.snapshot()
        var merged = before
        Self.fillGaps(&merged, from: cnSnap)
        if merged != before {
            match.apply(merged)
            DataStore.recordRevision(for: match, previous: before, source: "contacts")
        }
        let applePhoto = cn.isKeyAvailable(CNContactImageDataKey) ? cn.imageData : nil
        if let img = applePhoto, match.photoData == nil || (applePhotoWins && Self.sig(match.photoData) != Self.sig(img)) {
            match.photoData = img
            match.thumbnailData = (cn.isKeyAvailable(CNContactThumbnailImageDataKey) ? cn.thumbnailImageData : nil) ?? ImageTools.thumbnail(from: img)
        }
        let contaxHash = self.contaxHash(match, options)
        let intended = SyncMerge.syncView(match.snapshot(includeNotes: false))
        let apple = SyncMerge.syncView(PersonSnapshot(cn: cn, id: match.uuid, includeNotes: false))
        let composed = options.includeNotes ? Self.composedNote(for: match) : nil
        let noteDiffers = composed != nil && cn.isKeyAvailable(CNContactNoteKey) && cn.note != composed
        let photoDiffers = match.photoData != nil && Self.sig(match.photoData) != Self.sig(applePhoto)
        if options.writeBack && (!SyncMerge.differences(intended, apple).isEmpty || noteDiffers || photoDiffers) {
            let m = cn.mutableCopy() as! CNMutableContact
            self.writeContax(match, to: m, options: options)
            writes.append(PendingWrite(personID: match.uuid, mutable: m, isNew: false, intended: intended, contaxHash: contaxHash,
                                       contaxPhotoSig: Self.sig(match.photoData), contaxNoteSig: composed.map(Self.sig),
                                       before: cn, previous: nil))
        } else {
            self.links.set(.init(cnIdentifier: cnID, cnHash: self.appleHash(cn, id: match.uuid, options), contaxHash: contaxHash,
                                 agreed: options.writeBack ? intended : apple,
                                 contaxPhotoSig: Self.sig(match.photoData), applePhotoSig: Self.sig(applePhoto),
                                 contaxNoteSig: composed.map(Self.sig), appleNoteSig: self.appleNote(cn, options).map(Self.sig)),
                           for: match.uuid)
        }
    }

    /// Links your Contax card to your Apple card on this device: the card you chose ("This is me"), one a person
    /// merged into your card on another device left behind, or a unique strong match. The person that card was
    /// imported as is merged into your card (the Apple card itself is never deleted). Returns the card to ask
    /// "Is this you?" about when the match isn't strong. Runs on `ctx`'s queue.
    private func linkMeCard(_ me: Person, cnContacts: [String: CNContact], people: inout [Person], peopleByID: inout [UUID: Person],
                            sharedIDs: Set<UUID>, linkedCN: inout Set<String>, ctx: NSManagedObjectContext, options: Options,
                            writes: inout [PendingWrite], report: inout Report) -> String? {
        // Links of people merged into your card (here or on another device): that card is yours.
        var adopt: String?
        for (pid, link) in links.all where peopleByID[pid] == nil && meCard.mergedPeople.contains(pid) {
            links.remove(pid)
            if cnContacts[link.cnIdentifier] != nil, adopt == nil { adopt = link.cnIdentifier }
        }
        if let meLink = links.link(for: me.uuid) {
            if cnContacts[meLink.cnIdentifier] != nil {
                if meCard.linkedCNIdentifier != meLink.cnIdentifier { meCard.setLinked(meLink.cnIdentifier) }
                linkedCN.insert(meLink.cnIdentifier)
            } else if meCard.linkedCNIdentifier == meLink.cnIdentifier {
                meCard.clearLink() // Deleted in Apple Contacts: step 1 unlinks; detection runs again next pass.
            }
            return nil
        }
        let personByCN = Dictionary(links.all.map { ($0.value.cnIdentifier, $0.key) }, uniquingKeysWith: { a, _ in a })
        var target: String?
        if let id = meCard.linkedCNIdentifier {
            if cnContacts[id] != nil { target = id } else { meCard.clearLink() }
        }
        if target == nil { target = adopt }
        var askCN: String?
        if target == nil {
            let declinedCN = meCard.declinedCNs, declinedPeople = meCard.declinedPeople
            let candidates: [MeCardDetector.Candidate] = cnContacts.compactMap { id, cn in
                if declinedCN.contains(id) { return nil }
                let pid = personByCN[id]
                if let pid, declinedPeople.contains(pid) || sharedIDs.contains(pid) { return nil }
                return .init(cnIdentifier: id, snapshot: PersonSnapshot(cn: cn, includeNotes: false), personID: pid)
            }
            switch MeCardDetector.decide(candidates, me: meCard.identity(me: me, in: ctx)) {
            case .link(let m):
                target = m.cnIdentifier
            case .ask(let m):
                // Already confirmed on another device, and this card has your name: it's you.
                if meCard.linkedOnAnotherDevice, m.reasons.contains("name") { target = m.cnIdentifier } else { askCN = m.cnIdentifier }
            case .none:
                meCard.clearSuggestion()
            }
        }
        guard let target, let cn = cnContacts[target] else { return askCN }
        if let pid = personByCN[target], pid != me.uuid {
            if let dup = peopleByID[pid] {
                MeCardLinker.mergeIntoMe(dup, me: me, store: meCard, in: ctx)
                people.removeAll { $0 == dup }
                peopleByID[pid] = nil
            }
            links.remove(pid)
        }
        meCard.setLinked(target)
        linkedCN.insert(target)
        firstLink(me, cn, options: options, applePhotoWins: true, writes: &writes)
        report.linkedMeCard = true
        return nil
    }

    // MARK: Reconcile one linked person

    private struct PendingWrite {
        let personID: UUID
        let mutable: CNMutableContact
        let isNew: Bool
        /// The synced fields Contax wants Apple Contacts to show (SyncMerge.syncView).
        let intended: PersonSnapshot
        /// Contax hash after this pass's Contax-side changes (stored only once the write is verified).
        let contaxHash: String
        let contaxPhotoSig: String?
        let contaxNoteSig: String?
        /// The Apple record before the write.
        let before: CNContact?
        let previous: ContactLinkStore.Link?
    }

    /// Applies Apple-side changes to the person and returns the Apple Contacts write Contax needs, if any.
    /// Runs on the person's context queue.
    private func reconcile(_ person: Person, _ cn: CNContact, _ link: ContactLinkStore.Link, _ options: Options,
                           report: inout Report) -> PendingWrite? {
        let id = person.uuid
        let curApple = appleHash(cn, id: id, options)
        let curContax = contaxHash(person, options)
        let appleChanged = curApple != link.cnHash
        let contaxChanged = curContax != link.contaxHash || link.pendingContax
        let apple = SyncMerge.syncView(PersonSnapshot(cn: cn, id: id, includeNotes: false))
        let contax = SyncMerge.syncView(person.snapshot(includeNotes: false))
        let aNote = appleNote(cn, options)
        let aPhoto = cn.isKeyAvailable(CNContactImageDataKey) ? cn.imageData : nil

        guard appleChanged || contaxChanged else {
            if link.agreed == nil {
                // Link from before field-level merge: seed the base from the (agreeing) current state.
                links.update(id) {
                    $0.agreed = contax
                    $0.contaxPhotoSig = Self.sig(person.photoData)
                    $0.applePhotoSig = Self.sig(aPhoto)
                    $0.contaxNoteSig = aNote != nil ? Self.sig(Self.composedNote(for: person)) : nil
                    $0.appleNoteSig = aNote.map(Self.sig)
                }
            }
            return nil
        }

        // Synced fields: three-way merge against the last agreed snapshot; without one, the side that
        // changed wins (Contax when both did, or when a Contax write is still pending).
        let merged: PersonSnapshot
        if let base = link.agreed {
            merged = SyncMerge.merge(base: base, contax: contax, apple: apple)
        } else {
            merged = contaxChanged ? contax : apple
        }

        // Photo and note: whole-value, the side that changed wins (Contax on conflict).
        let cPhotoSig = Self.sig(person.photoData), aPhotoSig = Self.sig(aPhoto)
        var takeApplePhoto = false, pushPhoto = false
        if cPhotoSig != aPhotoSig {
            if link.contaxPhotoSig != nil || link.applePhotoSig != nil {
                let cChanged = cPhotoSig != link.contaxPhotoSig, aChanged = aPhotoSig != link.applePhotoSig
                if cChanged, person.photoData != nil { pushPhoto = true }
                else if !cChanged, aChanged, aPhoto != nil { takeApplePhoto = true }
            } else if contaxChanged, person.photoData != nil {
                pushPhoto = true
            } else if appleChanged, aPhoto != nil {
                takeApplePhoto = true
            }
        }
        var importNote = false, pushNote = false
        if let aNote {
            let composed = Self.composedNote(for: person)
            if aNote != composed {
                if link.contaxNoteSig != nil || link.appleNoteSig != nil {
                    let cChanged = Self.sig(composed) != link.contaxNoteSig, aChanged = Self.sig(aNote) != link.appleNoteSig
                    if cChanged { pushNote = true } else if aChanged { importNote = true }
                } else if contaxChanged {
                    pushNote = true
                } else if appleChanged {
                    importNote = true
                }
            }
        }

        // Apple → Contax, only for what Apple changed (merge never takes Apple's value for a field Contax changed).
        let contaxNeedsUpdate = !SyncMerge.differences(merged, contax).isEmpty || takeApplePhoto || importNote
        if contaxNeedsUpdate {
            let before = person.snapshot()
            var next = before
            SyncMerge.copySyncFields(from: merged, into: &next)
            if before.city.isEmpty && before.country.isEmpty, let first = merged.addresses.first {
                next.city = first.city; next.region = first.state; next.country = first.country
            }
            next.notes = []
            next.groups = []
            person.apply(next)
            if takeApplePhoto, let img = aPhoto {
                person.photoData = img
                person.thumbnailData = cn.thumbnailImageData ?? ImageTools.thumbnail(from: img)
            }
            if importNote, let aNote { person.importedNote = aNote }
            DataStore.recordRevision(for: person, previous: before, source: "contacts")
            report.updatedFromContacts += 1
        }
        let newContax = contaxNeedsUpdate ? contaxHash(person, options) : curContax
        let composedNow = aNote != nil ? Self.composedNote(for: person) : nil
        let appleNeedsUpdate = !SyncMerge.differences(merged, apple).isEmpty || pushPhoto || pushNote

        guard options.writeBack, appleNeedsUpdate else {
            // Both sides agree now (or write-back is off: then the base tracks Apple so fields that
            // only differ because Contax diverged stay Contax's).
            var l = link
            l.cnHash = curApple
            l.contaxHash = newContax
            l.agreed = options.writeBack ? merged : apple
            l.contaxPhotoSig = Self.sig(person.photoData)
            l.applePhotoSig = aPhotoSig
            l.contaxNoteSig = composedNow.map(Self.sig)
            l.appleNoteSig = aNote.map(Self.sig)
            l.pendingContax = false
            l.failedAttempts = 0
            l.lastError = nil
            l.attemptedContaxHash = nil
            l.nextRetryAt = nil
            links.set(l, for: id)
            return nil
        }

        // A write that already failed for this exact content waits for its backoff (or for Retry).
        if link.pendingContax, link.attemptedContaxHash == curContax {
            let gaveUp = link.failedAttempts >= Self.maxAttempts
            let waiting = (link.nextRetryAt ?? .distantPast) > now()
            if gaveUp || waiting {
                links.update(id) {
                    $0.cnHash = curApple
                    $0.attemptedContaxHash = newContax
                }
                return nil
            }
        }

        let m = cn.mutableCopy() as! CNMutableContact
        merged.write(to: m, includeNotes: pushNote, noteText: composedNow)
        if pushPhoto, let photo = person.photoData { m.imageData = photo }
        return PendingWrite(personID: id, mutable: m, isNew: false, intended: merged, contaxHash: newContax,
                            contaxPhotoSig: Self.sig(person.photoData), contaxNoteSig: composedNow.map(Self.sig),
                            before: cn, previous: link)
    }

    // MARK: Write + verify

    private func commit(_ writes: [PendingWrite], _ options: Options, report: inout Report) {
        guard !writes.isEmpty else { return }
        let ops: [ContactSaveOperation] = writes.map { $0.isNew ? .add($0.mutable, containerIdentifier: nil) : .update($0.mutable) }
        var errors: [Int: Error] = [:]
        do {
            try contacts.execute(ops)
        } catch {
            log.error("Contacts write failed, retrying one by one: \(error.localizedDescription)")
            for (i, w) in writes.enumerated() {
                if w.isNew, ((try? contacts.unifiedContact(withIdentifier: w.mutable.identifier, keys: [CNContactIdentifierKey as CNKeyDescriptor])) ?? nil) != nil {
                    continue // Already created by the batch.
                }
                do { try contacts.execute([ops[i]]) } catch { errors[i] = error }
            }
        }
        noteOwnSave()
        let keys = CNKeys.keys(includeNotes: options.includeNotes)
        for (i, w) in writes.enumerated() {
            verify(w, error: errors[i], keys: keys, options: options, report: &report)
        }
    }

    /// Re-reads the unified contact and compares it with what Contax intended. Values lingering on
    /// linked cards are removed from those cards, then it is checked again.
    private func verify(_ w: PendingWrite, error: Error?, keys: [CNKeyDescriptor], options: Options, report: inout Report) {
        let cnID = w.previous?.cnIdentifier ?? w.mutable.identifier
        guard var after = (try? contacts.unifiedContact(withIdentifier: cnID, keys: keys)) ?? nil else {
            if w.isNew {
                // Not created: stays unlinked, so the next full pass matches or exports it again.
                log.error("Contacts export failed: \(error?.localizedDescription ?? "not saved")")
                report.failedWrites += 1
            } else {
                recordFailure(w, actual: nil, message: Self.genericFailure(error), options: options, report: &report)
            }
            return
        }
        var check = SyncMerge.verify(intended: w.intended, actual: SyncMerge.syncView(PersonSnapshot(cn: after, includeNotes: false)))
        var issues: [String] = []
        if !check.lingering.isEmpty {
            issues = removeFromLinkedCards(check.lingering, unified: after, before: w.before)
            noteOwnSave()
            if let again = (try? contacts.unifiedContact(withIdentifier: cnID, keys: keys)) ?? nil {
                after = again
                check = SyncMerge.verify(intended: w.intended, actual: SyncMerge.syncView(PersonSnapshot(cn: after, includeNotes: false)))
            }
        }
        if check.isClean {
            links.set(.init(cnIdentifier: cnID, cnHash: appleHash(after, id: w.personID, options), contaxHash: w.contaxHash,
                            agreed: w.intended, contaxPhotoSig: w.contaxPhotoSig,
                            applePhotoSig: Self.sig(after.isKeyAvailable(CNContactImageDataKey) ? after.imageData : nil),
                            contaxNoteSig: w.contaxNoteSig, appleNoteSig: appleNote(after, options).map(Self.sig)),
                      for: w.personID)
            report.verifiedWrites += 1
            if w.isNew { report.exported += 1 } else { report.updatedInContacts += 1 }
        } else {
            let message = issues.first ?? describe(check, cnID: cnID, error: error)
            recordFailure(w, actual: after, message: message, options: options, report: &report)
        }
    }

    /// Keeps the Contax edit pending: the link's Contax hash and agreed snapshot stay at their pre-edit
    /// values, so every later pass still sees Contax as changed and Contax keeps winning.
    private func recordFailure(_ w: PendingWrite, actual: CNContact?, message: String, options: Options, report: inout Report) {
        var l = w.previous ?? .init(cnIdentifier: actual?.identifier ?? w.mutable.identifier, cnHash: "", contaxHash: "")
        if let actual { l.cnHash = appleHash(actual, id: w.personID, options) }
        let sameContent = l.pendingContax && l.attemptedContaxHash == w.contaxHash
        l.failedAttempts = (sameContent ? l.failedAttempts : 0) + 1
        l.pendingContax = true
        l.attemptedContaxHash = w.contaxHash
        l.lastError = message
        l.nextRetryAt = l.failedAttempts < Self.maxAttempts
            ? now().addingTimeInterval(Self.retryDelays[min(l.failedAttempts - 1, Self.retryDelays.count - 1)])
            : nil
        links.set(l, for: w.personID)
        report.failedWrites += 1
        log.error("Contacts write didn't stick (attempt \(l.failedAttempts)): \(message)")
    }

    /// Finds the underlying cards of the same person (equal given+family name or nickname) that still
    /// hold the values, and removes the values from those in writable accounts. Returns problems.
    private func removeFromLinkedCards(_ lingering: [SyncValue], unified: CNContact, before: CNContact?) -> [String] {
        var names = SyncMerge.nameKeys(unified)
        if let before { names.formUnion(SyncMerge.nameKeys(before)) }
        guard !names.isEmpty else {
            return lingering.map { "Couldn't remove \($0.display) from Apple Contacts: the contact has no name to find its linked cards by." }
        }
        var queries: [ContactCardQuery] = [.identifiers(Array(Set([unified.identifier] + [before?.identifier].compactMap { $0 })))]
        for v in lingering {
            switch v {
            case .phone(let p): queries.append(.phone(p))
            case .email(let e): queries.append(.email(e))
            default: break
            }
        }
        for c in [unified, before].compactMap({ $0 }) {
            let full = [c.givenName, c.familyName].filter { !$0.isEmpty }.joined(separator: " ")
            if !full.isEmpty { queries.append(.name(full)) }
            if !c.nickname.isEmpty { queries.append(.name(c.nickname)) }
        }
        var cards: [String: CNContact] = [:]
        var otherNameHolders = Set<SyncValue>()
        for q in queries {
            for card in (try? contacts.cards(matching: q, keys: CNKeys.cardKeys)) ?? [] {
                if SyncMerge.nameKeys(card).isDisjoint(with: names) {
                    // Never touch a card with a different name.
                    for v in lingering where SyncMerge.contains(card, v) { otherNameHolders.insert(v) }
                } else {
                    cards[card.identifier] = card
                }
            }
        }

        var issues: [String] = []
        var removed = Set<SyncValue>()
        for card in cards.values.sorted(by: { $0.identifier < $1.identifier }) {
            let values = lingering.filter { SyncMerge.contains(card, $0) }
            guard !values.isEmpty else { continue }
            let info = contacts.container(forContactWithIdentifier: card.identifier)
            guard let info, info.isWritable else {
                issues += values.map { Self.cannotRemove($0, in: info) }
                continue
            }
            let m = card.mutableCopy() as! CNMutableContact
            guard SyncMerge.remove(values, from: m) else { continue }
            do {
                try contacts.execute([.update(m)])
                removed.formUnion(values)
            } catch {
                log.error("Couldn't edit linked card in \(info.name): \(error.localizedDescription)")
                // A writable account refused this edit: say what Apple said, not "can't edit".
                let ns = error as NSError
                if ns.domain == CNErrorDomain, ns.code == CNError.Code.recordNotWritable.rawValue {
                    issues += values.map { "\($0.display) is on a read-only card linked to this contact in Apple Contacts, so only the Contacts app can remove it. It stays removed in Contax." }
                    continue
                }
                issues += values.map { "Couldn't remove \($0.display) from \(info.friendlyDescription): Apple Contacts refused the change (\(ns.localizedDescription), code \(ns.code))." }
            }
        }
        for v in lingering where !removed.contains(v) && !cards.values.contains(where: { SyncMerge.contains($0, v) }) {
            issues.append(otherNameHolders.contains(v)
                ? "Couldn't remove \(v.display) from Apple Contacts: it's on a linked card with a different name, which Contax leaves alone."
                : "Couldn't remove \(v.display) from Apple Contacts.")
        }
        return issues
    }

    private static func cannotRemove(_ v: SyncValue, in info: ContactContainerInfo?) -> String {
        "Couldn't remove \(v.display) from Apple Contacts: it's saved in \(info?.friendlyDescription ?? "another account"), which Contax can't edit."
    }

    private static func genericFailure(_ error: Error?) -> String {
        if let error { return "Apple Contacts didn't save the change (\(error.localizedDescription))." }
        return "Apple Contacts didn't save the change."
    }

    private func describe(_ check: SyncMerge.Verification, cnID: String, error: Error?) -> String {
        let info = contacts.container(forContactWithIdentifier: cnID)
        let whereSaved = info.map { $0.isWritable ? "" : ": it's saved in \($0.friendlyDescription), which Contax can't edit" } ?? ""
        if let v = check.missing.first { return "Apple Contacts didn't keep \(v.display)\(whereSaved)." }
        if let f = check.mismatched.first { return "Apple Contacts didn't accept the new \(f.rawValue)\(whereSaved)." }
        if let v = check.lingering.first { return "Couldn't remove \(v.display) from Apple Contacts\(whereSaved)." }
        return Self.genericFailure(error)
    }

    // MARK: Deletes

    /// Deletes a contact and any leftover linked card of the same person, then checks it's gone.
    @discardableResult
    private func deleteVerified(_ cn: CNContact) -> Bool {
        let keys = CNKeys.cardKeys
        do { try contacts.execute([.delete(cn.mutableCopy() as! CNMutableContact)]) } catch {
            log.error("Contacts delete failed: \(error.localizedDescription)")
        }
        noteOwnSave()
        // Linked cards of the same person (same name and a shared phone/email) may survive.
        let names = SyncMerge.nameKeys(cn)
        var queries: [ContactCardQuery] = []
        if cn.isKeyAvailable(CNContactPhoneNumbersKey) { queries += cn.phoneNumbers.map { .phone($0.value.stringValue) } }
        if cn.isKeyAvailable(CNContactEmailAddressesKey) { queries += cn.emailAddresses.map { .email($0.value as String) } }
        var leftovers: [String: CNContact] = [:]
        if !names.isEmpty {
            for q in queries {
                for card in (try? contacts.cards(matching: q, keys: keys)) ?? [] where !SyncMerge.nameKeys(card).isDisjoint(with: names) {
                    leftovers[card.identifier] = card
                }
            }
        }
        for card in leftovers.values {
            guard let info = contacts.container(forContactWithIdentifier: card.identifier), info.isWritable else { continue }
            do { try contacts.execute([.delete(card.mutableCopy() as! CNMutableContact)]) } catch {
                log.error("Couldn't delete linked card in \(info.name): \(error.localizedDescription)")
            }
        }
        if !leftovers.isEmpty { noteOwnSave() }
        let gone = ((try? contacts.unifiedContact(withIdentifier: cn.identifier, keys: [CNContactIdentifierKey as CNKeyDescriptor])) ?? nil) == nil
        if !gone { log.error("Contacts delete didn't stick for a linked contact") }
        return gone
    }

    /// Removes the Apple Contacts record(s) linked to people (used for explicit deletes).
    func deleteLinked(_ personIDs: [UUID]) {
        guard contacts.hasAccess, !ContaxSafety.blockExternalWrites else { return }
        for id in personIDs {
            guard let link = links.link(for: id) else { continue }
            if let cn = (try? contacts.unifiedContact(withIdentifier: link.cnIdentifier, keys: CNKeys.cardKeys)) ?? nil {
                deleteVerified(cn)
            }
            links.remove(id)
        }
        links.persist()
    }

    // MARK: Baseline

    private static let baselineKey = "contactsBaselineDate"

    /// When this device first reconciled with Apple Contacts (per device, never synced).
    static var baselineDate: Date? {
        get { UserDefaults.standard.object(forKey: baselineKey) as? Date }
        set { UserDefaults.standard.set(newValue, forKey: baselineKey) }
    }

    private var baseline: Date? {
        get { defaults.object(forKey: Self.baselineKey) as? Date }
        set { defaults.set(newValue, forKey: Self.baselineKey) }
    }

    // MARK: Helpers

    private func appleHash(_ cn: CNContact, id: UUID, _ options: Options) -> String {
        PersonSnapshot(cn: cn, id: id, includeNotes: options.includeNotes)
            .syncHash(photo: cn.isKeyAvailable(CNContactImageDataKey) ? cn.imageData : nil, includeNotes: options.includeNotes)
    }

    private func contaxHash(_ person: Person, _ options: Options) -> String {
        person.snapshot().syncHash(photo: person.photoData, includeNotes: options.includeNotes)
    }

    private func appleNote(_ cn: CNContact, _ options: Options) -> String? {
        options.includeNotes && cn.isKeyAvailable(CNContactNoteKey) ? cn.note : nil
    }

    static func sig(_ data: Data?) -> String? {
        data.map { SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined() }
    }

    static func sig(_ text: String) -> String { sig(Data(text.utf8))! }

    private func writeContax(_ person: Person, to m: CNMutableContact, options: Options) {
        let snap = person.snapshot()
        snap.write(to: m, includeNotes: options.includeNotes, noteText: options.includeNotes ? Self.composedNote(for: person) : nil)
        if let photo = person.photoData, photo != m.imageData {
            m.imageData = photo
        }
    }

    /// Contax keeps multiple timestamped notes; Apple Contacts gets them as one appended string.
    static func composedNote(for person: Person) -> String {
        var parts: [String] = []
        if let imported = person.importedNote, !imported.isEmpty { parts.append(imported) }
        let df = DateFormatter()
        df.dateStyle = .medium
        for note in person.noteList.reversed() {
            guard let body = note.body, !body.isEmpty else { continue }
            if parts.contains(where: { $0.contains(body) }) { continue }
            parts.append("[\(df.string(from: note.createdAt ?? .now))] \(body)")
        }
        return parts.joined(separator: "\n\n")
    }

    static func fillGaps(_ a: inout PersonSnapshot, from b: PersonSnapshot) {
        func fill(_ kp: WritableKeyPath<PersonSnapshot, String>) { if a[keyPath: kp].isEmpty { a[keyPath: kp] = b[keyPath: kp] } }
        [\PersonSnapshot.givenName, \.middleName, \.familyName, \.nickname, \.jobTitle, \.department, \.organization].forEach(fill)
        for p in b.phones where !a.phones.contains(where: { PhoneNormalizer.normalize($0.value) == PhoneNormalizer.normalize(p.value) }) { a.phones.append(p) }
        for e in b.emails where !a.emails.contains(where: { $0.value.lowercased() == e.value.lowercased() }) { a.emails.append(e) }
        for ad in b.addresses where !a.addresses.contains(ad) { a.addresses.append(ad) }
        for s in b.socials where !a.socials.contains(where: { $0.url == s.url }) { a.socials.append(s) }
        if a.birthday == nil { a.birthday = b.birthday }
        for d in b.dates where !a.dates.contains(d) { a.dates.append(d) }
        a.notes = []
    }
}
