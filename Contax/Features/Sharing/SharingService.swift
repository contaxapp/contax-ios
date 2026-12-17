import CloudKit
import CoreData
import SwiftUI
import UIKit

/// iCloud sharing for people and "live" Me cards.
///
/// Sharing is copy-based: a `SharedCollection` holds `SharedCard` snapshots of people rather than the
/// people themselves. Core Data + CloudKit moves a shared object *and its whole related graph* into
/// the share's zone, so sharing real `Person` objects (linked many-to-many to groups) would drag most
/// of the private store along. Snapshots keep the private graph private; the owner's device keeps
/// the cards fresh via `refreshOwnedCollections`.
@MainActor
enum SharingService {
    enum SharingError: LocalizedError {
        case cloudDisabled, noAccount, noMeCard, nothingToShare

        var errorDescription: String? {
            switch self {
            case .cloudDisabled: "iCloud sync is turned off on this device, so sharing isn't available."
            case .noAccount: "Sign in to iCloud in Settings to share contacts."
            case .noMeCard: "Set up your own card first (Settings → My Card)."
            case .nothingToShare: "Choose at least one person to share."
            }
        }
    }

    static var persistence: PersistenceController { .shared }

    static func ensureAvailable() async throws {
        guard persistence.cloudKitEnabled, persistence.privateStore != nil else { throw SharingError.cloudDisabled }
        let status = (try? await persistence.ckContainer.accountStatus()) ?? .couldNotDetermine
        guard status == .available else { throw SharingError.noAccount }
    }

    // MARK: Building collections

    static func makeCollection(title: String, kind: SharedCollectionKind, in ctx: NSManagedObjectContext) -> SharedCollection {
        let c = SharedCollection(context: ctx)
        if let store = persistence.privateStore { ctx.assign(c, to: store) }
        c.title = title
        c.kindRaw = kind.rawValue
        c.ownerName = Preferences.shared.userName
        return c
    }

    /// Snapshot used for team sharing: no private notes or group names.
    static func shareableSnapshot(of person: Person) -> PersonSnapshot {
        var s = person.snapshot(includeNotes: false)
        s.notes = []
        s.groups = []
        return s
    }

    @discardableResult
    static func addCard(for person: Person, to collection: SharedCollection, snapshot: PersonSnapshot? = nil, includePhoto: Bool = true) -> SharedCard? {
        guard let ctx = collection.managedObjectContext else { return nil }
        let card = SharedCard(context: ctx)
        if let store = collection.objectID.persistentStore ?? persistence.privateStore { ctx.assign(card, to: store) }
        card.sourcePersonID = person.id
        card.store(snapshot ?? shareableSnapshot(of: person))
        if includePhoto { card.photoData = person.thumbnailData ?? person.photoData.flatMap { ImageTools.thumbnail(from: $0) } }
        card.collection = collection
        collection.modifiedAt = .now
        return card
    }

    /// Creates the CKShare for a collection (or returns the existing one).
    static func share(_ collection: SharedCollection) async throws -> CKShare {
        try await ensureAvailable()
        let ctx = collection.managedObjectContext ?? persistence.viewContext
        ctx.saveIfNeeded()
        if let existing = persistence.existingShare(for: collection) { return existing }
        let (_, share, _) = try await persistence.container.share([collection], to: nil)
        share[CKShare.SystemFieldKey.title] = (collection.title ?? "Contax") as CKRecordValue
        share[CKShare.SystemFieldKey.shareType] = "app.contax.ios.collection" as CKRecordValue
        if let thumb = thumbnail(for: collection) { share[CKShare.SystemFieldKey.thumbnailImageData] = thumb as CKRecordValue }
        if let store = persistence.privateStore {
            return try await persistence.container.persistUpdatedShare(share, in: store)
        }
        return share
    }

    static func share(people: [Person], title: String) async throws -> (SharedCollection, CKShare) {
        guard !people.isEmpty else { throw SharingError.nothingToShare }
        try await ensureAvailable()
        let ctx = persistence.viewContext
        let collection = makeCollection(title: title, kind: .people, in: ctx)
        for p in people { addCard(for: p, to: collection) }
        ctx.saveIfNeeded()
        do {
            let share = try await share(collection)
            return (collection, share)
        } catch {
            ctx.delete(collection)
            ctx.saveIfNeeded()
            throw error
        }
    }

