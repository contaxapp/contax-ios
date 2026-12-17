import ActivityKit
import CallKit
import CloudKit
import Contacts
import EventKit
import Observation
import SwiftUI
import UserNotifications
import WidgetKit

/// Everything Contax can connect to, with a live status. Powers the For You setup checklist,
/// the Integrations hub and the "needs attention" banner.
enum IntegrationKind: String, CaseIterable, Identifiable {
    case contacts, icloud, circles, notifications, calendar, reminders, callerID, widgets, shortcuts, focus, liveActivities, backup, webUpdates, advancedAI

    var id: String { rawValue }

    var title: String {
        switch self {
        case .contacts: "Apple Contacts"
        case .icloud: "iCloud sync"
        case .circles: "Your circles"
        case .notifications: "Notifications"
        case .calendar: "Calendar"
        case .reminders: "Reminders"
        case .callerID: "Caller ID"
        case .widgets: "Widgets"
        case .shortcuts: "Shortcuts & Siri"
        case .focus: "Focus filters"
        case .liveActivities: "Live Activities"
        case .backup: "iCloud Drive backup"
        case .webUpdates: "Web updates"
        case .advancedAI: "Advanced AI"
        }
    }

    /// Short line for the checklist.
    var checklistTitle: String {
        switch self {
        case .contacts: "Import your contacts"
        case .circles: "Sort people into circles"
        case .notifications: "Get birthday reminders"
        case .calendar: "Connect your calendar"
        case .widgets: "Add a widget"
        case .shortcuts: "Use Contax with Siri"
        case .callerID: "Turn on Caller ID"
        case .focus: "Add Contax to a Focus"
        case .backup: "Back up to iCloud Drive"
        case .advancedAI: "Turn on Advanced AI"
        default: title
        }
    }

    var blurb: String {
        switch self {
        case .contacts: "Keep Contax and the Contacts app in sync, both ways."
        case .icloud: "Your people, notes and groups on every device, in your private iCloud."
        case .circles: "Tell Contax who's closest so it can remind you to stay in touch."
        case .notifications: "A nudge before birthdays and anniversaries, and after calls."
        case .calendar: "See who you're meeting next, and count meetings as time together."
        case .reminders: "Follow-ups show up in a Contax list in the Reminders app."
        case .callerID: "Know who's calling, even for numbers that aren't saved in Contacts."
        case .widgets: "Birthdays and people to reach out to, right on your Home Screen."
        case .shortcuts: "Add people, log a chat or find someone by just asking Siri."
        case .focus: "At work, only see work people. On holiday, pause nudges."
        case .liveActivities: "A meeting brief on your Lock Screen before you meet someone."
        case .backup: "A weekly copy of everyone in Files, as a vCard you can open anywhere."
        case .webUpdates: "Check public profiles for new jobs and titles. Premium."
        case .advancedAI: "Gemini helps when on-device AI can't, like answering questions about your whole network."
        }
    }

    var symbol: String {
        switch self {
        case .contacts: "person.crop.circle.fill"
        case .icloud: "icloud.fill"
        case .circles: "circle.hexagongrid.fill"
        case .notifications: "bell.badge.fill"
        case .calendar: "calendar"
        case .reminders: "checklist"
        case .callerID: "phone.badge.waveform.fill"
        case .widgets: "square.grid.2x2.fill"
        case .shortcuts: "square.stack.3d.forward.dottedline.fill"
        case .focus: "moon.fill"
        case .liveActivities: "platter.filled.bottom.iphone"
        case .backup: "icloud.and.arrow.up.fill"
        case .webUpdates: "globe"
        case .advancedAI: "sparkles"
        }
    }

    var tint: Color {
        switch self {
        case .contacts: .gray
        case .icloud: .blue
        case .circles: .pink
        case .notifications: .red
        case .calendar: .red
        case .reminders: .orange
        case .callerID: .green
        case .widgets: .indigo
        case .shortcuts: .purple
        case .focus: .indigo
        case .liveActivities: .teal
        case .backup: .cyan
        case .webUpdates: .mint
        case .advancedAI: .purple
        }
    }

