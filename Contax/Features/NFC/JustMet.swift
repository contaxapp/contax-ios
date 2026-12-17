import CoreData
import Foundation
import SwiftUI
import UserNotifications

/// "Just met": people who newly appeared in Apple Contacts — typically via NameDrop, AirDrop or the
/// Contacts app — get a gentle prompt to add how you met while it's fresh.
/// Stored per device in UserDefaults (no model change); entries expire after 48 hours.
@MainActor
enum JustMet {
    struct Entry: Codable, Equatable {
        var id: UUID
        var date: Date
        var done: Bool = false
    }

    static let enabledKey = "askHowWeMet"
    static let storeKey = "justMetEntries"
    static let category = "CONTAX_JUST_MET"
    static let addHowAction = "CONTAX_JUST_MET_ADD"
    static let laterAction = "CONTAX_JUST_MET_LATER"
    static let window: TimeInterval = 48 * 3600

    /// "Ask how we met for new contacts" (default on).
    static var isEnabled: Bool {
        get { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: enabledKey) }
    }

    // MARK: Storage (pure helpers are testable with any UserDefaults)

    static func load(_ defaults: UserDefaults = .standard) -> [Entry] {
        guard let data = defaults.data(forKey: storeKey) else { return [] }
        return (try? JSONDecoder().decode([Entry].self, from: data)) ?? []
    }

    static func save(_ entries: [Entry], _ defaults: UserDefaults = .standard) {
        defaults.set(try? JSONEncoder().encode(entries), forKey: storeKey)
    }

    /// Drops expired entries.
    static func prune(_ entries: [Entry], now: Date = .now) -> [Entry] {
        entries.filter { now.timeIntervalSince($0.date) < window }
    }

    /// Open (not yet completed) entries within the window, newest first.
    static func active(_ defaults: UserDefaults = .standard, now: Date = .now) -> [Entry] {
        prune(load(defaults), now: now).filter { !$0.done }.sorted { $0.date > $1.date }
    }

    /// Records newly detected people. Returns the entries that were added.
    @discardableResult
    static func record(newlyDetected ids: [UUID], now: Date = .now, defaults: UserDefaults = .standard, notify: Bool = true) -> [Entry] {
        guard isEnabled || defaults != .standard, !ids.isEmpty else { return [] }
        var entries = prune(load(defaults), now: now)
        let known = Set(entries.map(\.id))
        let added = ids.filter { !known.contains($0) }.map { Entry(id: $0, date: now) }
        guard !added.isEmpty else { return [] }
        entries.append(contentsOf: added)
        save(entries, defaults)
        if notify, defaults == .standard, !FocusFilterState.pauseNudges {
            scheduleNotification(for: added.map(\.id))
        }
        return added
    }

    static func markDone(_ id: UUID, defaults: UserDefaults = .standard) {
        var entries = load(defaults)
        for i in entries.indices where entries[i].id == id { entries[i].done = true }
        save(entries, defaults)
    }

    static func markAllDone(defaults: UserDefaults = .standard) {
        save(load(defaults).map { var e = $0; e.done = true; return e }, defaults)
    }

    // MARK: Notification

    /// Adds the "Just met" category alongside the app's other notification categories.
    static func registerCategory() {
        let center = UNUserNotificationCenter.current()
        let add = UNTextInputNotificationAction(identifier: addHowAction, title: "Add how we met", options: [],
                                                icon: UNNotificationActionIcon(systemImageName: "sparkles"),
                                                textInputButtonTitle: "Save", textInputPlaceholder: "Where or how did you meet?")
        let later = UNNotificationAction(identifier: laterAction, title: "Later", options: [],
                                         icon: UNNotificationActionIcon(systemImageName: "clock"))
        let mine = UNNotificationCategory(identifier: category, actions: [add, later], intentIdentifiers: [])
        center.getNotificationCategories { existing in
            var all = existing.filter { $0.identifier != category }
            all.insert(mine)
            center.setNotificationCategories(all)
        }
    }

    private static func scheduleNotification(for ids: [UUID]) {
        let ctx = PersistenceController.shared.viewContext
        let people = ids.compactMap { DataStore.person(id: $0, in: ctx) }
        guard let first = people.first else { return }
        let content = UNMutableNotificationContent()
        if people.count == 1 {
            content.title = "Just added \(first.firstName)?"
            content.body = "Add how you met while it's fresh."
            content.userInfo = ["personID": first.uuid.uuidString, "justMet": true]
        } else {
            content.title = "\(people.count) new people in your contacts"
            content.body = "Add how you met \(first.firstName) and the others while it's fresh."
            content.userInfo = ["justMet": true]
        }
        content.sound = .default
        content.categoryIdentifier = category
        content.threadIdentifier = "justMet"
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 45, repeats: false)
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "contax.justmet.\(first.uuid.uuidString)", content: content, trigger: trigger))
    }

    /// Handles taps/actions on "Just met" notifications. Returns true when handled.
    static func handle(_ response: UNNotificationResponse) async -> Bool {
        let content = response.notification.request.content
        guard content.categoryIdentifier == category else { return false }
        let info = content.userInfo
        let personID = (info["personID"] as? String).flatMap(UUID.init(uuidString:))
        switch response.actionIdentifier {
        case addHowAction:
            guard let id = personID, let text = (response as? UNTextInputNotificationResponse)?.userText else { return true }
            applyHowWeMet(text, to: id)
        case laterAction, UNNotificationDismissActionIdentifier:
            break
        default:
            // Opened: take them to the person (or For You when several).
            if let id = personID { AppRouter.shared.openPerson(id: id) } else { AppRouter.shared.tab = .forYou }
        }
        return true
    }

    /// Saves free text as "how you met" (place / event) plus a note.
    static func applyHowWeMet(_ text: String, to id: UUID) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let ctx = PersistenceController.shared.viewContext
        guard let p = DataStore.person(id: id, in: ctx) else { return }
        if (p.metAt ?? "").isEmpty { p.metAt = trimmed }
        if p.metDate == nil { p.metDate = p.createdAt ?? .now }
        DataStore.addNote("How we met: \(trimmed)", to: p)
        ctx.saveIfNeeded()
        markDone(id)
    }
}

