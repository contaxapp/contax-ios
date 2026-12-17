import CoreData
import EventKit
import Foundation

/// Mirrors Contax follow-up reminders into a "Contax" list in Apple Reminders, two-way:
/// title, due date and completion. Reminders added to the Contax list in Reminders.app whose title
/// mentions someone you know are linked to that person. Opt-in ("remindersSyncEnabled").
@MainActor
enum RemindersBridge {
    static let store = EKEventStore()
    private static var running = false
    private static var lastRun: Date?

    static var isEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: "remindersSyncEnabled") }
        set { UserDefaults.standard.set(newValue, forKey: "remindersSyncEnabled") }
    }

    static var hasAccess: Bool { EKEventStore.authorizationStatus(for: .reminder) == .fullAccess }

    static func requestAccess() async -> Bool {
        (try? await store.requestFullAccessToReminders()) ?? false
    }

    /// Turns syncing on (asks for access) and runs a first pass.
    static func enable(in ctx: NSManagedObjectContext) async -> Bool {
        guard await requestAccess() else { isEnabled = false; return false }
        isEnabled = true
        await syncNow(in: ctx)
        return true
    }

    // MARK: Mapping (per device; EventKit identifiers are device-local)

    private struct Link: Codable {
        var ekID: String
        var title: String
        var due: Date?
        var done: Bool
    }

    private static var mappingURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Contax", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("reminder-links.json")
    }

    private static func loadLinks() -> [UUID: Link] {
        guard let d = try? Data(contentsOf: mappingURL) else { return [:] }
        return (try? JSONDecoder().decode([UUID: Link].self, from: d)) ?? [:]
    }

    private static func saveLinks(_ links: [UUID: Link]) {
        if let d = try? JSONEncoder().encode(links) { try? d.write(to: mappingURL, options: .atomic) }
    }

    // MARK: Sync

    /// Cheap no-op when disabled; throttled to once every 30 s.
    static func sync(in ctx: NSManagedObjectContext) {
        guard isEnabled, hasAccess, !running else { return }
        if let last = lastRun, Date.now.timeIntervalSince(last) < 30 { return }
        Task { await syncNow(in: ctx) }
    }

    static func syncNow(in ctx: NSManagedObjectContext) async {
        guard isEnabled, hasAccess, !running else { return }
        running = true
        defer { running = false; lastRun = .now }
        guard let list = contaxList() else { return }
        let ekReminders = await fetchReminders(in: list)
        var ekByID = Dictionary(uniqueKeysWithValues: ekReminders.map { ($0.calendarItemIdentifier, $0) })
        var links = loadLinks()

        let req = NSFetchRequest<Reminder>(entityName: "Reminder")
        let contax = (try? ctx.fetch(req)) ?? []
        var contaxByID: [UUID: Reminder] = [:]
        for r in contax { if let id = r.id { contaxByID[id] = r } }
        var changedEK = false

        // 1. Linked pairs.
        for (rid, link) in links {
            let ek = ekByID[link.ekID]
            let r = contaxByID[rid]
            switch (r, ek) {
            case (nil, let ek?):
                try? store.remove(ek, commit: false); changedEK = true
                links[rid] = nil
            case (let r?, nil):
                // Deleted in Reminders.app.
                ctx.delete(r)
                links[rid] = nil
            case (let r?, let ek?):
                let ekState = Link(ekID: link.ekID, title: ek.title ?? "", due: ek.dueDateComponents.flatMap { Calendar.current.date(from: $0) }, done: ek.isCompleted)
                let contaxState = Link(ekID: link.ekID, title: title(for: r), due: r.dueDate, done: r.isDone)
                let ekChanged = !same(ekState, link)
                let contaxChanged = !same(contaxState, link)
                if ekChanged && !contaxChanged {
                    r.isDone = ek.isCompleted
                    r.dueDate = ekState.due
                    r.title = stripPersonSuffix(ekState.title, person: r.person)
                    links[rid] = ekState
                } else if contaxChanged {
                    apply(r, to: ek)
                    try? store.save(ek, commit: false); changedEK = true
                    links[rid] = contaxState
                }
                ekByID[link.ekID] = nil
            case (nil, nil):
                links[rid] = nil
            }
        }

        // 2. Contax reminders not yet in Reminders.
        for r in contax where r.id != nil && links[r.id!] == nil {
            if r.isDone, (r.dueDate ?? .distantPast) < Date.now.addingTimeInterval(-7 * 86_400) { continue }
            let ek = EKReminder(eventStore: store)
            ek.calendar = list
            apply(r, to: ek)
            do {
                try store.save(ek, commit: false); changedEK = true
                links[r.id!] = Link(ekID: ek.calendarItemIdentifier, title: title(for: r), due: r.dueDate, done: r.isDone)
            } catch {
                log.debug("Reminder export failed: \(error.localizedDescription)")
            }
        }

        // 3. New reminders in the Contax list → link to a person when the title mentions them.
        let people = DataStore.allPeople(in: ctx)
        for ek in ekByID.values where !links.values.contains(where: { $0.ekID == ek.calendarItemIdentifier }) {
            let text = ek.title ?? ""
            let person = personFromURL(ek.url, in: ctx) ?? bestPerson(mentionedIn: text, people: people)
            guard let person else { continue }
            let r = Reminder(context: ctx)
            r.title = stripPersonSuffix(text, person: person)
            r.dueDate = ek.dueDateComponents.flatMap { Calendar.current.date(from: $0) }
            r.isDone = ek.isCompleted
            r.person = person
            if ek.url == nil { ek.url = DeepLink.person(person.uuid); try? store.save(ek, commit: false); changedEK = true }
            links[r.id!] = Link(ekID: ek.calendarItemIdentifier, title: text, due: r.dueDate, done: r.isDone)
        }

        if changedEK { try? store.commit() }
        ctx.saveIfNeeded()
        saveLinks(links)
        // Data-driven: skipped when nothing changed since the last schedule.
        NotificationScheduler.shared.reschedule()
    }

    // MARK: Helpers

    private static func same(_ a: Link, _ b: Link) -> Bool {
        let dueSame: Bool = {
            switch (a.due, b.due) {
            case (nil, nil): true
            case let (x?, y?): abs(x.timeIntervalSince(y)) < 60
            default: false
            }
        }()
        return a.title == b.title && a.done == b.done && dueSame
    }

    private static func title(for r: Reminder) -> String {
        let base = r.title?.isEmpty == false ? r.title! : "Follow up"
        guard let p = r.person else { return base }
        return base.localizedCaseInsensitiveContains(p.firstName) ? base : "\(base) — \(p.displayName)"
    }

    private static func stripPersonSuffix(_ text: String, person: Person?) -> String {
        guard let p = person else { return text }
        let suffix = " — \(p.displayName)"
        return text.hasSuffix(suffix) ? String(text.dropLast(suffix.count)) : text
    }

    private static func apply(_ r: Reminder, to ek: EKReminder) {
        ek.title = title(for: r)
        ek.isCompleted = r.isDone
        if let due = r.dueDate {
            ek.dueDateComponents = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: due)
            if ek.alarms?.isEmpty ?? true { ek.addAlarm(EKAlarm(absoluteDate: due)) }
        } else {
            ek.dueDateComponents = nil
        }
        if let p = r.person {
            ek.url = DeepLink.person(p.uuid)
            if ek.notes?.isEmpty ?? true { ek.notes = "Open in Contax: \(DeepLink.person(p.uuid).absoluteString)" }
        }
    }

    private static func personFromURL(_ url: URL?, in ctx: NSManagedObjectContext) -> Person? {
        guard let url, url.scheme == DeepLink.scheme, url.host == "person", let id = UUID(uuidString: url.lastPathComponent) else { return nil }
        return DataStore.person(id: id, in: ctx)
    }

    private static func bestPerson(mentionedIn text: String, people: [Person]) -> Person? {
        let folded = text.folded
        let full = people.filter { p in
            let name = p.displayName.folded
            return name.contains(" ") && folded.contains(name)
        }
        if full.count == 1 { return full[0] }
        let first = people.filter { p in
            let f = p.firstName.folded
            return f.count >= 3 && folded.split(whereSeparator: { !$0.isLetter }).contains { String($0) == f }
        }
        return first.count == 1 ? first[0] : nil
    }

    private static func contaxList() -> EKCalendar? {
        if let id = UserDefaults.standard.string(forKey: "contaxReminderListID"), let cal = store.calendar(withIdentifier: id) {
            return cal
        }
        if let existing = store.calendars(for: .reminder).first(where: { $0.title == "Contax" }) {
            UserDefaults.standard.set(existing.calendarIdentifier, forKey: "contaxReminderListID")
            return existing
        }
        let cal = EKCalendar(for: .reminder, eventStore: store)
        cal.title = "Contax"
        cal.cgColor = CGColor(red: 0.051, green: 0.584, blue: 0.494, alpha: 1)
        guard let source = store.defaultCalendarForNewReminders()?.source
                ?? store.sources.first(where: { $0.sourceType == .calDAV })
                ?? store.sources.first(where: { $0.sourceType == .local }) else { return nil }
        cal.source = source
        do {
            try store.saveCalendar(cal, commit: true)
            UserDefaults.standard.set(cal.calendarIdentifier, forKey: "contaxReminderListID")
            return cal
        } catch {
            log.debug("Couldn't create Contax reminder list: \(error.localizedDescription)")
            return nil
        }
    }

    private static func fetchReminders(in list: EKCalendar) async -> [EKReminder] {
        let predicate = store.predicateForReminders(in: [list])
        return await withCheckedContinuation { cont in
            store.fetchReminders(matching: predicate) { reminders in
                cont.resume(returning: reminders ?? [])
            }
        }
    }
}