    static func thumbnail(for collection: SharedCollection) -> Data? {
        collection.cardList.first(where: { $0.photoData != nil })?.photoData
    }

    // MARK: Live Me card

    private static func profileKey(_ c: SharedCollection) -> String { "meCardProfile.\(c.id?.uuidString ?? "")" }

    static func meCardSnapshot(of me: Person, fields: Set<ProfileField>?) -> PersonSnapshot {
        var s = shareableSnapshot(of: me)
        guard let fields else { return s }
        if !fields.contains(.nickname) { s.nickname = "" }
        if !fields.contains(.work) { s.jobTitle = ""; s.organization = ""; s.department = "" }
        let workLabels: Set<String> = ["work", "main", "office", "work fax", "pager"]
        s.phones = s.phones.filter { p in
            let isWork = workLabels.contains(p.label.lowercased())
            return isWork ? fields.contains(.workPhone) : fields.contains(.personalPhone)
        }
        s.emails = s.emails.filter { e in
            let isWork = e.label.lowercased() == "work"
            return isWork ? fields.contains(.workEmail) : fields.contains(.personalEmail)
        }
        if !fields.contains(.address) { s.addresses = []; s.city = ""; s.region = ""; s.country = "" }
        if !fields.contains(.birthday) { s.birthday = nil; s.dates = [] }
        s.socials = s.socials.filter { $0.service == "website" ? fields.contains(.website) : fields.contains(.socials) }
        s.metAt = ""
        s.metEvent = ""
        return s
    }

    /// Creates (or refreshes) the live card collection for a profile.
    static func liveCardCollection(for profile: MeProfile?, in ctx: NSManagedObjectContext) throws -> SharedCollection {
        guard let me = DataStore.me(in: ctx) else { throw SharingError.noMeCard }
        let profileID = profile?.id?.uuidString ?? "all"
        let req = SharedCollection.fetchRequest()
        req.predicate = NSPredicate(format: "kindRaw == %d", SharedCollectionKind.meCard.rawValue)
        if let store = persistence.privateStore { req.affectedStores = [store] }
        let existing = ((try? ctx.fetch(req)) ?? []).first { UserDefaults.standard.string(forKey: profileKey($0)) == profileID }
        let title = [me.displayName, profile?.name].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        let collection = existing ?? makeCollection(title: title, kind: .meCard, in: ctx)
        collection.title = title
        UserDefaults.standard.set(profileID, forKey: profileKey(collection))
        let snap = meCardSnapshot(of: me, fields: profile?.fields)
        let includePhoto = profile?.fields.contains(.photo) ?? true
        if let card = collection.cardList.first {
            if card.decoded != snap { card.store(snap) }
            card.photoData = includePhoto ? (me.thumbnailData ?? me.photoData.flatMap { ImageTools.thumbnail(from: $0) }) : nil
        } else {
            addCard(for: me, to: collection, snapshot: snap, includePhoto: includePhoto)
        }
        ctx.saveIfNeeded()
        return collection
    }

    // MARK: Keeping owned cards fresh

    /// Re-snapshots cards in collections this user owns whenever the source person changed,
    /// so everyone the collection is shared with sees the update ("live" cards).
    static func refreshOwnedCollections(in ctx: NSManagedObjectContext) {
        guard let privateStore = persistence.privateStore else { return }
        let req = SharedCollection.fetchRequest()
        req.affectedStores = [privateStore]
        guard let collections = try? ctx.fetch(req), !collections.isEmpty else { return }
        let profiles = (try? ctx.fetch(NSFetchRequest<MeProfile>(entityName: "MeProfile"))) ?? []
        var changed = false
        for collection in collections {
            var collectionChanged = false
            for card in collection.cardList {
                guard let pid = card.sourcePersonID, let person = DataStore.person(id: pid, in: ctx) else { continue }
                let snap: PersonSnapshot
                if collection.kind == .meCard {
                    let profileID = UserDefaults.standard.string(forKey: profileKey(collection))
                    let profile = profiles.first { $0.id?.uuidString == profileID }
                    snap = meCardSnapshot(of: person, fields: profile?.fields)
                } else {
                    snap = shareableSnapshot(of: person)
                }
                if card.decoded != snap {
                    card.store(snap)
                    collectionChanged = true
                }
                let photo = person.thumbnailData
                if collection.kind == .people, photo != nil, photo != card.photoData {
                    card.photoData = photo
                    collectionChanged = true
                }
            }
            if collectionChanged { collection.modifiedAt = .now; changed = true }
        }
        if changed { ctx.saveIfNeeded() }
    }

