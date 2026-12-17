import CoreData
import SwiftUI

/// "Playground mode" (Notion: let people explore before committing). Loads sample people with
/// Apple Contacts sync off; switching to real contacts removes exactly the sample objects.
@MainActor
enum Playground {
    private static let flagKey = "playgroundMode"
    private static let peopleKey = "playgroundPersonIDs"
    private static let groupsKey = "playgroundGroupIDs"

    static var isActive: Bool { UserDefaults.standard.bool(forKey: flagKey) }

    /// Loads sample data and remembers which objects it created.
    static func start(in ctx: NSManagedObjectContext) {
        let beforePeople = Set(DataStore.fetchPeople(in: ctx).compactMap(\.id))
        let beforeGroups = Set(DataStore.groups(in: ctx).compactMap(\.id))
        UserDefaults.standard.set(true, forKey: flagKey)
        SampleData.populate(ctx)
        let newPeople = DataStore.fetchPeople(in: ctx).compactMap(\.id).filter { !beforePeople.contains($0) }
        let newGroups = DataStore.groups(in: ctx).filter { $0.kind != .accessLevel }.compactMap(\.id).filter { !beforeGroups.contains($0) }
        UserDefaults.standard.set(newPeople.map(\.uuidString), forKey: peopleKey)
        UserDefaults.standard.set(newGroups.map(\.uuidString), forKey: groupsKey)
    }

    /// Deletes the sample people/groups (seeded circles and templates stay), then connects real contacts.
    static func switchToRealContacts(in ctx: NSManagedObjectContext) async {
        let personIDs = Set((UserDefaults.standard.stringArray(forKey: peopleKey) ?? []).compactMap(UUID.init))
        let groupIDs = Set((UserDefaults.standard.stringArray(forKey: groupsKey) ?? []).compactMap(UUID.init))
        for p in DataStore.fetchPeople(in: ctx) where p.id.map(personIDs.contains) == true { ctx.delete(p) }
        for g in DataStore.groups(in: ctx) where g.kind != .accessLevel && g.id.map(groupIDs.contains) == true { ctx.delete(g) }
        ctx.saveIfNeeded()
        UserDefaults.standard.removeObject(forKey: flagKey)
        UserDefaults.standard.removeObject(forKey: peopleKey)
        UserDefaults.standard.removeObject(forKey: groupsKey)
        if await AppleContactsSync.shared.requestAccess() {
            SyncCoordinator.shared.start(persistence: .shared)
            await SyncCoordinator.shared.syncContacts()
        }
        await SetupCenter.shared.refresh()
    }
}

/// For You: persistent, friendly reminder that you're exploring with sample people.
struct PlaygroundBanner: View {
    @Environment(\.managedObjectContext) private var ctx
    @State private var active = Playground.isActive
    @State private var confirm = false
    @State private var switching = false
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        if active {
            let layout = typeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
                : AnyLayout(HStackLayout(spacing: 12))
            layout {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Image(systemName: "sparkles").font(.title3).foregroundStyle(.tint)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("You're exploring with sample people").font(.subheadline.weight(.semibold))
                        Text("Play around: nothing here touches your real contacts.").font(.caption).foregroundStyle(.secondary)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
                if !typeSize.isAccessibilitySize { Spacer(minLength: 4) }
                Button { confirm = true } label: {
                    if switching { ProgressView() } else { Text("Use my contacts").font(.caption.weight(.semibold)) }
                }
                .padding(.horizontal, 12).padding(.vertical, 7)
                .glassCapsule(tint: .accentColor)
                .disabled(switching)
            }
            .padding(14)
            .glassSurface(in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .confirmationDialog("Switch to your real contacts?", isPresented: $confirm, titleVisibility: .visible) {
                Button("Remove sample people and import mine") {
                    switching = true
                    Task {
                        await Playground.switchToRealContacts(in: ctx)
                        switching = false
                        withAnimation { active = Playground.isActive }
                    }
                }
            } message: {
                Text("The sample people and groups are removed. Your circles and settings stay.")
            }
        }
    }
}
