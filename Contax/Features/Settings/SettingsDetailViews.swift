import CloudKit
import Contacts
import CoreData
import SwiftUI
import UserNotifications

// MARK: - Sync

struct SyncSettingsView: View {
    @Environment(Preferences.self) private var prefs
    @Environment(SyncCoordinator.self) private var sync
    @State private var confirmReset = false

    var body: some View {
        @Bindable var prefs = prefs
        List {
            Section {
                LabeledContent("Status", value: sync.statusLine)
                LabeledContent("iCloud account", value: accountText)
                if let e = sync.lastCloudImport { LabeledContent("Last received", value: e.formatted(.relative(presentation: .named))) }
                if let e = sync.lastCloudExport { LabeledContent("Last sent", value: e.formatted(.relative(presentation: .named))) }
                if let err = sync.cloudError { Text(err).font(.caption).foregroundStyle(.red) }
            } header: {
                Text("iCloud")
            } footer: {
                Text("People, groups, notes and history sync across your devices through your private iCloud database. Contax has no servers.")
            }

            Section {
                LabeledContent("Access", value: accessText)
                if sync.contactsAccess == .denied || sync.contactsAccess == .restricted || sync.contactsAccess == .notDetermined {
                    Button(sync.contactsAccess == .notDetermined ? "Allow access to Contacts" : "Open Settings") {
                        if sync.contactsAccess == .notDetermined {
                            Task {
                                _ = await AppleContactsSync.shared.requestAccess()
                                sync.contactsAccess = AppleContactsSync.authorizationStatus
                                await sync.syncContacts()
                            }
                        } else if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    }
                }
                Toggle("Write changes back to Contacts", isOn: $prefs.writeBackToContacts)
                Toggle("Sync notes to Contacts", isOn: $prefs.syncNotesToContacts)
                Toggle("Delete from Contacts when deleted here", isOn: $prefs.propagateDeletes)
                    .disabled(!prefs.writeBackToContacts)
                Button {
                    Task { await sync.syncContacts() }
                } label: {
                    HStack {
                        Text("Sync with Contacts now")
                        if sync.phase == .syncing { Spacer(); ProgressView() }
                    }
                }
                .disabled(!AppleContactsSync.hasAccess || sync.phase == .syncing)
                if let baseline = AppleContactsSync.baselineDate {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Tracking new contacts since \(baseline.formatted(date: .abbreviated, time: .omitted))").font(.subheadline)
                        Text("iOS doesn't record when contacts were added, so Contax tracks “date added” from your first sync on. Earlier contacts show as “Before Contax”.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                if let r = sync.lastReport, let d = sync.lastContactsSync {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Last sync \(d.formatted(.relative(presentation: .named)))").font(.subheadline)
                        Text(r.description).font(.caption).foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("Apple Contacts")
            } footer: {
                Text("Contax keeps the Contacts app in sync so other apps always see up-to-date info. Notes sync requires Apple's contacts-notes entitlement; leave it off unless your build has it.")
            }

            Section {
                Button("Reset Contacts links", role: .destructive) { confirmReset = true }
            } footer: {
                Text("Forgets how people on this device are linked to Contacts records. The next sync re-matches them by phone, email and name. No data is deleted.")
            }
        }
        .navigationTitle("iCloud & Contacts")
        .confirmationDialog("Reset links?", isPresented: $confirmReset, titleVisibility: .visible) {
            Button("Reset and re-match", role: .destructive) {
                ContactLinkStore.shared.reset()
                Task { await sync.syncContacts() }
            }
        }
        .task {
            await sync.refreshAccountStatus()
            sync.contactsAccess = AppleContactsSync.authorizationStatus
        }
    }

    private var accountText: String {
        switch sync.accountStatus {
        case .available: "Signed in"
        case .noAccount: "Not signed in"
        case .restricted: "Restricted"
        case .temporarilyUnavailable: "Temporarily unavailable"
        default: "Checking…"
        }
    }

    private var accessText: String {
        switch sync.contactsAccess {
        case .authorized: "Full access"
        case .limited: "Selected contacts"
        case .denied: "Denied"
        case .restricted: "Restricted"
        case .notDetermined: "Not asked yet"
        @unknown default: "Unknown"
        }
    }
}

// MARK: - Circles

struct CirclesSettingsView: View {
    @Environment(Preferences.self) private var prefs
    @Environment(AppRouter.self) private var router
    @FetchRequest(sortDescriptors: [NSSortDescriptor(key: "accessRank", ascending: true)],
                  predicate: NSPredicate(format: "kindRaw == %d", GroupKind.accessLevel.rawValue))
    private var levels: FetchedResults<ContactGroup>