    // MARK: Stopping

    static func deleteCollection(_ collection: SharedCollection) {
        guard let ctx = collection.managedObjectContext else { return }
        UserDefaults.standard.removeObject(forKey: profileKey(collection))
        ctx.delete(collection)
        ctx.saveIfNeeded()
    }

    /// Participant: remove a collection someone shared with us from this account.
    static func leave(_ collection: SharedCollection) async throws {
        guard let sharedStore = persistence.sharedStore, let share = persistence.existingShare(for: collection) else {
            deleteCollection(collection)
            return
        }
        try await persistence.container.purgeObjectsAndRecordsInZone(with: share.recordID.zoneID, in: sharedStore)
    }

    // MARK: Saving cards locally

    static func localPerson(for card: SharedCard, in ctx: NSManagedObjectContext) -> Person? {
        guard let id = card.id?.uuidString else { return nil }
        return DataStore.fetchPeople(in: ctx, predicate: NSPredicate(format: "sourceCardID == %@", id), limit: 1).first
    }

    enum CardStatus { case notSaved, saved(Person), updateAvailable(Person) }

    static func status(of card: SharedCard, in ctx: NSManagedObjectContext) -> CardStatus {
        guard let p = localPerson(for: card, in: ctx) else { return .notSaved }
        if let cardDate = card.modifiedAt, let seen = p.sourceCardModifiedAt, cardDate > seen.addingTimeInterval(1) {
            return .updateAvailable(p)
        }
        return .saved(p)
    }

    /// Saves a shared card into the user's own contacts, linking to an existing person when one matches.
    @discardableResult
    static func saveToMyContacts(_ card: SharedCard, in ctx: NSManagedObjectContext) -> Person? {
        guard var snap = card.decoded else { return nil }
        if let existing = localPerson(for: card, in: ctx) { return applyUpdate(card, to: existing) }
        let matcher = ContactMatcher(people: DataStore.allPeople(in: ctx))
        let person: Person
        if let match = matcher.bestMatch(for: snap) {
            let before = match.snapshot()
            var merged = before
            AppleContactsSync.fillGaps(&merged, from: snap)
            match.apply(merged)
            DataStore.recordRevision(for: match, previous: before, summary: "Filled in from a shared card", source: "share")
            person = match
        } else {
            snap.id = UUID()
            snap.notes = []
            person = DataStore.createPerson(from: snap, in: ctx, source: "share")
            ConferenceMode.shared.tag(person)
        }
        if person.photoData == nil, let photo = card.photoData {
            person.photoData = photo
            person.thumbnailData = ImageTools.thumbnail(from: photo)
        }
        person.sourceCardID = card.id?.uuidString
        person.sourceCardModifiedAt = card.modifiedAt ?? .now
        person.timeZoneID = TimeZoneResolver.timeZoneID(for: person)
        ctx.saveIfNeeded()
        return person
    }

    /// Applies a newer version of a shared card to the linked person (the "update request").
    @discardableResult
    static func applyUpdate(_ card: SharedCard, to person: Person) -> Person {
        guard var snap = card.decoded else { return person }
        let before = person.snapshot()
        snap.id = person.uuid
        snap.notes = []
        // Keep the recipient's own context about the person.
        snap.metAt = before.metAt
        snap.metEvent = before.metEvent
        if snap.city.isEmpty { snap.city = before.city; snap.region = before.region; snap.country = before.country }
        person.apply(snap)
        if let photo = card.photoData, photo != person.thumbnailData {
            person.photoData = photo
            person.thumbnailData = ImageTools.thumbnail(from: photo)
        }
        person.sourceCardModifiedAt = card.modifiedAt ?? .now
        DataStore.recordRevision(for: person, previous: before, summary: "Updated from \(snap.givenName.isEmpty ? "their" : snap.givenName + "'s") shared card", source: "share")
        person.managedObjectContext?.saveIfNeeded()
        return person
    }
}

// MARK: - UIKit presentation

@MainActor
enum UIKitPresenter {
    static func top() -> UIViewController? {
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive } ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        var vc = scene?.windows.first(where: \.isKeyWindow)?.rootViewController ?? scene?.windows.first?.rootViewController
        while let presented = vc?.presentedViewController, !presented.isBeingDismissed { vc = presented }
        return vc
    }

