#if DEBUG
import BackgroundTasks
import CloudKit
import CoreData
import CoreSpotlight
import Security
import SwiftUI
import UserNotifications
import WidgetKit

/// DEBUG: erase everything Contax knows — locally and in iCloud — so the app can be experienced
/// from scratch on a real device. The user's Apple Contacts are never touched:
///  1. `ContaxSafety.blockExternalWrites` stops Contacts sync, the "My Card" writer and connectors.
///  2. The Contax ↔ Contacts link table is cleared (so no delete can ever propagate), never the contacts themselves.
///  3. Contax's iCloud zone is purged, local stores destroyed, and every cache/preference removed.
@MainActor
enum FreshStart {
    struct Options { var deleteICloudBackups = false }

    static func run(_ options: Options, progress: (String) -> Void) async {
        ContaxSafety.blockExternalWrites = true
        BGTaskScheduler.shared.cancelAllTaskRequests()

        progress("Unlinking from Contacts…")
        ContactLinkStore.shared.reset()

        let pc = PersistenceController.shared
        if pc.cloudKitEnabled, let store = pc.privateStore {
            progress("Erasing Contax data in iCloud…")
            await purgeICloud(pc.container, store: store)
        }

        progress("Erasing data on this iPhone…")
        destroyStores(pc)
        clearAppGroup()
        clearDirectories()
        clearKeychain()
        clearKeyValueStore()
        if options.deleteICloudBackups { await deleteICloudBackups() }

        progress("Tidying up…")
        let center = UNUserNotificationCenter.current()
        center.removeAllPendingNotificationRequests()
        center.removeAllDeliveredNotifications()
        try? await CSSearchableIndex.default().deleteAllSearchableItems()
        LiveActivityController.endConference()
        LiveActivityController.endMeetingBrief()
        WidgetCenter.shared.reloadAllTimelines()

        if let id = Bundle.main.bundleIdentifier { UserDefaults.standard.removePersistentDomain(forName: id) }
        UserDefaults(suiteName: AppGroup.identifier)?.removePersistentDomain(forName: AppGroup.identifier)
        // TipKit's datastore can only be reset before `Tips.configure()`, i.e. on next launch.
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: support.appendingPathComponent("reset-tips").path, contents: Data())
    }

    private static func purgeICloud(_ container: NSPersistentCloudKitContainer, store: NSPersistentStore) async {
        let zone = CKRecordZone.ID(zoneName: "com.apple.coredata.cloudkit.zone", ownerName: CKCurrentUserDefaultName)
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            container.purgeObjectsAndRecordsInZone(with: zone, in: store) { _, error in
                if let error { log.error("Fresh start purge: \(error.localizedDescription)") }
                cont.resume()
            }
        }
    }

    /// Removes the local SQLite stores without exporting deletions (shared-with-me data stays theirs).
    private static func destroyStores(_ pc: PersistenceController) {
        let coordinator = pc.container.persistentStoreCoordinator
        for store in coordinator.persistentStores {
            guard let url = store.url else { continue }
            try? coordinator.remove(store)
            try? coordinator.destroyPersistentStore(at: url, ofType: NSSQLiteStoreType, options: nil)
        }
    }

    private static func clearAppGroup() {
        let fm = FileManager.default
        for url in [WidgetSnapshot.fileURL, PendingActionQueue.url, CallDirectoryData.url, ShareInbox.folder] {
            try? fm.removeItem(at: url)
        }
    }

    private static func clearDirectories() {
        let fm = FileManager.default
        for dir in [fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0],
                    fm.urls(for: .cachesDirectory, in: .userDomainMask)[0],
                    fm.urls(for: .documentDirectory, in: .userDomainMask)[0],
                    fm.temporaryDirectory] {
            for item in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [] {
                try? fm.removeItem(at: item)
            }
        }
    }

    /// Every keychain item this app owns (Apple sign-in cache, email connector tokens, debug keys).
    private static func clearKeychain() {
        for cls in [kSecClassGenericPassword, kSecClassInternetPassword] {
            SecItemDelete([kSecClass as String: cls] as CFDictionary)
        }
    }

    private static func clearKeyValueStore() {
        let kvs = NSUbiquitousKeyValueStore.default
        for key in kvs.dictionaryRepresentation.keys { kvs.removeObject(forKey: key) }
        kvs.synchronize()
    }

    private static func deleteICloudBackups() async {
        let id = PersistenceController.cloudKitContainerID
        let url: URL? = await Task.detached { FileManager.default.url(forUbiquityContainerIdentifier: id) }.value
        guard let backups = url?.appendingPathComponent("Documents/Backups", isDirectory: true) else { return }
        try? FileManager.default.removeItem(at: backups)
    }
}

/// Settings → Advanced → Debug row.
struct FreshStartRow: View {
    @State private var showing = false

    var body: some View {
        Button(role: .destructive) { showing = true } label: {
            Label("Start fresh…", systemImage: "arrow.counterclockwise.circle")
        }
        .sheet(isPresented: $showing) { FreshStartSheet() }
    }
}

private struct FreshStartSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var options = FreshStart.Options()
    @State private var confirm = false
    @State private var status: String?
    @State private var done = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Label("Your iPhone Contacts won't be changed.", systemImage: "checkmark.shield.fill")
                        .font(.headline).foregroundStyle(.green)
                } footer: {
                    Text("Contax stops syncing and forgets which contacts it was linked to first, so nothing is deleted from the Contacts app.")
                }
                Section("This erases") {
                    Label("Everything in Contax on this iPhone and in iCloud (all your devices)", systemImage: "icloud.slash")
                    Label("Circles, groups, notes, history, updates and shares you made", systemImage: "square.stack.3d.up.slash")
                    Label("Settings, onboarding, tips, widgets and caches", systemImage: "gearshape")
                    Label("Connected email accounts and saved sign-ins", systemImage: "key")
                }
                Section {
                    Toggle("Also delete iCloud Drive backups", isOn: $options.deleteICloudBackups)
                }
                if let status {
                    Section { HStack { if !done { ProgressView() }; Text(status) } }
                }
            }
            .navigationTitle("Start fresh")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(status != nil) }
            }
            .safeAreaInset(edge: .bottom) {
                Button(role: .destructive) { confirm = true } label: {
                    Text("Erase Contax data").font(.headline).frame(maxWidth: .infinity).padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent).tint(.red).controlSize(.large)
                .padding()
                .disabled(status != nil)
            }
            .confirmationDialog("Erase everything in Contax?", isPresented: $confirm, titleVisibility: .visible) {
                Button("Erase and close Contax", role: .destructive) { erase() }
            } message: {
                Text("This can't be undone. Your iPhone Contacts won't be changed.")
            }
            .interactiveDismissDisabled(status != nil)
        }
    }

    private func erase() {
        Task {
            await FreshStart.run(options) { status = $0 }
            done = true
            status = "Done. Contax will close. Reopen it to start fresh."
            try? await Task.sleep(for: .seconds(1.8))
            exit(0)
        }
    }
}
#endif