    var body: some View {
        @Bindable var prefs = prefs
        List {
            Section {
                Toggle("Show circles", isOn: $prefs.showAccessLevels)
                Toggle("Get back in touch suggestions", isOn: $prefs.reconnectSuggestions)
            } footer: {
                Text("Circles sort people by how close you are. Each circle has a check-in rhythm used for “Get back in touch”.")
            }
            Section("Your circles") {
                ForEach(levels) { g in
                    Button { router.sheet = .editGroup(g.objectID) } label: {
                        HStack(spacing: 12) {
                            GroupIcon(group: g, size: 36)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(g.displayName).foregroundStyle(.primary)
                                Text(g.reconnectDays > 0 ? "Check in every \(g.reconnectDays) days · \(g.memberCount) people" : "No reminders · \(g.memberCount) people")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .navigationTitle("Circles")
    }
}

// MARK: - Contact template

struct ContactTemplateSettingsView: View {
    @Environment(Preferences.self) private var prefs

    var body: some View {
        List {
            Section {
                ForEach(prefs.sectionOrder) { section in
                    Toggle(isOn: Binding(
                        get: { !prefs.hiddenSections.contains(section) },
                        set: { visible in
                            if visible { prefs.hiddenSections.remove(section) } else { prefs.hiddenSections.insert(section) }
                        })) {
                        Label(section.title, systemImage: section.symbol)
                    }
                }
                .onMove { from, to in prefs.sectionOrder.move(fromOffsets: from, toOffset: to) }
            } header: {
                Text("Sections")
            } footer: {
                Text("Choose what you see on each person and in what order. Drag to reorder. This layout syncs to your other devices.")
            }
            Section {
                Button("Reset to default") {
                    prefs.sectionOrder = PersonSection.allCases
                    prefs.hiddenSections = []
                }
            }
        }
        .environment(\.editMode, .constant(.active))
        .navigationTitle("Contact layout")
    }
}

// MARK: - Intro templates

struct IntroTemplatesView: View {
    @Environment(\.managedObjectContext) private var ctx
    @FetchRequest(sortDescriptors: [NSSortDescriptor(key: "createdAt", ascending: true)])
    private var templates: FetchedResults<IntroTemplate>

    var body: some View {
        List {
            Section {
                ForEach(templates) { t in
                    NavigationLink { IntroTemplateEditor(template: t) } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(t.name?.isEmpty == false ? t.name! : "Untitled")
                                if t.isDefault { Chip(title: "Default", tint: .accentColor) }
                            }
                            Text(t.body ?? "").font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                    }
                }
                .onDelete { idx in
                    idx.map { templates[$0] }.forEach(ctx.delete)
                    ctx.saveIfNeeded()
                }
            } footer: {
                Text("Use tokens like {{a.first}}, {{b.first}}, {{a.role}}, {{b.company}} and {{me.first}}. Every intro can still be edited before sending.")
            }
        }
        .navigationTitle("Introduction templates")
        .toolbar {
            Button {
                let t = IntroTemplate(context: ctx)
                t.name = "New template"
                t.subject = "Intro: {{a.first}} <> {{b.first}}"
                t.body = "Hi {{a.first}} and {{b.first}},\n\n"
                ctx.saveIfNeeded()
            } label: { Image(systemName: "plus") }
            .accessibilityLabel("New template")
        }
    }
}

private struct IntroTemplateEditor: View {
    @ObservedObject var template: IntroTemplate
    @Environment(\.managedObjectContext) private var ctx
    @FetchRequest(sortDescriptors: []) private var all: FetchedResults<IntroTemplate>

    private let tokens = ["{{a.first}}", "{{b.first}}", "{{a.role}}", "{{b.role}}", "{{a.company}}", "{{b.company}}", "{{me.first}}"]

    var body: some View {
        Form {
            Section("Name") {
                TextField("Name", text: Binding(get: { template.name ?? "" }, set: { template.name = $0 }))
                Toggle("Use by default", isOn: Binding(get: { template.isDefault }, set: { on in
                    if on { all.forEach { $0.isDefault = false } }
                    template.isDefault = on
                }))
            }
            Section("Subject") {
                TextField("Subject", text: Binding(get: { template.subject ?? "" }, set: { template.subject = $0 }))
            }
            Section {
                TextEditor(text: Binding(get: { template.body ?? "" }, set: { template.body = $0 }))
                    .frame(minHeight: 200)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack {
                        ForEach(tokens, id: \.self) { t in
                            Button { template.body = (template.body ?? "") + t } label: { Chip(title: t) }
                                .buttonStyle(.plain)
                        }
                    }
                }
            } header: {
                Text("Message")
            } footer: {
                Text("Tap a token to insert it. {{a.role}} becomes “ (Designer at Figma)” when known.")
            }
        }
        .navigationTitle(template.name ?? "Template")
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear { ctx.saveIfNeeded() }
    }
}

// MARK: - Me profiles

struct MeProfilesView: View {
    @Environment(\.managedObjectContext) private var ctx
    @FetchRequest(sortDescriptors: [NSSortDescriptor(key: "sortOrder", ascending: true)])
    private var profiles: FetchedResults<MeProfile>

    var body: some View {
        List {
            Section {
                ForEach(profiles) { p in
                    NavigationLink { MeProfileEditor(profile: p) } label: {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(p.name ?? "Profile")
                                Text(p.fields.sorted { $0.rawValue < $1.rawValue }.map(\.title).joined(separator: ", "))
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                        } icon: {
                            Image(systemName: p.symbolName ?? "person.crop.circle")
                        }
                    }
                }
                .onDelete { idx in
                    idx.map { profiles[$0] }.forEach(ctx.delete)
                    ctx.saveIfNeeded()
                }
            } footer: {
                Text("Share different versions of your card depending on the moment — professional at a conference, personal at a party.")
            }
        }
        .navigationTitle("My card profiles")
        .toolbar {
            Button {
                let p = MeProfile(context: ctx)
                p.name = "New profile"
                p.symbolName = "person.crop.circle"
                p.fields = [.name, .photo]
                p.sortOrder = Int16(profiles.count)
                ctx.saveIfNeeded()
            } label: { Image(systemName: "plus") }
            .accessibilityLabel("New profile")
        }
    }
}

private struct MeProfileEditor: View {
    @ObservedObject var profile: MeProfile
    @Environment(\.managedObjectContext) private var ctx
    private let symbols = ["person.crop.circle", "briefcase.fill", "party.popper.fill", "graduationcap.fill", "figure.run", "heart.fill", "star.fill"]

