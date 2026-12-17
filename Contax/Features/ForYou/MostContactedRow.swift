import SwiftUI

/// For You: quick access to the people you talk to most (interactions in the last 90 days).
/// From user testing: "show most frequently communicated with". Hidden until 3+ people qualify.
struct MostContactedRow: View {
    @Environment(AppRouter.self) private var router
    @Environment(\.managedObjectContext) private var ctx
    private let stats = PersonStatsStore.shared

    /// From the precomputed stats index (background, once per data change). This used to sort every
    /// person's interactions on each render of the People list.
    private var top: [Person] {
        stats.index.mostContacted(limit: 12).compactMap { s -> Person? in
            guard let p = try? ctx.existingObject(with: s.personID) as? Person,
                  !p.isDeleted, !p.isArchived, !p.isMe else { return nil }
            return p
        }
        .prefix(8).map { $0 }
    }

    var body: some View {
        let list = top
        if list.count >= 3 {
            VStack(alignment: .leading, spacing: 10) {
                SectionTitle(title: "Most contacted", symbol: "person.2.wave.2.fill")
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 16) {
                        ForEach(list) { p in
                            Button { router.push(.person(p.objectID)) } label: {
                                VStack(spacing: 6) {
                                    WarmthAvatar(person: p, size: 58)
                                    Text(p.firstName).font(.caption.weight(.medium)).foregroundStyle(.primary).lineLimit(1)
                                }
                                .frame(width: 70)
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                if let phone = p.phoneList.first?.value {
                                    Button { Communicator.call(phone, person: p) } label: { Label("Call", systemImage: "phone") }
                                    Button { Communicator.openMessages(phone); DataStore.logInteraction(.message, with: p); p.managedObjectContext?.saveIfNeeded() } label: { Label("Message", systemImage: "message") }
                                }
                                if let email = p.emailList.first?.value {
                                    Button { Communicator.openMail(email) } label: { Label("Email", systemImage: "envelope") }
                                }
                            }
                            .accessibilityHint("Opens \(p.firstName). Long press for quick actions.")
                        }
                    }
                    .padding(.horizontal, 4)
                    .padding(.vertical, 2)
                }
            }
        }
    }
}
