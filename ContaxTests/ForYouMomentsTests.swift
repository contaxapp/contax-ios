import CoreData
import XCTest
@testable import Contax

/// Event mode and Year in People as For You items.
final class ForYouMomentsTests: XCTestCase {
    private var cal: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Kolkata")!
        return c
    }()

    private func date(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 10) -> Date {
        cal.date(from: DateComponents(year: y, month: m, day: d, hour: h))!
    }

    // MARK: Year in People

    func testRecapOfferedInDecemberAndJanuary() {
        XCTAssertEqual(YearInPeopleSeason.offeredYear(now: date(2026, 12, 3), firstUse: nil, calendar: cal), 2026)
        XCTAssertEqual(YearInPeopleSeason.offeredYear(now: date(2027, 1, 20), firstUse: nil, calendar: cal), 2026, "January looks back at last year")
        XCTAssertNil(YearInPeopleSeason.offeredYear(now: date(2026, 11, 15), firstUse: nil, calendar: cal))
    }

    func testRecapOfferedTheWeekAfterYourAnniversary() {
        let first = date(2025, 6, 10)
        XCTAssertEqual(YearInPeopleSeason.offeredYear(now: date(2026, 6, 10), firstUse: first, calendar: cal), 2026)
        XCTAssertEqual(YearInPeopleSeason.offeredYear(now: date(2026, 6, 16), firstUse: first, calendar: cal), 2026)
        XCTAssertNil(YearInPeopleSeason.offeredYear(now: date(2026, 6, 17), firstUse: first, calendar: cal))
        XCTAssertNil(YearInPeopleSeason.offeredYear(now: date(2026, 6, 9), firstUse: first, calendar: cal))
        XCTAssertNil(YearInPeopleSeason.offeredYear(now: date(2025, 6, 12), firstUse: first, calendar: cal), "not before a full year")
    }

    func testDefaultYear() {
        XCTAssertEqual(YearInPeopleSeason.defaultYear(now: date(2027, 1, 2), calendar: cal), 2026)
        XCTAssertEqual(YearInPeopleSeason.defaultYear(now: date(2026, 7, 2), calendar: cal), 2026)
    }

    // MARK: Event mode

    func testTitlesThatLookLikeEvents() {
        for t in ["Web Summit 2026", "RubyConf", "Founders Meetup", "AWS re:Invent Expo", "ETHGlobal Hackathon",
                  "Product Demo Day", "Mumbai Tech Week", "HR Tech Conference (Day 2)"] {
            XCTAssertTrue(EventModeDetector.looksLikeEvent(t), t)
        }
        for t in ["1:1 with Neha", "Standup", "Dentist", "Confirm flights", "Lunch with the Forums team"] {
            XCTAssertFalse(EventModeDetector.looksLikeEvent(t), t)
        }
    }

    func testPickPrefersTodaysEarliestUnfinishedEvent() {
        let now = date(2026, 11, 15, 11)
        let events: [EventModeDetector.Event] = [
            .init(id: "a", title: "Standup", start: date(2026, 11, 15, 9), end: date(2026, 11, 15, 10)),
            .init(id: "b", title: "Breakfast Meetup", start: date(2026, 11, 15, 8), end: date(2026, 11, 15, 10)),
            .init(id: "c", title: "Web Summit", start: cal.startOfDay(for: now), end: date(2026, 11, 16, 0)),
            .init(id: "d", title: "Pitch Conference", start: date(2026, 11, 15, 14), end: date(2026, 11, 15, 18)),
        ]
        XCTAssertEqual(EventModeDetector.pick(events, now: now, calendar: cal)?.id, "c", "the meetup is over; the all-day summit started first")
        XCTAssertNil(EventModeDetector.pick([events[0]], now: now, calendar: cal))
    }

    func testCleanName() {
        XCTAssertEqual(EventModeDetector.cleanName("Web Summit 2026 (Day 2)"), "Web Summit")
        XCTAssertEqual(EventModeDetector.cleanName("RubyConf – 2026"), "RubyConf")
        XCTAssertEqual(EventModeDetector.cleanName("Founders Meetup"), "Founders Meetup")
    }

    // MARK: In the briefing

    @MainActor
    func testEventModeSitsInTodayWithoutTakingAPersonSlot() {
        let event = EventModeDetector.Event(id: "e1", title: "Web Summit 2026", start: .now, end: .now.addingTimeInterval(3600))
        let item = ForYouItem.eventMode(event)
        XCTAssertEqual(item.kind, .meeting)
        XCTAssertEqual(item.title, "At Web Summit?")
        XCTAssertFalse(item.isAboutAPerson)
        let b = ForYouEngine.assemble([.meeting: [item]])
        XCTAssertEqual(b.section(.meeting)?.items.map(\.id), [item.id])
        XCTAssertTrue(ForYouEngine.assemble([.meeting: [item]], hidden: [item.id]).isEmpty, "Not now hides it")
    }

    @MainActor
    func testYearInPeopleIsLowestPriorityAndCapped() {
        let recap = ForYouItem.yearInPeople(2026)
        XCTAssertEqual(recap.title, "Your 2026 in people")
        let quiet = ForYouEngine.assemble([.lookBack: [recap, ForYouItem.yearInPeople(2025)]])
        XCTAssertEqual(quiet.sections.map(\.kind), [.lookBack])
        XCTAssertEqual(quiet.section(.lookBack)?.items.count, 1)

        var full: [ForYouItem.Kind: [ForYouItem]] = [:]
        for k in ForYouItem.Kind.allCases where k != .lookBack {
            full[k] = (0..<5).map { n in
                ForYouItem(id: "\(k.rawValue):\(n)", kind: k, personID: recap.personID, personUUID: UUID(),
                           firstName: "P", name: "P", title: "P", reason: "r", date: .now)
            }
        }
        full[.lookBack] = [recap]
        let b = ForYouEngine.assemble(full)
        XCTAssertEqual(b.items.count, ForYouEngine.maxItems)
        XCTAssertFalse(b.sections.contains { $0.kind == .lookBack }, "a full day leaves no room for the recap")
    }
}
