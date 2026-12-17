import CoreData
import Foundation
import UserNotifications

/// Local notifications for birthdays/anniversaries, user reminders and post-call follow-ups.
@MainActor
final class NotificationScheduler {
    static let shared = NotificationScheduler()
    private let center = UNUserNotificationCenter.current()
    private let prefix = "contax."

    func requestAuthorization() async -> Bool {
        (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) ?? false
    }

    private var running: Task<Void, Never>?
    private var runAgain = false

    /// Rebuilds pending date and reminder notifications. Without `force` (the derived-refresh path, after
    /// every save) it's skipped when neither the data nor the notification settings changed. Calls are
    /// coalesced: overlapping runs used to interleave their remove/add and could duplicate notifications.
    func reschedule(force: Bool = false) {
        let p = Preferences.shared
        let key = "notifications|\(p.dateReminders)|\(p.reminderHour)|\(p.dateReminderLeadDays)|\(FocusFilterState.activeCircleNames ?? [])|\(FocusFilterState.pauseNudges)"
        guard force || DataGeneration.shared.claim(key) else { return }
        if running != nil { runAgain = true; return }
        running = Task {
            repeat {
                runAgain = false
                let interval = Perf.begin("Derived.notifications")
                await rescheduleNow()
                Perf.end(interval)
            } while runAgain
            running = nil
        }
    }

    private func rescheduleNow() async {
        let settings = await center.notificationSettings()
        guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else { return }
        let pending = await center.pendingNotificationRequests()
        center.removePendingNotificationRequests(withIdentifiers: pending.map(\.identifier).filter { $0.hasPrefix(prefix) && !$0.hasPrefix(prefix + "call.") })

        let prefs = Preferences.shared
        let ctx = PersistenceController.shared.viewContext
        var requests: [UNNotificationRequest] = []
        let cal = Calendar.current

        if prefs.dateReminders {
            // Only people you'd actually wish (close, talked this year, wished before, or "Always remind me"),
            // decided off the main thread by the same rule as For You.
            let pc = PersistenceController.shared
            let upcoming = await Task.detached(priority: .utility) {
                let bg = pc.container.newBackgroundContext()
                bg.name = "notifications"
                return await bg.perform { () -> [UpcomingCelebration] in
                    let all = CelebrationRule.upcoming(in: bg, within: 60).filter { $0.reason != nil }
                    return all.filter { c in (try? bg.existingObject(with: c.personID) as? Person).map(FocusFilterState.allows) ?? false }
                }
            }.value
            for item in upcoming.prefix(40) {
                guard let fireDay = cal.date(byAdding: .day, value: -prefs.dateReminderLeadDays, to: item.date),
                      var comps = Optional(cal.dateComponents([.year, .month, .day], from: fireDay)) else { continue }
                comps.hour = prefs.reminderHour
                guard let fireDate = cal.date(from: comps), fireDate > .now else { continue }
                let content = UNMutableNotificationContent()
                let when = prefs.dateReminderLeadDays == 0 ? "today" : prefs.dateReminderLeadDays == 1 ? "tomorrow" : "on \(item.date.formatted(.dateTime.month().day()))"
                let turning = item.turning.map { $0 > 0 && $0 < 120 ? " (turning \($0))" : "" } ?? ""
                content.title = "\(item.displayName)'s \(item.label.lowercased()) is \(when)"
                content.body = (item.reason?.text ?? "") + (item.label == "Birthday" ? turning : "")
                content.sound = .default
                content.userInfo = ["personID": item.personUUID.uuidString]
                content.threadIdentifier = "dates"
                content.categoryIdentifier = "CONTAX_DATE"
                let trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: false)
                requests.append(UNNotificationRequest(identifier: "\(prefix)date.\(item.personUUID.uuidString).\(item.label.lowercased())", content: content, trigger: trigger))
            }
        }

        let req = NSFetchRequest<Reminder>(entityName: "Reminder")
        req.predicate = NSPredicate(format: "isDone == NO AND dueDate > %@", Date.now as NSDate)
        req.fetchLimit = 20
        req.sortDescriptors = [NSSortDescriptor(key: "dueDate", ascending: true)]
        for r in (try? ctx.fetch(req)) ?? [] {
            guard let due = r.dueDate, let id = r.id else { continue }
            let content = UNMutableNotificationContent()
            content.title = r.title?.isEmpty == false ? r.title! : "Reminder"
            content.body = r.person.map { "About \($0.displayName)" } ?? ""
            content.sound = .default
            if let pid = r.person?.id { content.userInfo = ["personID": pid.uuidString, "reminderID": id.uuidString] }
            content.categoryIdentifier = "CONTAX_REMINDER"
            let trigger = UNCalendarNotificationTrigger(dateMatching: cal.dateComponents([.year, .month, .day, .hour, .minute], from: due), repeats: false)
            requests.append(UNNotificationRequest(identifier: "\(prefix)reminder.\(id.uuidString)", content: content, trigger: trigger))
        }

        for r in requests { try? await center.add(r) }
    }

    /// Nudges the user to jot down takeaways after a call started from Contax.
    func schedulePostCallNudge(for person: Person, after seconds: TimeInterval = 120) {
        let content = UNMutableNotificationContent()
        content.title = "How was your call with \(person.firstName)?"
        content.body = "Tap to note down key takeaways while they're fresh."
        content.sound = .default
        content.userInfo = ["personID": person.uuid.uuidString, "action": "logCall"]
        content.categoryIdentifier = "CONTAX_CALL_FOLLOWUP"
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: seconds, repeats: false)
        center.add(UNNotificationRequest(identifier: "\(prefix)call.\(person.uuid.uuidString)", content: content, trigger: trigger))
    }

    func cancelPostCallNudge(for person: Person) {
        center.removePendingNotificationRequests(withIdentifiers: ["\(prefix)call.\(person.uuid.uuidString)"])
    }
}
