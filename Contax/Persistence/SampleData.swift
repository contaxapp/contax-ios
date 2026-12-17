import CoreData
import Foundation

/// Demo content for previews, screenshots and the "Load demo data" debug action.
enum SampleData {
    @MainActor
    static func populate(_ ctx: NSManagedObjectContext) {
        DataStore.seedDefaults(in: ctx)
        let levels = DataStore.groups(in: ctx, kind: .accessLevel)
        func level(_ name: String) -> ContactGroup? { levels.first { $0.name == name } }

        let boston = ContactGroup(context: ctx)
        boston.name = "Boston Crew"; boston.symbolName = "building.columns.fill"; boston.colorName = "blue"
        boston.details = "Friends from grad school in Boston"
        let yc = ContactGroup(context: ctx)
        yc.name = "Code Conference"; yc.kind = .event; yc.symbolName = "ticket.fill"; yc.colorName = "purple"
        yc.eventDate = Calendar.current.date(byAdding: .day, value: -12, to: .now)
        let family = ContactGroup(context: ctx)
        family.name = "Family"; family.symbolName = "house.fill"; family.colorName = "green"

        struct Seed {
            var given: String, family: String, org: String = "", title: String = "", city: String = ""
            var phone: String = "", email: String = "", bday: (Int, Int, Int)? = nil
            var level: String? = nil, groups: [ContactGroup] = [], met: String = "", event: String = ""
            var daysAgoTouched: Int = 10, note: String = ""
        }
        let seeds: [Seed] = [
            .init(given: "Priya", family: "Shah", org: "Stripe", title: "Product Manager", city: "San Francisco", phone: "+1 415 555 0134", email: "priya@stripe.com", bday: (Calendar.current.component(.day, from: .now.addingTimeInterval(86_400)), Calendar.current.component(.month, from: .now.addingTimeInterval(86_400)), 1992), level: "Core", groups: [boston], daysAgoTouched: 20, note: "Loves rock climbing. Ask about her Patagonia trip."),
            .init(given: "Gabe", family: "Ruiz", org: "Blue Ashva Capital", title: "Partner", city: "New York", phone: "+1 212 555 0199", email: "gabe@blueashva.com", level: "Network", groups: [yc], event: "Code Conference", daysAgoTouched: 140, note: "Investing in dev tools. Intro to Waseem?"),
            .init(given: "Waseem", family: "Ali", org: "Linear", title: "Engineer", city: "London", phone: "+44 20 7946 0958", email: "waseem@linear.app", bday: (14, 2, 0), level: "Circle", groups: [boston], daysAgoTouched: 75),
            .init(given: "Maya", family: "Iyer", org: "", city: "Mumbai", phone: "+91 98200 12345", bday: (Calendar.current.component(.day, from: .now.addingTimeInterval(5 * 86_400)), Calendar.current.component(.month, from: .now.addingTimeInterval(5 * 86_400)), 1995), level: "Core", groups: [family], daysAgoTouched: 30),
            .init(given: "Rohan", family: "Mehta", org: "Zerodha", title: "Analyst", city: "Bengaluru", phone: "+91 99001 54321", email: "satyam@zerodha.com", level: "Circle", daysAgoTouched: 45),
            .init(given: "Michelle", family: "Park", org: "Figma", title: "Designer", city: "San Francisco", email: "michelle@figma.com", groups: [yc], event: "Code Conference", daysAgoTouched: 12),
            .init(given: "Andrew", family: "Anderson", org: "Notion", title: "Founder", city: "San Francisco", phone: "+1 650 555 0101", level: "Network", met: "Blue Bottle, Hayes Valley", daysAgoTouched: 200),
            .init(given: "Kyle", family: "Chen", city: "Toronto", phone: "+1 416 555 0123", groups: [yc], event: "Code Conference", daysAgoTouched: 12),
            .init(given: "Ananya", family: "Kapoor", city: "Delhi", phone: "+91 98111 22233", level: "Orbit", daysAgoTouched: 400),
        ]
        for s in seeds {
            let p = Person(context: ctx)
            p.givenName = s.given; p.familyName = s.family; p.organization = s.org; p.jobTitle = s.title; p.city = s.city
            p.metAt = s.met; p.metEvent = s.event
            if let b = s.bday { p.birthday = .init(label: "birthday", day: b.0, month: b.1, year: b.2) }
            if !s.phone.isEmpty { let ph = PhoneNumber(context: ctx); ph.label = "mobile"; ph.value = s.phone; ph.person = p }
            if !s.email.isEmpty { let em = EmailAddress(context: ctx); em.label = "work"; em.value = s.email; em.person = p }
            if let l = s.level, let g = level(l) { p.addToGroups(g) }
            s.groups.forEach { p.addToGroups($0) }
            p.lastContactedAt = Calendar.current.date(byAdding: .day, value: -s.daysAgoTouched, to: .now)
            p.createdAt = Calendar.current.date(byAdding: .day, value: -s.daysAgoTouched - Int.random(in: 5...300), to: .now)
            if !s.note.isEmpty { DataStore.addNote(s.note, to: p) }
            p.timeZoneID = TimeZoneResolver.timeZoneID(for: p)
            DataStore.logInteraction(.call, with: p, summary: "Caught up", date: p.lastContactedAt ?? .now)
        }
        let me = Person(context: ctx)
        me.isMe = true; me.givenName = "Alex"; me.familyName = "Morgan"; me.organization = "Contax"; me.jobTitle = "Founder"
        ctx.saveIfNeeded()
    }
}
