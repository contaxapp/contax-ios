import SwiftUI

/// A quiet inline row on the person screen when a Contax edit couldn't be written to Apple Contacts.
struct ContactsWriteIssueRow: View {
    let personID: UUID
    private var sync: SyncCoordinator { .shared }

    var body: some View {
        if let message = sync.contactsWriteIssue(for: personID) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Retry") { sync.retryContactsWrite(for: personID) }
                    .font(.footnote.weight(.semibold))
                    .buttonStyle(.borderless)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .accessibilityElement(children: .combine)
        }
    }
}
