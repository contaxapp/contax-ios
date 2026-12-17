import CoreData
import XCTest
@testable import Contax

@MainActor
class StoreTestCase: XCTestCase {
    var pc: PersistenceController!
    var ctx: NSManagedObjectContext { pc.viewContext }

    override func setUp() async throws {
        try await super.setUp()
        pc = PersistenceController(inMemory: true)
    }

    override func tearDown() async throws {
        pc = nil
        try await super.tearDown()
    }

    @discardableResult
    func makePerson(_ given: String, _ family: String = "", phones: [String] = [], emails: [String] = [],
                    company: String = "", city: String = "", createdDaysAgo: Int = 0) -> Person {
        var s = PersonSnapshot()
        s.givenName = given
        s.familyName = family
        s.phones = phones.map { .init(label: "mobile", value: $0) }
        s.emails = emails.map { .init(label: "work", value: $0) }
        s.organization = company
        s.city = city
        let p = DataStore.createPerson(from: s, in: ctx)
        p.createdAt = Calendar.current.date(byAdding: .day, value: -createdDaysAgo, to: .now)
        return p
    }

    func daysAgo(_ n: Int) -> Date { Calendar.current.date(byAdding: .day, value: -n, to: .now)! }
}