    /// Items shown on the For You checklist, in order.
    /// The few setup steps that pay off immediately. Everything else lives in Connected apps.
    static let checklist: [IntegrationKind] = [.contacts, .circles, .notifications, .calendar, .widgets]
}

enum IntegrationStatus: Equatable {
    case on
    case off
    /// The user turned it on but something is broken (permission revoked, signed out…).
    case attention(String)
    case checking
    /// Not possible in this version (e.g. a cloud service isn't configured). Never offers a toggle.
    case unavailable(String)
    /// Needs Premium.
    case locked

    var label: String {
        switch self {
        case .on: "On"
        case .off: "Off"
        case .attention: "Needs attention"
        case .checking: "Checking…"
        case .unavailable: "Coming soon"
        case .locked: "Premium"
        }
    }

    var color: Color {
        switch self {
        case .on: .green
        case .off: .secondary
        case .attention: .orange
        case .checking: .secondary
        case .unavailable: .secondary
        case .locked: .orange
        }
    }

    var symbol: String {
        switch self {
        case .on: "checkmark.circle.fill"
        case .off: "circle"
        case .attention: "exclamationmark.triangle.fill"
        case .checking: "ellipsis.circle"
        case .unavailable: "clock"
        case .locked: "crown.fill"
        }
    }

    var isOn: Bool { self == .on }
    var needsAttention: Bool { if case .attention = self { true } else { false } }
    var isUnavailable: Bool { if case .unavailable = self { true } else { false } }
    /// Explanation for unavailable items.
    var reason: String? { if case .unavailable(let r) = self { r } else { nil } }
}

@MainActor
@Observable
final class SetupCenter {
    static let shared = SetupCenter()

    private(set) var statuses: [IntegrationKind: IntegrationStatus] = [:]
    private(set) var lastRefresh: Date?

    var checklistDismissed: Bool {
        didSet { UserDefaults.standard.set(checklistDismissed, forKey: "setupChecklistDismissed") }
    }

    init() {
        checklistDismissed = UserDefaults.standard.bool(forKey: "setupChecklistDismissed")
    }

    func status(_ kind: IntegrationKind) -> IntegrationStatus { statuses[kind] ?? .checking }

    var checklistProgress: (done: Int, total: Int) {
        let items = IntegrationKind.checklist.filter { !status($0).isUnavailable }
        return (items.filter { status($0).isOn }.count, items.count)
    }

    var checklistComplete: Bool { checklistProgress.done == checklistProgress.total }

    /// Things the user turned on that are now broken, most important first.
    var attention: [(IntegrationKind, String)] {
        IntegrationKind.allCases.compactMap { k in
            if case .attention(let msg) = status(k) { return (k, msg) }
            return nil
        }
    }

    // MARK: Manual completion flags (things iOS can't report)

    static func markDone(_ kind: IntegrationKind) {
        UserDefaults.standard.set(true, forKey: "setupDone.\(kind.rawValue)")
    }

    static func isMarkedDone(_ kind: IntegrationKind) -> Bool {
        UserDefaults.standard.bool(forKey: "setupDone.\(kind.rawValue)")
    }

    // MARK: Refresh

