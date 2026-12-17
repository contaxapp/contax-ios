import CoreData
import EventKit
import Foundation

/// Calendar as a source of truth about relationships:
/// - past meetings with known people are logged as touchpoints (how often you're really in touch)
/// - an invite from someone's new work address suggests a job change ("Looks like Priya is at Stripe now")
extension CalendarService {
    static var autoLogMeetings: Bool {
        get { UserDefaults.standard.object(forKey: "autoLogMeetings") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "autoLogMeetings") }
    }

    static let personalDomains: Set<String> = [
        "gmail.com", "googlemail.com", "icloud.com", "me.com", "mac.com", "outlook.com", "hotmail.com", "live.com",
        "yahoo.com", "ymail.com", "aol.com", "proton.me", "protonmail.com", "hey.com", "fastmail.com", "gmx.com",
        "zoho.com", "yandex.com", "mail.com", "msn.com", "qq.com", "163.com",
    ]

    /// Runs both signals, at most every 6 hours.
    func runSignals(in ctx: NSManagedObjectContext, force: Bool = false) {
        guard Preferences.shared.calendarEnabled, hasAccess else { return }
        let key = "calendarSignalsRunAt"
        if !force, let last = UserDefaults.standard.object(forKey: key) as? Date, Date.now.timeIntervalSince(last) < 6 * 3600 { return }
        UserDefaults.standard.set(Date.now, forKey: key)
        let people = DataStore.allPeople(in: ctx)
        // Meetings are logged by CalendarConnector (attended events only, de-duplicated, video-aware).
        if Self.autoLogMeetings { Task { await CalendarConnector.shared.importNow() } }
        detectJobChanges(people: people)
        ctx.saveIfNeeded()
    }

    /// Logs meetings since the last run (first run: last 90 days). Returns how many were logged.
    @discardableResult
    func logPastMeetings(people: [Person]) -> Int {
        let key = "meetingsLoggedThrough"
        let cal = Calendar.current
        let since = (UserDefaults.standard.object(forKey: key) as? Date) ?? cal.date(byAdding: .day, value: -90, to: .now)!
        let now = Date.now
        var logged = 0
        for event in events(from: since, to: now) where (event.endDate ?? event.startDate) <= now {
            let title = (event.title?.isEmpty == false ? event.title! : "Meeting")
            for attendee in attendees(of: event) {
                guard let person = match(attendee, in: people) else { continue }
                let day = cal.startOfDay(for: event.startDate)
                let already = person.interactionList.contains {
                    $0.interactionKind == .meeting && cal.startOfDay(for: $0.date ?? .distantPast) == day && ($0.summary ?? "").contains(title)
                }
                guard !already else { continue }
                DataStore.logInteraction(.meeting, with: person, summary: "Meeting: \(title)", date: event.startDate)
                logged += 1
            }
        }
        UserDefaults.standard.set(now, forKey: key)
        return logged
    }

    /// Someone known by name shows up from a different company domain → propose the change.
    @discardableResult
    func detectJobChanges(people: [Person]) -> Int {
        let cal = Calendar.current
        let start = cal.date(byAdding: .day, value: -30, to: .now)!
        let end = cal.date(byAdding: .day, value: 14, to: .now)!
        var proposed = 0
        for event in events(from: start, to: end) {
            for attendee in attendees(of: event) {
                guard let email = attendee.email, let domain = email.split(separator: "@").last.map(String.init),
                      !Self.personalDomains.contains(domain) else { continue }
                // Only name matches: an email match means we already know this address.
                let key = ContactMatcher.nameKey(attendee.givenName, attendee.familyName)
                guard key.contains(" ") else { continue }
                let named = people.filter { ContactMatcher.nameKey($0.givenName ?? "", $0.familyName ?? "") == key }
                guard named.count == 1, let person = named.first else { continue }
                let knownDomains = Set(person.emailList.compactMap { $0.value?.lowercased().split(separator: "@").last.map(String.init) })
                guard !knownDomains.contains(domain) else { continue }
                let company = Self.companyName(fromDomain: domain)
                let org = (person.organization ?? "").folded
                var changes: [UpdateEngine.Change] = [.init(field: .email, label: "work", newValue: email)]
                let sameCompany = !org.isEmpty && (org.contains(company.folded) || company.folded.contains(org))
                if !company.isEmpty, !sameCompany {
                    changes.insert(.init(field: .organization, oldValue: person.organization ?? "", newValue: company), at: 0)
                }
                proposed += UpdateEngine.propose(changes, for: person, source: .calendar,
                                                 detail: "Invite: \(event.title ?? "meeting") · \(email)").count
            }
        }
        return proposed
    }

    /// "mail.stripe.com" → "Stripe", "acme-labs.io" → "Acme Labs".
    static func companyName(fromDomain domain: String) -> String {
        let parts = domain.split(separator: ".").map(String.init)
        guard parts.count >= 2 else { return "" }
        let secondLevel = ["co", "com", "org", "net", "ac", "gov"]
        var core = parts[parts.count - 2]
        if secondLevel.contains(core), parts.count >= 3 { core = parts[parts.count - 3] }
        return core.replacingOccurrences(of: "-", with: " ").split(separator: " ").map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
    }
}
