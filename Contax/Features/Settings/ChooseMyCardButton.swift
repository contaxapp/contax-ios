import Contacts
import ContactsUI
import SwiftUI

/// "Choose my card from Contacts": opens the system contact picker and makes the picked card your own.
struct ChooseMyCardButton: View {
    @Environment(\.managedObjectContext) private var ctx
    @Environment(AppRouter.self) private var router

    var body: some View {
        Button {
            ContactPickerPresenter.shared.present { contact in pick(contact) }
        } label: {
            Label(MeCardStore.shared.isLinked ? "Change my card in Contacts" : "Choose my card from Contacts",
                  systemImage: "person.crop.circle.badge.checkmark")
        }
    }

    private func pick(_ contact: CNContact) {
        let links = ContactLinkStore.shared
        // The picker can return a linked (non-unified) card; map it to the unified identifier we link by.
        let unifiedID = (try? CNContactStore().unifiedContact(withIdentifier: contact.identifier,
                                                              keysToFetch: [CNContactIdentifierKey as CNKeyDescriptor]).identifier) ?? contact.identifier
        if let personID = links.personID(forCN: unifiedID) ?? links.personID(forCN: contact.identifier),
           let person = DataStore.person(id: personID, in: ctx) {
            if person.isMe { router.show(toast: "That's already your contact card"); return }
            MeCardLinker.confirm(person, in: ctx)
        } else {
            // Not imported yet (or skipped): the next contacts pass links it to your card.
            MeCardStore.shared.setLinked(unifiedID)
            SyncCoordinator.shared.scheduleContactsSync(after: 0.3)
        }
        router.show(toast: "Linked your own contact card")
    }
}

/// Presents CNContactPickerViewController modally from the top view controller (it can't be embedded).
@MainActor
final class ContactPickerPresenter: NSObject, CNContactPickerDelegate {
    static let shared = ContactPickerPresenter()
    private var onPick: ((CNContact) -> Void)?

    func present(onPick: @escaping (CNContact) -> Void) {
        self.onPick = onPick
        let picker = CNContactPickerViewController()
        picker.delegate = self
        picker.predicateForEnablingContact = NSPredicate(format: "contactType == %d", CNContactType.person.rawValue)
        guard let top = Self.topViewController() else { return }
        top.present(picker, animated: true)
    }

    nonisolated func contactPicker(_ picker: CNContactPickerViewController, didSelect contact: CNContact) {
        MainActor.assumeIsolated {
            onPick?(contact)
            onPick = nil
        }
    }

    nonisolated func contactPickerDidCancel(_ picker: CNContactPickerViewController) {
        MainActor.assumeIsolated { onPick = nil }
    }

    private static func topViewController() -> UIViewController? {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first { $0.activationState == .foregroundActive }
        var top = scene?.keyWindow?.rootViewController
        while let next = top?.presentedViewController { top = next }
        return top
    }
}