// MARK: - For You card

/// "Just met" card for For You: people added in the last 48 hours with quick ways to add context.
struct JustMetCard: View {
    @Environment(\.managedObjectContext) private var ctx
    @State private var entries: [JustMet.Entry] = JustMet.active()
    @State private var tick = 0

    private var people: [Person] {
        _ = tick
        return entries.compactMap { DataStore.person(id: $0.id, in: ctx) }.filter { !$0.isDeleted && !$0.isMe }
    }

    var body: some View {
        if JustMet.isEnabled, !people.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Label("Just met", systemImage: "sparkles").font(.headline)
                    Spacer()
                    if people.count > 1 {
                        Button("Done") { JustMet.markAllDone(); reload() }.font(.subheadline.weight(.medium))
                    }
                }
                Text(people.count == 1 ? "You just added someone. Add how you met while it's fresh."
                                       : "You just added \(people.count) people. Add how you met while it's fresh.")
                    .font(.subheadline).foregroundStyle(.secondary)
                ForEach(people) { p in
                    JustMetRow(person: p) { JustMet.markDone(p.uuid); reload() }
                    if p != people.last { Divider() }
                }
            }
            .card()
            .onReceive(NotificationCenter.default.publisher(for: .NSManagedObjectContextDidSave)) { _ in reload() }
            .animation(.smooth, value: entries)
        } else {
            Color.clear.frame(height: 0)
                .onAppear { reload() }
                .onReceive(NotificationCenter.default.publisher(for: .NSManagedObjectContextDidSave)) { _ in reload() }
        }
    }

    private func reload() {
        let fresh = JustMet.active()
        if fresh != entries { entries = fresh }
        tick &+= 1
    }
}

private struct JustMetRow: View {
    @ObservedObject var person: Person
    var onDone: () -> Void
    @Environment(\.managedObjectContext) private var ctx
    @Environment(AppRouter.self) private var router
    @State private var noteOpen = false
    @State private var note = ""
    @State private var locating = false
    @State private var suggestions: [NoteIntelligence.FactSuggestion] = []

