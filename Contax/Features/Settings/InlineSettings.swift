import SwiftUI
import UserNotifications

/// "Adjust rhythm" for one person, usable inside any Menu (reconnect rows, Moments, person screen).
struct RhythmMenu: View {
    @ObservedObject var person: Person
    var title: String = "Adjust rhythm"
    @Environment(\.managedObjectContext) private var ctx

    var body: some View {
        Menu {
            Picker(title, selection: Binding(
                get: { Int(person.reconnectDays) },
                set: { person.reconnectDays = Int16($0); person.snoozedUntil = nil; ctx.saveIfNeeded() })) {
                if let level = person.accessLevel {
                    Text("\(level.displayName) default · \(GroupCadence.label(Int(level.reconnectDays)).lowercased())").tag(0)
                } else {
                    Text("No reminders").tag(0)
                }
                ForEach([7, 14, 30, 60, 90, 180, 365], id: \.self) { d in Text(GroupCadence.label(d)).tag(d) }
                Text("Never").tag(Int(FamilySignals.noCadence))
            }
        } label: {
            Label(title, systemImage: "metronome")
        }
    }
}

/// Inline cadence control for a circle (group headers and context menus).
struct CircleCadencePicker: View {
    @ObservedObject var group: ContactGroup
    @Environment(\.managedObjectContext) private var ctx

    var body: some View {
        Picker(selection: Binding(
            get: { Int(group.reconnectDays) },
            set: { group.reconnectDays = Int16($0); ctx.saveIfNeeded(); SyncCoordinator.shared.scheduleDerivedRefresh() })) {
            ForEach(GroupCadence.options, id: \.self) { d in Text(GroupCadence.label(d)).tag(d) }
        } label: {
            Label("Check in", systemImage: "metronome")
        }
    }
}

/// Section layout editor shown as a sheet from the person screen ("Customise this layout").
struct LayoutEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            ContactTemplateSettingsView()
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}

/// Notification settings as a sheet, opened from cards that send notifications.
struct NotificationSettingsSheet: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            NotificationSettingsView()
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
    }
}

/// Asks for notification permission the first time something needs it (a birthday was added,
/// a reminder was set) — never up front.
@MainActor
enum JustInTime {
    static func notificationsIfNeeded() {
        Task {
            let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
            guard status == .notDetermined else { return }
            if await NotificationScheduler.shared.requestAuthorization() { NotificationScheduler.shared.reschedule(force: true) }
        }
    }
}
