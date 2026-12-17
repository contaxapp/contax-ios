import XCTest
@testable import Contax

final class TravelDetectorTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let day: TimeInterval = 86_400

    /// Mumbai ×3 (one via a second address), Delhi ×2, Pune ×1, one person with no city.
    private let people: [[String]] = [
        ["Mumbai"], ["mumbai "], ["Pune", "Mumbai"],
        ["Delhi"], ["New York", "DELHI"],
        ["Pune"],
        [],
    ]

    // MARK: Home vs away

    func testEventCityVersusHomeCity() {
        XCTAssertFalse(TravelDetector.isAway("Mumbai", home: "Mumbai"))
        XCTAssertFalse(TravelDetector.isAway("  mumbai ", home: "Mumbai"), "case and whitespace don't make it a trip")
        XCTAssertFalse(TravelDetector.isAway("São Paulo", home: "Sao Paulo"), "diacritics don't make it a trip")
        XCTAssertTrue(TravelDetector.isAway("Delhi", home: "Mumbai"))
        XCTAssertTrue(TravelDetector.isAway("Delhi", home: nil), "no home known: any city counts")
        XCTAssertFalse(TravelDetector.isAway(nil, home: "Mumbai"))
        XCTAssertFalse(TravelDetector.isAway("", home: "Mumbai"))
    }

    // MARK: People in a city

    func testPeopleInCityCount() {
        XCTAssertEqual(TravelDetector.count(in: "Mumbai", peopleCities: people), 3)
        XCTAssertEqual(TravelDetector.count(in: "delhi", peopleCities: people), 2)
        XCTAssertEqual(TravelDetector.count(in: "Pune", peopleCities: people), 2)
        XCTAssertEqual(TravelDetector.count(in: "London", peopleCities: people), 0)
        XCTAssertEqual(TravelDetector.count(in: "", peopleCities: people), 0, "an empty city matches no one")
        XCTAssertTrue(TravelDetector.lives(in: "Mumbai", cities: ["Pune", "Mumbai"]))
        XCTAssertFalse(TravelDetector.lives(in: "Mumbai", cities: []))
    }

    // MARK: Detection

    func testCurrentCityAwayFromHomeWins() {
        let r = TravelDetector.detect(home: "Pune", current: "Mumbai",
                                      events: [.init(city: "Delhi", start: now.addingTimeInterval(2 * day))],
                                      peopleCities: people, now: now)
        XCTAssertEqual(r, .init(city: "Mumbai", source: .here, count: 3))
    }

    func testAtHomeFallsBackToCalendarTrip() {
        let trip = now.addingTimeInterval(5 * day)
        let r = TravelDetector.detect(home: "Mumbai", current: "mumbai",
                                      events: [.init(city: "Mumbai", start: now.addingTimeInterval(day)),
                                               .init(city: "Delhi", start: trip)],
                                      peopleCities: people, now: now)
        XCTAssertEqual(r, .init(city: "Delhi", source: .calendar(trip), count: 2))
    }

    func testCalendarTripMustBeWithinSevenDays() {
        let r = TravelDetector.detect(home: "Mumbai", current: nil,
                                      events: [.init(city: "Delhi", start: now.addingTimeInterval(8 * day))],
                                      peopleCities: people, now: now)
        XCTAssertNil(r)
        XCTAssertEqual(TravelDetector.horizonDays, 7)
    }

    func testEarliestTripWithPeopleIsChosen() {
        let soon = now.addingTimeInterval(1 * day), later = now.addingTimeInterval(3 * day)
        let r = TravelDetector.detect(home: "Mumbai", current: nil,
                                      events: [.init(city: "Delhi", start: later),
                                               .init(city: "London", start: soon), // no one there
                                               .init(city: nil, start: soon),       // video call
                                               .init(city: "Pune", start: later.addingTimeInterval(3600))],
                                      peopleCities: people, now: now)
        XCTAssertEqual(r?.city, "Delhi")
        XCTAssertEqual(r?.count, 2)
    }

    func testNoOneThereMeansNothingToShow() {
        XCTAssertNil(TravelDetector.detect(home: "Mumbai", current: "London", events: [], peopleCities: people, now: now))
        XCTAssertNil(TravelDetector.detect(home: "Mumbai", current: "Mumbai", events: [], peopleCities: people, now: now))
    }

    func testPastEventsIgnored() {
        let r = TravelDetector.detect(home: "Mumbai", current: nil,
                                      events: [.init(city: "Delhi", start: now.addingTimeInterval(-2 * day))],
                                      peopleCities: people, now: now)
        XCTAssertNil(r)
    }

    // MARK: Copy

    func testHeadlineAndDetail() {
        XCTAssertEqual(TravelDetector.headline(city: "Mumbai", source: .here, now: now), "You're in Mumbai")
        let cal = Calendar.current
        let tomorrow = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: now))!.addingTimeInterval(9 * 3600)
        XCTAssertEqual(TravelDetector.headline(city: "Delhi", source: .calendar(tomorrow), now: now), "Trip to Delhi tomorrow")
        let inFive = cal.date(byAdding: .day, value: 5, to: cal.startOfDay(for: now))!.addingTimeInterval(9 * 3600)
        XCTAssertEqual(TravelDetector.headline(city: "Delhi", source: .calendar(inFive), now: now), "Trip to Delhi in 5 days")
        XCTAssertEqual(TravelDetector.detail(count: 6, source: .here), "6 people you know are here")
        XCTAssertEqual(TravelDetector.detail(count: 1, source: .here), "1 person you know is here")
        XCTAssertEqual(TravelDetector.detail(count: 4, source: .calendar(now)), "4 people you know live there")
    }

    // MARK: For You placement

    @MainActor
    func testTravelIsLowestPriorityWithinTheCap() {
        let p = UUID()
        func item(_ kind: ForYouItem.Kind, _ n: Int, person: UUID = UUID()) -> ForYouItem {
            ForYouItem(id: "\(kind.rawValue):\(n)", kind: kind, personID: NSManagedObjectIDStub.id, personUUID: person,
                       firstName: "P", name: "P", title: "P", reason: "r", date: now)
        }
        // A full briefing leaves no room for travel.
        var full: [ForYouItem.Kind: [ForYouItem]] = [:]
        for k in ForYouItem.Kind.allCases where k != .travel { full[k] = (0..<5).map { item(k, $0) } }
        full[.travel] = [item(.travel, 0)]
        XCTAssertFalse(ForYouEngine.assemble(full).sections.contains { $0.kind == .travel })

        // A quiet day shows it last, once, even if its lead person already appears.
        let b = ForYouEngine.assemble([.drifting: [item(.drifting, 0, person: p)],
                                       .travel: [item(.travel, 0, person: p), item(.travel, 1)]])
        XCTAssertEqual(b.sections.map(\.kind), [.drifting, .travel])
        XCTAssertEqual(b.section(.travel)?.items.count, 1)
    }
}

import CoreData
private enum NSManagedObjectIDStub {
    static let id: NSManagedObjectID = {
        let model = NSManagedObjectModel()
        let entity = NSEntityDescription()
        entity.name = "Stub"
        entity.managedObjectClassName = NSStringFromClass(NSManagedObject.self)
        model.entities = [entity]
        let ctx = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
        ctx.persistentStoreCoordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
        return NSManagedObject(entity: entity, insertInto: ctx).objectID
    }()
}
