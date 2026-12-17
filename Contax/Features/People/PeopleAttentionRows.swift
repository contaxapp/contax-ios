import CoreData
import SwiftUI

/// Quiet rows at the top of People that appear only when there's something to do: suggested updates to
/// review, and people who look saved twice. Each opens the screen that deals with it.
struct PeopleAttentionRows: View {
    @Environment(AppRouter.self) private var router
    @Environment(PremiumStore.self) private var premium

    @FetchRequest(sortDescriptors: [], predicate: NSPredicate(format: "statusRaw == 0 AND person != nil AND person.isMe == NO"))
    private var pendingUpdates: FetchedResults<ProposedUpdate>

    /// How many people are saved, so the duplicate check reruns when that changes.
    let peopleCount: Int

    @State private var duplicates = 0
    /// "Not now" on the duplicates row holds until the number changes.
    @AppStorage("people.duplicatesDismissedAt") private var dismissedAt = -1

    private var updateCount: Int { pendingUpdates.count }

    var body: some View {
        VStack(spacing: 8) {
            if updateCount > 0 {
                row(symbol: "sparkles", tint: .mint,
                    title: "\(updateCount) \(updateCount == 1 ? "update" : "updates") to review",
                    detail: "New jobs, numbers and moves, with where they came from") {
                    router.push(.updates)
                }
            }
            if duplicates > 0, duplicates != dismissedAt {
                row(symbol: "person.2.badge.gearshape.fill", tint: .purple,
                    title: "\(duplicates) possible \(duplicates == 1 ? "duplicate" : "duplicates")",
                    detail: "People who look saved twice", badge: !premium.isPremium,
                    dismiss: { withAnimation { dismissedAt = duplicates } }) {
                    router.requirePremium(.duplicates) { router.push(.duplicates) }
                }
            }
        }
        .animation(.smooth, value: duplicates)
        .task(id: peopleCount) { duplicates = await Self.countDuplicates() }
    }

    private func row(symbol: String, tint: Color, title: String, detail: String, badge: Bool = false,
                     dismiss: (() -> Void)? = nil, action: @escaping () -> Void) -> some View {
        HStack(spacing: 12) {
            Button(action: action) {
                HStack(spacing: 12) {
                    Image(systemName: symbol)
                        .font(.system(size: 14, weight: .semibold)).foregroundStyle(.white)
                        .frame(width: 30, height: 30)
                        .background(tint.gradient, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 6) {
                            Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                                .contentTransition(.numericText())
                            if badge { PremiumBadge() }
                        }
                        Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if let dismiss {
                Button(action: dismiss) {
                    Image(systemName: "xmark").font(.caption.weight(.bold)).foregroundStyle(.secondary)
                        .frame(width: 28, height: 28).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Hide until there are new duplicates")
            }
        }
        .card(padding: 12)
    }

    /// Duplicate clusters you haven't marked "not duplicates", counted off the main thread.
    private static func countDuplicates() async -> Int {
        let container = PersistenceController.shared.container
        return await Task.detached(priority: .utility) {
            let ctx = container.newBackgroundContext()
            ctx.name = "peopleDuplicates"
            return await ctx.perform {
                let req = Person.fetchRequest()
                req.predicate = DataStore.activePeoplePredicate
                req.relationshipKeyPathsForPrefetching = ["phones", "emails"]
                let people = (try? ctx.fetch(req)) ?? []
                let ignored = IgnoredDuplicates.all
                return DuplicateDetector.findDuplicates(in: people).filter { !ignored.contains(IgnoredDuplicates.key(for: $0)) }.count
            }
        }.value
    }
}