    var body: some View {
        Form {
            Section("Name") {
                TextField("Name", text: Binding(get: { profile.name ?? "" }, set: { profile.name = $0 }))
                Picker("Icon", selection: Binding(get: { profile.symbolName ?? "person.crop.circle" }, set: { profile.symbolName = $0 })) {
                    ForEach(symbols, id: \.self) { Image(systemName: $0).tag($0) }
                }
                .pickerStyle(.navigationLink)
            }
            Section("Included in this card") {
                ForEach(ProfileField.allCases) { f in
                    Toggle(f.title, isOn: Binding(get: { profile.fields.contains(f) }, set: { on in
                        var s = profile.fields
                        if on { s.insert(f) } else { s.remove(f) }
                        profile.fields = s
                    }))
                }
            }
        }
        .navigationTitle(profile.name ?? "Profile")
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear { ctx.saveIfNeeded() }
    }
}

// MARK: - Notifications

struct NotificationSettingsView: View {
    @Environment(Preferences.self) private var prefs
    @State private var authorized: UNAuthorizationStatus = .notDetermined

    var body: some View {
        @Bindable var prefs = prefs
        Form {
            if authorized != .authorized && authorized != .provisional {
                Section {
                    Button("Allow notifications") {
                        Task {
                            _ = await NotificationScheduler.shared.requestAuthorization()
                            await refresh()
                            NotificationScheduler.shared.reschedule(force: true)
                        }
                    }
                } footer: {
                    Text(authorized == .denied ? "Notifications are off for Contax. Turn them on in the Settings app." : "Contax only sends notifications you choose below.")
                }
            }
            Section {
                Toggle("Birthdays & anniversaries", isOn: $prefs.dateReminders)
                Picker("Remind me", selection: $prefs.dateReminderLeadDays) {
                    Text("On the day").tag(0)
                    Text("1 day before").tag(1)
                    Text("2 days before").tag(2)
                    Text("3 days before").tag(3)
                    Text("1 week before").tag(7)
                }
                .disabled(!prefs.dateReminders)
                Picker("At", selection: $prefs.reminderHour) {
                    ForEach(6..<23) { h in
                        Text(Calendar.current.date(bySettingHour: h, minute: 0, second: 0, of: .now)!.formatted(date: .omitted, time: .shortened)).tag(h)
                    }
                }
                .disabled(!prefs.dateReminders)
            } header: { Text("Important dates") }
            Section {
                Toggle("Ask for takeaways after calls", isOn: $prefs.postCallPrompt)
            } footer: {
                Text("After you call someone from Contax, you'll get a nudge to jot down key takeaways while they're fresh.")
            }
        }
        .navigationTitle("Notifications")
        .task { await refresh() }
    }

