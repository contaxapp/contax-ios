import AppIntents
import CallKit
import CoreData
import SwiftUI

/// One focused screen to set up a single integration. Opened from the For You checklist,
/// the Integrations hub and the "needs attention" banner. Never sends people into Settings.
struct SetupSheet: View {
    let kind: IntegrationKind
    @Environment(\.dismiss) private var dismiss
    @Environment(\.managedObjectContext) private var ctx
    @Environment(AppRouter.self) private var router
    @Environment(Preferences.self) private var prefs
    @Environment(PremiumStore.self) private var premium
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var setup = SetupCenter.shared
    @State private var working = false
    @State private var justFinished = false
    @State private var showCalendarImport = false

    var body: some View {
        NavigationStack {
            Group {
                if kind.usesFormLayout {
                    // Settings-style content lives in a real Form (never a Form inside a ScrollView,
                    // which clips and fights for scrolling).
                    Form {
                        Section { hero.frame(maxWidth: .infinity).padding(.vertical, Spacing.s) }
                            .listRowBackground(Color.clear)
                        content
                    }
                } else {
                    ScrollView {
                        VStack(spacing: Spacing.l) {
                            hero
                            statusBlock
                            content
                        }
                        .padding(.horizontal, Spacing.l)
                        .padding(.vertical, Spacing.m)
                        .frame(maxWidth: .infinity)
                    }
                    .background(Color(.systemGroupedBackground))
                }
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .task { await setup.refresh() }
            .onChange(of: setup.status(kind)) { old, new in
                if new.isOn && !old.isOn { justFinished = true }
            }
            .sensoryFeedback(.success, trigger: justFinished)
        }
        .presentationDetents([.large])
    }

    // MARK: Hero

    private var hero: some View {
        let status = setup.status(kind)
        return VStack(spacing: 12) {
            ZStack(alignment: .bottomTrailing) {
                Image(systemName: kind.symbol)
                    .font(.system(size: 34, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 76, height: 76)
                    .background(kind.tint.gradient, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                if status.isOn {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.title2)
                        .foregroundStyle(.white, .green)
                        .offset(x: 8, y: 8)
                        .transition(.scale.combined(with: .opacity))
                }
            }
            .animation(reduceMotion ? nil : .spring(duration: 0.45, bounce: 0.4), value: status.isOn)
            Text(kind.title).font(.title2.weight(.bold)).multilineTextAlignment(.center)
            Text(kind.blurb).font(.body).foregroundStyle(.secondary).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            statusPill(status)
        }
    }

    /// Explains unavailable / Premium states consistently, before any controls.
    @ViewBuilder private var statusBlock: some View {
        let status = setup.status(kind)
        if let reason = status.reason {
            Label { Text(reason) } icon: { Image(systemName: "clock").foregroundStyle(.secondary) }
                .font(.subheadline).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .card(padding: Spacing.m)
        } else if status == .locked {
            VStack(spacing: Spacing.s) {
                HStack { Text("Part of Contax Premium").font(.subheadline.weight(.semibold)); Spacer(); PremiumBadge() }
                primary("See Premium") { dismiss(); router.sheet = .paywall(kind == .advancedAI ? .advancedAI : .enrichment) }
            }
            .card(padding: Spacing.m)
        }
    }

    @ViewBuilder private var statusSections: some View {
        let status = setup.status(kind)
        if let reason = status.reason {
            Section { Label { Text(reason) } icon: { Image(systemName: "clock") }.foregroundStyle(.secondary).font(.subheadline) }
        }
    }

    private func statusPill(_ status: IntegrationStatus) -> some View {
        HStack(spacing: 6) {
            Image(systemName: status.symbol)
            if case .attention(let msg) = status { Text(msg).multilineTextAlignment(.leading) } else { Text(status.label) }
        }
        .font(.footnote.weight(.semibold))
        .foregroundStyle(status.color)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(status.color.opacity(0.12), in: Capsule())
        .contentTransition(.opacity)
    }

    // MARK: Content per integration

    @ViewBuilder private var content: some View {
        switch kind {
        case .contacts: contactsContent
        case .icloud: icloudContent
        case .circles: CircleQuickSort().frame(maxWidth: .infinity)
        case .notifications: notificationsContent
        case .calendar: calendarContent
        case .reminders: remindersContent
        case .callerID: callerIDContent
        case .widgets: widgetsContent
        case .shortcuts: shortcutsContent
        case .focus: focusContent
        case .liveActivities: liveActivitiesContent
        case .backup: backupContent
        case .webUpdates: webUpdatesContent
        case .advancedAI: advancedAIContent
        }
    }

    private var contactsContent: some View {
        VStack(spacing: 14) {
            if AppleContactsSync.authorizationStatus == .notDetermined {
                primary("Allow access to Contacts") {
                    if await AppleContactsSync.shared.requestAccess() {
                        SyncCoordinator.shared.start(persistence: .shared)
                        await SyncCoordinator.shared.syncContacts()
                    }
                }
            } else if !AppleContactsSync.hasAccess {
                primary("Open iOS Settings") { SetupCenter.openAppSettings() }
                hint("Settings › Apps › Contax › Contacts › Full Access")
            } else {
                primary("Sync now") { await SyncCoordinator.shared.syncContacts() }
                Toggle("Keep the Contacts app updated too", isOn: Bindable(prefs).writeBackToContacts)
                    .card(padding: 14)
            }
        }
    }

    private var icloudContent: some View {
        VStack(spacing: 14) {
            if case .attention = setup.status(.icloud) {
                primary("Open iOS Settings") { SetupCenter.openAppSettings() }
                hint("Tap your name at the top of Settings and sign in to iCloud. Contax syncs as soon as you do.")
            } else {
                bullets([
                    ("lock.icloud.fill", "Stored in your private iCloud. Contax has no servers."),
                    ("arrow.triangle.2.circlepath", SyncCoordinator.shared.statusLine),
                ])
            }
        }
    }

    private var notificationsContent: some View {
        VStack(spacing: 14) {
            if setup.status(.notifications).needsAttention {
                primary("Open iOS Settings") { SetupCenter.openAppSettings() }
            } else if !setup.status(.notifications).isOn {
                primary("Turn on reminders") {
                    prefs.dateReminders = true
                    _ = await NotificationScheduler.shared.requestAuthorization()
                    NotificationScheduler.shared.reschedule(force: true)
                }
            }
            VStack(spacing: 0) {
                Toggle("Birthdays & anniversaries", isOn: Bindable(prefs).dateReminders)
                    .padding(.vertical, 8)
                Divider()
                Picker("Remind me", selection: Bindable(prefs).dateReminderLeadDays) {
                    Text("On the day").tag(0)
                    Text("1 day before").tag(1)
                    Text("2 days before").tag(2)
                    Text("1 week before").tag(7)
                }
                .padding(.vertical, 8)
                Divider()
                Toggle("Ask for takeaways after calls", isOn: Bindable(prefs).postCallPrompt)
                    .padding(.vertical, 8)
            }
            .card(padding: 14)
        }
    }

    private var calendarContent: some View {
        VStack(spacing: 14) {
            if setup.status(.calendar).needsAttention {
                primary("Open iOS Settings") { SetupCenter.openAppSettings() }
                hint("Settings › Apps › Contax › Calendars › Full Access")
            } else if !setup.status(.calendar).isOn {
                primary("Connect Calendar") {
                    prefs.calendarEnabled = await CalendarService.shared.requestAccess()
                    if prefs.calendarEnabled { CalendarService.shared.runSignals(in: ctx, force: true) }
                }
            }
            bullets([
                ("calendar.badge.clock", "“Up next” shows who you're meeting, with notes and how you met."),
                ("person.2.fill", "Meetings with people you know count as time together."),
                ("briefcase.fill", "An invite from a new work address suggests a job change."),
            ])
            Toggle("Log meetings automatically", isOn: Binding(get: { CalendarService.autoLogMeetings }, set: { CalendarService.autoLogMeetings = $0 }))
                .card(padding: 14)
            if setup.status(.calendar).isOn {
                Button { showCalendarImport = true } label: {
                    Label("Import people from a calendar event", systemImage: "calendar.badge.plus").frame(maxWidth: .infinity)
                }
                .glassButtonStyle()
                .controlSize(.large)
            }
        }
        .sheet(isPresented: $showCalendarImport) { CalendarImportSheet() }
    }

    private var remindersContent: some View {
        VStack(spacing: 14) {
            if setup.status(.reminders).needsAttention {
                primary("Open iOS Settings") { SetupCenter.openAppSettings() }
            } else if !setup.status(.reminders).isOn {
                primary("Use the Reminders app") { _ = await RemindersBridge.enable(in: ctx) }
            } else {
                Button("Turn off", role: .destructive) { RemindersBridge.isEnabled = false; Task { await setup.refresh() } }
            }
            hint("Your Contax follow-ups appear in a “Contax” list, and ticking them off in Reminders ticks them off here.")
        }
    }

    private var callerIDContent: some View {
        VStack(spacing: 14) {
            if !setup.status(.callerID).isOn {
                primary("Open Phone settings") {
                    CXCallDirectoryManager.sharedInstance.openSettings { _ in }
                }
            }
            steps([
                "Open Settings › Apps › Phone",
                "Tap Call Blocking & Identification",
                "Turn on Contax",
            ])
            hint("Labels calls from numbers that aren't saved in Contacts, like number-only people and teammates' shared contacts.")
        }
    }

    private var widgetsContent: some View {
        VStack(spacing: 14) {
            WidgetIllustration()
            steps([
                "Touch and hold an empty spot on your Home Screen",
                "Tap Edit, then Add Widget",
                "Search for Contax and pick a widget",
            ])
            hint("Lock Screen and Control Center have Contax widgets too: add one from the same places.")
        }
    }

    private var shortcutsContent: some View {
        VStack(spacing: 14) {
            ShortcutsLink().shortcutsLinkStyle(.automaticOutline)
            bullets([
                ("quote.bubble.fill", "“Add a contact in Contax”"),
                ("quote.bubble.fill", "“When did I last talk to Priya in Contax”"),
                ("quote.bubble.fill", "“Remember Priya's coffee order in Contax”"),
            ])
            NavigationLink { TrackMessagesGuideSheet() } label: {
                Label("Track messages automatically", systemImage: "bolt.badge.automatic")
                    .frame(maxWidth: .infinity)
            }
            .glassButtonStyle()
            doneButton(.shortcuts, "I've tried it")
        }
    }

    private var focusContent: some View {
        VStack(spacing: 14) {
            steps([
                "Open Settings › Focus and pick a Focus",
                "Under Focus Filters, tap Add Filter",
                "Choose Contax and the circles to show",
            ])
            primary("Open iOS Settings") { SetupCenter.openAppSettings() }
            doneButton(.focus, "I've added it")
        }
    }

    private var liveActivitiesContent: some View {
        VStack(spacing: 14) {
            Toggle("Meeting briefs on the Lock Screen", isOn: Binding(
                get: { LiveActivityController.meetingBriefsEnabled },
                set: { on in
                    LiveActivityController.meetingBriefsEnabled = on
                    if on { LiveActivityController.refreshMeetingBrief(in: ctx) } else { LiveActivityController.endMeetingBrief() }
                    Task { await setup.refresh() }
                }))
                .card(padding: 14)
            if !prefs.calendarEnabled {
                hint("Briefs need your calendar to know who you're meeting.")
                Button("Connect Calendar") { Task { prefs.calendarEnabled = await CalendarService.shared.requestAccess(); await setup.refresh() } }
                    .glassButtonStyle()
            }
            if setup.status(.liveActivities).needsAttention {
                primary("Open iOS Settings") { SetupCenter.openAppSettings() }
            }
        }
    }

    private var backupContent: some View {
        VStack(spacing: 14) {
            Toggle("Weekly backup", isOn: Binding(get: { ICloudBackup.isEnabled }, set: { ICloudBackup.isEnabled = $0; Task { await setup.refresh() } }))
                .card(padding: 14)
            primary("Back up now") { try? await ICloudBackup.backUpNow(in: ctx) }
            hint("Find it in Files › iCloud Drive › Contax › Backups. The last 8 weeks are kept.")
        }
    }

    @ViewBuilder private var webUpdatesContent: some View {
        VStack(spacing: 14) {
            if !premium.isPremium {
                // The Premium call to action is shown once, by `statusBlock`.
                EmptyView()
            } else if !EnrichmentService.hasConsent {
                bullets([
                    ("paperplane.fill", "Only a person's name, company and city are sent to search public profiles."),
                    ("hand.raised.fill", "Nothing is changed without you. Updates wait for your OK."),
                ])
                primary("Turn on web updates") { EnrichmentService.hasConsent = true }
            } else {
                Button("Turn off web updates", role: .destructive) { EnrichmentService.hasConsent = false; Task { await setup.refresh() } }
            }
        }
    }

    @ViewBuilder private var advancedAIContent: some View {
        IntelligenceSettingsSection()
            .onDisappear { Task { await setup.refresh() } }
    }

    // MARK: Building blocks

    private func primary(_ title: String, action: @escaping () async -> Void) -> some View {
        Button {
            Task {
                working = true
                await action()
                await setup.refresh()
                working = false
            }
        } label: {
            HStack {
                if working { ProgressView().tint(.white) }
                Text(title).font(.headline)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
        }
        .prominentButtonStyle()
        .controlSize(.large)
        .disabled(working)
    }

    private func doneButton(_ kind: IntegrationKind, _ title: String) -> some View {
        Button {
            SetupCenter.markDone(kind)
            Task { await setup.refresh() }
        } label: {
            Label(title, systemImage: "checkmark").frame(maxWidth: .infinity)
        }
        .glassButtonStyle()
        .disabled(setup.status(kind).isOn)
    }

    private func hint(_ text: String) -> some View {
        Text(text).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
    }

    private func bullets(_ items: [(String, String)]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(items, id: \.1) { item in
                Label { Text(item.1) } icon: { Image(systemName: item.0).foregroundStyle(kind.tint) }
            }
        }
        .font(.subheadline)
        .card(padding: 16)
    }

    private func steps(_ items: [String]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(Array(items.enumerated()), id: \.offset) { i, text in
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text("\(i + 1)")
                        .font(.footnote.weight(.bold)).foregroundStyle(.white)
                        .frame(width: 24, height: 24)
                        .background(kind.tint.gradient, in: Circle())
                    Text(text).font(.subheadline)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card(padding: 16)
    }
}

/// Quick way to sort people into circles without leaving the setup sheet.
private struct CircleQuickSort: View {
    @Environment(\.managedObjectContext) private var ctx
    @FetchRequest(sortDescriptors: [NSSortDescriptor(key: "lastContactedAt", ascending: false)], predicate: DataStore.activePeoplePredicate)
    private var people: FetchedResults<Person>
    @State private var setup = SetupCenter.shared

    private var circles: [ContactGroup] { DataStore.groups(in: ctx, kind: .accessLevel) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Start with the people you talk to most.").font(.subheadline).foregroundStyle(.secondary)
            VStack(spacing: 0) {
                ForEach(Array(people.prefix(15).enumerated()), id: \.element.objectID) { idx, p in
                    HStack(spacing: 12) {
                        AvatarView(person: p, size: 36)
                        Text(p.displayName).font(.subheadline.weight(.medium)).lineLimit(1)
                        Spacer()
                        Menu {
                            ForEach(circles) { g in
                                Button { assign(p, g) } label: { Label(g.displayName, systemImage: g.symbol) }
                            }
                            Button("No circle") { assign(p, nil) }
                        } label: {
                            if let level = p.accessLevel {
                                Chip(title: level.displayName, symbol: level.symbol, tint: level.color, selected: true)
                            } else {
                                Chip(title: "Choose", symbol: "plus", tint: .secondary)
                            }
                        }
                    }
                    .padding(.vertical, 8)
                    if idx < min(people.count, 15) - 1 { Divider().padding(.leading, 48) }
                }
            }
            .card(padding: 12)
        }
    }

    private func assign(_ p: Person, _ g: ContactGroup?) {
        DataStore.setAccessLevel(g, for: p)
        ctx.saveIfNeeded()
        Task { await setup.refresh() }
    }
}

/// A tiny Home Screen mock showing where a Contax widget goes.
private struct WidgetIllustration: View {
    var body: some View {
        RoundedRectangle(cornerRadius: 28, style: .continuous)
            .fill(LinearGradient(colors: [.indigo.opacity(0.35), .teal.opacity(0.35)], startPoint: .topLeading, endPoint: .bottomTrailing))
            .frame(height: 170)
            .overlay {
                HStack(spacing: 14) {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("Upcoming", systemImage: "gift.fill").font(.caption.weight(.semibold)).foregroundStyle(.pink)
                        Text("Priya · tomorrow").font(.caption2)
                        Text("Gabe · in 4 days").font(.caption2).foregroundStyle(.secondary)
                    }
                    .padding(12)
                    .frame(width: 130, height: 130, alignment: .topLeading)
                    .background(.background, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                    VStack(spacing: 14) {
                        ForEach(0..<2) { _ in
                            HStack(spacing: 14) {
                                ForEach(0..<2) { _ in
                                    RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.white.opacity(0.5)).frame(width: 44, height: 44)
                                }
                            }
                        }
                    }
                }
            }
            .accessibilityHidden(true)
    }
}

extension IntegrationKind {
    /// Kinds whose setup content is a list of settings rows render inside a Form.
    var usesFormLayout: Bool { self == .advancedAI }
}