    static func alert(_ title: String, message: String) {
        let a = UIAlertController(title: title, message: message, preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "OK", style: .default))
        top()?.present(a, animated: true)
    }
}

/// Presents Apple's iCloud sharing UI (invite people, permissions, stop sharing).
@MainActor
final class CloudSharingPresenter: NSObject, UICloudSharingControllerDelegate {
    static let shared = CloudSharingPresenter()

    private var title = ""
    private var thumbnail: Data?
    private var zoneID: CKRecordZone.ID?
    private var isParticipant = false

    func present(share: CKShare, title: String, thumbnail: Data?, isParticipant: Bool = false) {
        self.title = title
        self.thumbnail = thumbnail
        self.zoneID = share.recordID.zoneID
        self.isParticipant = isParticipant
        let controller = UICloudSharingController(share: share, container: PersistenceController.shared.ckContainer)
        controller.delegate = self
        controller.availablePermissions = [.allowPrivate, .allowReadWrite, .allowReadOnly]
        controller.modalPresentationStyle = .formSheet
        UIKitPresenter.top()?.present(controller, animated: true)
    }

    func cloudSharingController(_ csc: UICloudSharingController, failedToSaveShareWithError error: Error) {
        AppRouter.shared.show(toast: "Couldn't update sharing")
        log.error("Share save failed: \(error.localizedDescription)")
    }

    func itemTitle(for csc: UICloudSharingController) -> String? { title }

    func itemThumbnailData(for csc: UICloudSharingController) -> Data? { thumbnail }

    func itemType(for csc: UICloudSharingController) -> String? { "com.apple.contacts" }

    func cloudSharingControllerDidSaveShare(_ csc: UICloudSharingController) {
        AppRouter.shared.show(toast: "Sharing updated")
    }

    func cloudSharingControllerDidStopSharing(_ csc: UICloudSharingController) {
        guard isParticipant, let zoneID, let store = PersistenceController.shared.sharedStore else { return }
        Task {
            try? await PersistenceController.shared.container.purgeObjectsAndRecordsInZone(with: zoneID, in: store)
        }
    }
}

// MARK: - Buttons other areas embed

/// "Share with team…" — premium. Copies the people into an iCloud-shared collection.
struct ShareToTeamButton: View {
    let people: [Person]
    let title: String
    @State private var working = false

    var body: some View {
        Button {
            guard PremiumStore.shared.isPremium else {
                AppRouter.shared.sheet = .paywall(.sharing)
                return
            }
            share()
        } label: {
            if working {
                Label("Preparing share…", systemImage: "hourglass")
            } else {
                Label("Share with team…", systemImage: "person.3.sequence.fill")
            }
        }
        .disabled(working || people.isEmpty)
    }

    private func share() {
        working = true
        let people = people
        let title = title
        Task { @MainActor in
            defer { working = false }
            do {
                let (collection, share) = try await SharingService.share(people: people, title: title)
                CloudSharingPresenter.shared.present(share: share, title: collection.title ?? title, thumbnail: SharingService.thumbnail(for: collection))
            } catch {
                UIKitPresenter.alert("Can't Share", message: error.localizedDescription)
            }
        }
    }
}

/// "Share live card" — free. Recipients get your card and can accept later updates.
struct LiveCardShareButton: View {
    let profile: MeProfile?
    @State private var working = false

    var body: some View {
        Button {
            share()
        } label: {
            if working {
                Label("Preparing…", systemImage: "hourglass")
            } else {
                Label("Share live card via iCloud", systemImage: "person.crop.circle.badge.checkmark")
            }
        }
        .disabled(working)
    }

    private func share() {
        working = true
        let profile = profile
        Task { @MainActor in
            defer { working = false }
            do {
                try await SharingService.ensureAvailable()
                let collection = try SharingService.liveCardCollection(for: profile, in: PersistenceController.shared.viewContext)
                let share = try await SharingService.share(collection)
                CloudSharingPresenter.shared.present(share: share, title: collection.title ?? "My card", thumbnail: SharingService.thumbnail(for: collection))
            } catch {
                UIKitPresenter.alert("Can't Share Card", message: error.localizedDescription)
            }
        }
    }
}