    private func refresh() async {
        authorized = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }
}

// MARK: - Privacy

struct PrivacySettingsView: View {
    @Environment(Preferences.self) private var prefs

    var body: some View {
        @Bindable var prefs = prefs
        Form {
            Section {
                Toggle("Lock with Face ID", isOn: $prefs.appLock)
            } footer: {
                Text("Require Face ID or your passcode to open Contax.")
            }
            Section {
                Toggle("Remember where I met people", isOn: Binding(get: { prefs.recordMeetingLocation }, set: { on in
                    prefs.recordMeetingLocation = on
                    if on { LocationService.shared.requestPermission() }
                }))
            } footer: {
                Text("When you add someone, Contax saves the place (e.g. “Blue Bottle, Hayes Valley”). Your location never leaves your devices and iCloud.")
            }
            Section {
                Toggle("Meeting heads-ups from Calendar", isOn: Binding(get: { prefs.calendarEnabled && CalendarService.shared.hasAccess }, set: { on in
                    if on {
                        Task { prefs.calendarEnabled = await CalendarService.shared.requestAccess() }
                    } else {
                        prefs.calendarEnabled = false
                    }
                }))
            } footer: {
                Text("Shows who you're about to meet on For You, with notes and history. Calendar data is read on device only.")
            }
            Section("How Contax handles your data") {
                Label("No Contax servers — data lives in your iCloud", systemImage: "icloud")
                Label("No ads, no tracking, no data selling", systemImage: "eye.slash")
                Label("Text recognition and smart parsing run on device", systemImage: "cpu")
            }
            .font(.subheadline)
        }
        .navigationTitle("Privacy & security")
    }
}
