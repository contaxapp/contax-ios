import CallKit
import CoreData
import Foundation

/// App-side half of the App Group contracts (see Shared/AppGroupBridge.swift).
@MainActor
enum ExtensionBridge {

    /// Applies actions taken in widgets / Live Activities / controls while the app wasn't running.
    static func applyPendingActions(in ctx: NSManagedObjectContext) {
        let actions = PendingActionQueue.drain()
        guard !actions.isEmpty else { return }
        for a in actions {
            switch a.kind {
            case .markContacted:
                if let id = a.personID, let p = DataStore.person(id: id, in: ctx) {
                    DataStore.logInteraction(.message, with: p, summary: "Checked in (from widget)", date: a.date)
                }
            case .snooze:
                if let id = a.personID, let p = DataStore.person(id: id, in: ctx) {
                    p.snoozedUntil = Calendar.current.date(byAdding: .day, value: a.days ?? 14, to: a.date)
                }
            case .endConference:
                ConferenceMode.shared.stop()
            case .completeReminder:
                if let id = a.reminderID {
                    let req = NSFetchRequest<Reminder>(entityName: "Reminder")
                    req.predicate = NSPredicate(format: "id == %@", id as CVarArg)
                    (try? ctx.fetch(req))?.forEach { $0.isDone = true }
                }
            }
        }
        ctx.saveIfNeeded()
    }

    /// Writes caller-ID labels for numbers that aren't in Apple Contacts and reloads the extension.
    static func refreshCallDirectory(in ctx: NSManagedObjectContext) {
        let writeBack = Preferences.shared.writeBackToContacts
        let links = ContactLinkStore.shared
        var entries: [CallDirectoryEntry] = []
        for p in DataStore.allPeople(in: ctx) {
            // People already in Apple Contacts get iOS's own caller ID.
            let inContacts = writeBack && links.link(for: p.uuid) != nil && !p.isAnonymous
            guard !inContacts else { continue }
            let label = [p.isAnonymous ? (p.nickname?.isEmpty == false ? p.nickname! : "Contax contact") : p.displayName,
                         p.organization ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
            for phone in p.phoneList.compactMap(\.value) {
                if let n = e164Digits(phone) { entries.append(.init(number: n, label: label)) }
            }
        }
        // People from shared collections (teammates' contacts) too.
        let req = SharedCollection.fetchRequest()
        for c in (try? ctx.fetch(req)) ?? [] {
            for card in c.cardList {
                guard let s = card.decoded else { continue }
                let label = [s.displayName, "via \(c.title ?? "team")"].joined(separator: " · ")
                for phone in s.phones { if let n = e164Digits(phone.value) { entries.append(.init(number: n, label: label)) } }
            }
        }
        CallDirectoryData.save(entries)
        CXCallDirectoryManager.sharedInstance.reloadExtension(withIdentifier: CallDirectoryData.extensionIdentifier) { error in
            if let error { log.debug("Call directory reload: \(error.localizedDescription)") }
        }
    }

    /// Best-effort E.164 digits (CallKit needs country code + number, no "+").
    static func e164Digits(_ raw: String) -> Int64? {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        var digits = trimmed.filter(\.isNumber)
        guard digits.count >= 7 else { return nil }
        if trimmed.hasPrefix("+") || trimmed.hasPrefix("00") {
            if trimmed.hasPrefix("00") { digits.removeFirst(2) }
        } else if let region = Locale.current.region?.identifier,
                  let dial = TimeZoneResolver.dialCodes.first(where: { $0.code == region })?.dial_code.filter(\.isNumber) {
            if digits.hasPrefix("0") { digits.removeFirst() }
            digits = dial + digits
        }
        return Int64(digits)
    }

    /// Processes "Share to Contax" items; returns the first item that needs the user's review.
    static func nextInboxItem() -> InboxItem? {
        ShareInbox.items().first
    }
}
