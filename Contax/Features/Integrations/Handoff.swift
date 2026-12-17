import Contacts
import ContactsUI
import Intents
import SwiftUI

// MARK: - Handoff / Siri suggestions

extension View {
    /// Advertises the person being viewed for Handoff (continue on Mac/iPad), Spotlight and Siri predictions.
    func personHandoff(_ person: Person) -> some View {
        userActivity(SpotlightIndexer.viewPersonActivity, isActive: !person.isDeleted) { activity in
            activity.title = person.displayName
            activity.userInfo = ["id": person.uuid.uuidString]
            activity.requiredUserInfoKeys = ["id"]
            activity.targetContentIdentifier = person.uuid.uuidString
            activity.persistentIdentifier = person.uuid.uuidString
            activity.isEligibleForHandoff = true
            activity.isEligibleForSearch = true
            activity.isEligibleForPrediction = true
            activity.keywords = Set([person.organization ?? "", person.metEvent ?? ""].filter { !$0.isEmpty })
        }
    }
}

/// Donates calls and messages started in Contax so iOS learns who you talk to — these people
/// then show up in Siri Suggestions, the share sheet and Spotlight.
@MainActor
enum InteractionDonor {
    static func donate(_ kind: InteractionKind, person: Person, handle: String) {
        let isEmail = handle.contains("@")
        let inPerson = INPerson(
            personHandle: INPersonHandle(value: handle, type: isEmail ? .emailAddress : .phoneNumber),
            nameComponents: {
                var c = PersonNameComponents()
                c.givenName = person.givenName
                c.familyName = person.familyName
                return c
            }(),
            displayName: person.displayName,
            image: (person.thumbnailData ?? person.photoData).map { INImage(imageData: $0) },
            contactIdentifier: nil,
            customIdentifier: person.uuid.uuidString)
        let intent: INIntent
        switch kind {
        case .call:
            intent = INStartCallIntent(callRecordFilter: nil, callRecordToCallBack: nil, audioRoute: .unknown,
                                       destinationType: .normal, contacts: [inPerson], callCapability: .audioCall)
        default:
            intent = INSendMessageIntent(recipients: [inPerson], outgoingMessageType: .outgoingMessageText, content: nil,
                                         speakableGroupName: nil, conversationIdentifier: person.uuid.uuidString,
                                         serviceName: nil, sender: nil, attachments: nil)
        }
        let interaction = INInteraction(intent: intent, response: nil)
        interaction.direction = .outgoing
        interaction.identifier = UUID().uuidString
        interaction.donate { error in
            if let error { log.debug("Interaction donation failed: \(error.localizedDescription)") }
        }
    }
}

// MARK: - Limited Contacts access (iOS 18)

/// When the user chose "Limited Access" for Contacts, explain it and let them add people one at a
/// time with Apple's ContactAccessButton, or open the full picker.
struct ContactAccessBanner: View {
    @State private var status = CNContactStore.authorizationStatus(for: .contacts)
    @State private var query = ""
    @State private var showPicker = false

    var body: some View {
        if status == .limited {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "person.crop.circle.badge.questionmark")
                        .font(.title3).foregroundStyle(.tint)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Contax sees some of your contacts").font(.subheadline.weight(.semibold))
                        Text("You chose limited access. Add people from Contacts as you need them — nobody else is shared.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                HStack {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Find someone in Contacts", text: $query)
                        .textInputAutocapitalization(.words)
                        .autocorrectionDisabled()
                }
                .padding(10)
                .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                if !query.trimmingCharacters(in: .whitespaces).isEmpty {
                    ContactAccessButton(queryString: query) { _ in
                        query = ""
                        refresh()
                    }
                    .frame(maxWidth: .infinity, minHeight: 50)
                }
                Button("Choose more people…", systemImage: "person.2.badge.plus") { showPicker = true }
                    .font(.subheadline.weight(.medium))
            }
            .card()
            .contactAccessPicker(isPresented: $showPicker) { _ in refresh() }
            .onAppear { status = CNContactStore.authorizationStatus(for: .contacts) }
        }
    }

    private func refresh() {
        status = CNContactStore.authorizationStatus(for: .contacts)
        SyncCoordinator.shared.scheduleContactsSync(after: 0.5)
    }
}
