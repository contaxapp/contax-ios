import CoreData
import SwiftUI

/// People who expired (temporary contacts) or were archived during cleanup — kept, not lost.
struct ArchivedPeopleView: View {
    @Environment(\.managedObjectContext) private var ctx
    @Environment(AppRouter.self) private var router

    @FetchRequest(sortDescriptors: [NSSortDescriptor(key: "modifiedAt", ascending: false)], predicate: NSPredicate(format: "isMe == NO AND isArchived == YES"), animation: .default)
    private var archived: FetchedResults<Person>

    @FetchRequest(sortDescriptors: [NSSortDescriptor(key: "expiresAt", ascending: true)],
                  predicate: NSPredicate(format: "isMe == NO AND isArchived == NO AND expiresAt != nil"), animation: .default)
    private var expiring: FetchedResults<Person>

    @State private var confirmDelete: Person?

    var body: some View {
        List {
            let soon = ExpiringContacts.expiringSoon(Array(expiring), within: 30)
            if !soon.isEmpty {
                Section {
                    ForEach(soon) { p in
                        PersonRow(person: p, detail: "Expires \((p.expiresAt ?? .now).formatted(.relative(presentation: .named)))")
                            .swipeActions {
                                Button("Keep") { p.expiresAt = nil; save() }.tint(.green)
                                Button("+30 days") {
                                    p.expiresAt = Calendar.current.date(byAdding: .day, value: 30, to: p.expiresAt ?? .now)
                                    save()
                                }.tint(.blue)
                            }
                            .contextMenu {
                                Button("Keep permanently", systemImage: "infinity") { p.expiresAt = nil; save() }
                                Button("Extend 30 days", systemImage: "calendar.badge.plus") {
                                    p.expiresAt = Calendar.current.date(byAdding: .day, value: 30, to: p.expiresAt ?? .now); save()
                                }
                            }
                    }
                } header: {
                    Text("Expiring soon")
                } footer: {
                    Text("Temporary contacts are archived when they expire. Swipe to keep or extend.")
                }
            }

            Section {
                if archived.isEmpty {
                    ContentUnavailableView("Nothing archived", systemImage: "archivebox",
                                           description: Text("Expired and archived people appear here. You can restore them at any time."))
                        .listRowBackground(Color.clear)
                } else {
                    ForEach(archived) { p in
                        PersonRow(person: p, detail: p.expiresAt.map { "Expired \($0.formatted(date: .abbreviated, time: .omitted))" } ?? "Archived")
                            .swipeActions(edge: .trailing) {
                                Button("Delete", role: .destructive) { confirmDelete = p }
                                Button("Restore") { restore(p) }.tint(.accentColor)
                            }
                            .contextMenu {
                                Button("Restore", systemImage: "arrow.uturn.backward") { restore(p) }
                                Button("Delete", systemImage: "trash", role: .destructive) { confirmDelete = p }
                            }
                    }
                }
            } header: {
                Text("Archived")
            }
        }
        .navigationTitle("Archived & Expiring")
        .confirmationDialog("Delete \(confirmDelete?.displayName ?? "")?", isPresented: Binding(get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } }), titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                if let p = confirmDelete {
                    if Preferences.shared.writeBackToContacts && Preferences.shared.propagateDeletes {
                        AppleContactsSync.shared.deleteLinked([p.uuid])
                    }
                    ctx.delete(p)
                    save()
                }
                confirmDelete = nil
            }
        } message: {
            Text("This removes them from Contax on all your devices.")
        }
    }

    private func restore(_ p: Person) {
        p.isArchived = false
        p.expiresAt = nil
        DataStore.recordRevision(for: p, summary: "Restored from archive")
        save()
        router.show(toast: "Restored \(p.displayName)")
    }

    private func save() { ctx.saveIfNeeded() }
}
