import CoreData
import SwiftUI

/// "Is this you?" — shown once Contax thinks a card in Apple Contacts is your own but isn't sure enough to
/// link it on its own (see MeCardDetector). Appears in Settings › You and on that person's screen.
struct MeCardSuggestionCard: View {
    /// On a person screen: only show when the suggestion is this person.
    var personID: UUID? = nil
    /// Called after "This is me" (the person screen closes, since that person merges into your card).
    var onConfirm: (() -> Void)? = nil

    @Environment(\.managedObjectContext) private var ctx
    @Environment(AppRouter.self) private var router
    @AppStorage(MeCardStore.suggestionKey) private var suggestion = ""

    private var candidate: Person? {
        guard let id = UUID(uuidString: suggestion), personID == nil || personID == id,
              let p = DataStore.person(id: id, in: ctx), !p.isMe, !p.isDeleted else { return nil }
        return p
    }

    var body: some View {
        if let p = candidate {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    AvatarView(person: p, size: 44)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Is this you?").font(.headline)
                        Text(personID == nil
                             ? "\(p.displayName) in Contacts looks like your own card. Link it so edits sync both ways."
                             : "This looks like your own card. Make it your contact card so it stops showing as someone else.")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                HStack {
                    Button("This is me") { confirm(p) }
                        .prominentButtonStyle()
                    Button("Not me") {
                        withAnimation { MeCardLinker.decline(p.uuid) }
                        suggestion = ""
                    }
                    .buttonStyle(.bordered)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .accessibilityElement(children: .contain)
        }
    }

    private func confirm(_ p: Person) {
        if let onConfirm {
            onConfirm()
        } else {
            MeCardLinker.confirm(p, in: ctx)
            suggestion = ""
            router.show(toast: "Linked your own contact card")
        }
    }
}