    private var conference: ContactGroup? { ConferenceMode.shared.activeGroup }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Button { router.open(person: person) } label: {
                    HStack(spacing: 12) {
                        AvatarView(person: person, size: 40)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(person.displayName).font(.body.weight(.medium)).foregroundStyle(.primary)
                            Text(addedLine).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .buttonStyle(.plain)
                Spacer()
                Button("Done", action: onDone)
                    .font(.subheadline.weight(.semibold))
                    .buttonStyle(.borderless)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    Button(action: tagHere) {
                        Chip(title: placeTitle, symbol: locating ? "location.circle" : "mappin.and.ellipse", tint: .teal, selected: !(person.metAt ?? "").isEmpty)
                    }
                    if let event = conference {
                        let tagged = person.groupList.contains(event)
                        Button { if !tagged { ConferenceMode.shared.tag(person); ctx.saveIfNeeded() } } label: {
                            Chip(title: tagged ? "At \(event.displayName)" : "Add to \(event.displayName)", symbol: "ticket.fill", tint: .purple, selected: tagged)
                        }
                    }
                    Button { withAnimation(.smooth) { noteOpen.toggle() } } label: {
                        Chip(title: "Add a note", symbol: "square.and.pencil", tint: .orange, selected: noteOpen)
                    }
                    Menu {
                        ForEach(DataStore.groups(in: ctx, kind: .accessLevel)) { level in
                            Button { DataStore.setAccessLevel(level, for: person); ctx.saveIfNeeded() } label: {
                                Label(level.displayName, systemImage: level.symbol)
                            }
                        }
                    } label: {
                        Chip(title: person.accessLevel?.displayName ?? "Circle", symbol: person.accessLevel?.symbol ?? "circle.dashed",
                             tint: person.accessLevel?.color ?? .blue, selected: person.accessLevel != nil)
                    }
                }
                .buttonStyle(.plain)
            }
            if noteOpen {
                HStack {
                    TextField("e.g. Met at the YC dinner, works on payments", text: $note, axis: .vertical)
                        .textFieldStyle(.roundedBorder)
                        .submitLabel(.done)
                        .onSubmit(saveNote)
                    Button("Save", action: saveNote).disabled(note.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            if !suggestions.isEmpty {
                FlowLayout(spacing: 6) {
                    ForEach(suggestions) { s in
                        Button {
                            DataStore.addFact(category: s.category, label: s.label, value: s.value, to: person)
                            ctx.saveIfNeeded()
                            suggestions.removeAll { $0 == s }
                        } label: {
                            Chip(title: "\(s.label): \(s.value)", symbol: "plus", tint: .accentColor)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .sensoryFeedback(.success, trigger: person.metAt)
    }

    private var addedLine: String {
        let when = (person.createdAt ?? .now).formatted(.relative(presentation: .named))
        return "Added to Contacts \(when)"
    }

    private var placeTitle: String {
        if let met = person.metAt, !met.isEmpty { return met }
        return locating ? "Finding where you are…" : "Met here"
    }

    private func tagHere() {
        guard (person.metAt ?? "").isEmpty, !locating else { return }
        locating = true
        Task {
            if let (loc, name) = await LocationService.shared.currentPlace() {
                person.createdLatitude = loc.coordinate.latitude
                person.createdLongitude = loc.coordinate.longitude
                if !name.isEmpty { person.metAt = name; person.createdPlace = name }
                if person.metDate == nil { person.metDate = person.createdAt ?? .now }
                ctx.saveIfNeeded()
            } else {
                router.show(toast: "Couldn't get your location")
            }
            locating = false
        }
    }

    private func saveNote() {
        let text = note.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        DataStore.addNote(text, to: person)
        if (person.metEvent ?? "").isEmpty, (person.metAt ?? "").isEmpty { person.metAt = text.count <= 60 ? text : String(text.prefix(60)) }
        ctx.saveIfNeeded()
        note = ""
        noteOpen = false
        Task { suggestions = await NoteIntelligence.suggestFacts(from: text, for: person).value }
    }
}