    func refresh() async {
        let prefs = Preferences.shared
        var s: [IntegrationKind: IntegrationStatus] = [:]

        // Contacts
        switch AppleContactsSync.authorizationStatus {
        case .authorized, .limited: s[.contacts] = .on
        case .denied, .restricted: s[.contacts] = .attention("Contacts access is off in iOS Settings")
        default: s[.contacts] = .off
        }

        // iCloud
        if !PersistenceController.shared.cloudKitEnabled {
            s[.icloud] = .off
        } else {
            let account = SyncCoordinator.shared.accountStatus
            switch account {
            case .available: s[.icloud] = .on
            case .noAccount: s[.icloud] = .attention("Sign in to iCloud to sync your devices")
            case .restricted, .temporarilyUnavailable: s[.icloud] = .attention("iCloud is unavailable right now")
            default: s[.icloud] = .checking
            }
        }

        // Circles: at least 5 people sorted, or fewer if that's everyone.
        let ctx = PersistenceController.shared.viewContext
        let people = DataStore.allPeople(in: ctx)
        let sorted = people.filter { $0.accessLevel != nil }.count
        s[.circles] = (sorted >= 5 || (sorted > 0 && sorted == people.count)) ? .on : .off

        // Notifications
        let notif = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        switch notif {
        case .authorized, .provisional, .ephemeral:
            s[.notifications] = prefs.dateReminders ? .on : .off
        case .denied:
            s[.notifications] = prefs.dateReminders ? .attention("Notifications are off in iOS Settings") : .off
        default:
            s[.notifications] = .off
        }

        // Calendar
        let calendarAccess = CalendarService.shared.hasAccess
        if prefs.calendarEnabled {
            s[.calendar] = calendarAccess ? .on : .attention("Calendar access is off in iOS Settings")
        } else {
            s[.calendar] = .off
        }

        // Reminders
        if RemindersBridge.isEnabled {
            s[.reminders] = EKEventStore.authorizationStatus(for: .reminder) == .fullAccess ? .on : .attention("Reminders access is off in iOS Settings")
        } else {
            s[.reminders] = .off
        }

        // Caller ID
        let caller = await IntegrationsSettingsSection.callerIDStatus()
        if caller == .enabled {
            UserDefaults.standard.set(true, forKey: "callerIDWasEnabled")
            s[.callerID] = .on
        } else if caller == .disabled, UserDefaults.standard.bool(forKey: "callerIDWasEnabled") {
            s[.callerID] = .attention("Caller ID is off in iOS Settings")
        } else {
            s[.callerID] = .off
        }

        // Widgets: iOS reports which Contax widgets are installed.
        let widgets = (try? await WidgetCenter.shared.currentConfigurations()) ?? []
        s[.widgets] = widgets.isEmpty ? .off : .on

        // Shortcuts / Focus: iOS can't tell us, so rely on use or the user's tick.
        s[.shortcuts] = Self.isMarkedDone(.shortcuts) ? .on : .off
        s[.focus] = (FocusFilterState.activeCircleNames != nil || FocusFilterState.pauseNudges || Self.isMarkedDone(.focus)) ? .on : .off

        // Live Activities (meeting briefs)
        let activitiesAllowed = ActivityAuthorizationInfo().areActivitiesEnabled
        if LiveActivityController.meetingBriefsEnabled {
            s[.liveActivities] = activitiesAllowed ? (prefs.calendarEnabled ? .on : .attention("Connect Calendar so Contax knows who you're meeting")) : .attention("Live Activities are off for Contax in iOS Settings")
        } else {
            s[.liveActivities] = .off
        }

        // iCloud Drive backup
        if ICloudBackup.isEnabled {
            if FileManager.default.ubiquityIdentityToken == nil {
                s[.backup] = .attention("Sign in to iCloud Drive to keep backups")
            } else if let last = ICloudBackup.lastBackup, last < Calendar.current.date(byAdding: .day, value: -14, to: .now)! {
                s[.backup] = .attention("Last backup was \(last.formatted(.relative(presentation: .named)))")
            } else {
                s[.backup] = ICloudBackup.lastBackup == nil ? .off : .on
            }
        } else {
            s[.backup] = .off
        }

        // Web updates (Exa, Premium)
        if !PremiumStore.shared.isPremium {
            s[.webUpdates] = .locked
        } else {
            s[.webUpdates] = EnrichmentService.hasConsent ? .on : .off
        }

        // Advanced AI (Gemini fallback): needs the cloud service configured, then Premium, then the user's OK.
        if !ContaxCloud.firebaseConfigured {
            s[.advancedAI] = .unavailable("Advanced AI is on its way. Everything else, including smart search and suggestions, already runs on your iPhone.")
        } else if !PremiumStore.shared.isPremium {
            s[.advancedAI] = .locked
        } else {
            s[.advancedAI] = CloudAI.userEnabled ? .on : .off
        }

        withAnimation(.spring(duration: 0.4)) {
            statuses = s
            lastRefresh = .now
        }
    }

    // MARK: Helpers

    static func openAppSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
    }
}
