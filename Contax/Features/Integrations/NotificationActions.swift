import CoreData
import Foundation
import UserNotifications

/// Actionable notifications: act on a birthday, reconnect nudge, call follow-up or reminder
/// straight from the Lock Screen.
enum NotificationActions {
    enum Category: String, CaseIterable {
        case date = "CONTAX_DATE"
        case reconnect = "CONTAX_RECONNECT"
        case callFollowUp = "CONTAX_CALL_FOLLOWUP"
        case reminder = "CONTAX_REMINDER"
    }

    enum Action: String {
        case message = "CONTAX_MESSAGE"
        case call = "CONTAX_CALL"
        case snoozeDay = "CONTAX_SNOOZE_DAY"
        case snoozeTwoWeeks = "CONTAX_SNOOZE_2W"
        case logDone = "CONTAX_LOG_DONE"
        case addTakeaway = "CONTAX_ADD_TAKEAWAY"
        case complete = "CONTAX_COMPLETE"
        case snoozeHour = "CONTAX_SNOOZE_1H"
    }

    static func register() {
        let message = UNNotificationAction(identifier: Action.message.rawValue, title: "Message", options: [.foreground],
                                           icon: UNNotificationActionIcon(systemImageName: "message.fill"))
        let call = UNNotificationAction(identifier: Action.call.rawValue, title: "Call", options: [.foreground],
                                        icon: UNNotificationActionIcon(systemImageName: "phone.fill"))
        let snoozeDay = UNNotificationAction(identifier: Action.snoozeDay.rawValue, title: "Remind me tomorrow", options: [],
                                             icon: UNNotificationActionIcon(systemImageName: "clock"))
        let snooze2w = UNNotificationAction(identifier: Action.snoozeTwoWeeks.rawValue, title: "Snooze 2 weeks", options: [],
                                            icon: UNNotificationActionIcon(systemImageName: "moon.zzz"))
        let logDone = UNNotificationAction(identifier: Action.logDone.rawValue, title: "We caught up", options: [],
                                           icon: UNNotificationActionIcon(systemImageName: "checkmark.circle"))
        let takeaway = UNTextInputNotificationAction(identifier: Action.addTakeaway.rawValue, title: "Add takeaway", options: [],
                                                     icon: UNNotificationActionIcon(systemImageName: "square.and.pencil"),
                                                     textInputButtonTitle: "Save", textInputPlaceholder: "What did you talk about?")
        let complete = UNNotificationAction(identifier: Action.complete.rawValue, title: "Done", options: [],
                                            icon: UNNotificationActionIcon(systemImageName: "checkmark"))
        let snoozeHour = UNNotificationAction(identifier: Action.snoozeHour.rawValue, title: "In 1 hour", options: [],
                                              icon: UNNotificationActionIcon(systemImageName: "clock.arrow.circlepath"))
        UNUserNotificationCenter.current().setNotificationCategories([
            UNNotificationCategory(identifier: Category.date.rawValue, actions: [message, call, snoozeDay], intentIdentifiers: []),
            UNNotificationCategory(identifier: Category.reconnect.rawValue, actions: [message, snooze2w, logDone], intentIdentifiers: []),
            UNNotificationCategory(identifier: Category.callFollowUp.rawValue, actions: [takeaway], intentIdentifiers: []),
            UNNotificationCategory(identifier: Category.reminder.rawValue, actions: [complete, snoozeHour], intentIdentifiers: []),
        ])
    }

    /// Performs a custom action. Returns false for the default tap / dismiss so the caller can
    /// apply its usual "open the person" behaviour.
    static func handle(_ response: UNNotificationResponse) async -> Bool {
        guard let action = Action(rawValue: response.actionIdentifier) else { return false }
        let request = response.notification.request
        let content = request.content
        let personID = (content.userInfo["personID"] as? String).flatMap(UUID.init(uuidString:))
        let typed = (response as? UNTextInputNotificationResponse)?.userText

        return await MainActor.run {
            let ctx = PersistenceController.shared.viewContext
            let person = personID.flatMap { DataStore.person(id: $0, in: ctx) }
            switch action {
            case .message:
                guard let person else { return false }
                AppRouter.shared.openPerson(id: person.uuid)
                if let phone = person.phoneList.first?.value {
                    Communicator.openMessages(phone)
                    DataStore.logInteraction(.message, with: person, summary: "Messaged from a notification")
                } else if let email = person.emailList.first?.value {
                    Communicator.openMail(email)
                    DataStore.logInteraction(.email, with: person, summary: "Emailed from a notification")
                }
            case .call:
                guard let person, let phone = person.phoneList.first?.value else { return false }
                AppRouter.shared.openPerson(id: person.uuid)
                Communicator.call(phone, person: person)
            case .snoozeDay:
                reschedule(content, after: 86_400, idPrefix: "contax.snooze.")
            case .snoozeTwoWeeks:
                person?.snoozedUntil = Calendar.current.date(byAdding: .day, value: 14, to: .now)
            case .logDone:
                if let person { DataStore.logInteraction(.message, with: person, summary: "Caught up") }
            case .addTakeaway:
                guard let person else { return false }
                let text = (typed ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                DataStore.logInteraction(.call, with: person, summary: text.isEmpty ? "Call" : text)
                if !text.isEmpty {
                    DataStore.addNote(text, to: person)
                    Task { @MainActor in await UpdateEngine.proposeFromNotes(text, for: person) }
                }
            case .complete:
                if let r = reminder(for: request.identifier, in: ctx) { r.isDone = true }
            case .snoozeHour:
                if let r = reminder(for: request.identifier, in: ctx) {
                    r.dueDate = Date.now.addingTimeInterval(3600)
                } else {
                    reschedule(content, after: 3600, idPrefix: "contax.snooze.")
                }
            }
            ctx.saveIfNeeded()
            NotificationScheduler.shared.reschedule(force: true)
            RemindersBridge.sync(in: ctx)
            return true
        }
    }

    @MainActor
    private static func reminder(for identifier: String, in ctx: NSManagedObjectContext) -> Reminder? {
        guard identifier.hasPrefix("contax.reminder."), let id = UUID(uuidString: String(identifier.dropFirst("contax.reminder.".count))) else { return nil }
        let req = NSFetchRequest<Reminder>(entityName: "Reminder")
        req.predicate = NSPredicate(format: "id == %@", id as CVarArg)
        return try? ctx.fetch(req).first
    }

    private static func reschedule(_ content: UNNotificationContent, after seconds: TimeInterval, idPrefix: String) {
        guard let copy = content.mutableCopy() as? UNMutableNotificationContent else { return }
        let request = UNNotificationRequest(identifier: idPrefix + UUID().uuidString, content: copy,
                                            trigger: UNTimeIntervalNotificationTrigger(timeInterval: seconds, repeats: false))
        UNUserNotificationCenter.current().add(request)
    }
}
