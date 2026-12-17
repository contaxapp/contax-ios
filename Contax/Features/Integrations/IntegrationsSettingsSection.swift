import CallKit
import SwiftUI

/// Settings › "Apple integrations": Reminders, Caller ID, Focus, Travel, iCloud Drive backups,
/// Live Activities, card swap and the Share extension. Drop into a List/Form.
struct IntegrationsSettingsSection: View {
    @Environment(\.managedObjectContext) private var ctx
    @Environment(AppRouter.self) private var router

    @State private var remindersOn = RemindersBridge.isEnabled
    @State private var callerIDStatus: CXCallDirectoryManager.EnabledStatus = .unknown
    @State private var travelOn = TravelMonitor.isEnabled
    @State private var briefsOn = LiveActivityController.meetingBriefsEnabled
    @State private var backupOn = ICloudBackup.isEnabled
    @State private var lastBackup = ICloudBackup.lastBackup
    @State private var backingUp = false
    @State private var backups: [ICloudBackup.Backup] = []
    @State private var restoreTarget: ICloudBackup.Backup?
    @State private var message: String?

    var body: some View {
        Group {
            Section {
                Toggle(isOn: $remindersOn) {
                    Label { rowText("Reminders", "Follow-ups appear in a “Contax” list") } icon: { icon("checklist", .orange) }
                }
                .onChange(of: remindersOn) { _, on in
                    if on {
                        Task {
                            let ok = await RemindersBridge.enable(in: ctx)
                            if !ok { remindersOn = false; message = "Allow Contax to use Reminders in Settings › Privacy & Security › Reminders." }
                        }
                    } else {
                        RemindersBridge.isEnabled = false
                    }
                }
                Toggle(isOn: $briefsOn) {
                    Label { rowText("Meeting briefs", "A Live Activity before meetings with people you know") } icon: { icon("calendar.badge.clock", .red) }
                }
                .onChange(of: briefsOn) { _, on in
                    LiveActivityController.meetingBriefsEnabled = on
                    if !on { LiveActivityController.endMeetingBrief() } else { LiveActivityController.refreshMeetingBrief(in: ctx) }
                }
                HStack {
                    Label { rowText("Caller ID", callerIDText) } icon: { icon("phone.badge.waveform.fill", .green) }
                    Spacer()
                    if callerIDStatus != .enabled {
                        Button("Set up") { openSettings() }.font(.subheadline.weight(.semibold))
                    } else {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    }
                }
                Toggle(isOn: $travelOn) {
                    Label { rowText("Travel alerts", "When you land somewhere, see who you know there") } icon: { icon("airplane", .indigo) }
                }
                .onChange(of: travelOn) { _, on in TravelMonitor.shared.setEnabled(on) }
            } header: {
                Text("Apple integrations")
            } footer: {
                Text("Caller ID labels numbers that aren't saved in Contacts — like number-only people and teammates' shared contacts. Turn it on in Settings › Apps › Phone › Call Blocking & Identification.")
            }

            Section {
                Toggle(isOn: $backupOn) {
                    Label { rowText("Weekly iCloud Drive backup", lastBackupText) } icon: { icon("icloud.and.arrow.up.fill", .blue) }
                }
                .onChange(of: backupOn) { _, on in ICloudBackup.isEnabled = on }
                Button {
                    Task {
                        backingUp = true
                        defer { backingUp = false }
                        do {
                            try await ICloudBackup.backUpNow(in: ctx)
                            lastBackup = ICloudBackup.lastBackup
                            backups = await ICloudBackup.backups()
                            router.show(toast: "Backed up to iCloud Drive")
                        } catch {
                            message = error.localizedDescription
                        }
                    }
                } label: {
                    HStack {
                        Label("Back up now", systemImage: "arrow.clockwise.icloud")
                        Spacer()
                        if backingUp { ProgressView() }
                    }
                }
                .disabled(backingUp)
                if !backups.isEmpty {
                    Menu {
                        ForEach(backups) { b in
                            Button("\(b.date.formatted(date: .abbreviated, time: .shortened)) · \(b.count) people") { restoreTarget = b }
                        }
                    } label: {
                        Label("Restore from a backup…", systemImage: "clock.arrow.circlepath")
                    }
                }
            } header: {
                Text("Backups")
            } footer: {
                Text("Backups live in Files › iCloud Drive › Contax › Backups as a vCard you can open anywhere, plus a full Contax copy for restoring.")
            }

            Section {
                Button { router.sheet = .nearbySwap } label: {
                    Label { rowText("Swap cards nearby", "Exchange cards with another Contax user, no internet needed") } icon: { icon("wave.3.right", .teal) }
                }
                .foregroundStyle(.primary)
                Button { router.push(.peopleMap) } label: {
                    Label { rowText("People map", "See where everyone you know lives") } icon: { icon("map.fill", .green) }
                }
                .foregroundStyle(.primary)
                DisclosureGroup {
                    Text("In any app, tap Share and choose Contax to save a business-card photo, a LinkedIn profile, a vCard or a note about someone. It's waiting for you the next time you open Contax.")
                        .font(.footnote).foregroundStyle(.secondary)
                } label: {
                    Label { rowText("Share to Contax", "Save people from any app") } icon: { icon("square.and.arrow.down.fill", .purple) }
                }
                DisclosureGroup {
                    Text("Add Contax to a Focus in Settings › Focus › (your Focus) › Focus Filters. Choose which circles Contax nudges you about, or pause nudges entirely.")
                        .font(.footnote).foregroundStyle(.secondary)
                    if let names = FocusFilterState.activeCircleNames {
                        Text("Active now: \(ListFormatter.localizedString(byJoining: names))").font(.footnote.weight(.medium))
                    } else if FocusFilterState.pauseNudges {
                        Text("Active now: nudges paused").font(.footnote.weight(.medium))
                    }
                } label: {
                    Label { rowText("Focus filters", "Only see the circles that matter right now") } icon: { icon("moon.fill", .indigo) }
                }
            }
        }
        .task {
            callerIDStatus = await Self.callerIDStatus()
            backups = await ICloudBackup.backups()
        }
        .alert("Contax", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(message ?? "") }
        .confirmationDialog("Restore this backup?", isPresented: Binding(get: { restoreTarget != nil }, set: { if !$0 { restoreTarget = nil } }), titleVisibility: .visible) {
            Button("Restore") {
                guard let b = restoreTarget else { return }
                Task {
                    do {
                        let r = try await ICloudBackup.restore(b, in: ctx)
                        router.show(toast: "Restored · \(r.added) added, \(r.updated) updated")
                    } catch { message = error.localizedDescription }
                }
            }
        } message: {
            Text("People who are missing will be added back and existing people get any missing details. Nothing is deleted.")
        }
    }

    private var callerIDText: String {
        switch callerIDStatus {
        case .enabled: "On · labels numbers that aren't in Contacts"
        case .disabled: "Off · turn on in Phone settings"
        default: "Labels calls from numbers that aren't in Contacts"
        }
    }

    private var lastBackupText: String {
        if let d = lastBackup { return "Last backup \(d.formatted(.relative(presentation: .named)))" }
        return "Keeps your last 8 weeks in Files"
    }

    private func rowText(_ title: String, _ subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
            Text(subtitle).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func icon(_ name: String, _ color: Color) -> some View {
        Image(systemName: name)
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 28, height: 28)
            .background(color.gradient, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }

    private func openSettings() {
        if #available(iOS 18.0, *) {
            CXCallDirectoryManager.sharedInstance.openSettings { _ in }
        } else if let url = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(url)
        }
    }

    static func callerIDStatus() async -> CXCallDirectoryManager.EnabledStatus {
        await withCheckedContinuation { cont in
            CXCallDirectoryManager.sharedInstance.getEnabledStatusForExtension(withIdentifier: CallDirectoryData.extensionIdentifier) { status, _ in
                cont.resume(returning: status)
            }
        }
    }
}
