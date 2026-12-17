import CloudKit
import CoreSpotlight
import SwiftUI
import UserNotifications

@main
struct ContaxApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase

    private let persistence = PersistenceController.shared
    @State private var router = AppRouter.shared
    @State private var prefs = Preferences.shared
    @State private var premium = PremiumStore.shared
    @State private var sync = SyncCoordinator.shared
    @State private var conference = ConferenceMode.shared

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(\.managedObjectContext, persistence.viewContext)
                .environment(router)
                .environment(prefs)
                .environment(premium)
                .environment(sync)
                .environment(conference)
                .preferredColorScheme(prefs.appearance.colorScheme)
                .onOpenURL { router.handle(url: $0) }
                .onContinueUserActivity(NSUserActivityTypeBrowsingWeb) { activity in
                    if let url = activity.webpageURL { router.handle(url: url) }
                }
                .onContinueUserActivity(CSSearchableItemActionType) { activity in
                    if let id = activity.userInfo?[CSSearchableItemActivityIdentifier] as? String, let uuid = UUID(uuidString: id) {
                        router.openPerson(id: uuid)
                    }
                }
                .onContinueUserActivity(SpotlightIndexer.viewPersonActivity) { activity in
                    if let id = activity.userInfo?["id"] as? String, let uuid = UUID(uuidString: id) { router.openPerson(id: uuid) }
                }
                .task {
                    #if DEBUG
                    // `-demo` launch argument: skip onboarding and fill the store with sample people.
                    if ProcessInfo.processInfo.arguments.contains("-demo") {
                        if DataStore.allPeople(in: persistence.viewContext).isEmpty { SampleData.populate(persistence.viewContext) }
                        prefs.hasOnboarded = true
                    }
                    #endif
                    let interval = Perf.begin("Launch.rootTask")
                    premium.start()
                    if prefs.hasOnboarded { sync.start(persistence: persistence) }
                    Perf.end(interval)
                    // Not needed for the first frame: let it render, then warm the stats index and open
                    // the message store (both off the main thread).
                    try? await Task.sleep(for: .milliseconds(400))
                    PersonStatsStore.shared.start(persistence: persistence)
                    await MessageSync.open()
                }
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active:
                if prefs.hasOnboarded {
                    sync.scheduleContactsSync(after: 0.5)
                    ExtensionBridge.applyPendingActions(in: persistence.viewContext)
                    ConnectorScheduler.shared.runIfDue()
                    LiveActivityController.refreshMeetingBrief(in: persistence.viewContext)
                    MessageSync.openIfNeeded()
                    if router.sheet == nil, let item = ExtensionBridge.nextInboxItem() { router.sheet = .inbox(item) }
                }
                AppLock.shared.appBecameActive()
            case .background:
                persistence.viewContext.saveIfNeeded()
                AppLock.shared.appEnteredBackground()
                BackgroundRefresh.schedule()
                SpotlightIndexer.reindex(in: persistence.viewContext)
            default: break
            }
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        Perf.launch = Perf.begin("Launch.toFirstAppear")
        let interval = Perf.begin("Launch.didFinishLaunching")
        defer { Perf.end(interval) }
        ContaxCloud.configure()
        UNUserNotificationCenter.current().delegate = self
        application.registerForRemoteNotifications()
        BackgroundRefresh.register()
        Task { @MainActor in ConnectorScheduler.shared.start() }
        NotificationActions.register()
        JustMet.registerCategory()
        TipsSetup.configure()
        Task { @MainActor in TravelMonitor.shared.resumeIfEnabled() }
        ContaxIntentHooks.install()
        return true
    }

    func application(_ application: UIApplication, configurationForConnecting connectingSceneSession: UISceneSession, options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let config = UISceneConfiguration(name: nil, sessionRole: connectingSceneSession.role)
        config.delegateClass = SceneDelegate.self
        return config
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        if await JustMet.handle(response) { return }
        if await NotificationActions.handle(response) { return }
        let info = response.notification.request.content.userInfo
        guard let idString = info["personID"] as? String, let id = UUID(uuidString: idString) else { return }
        let action = info["action"] as? String
        await MainActor.run {
            let router = AppRouter.shared
            router.openPerson(id: id)
            if action == "logCall", let p = DataStore.person(id: id, in: PersistenceController.shared.viewContext) {
                router.sheet = .logInteraction(p.objectID, .call)
            }
        }
    }
}

final class SceneDelegate: NSObject, UIWindowSceneDelegate {
    /// Called when the user taps an iCloud share link for a Contax collection.
    func windowScene(_ windowScene: UIWindowScene, userDidAcceptCloudKitShareWith metadata: CKShare.Metadata) {
        Task { @MainActor in
            do {
                try await PersistenceController.shared.acceptShare(metadata)
                AppRouter.shared.tab = .groups
                AppRouter.shared.groupsPath.append(Route.sharedCollections)
                AppRouter.shared.show(toast: "Shared contacts added")
            } catch {
                AppRouter.shared.show(toast: "Couldn't open the share")
                log.error("Accept share failed: \(error.localizedDescription)")
            }
        }
    }
}
