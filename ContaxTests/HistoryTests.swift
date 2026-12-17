import CoreData
import XCTest
@testable import Contax

// MARK: - WhatsApp parser

final class WhatsAppParserTests: XCTestCase {
    private var utc: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }

    private func day(_ y: Int, _ m: Int, _ d: Int) -> Date { utc.date(from: DateComponents(year: y, month: m, day: d))! }

    func testIOSExportWithInvisibleMarksAnd12HourTimes() {
        let text = """
        \u{200E}[15/11/26, 9:41:03\u{202F}PM] Mom: \u{200E}Messages and calls are end-to-end encrypted. No one outside of this chat can read them.
        [15/11/26, 9:41:03\u{202F}PM] Mom: Did you eat?
        [15/11/26, 9:45:10\u{202F}PM] Arpit Bansal: Yes ma
        a second line of the same message
        [16/11/26, 12:05:00\u{202F}AM] Mom: \u{200E}image omitted
        [16/11/26, 8:00:00\u{202F}AM] Mom: Good morning
        """
        let chat = WhatsAppChatParser.parse(text, fileName: "WhatsApp Chat - Mom.zip", calendar: utc)
        XCTAssertEqual(chat.chatName, "Mom")
        XCTAssertEqual(chat.senderCounts["Mom"], 3, "the encryption notice isn't a message; media still counts")
        XCTAssertEqual(chat.senderCounts["Arpit Bansal"], 1)
        XCTAssertEqual(chat.days[day(2026, 11, 15)]?["Mom"], 1)
        XCTAssertEqual(chat.days[day(2026, 11, 16)]?["Mom"], 2, "12:05 AM belongs to the next day")
        XCTAssertFalse(chat.isGroup)
        XCTAssertEqual(utc.component(.hour, from: chat.lastDate!), 8)
    }

    func testAndroidExport24Hour() {
        let text = """
        15/11/2026, 21:41 - Messages and calls are end-to-end encrypted. No one outside of this chat, not even WhatsApp, can read or listen to them.
        15/11/2026, 21:41 - Rahul Sharma: Dinner tomorrow?
        15/11/2026, 21:50 - Arpit: Sure
        02/12/2026, 07:05 - Rahul Sharma: <Media omitted>
        """
        let chat = WhatsAppChatParser.parse(text, fileName: "WhatsApp Chat with Rahul Sharma.txt", calendar: utc)
        XCTAssertEqual(chat.chatName, "Rahul Sharma")
        XCTAssertEqual(chat.messageCount, 3)
        XCTAssertNotNil(chat.days[day(2026, 12, 2)], "day > 12 in the first slot means day/month order")
        XCTAssertNil(chat.days[day(2026, 2, 12)])
    }

    func testMonthFirstInferredFromValuesOver12() {
        let text = """
        11/15/26, 9:41 PM - Sam: hey
        12/01/26, 10:00 AM - Sam: hi again
        """
        let chat = WhatsAppChatParser.parse(text, dayFirst: true, calendar: utc)
        XCTAssertNotNil(chat.days[day(2026, 11, 15)])
        XCTAssertNotNil(chat.days[day(2026, 12, 1)], "the hint is ignored once a value > 12 shows the order")
    }

    func testAmbiguousDatesFollowHint() {
        let text = "[03/04/26, 10:00:00] Priya: hi\n"
        XCTAssertNotNil(WhatsAppChatParser.parse(text, dayFirst: true, calendar: utc).days[day(2026, 4, 3)])
        XCTAssertNotNil(WhatsAppChatParser.parse(text, dayFirst: false, calendar: utc).days[day(2026, 3, 4)])
    }

    func testGroupChatAndSystemNotices() {
        let text = """
        [01/10/26, 10:00:00 AM] Family: \u{200E}Papa created group “Family”
        [01/10/26, 10:01:00 AM] Papa: Welcome all
        [01/10/26, 10:02:00 AM] Didi: 🙏
        [01/10/26, 10:03:00 AM] Arpit: hi
        [01/10/26, 10:04:00 AM] Papa: \u{200E}Papa added Bhai
        """
        let chat = WhatsAppChatParser.parse(text, fileName: "WhatsApp Chat - Family.zip", calendar: utc)
        XCTAssertTrue(chat.isGroup)
        XCTAssertEqual(chat.senderCounts["Papa"], 1)
        XCTAssertNil(chat.senderCounts["Family"])
    }

    func testFileNames() {
        XCTAssertEqual(WhatsAppChatParser.chatName(fromFileName: "WhatsApp Chat with Mom.txt"), "Mom")
        XCTAssertEqual(WhatsAppChatParser.chatName(fromFileName: "WhatsApp Chat - Rahul S (2).zip"), "Rahul S")
        XCTAssertNil(WhatsAppChatParser.chatName(fromFileName: "_chat.txt"))
    }

    func testUnzipsDeflatedAndStoredExports() throws {
        let deflated = Data(base64Encoded: "UEsDBBQAAgAIAHBsb13yFrhPDAEAAFAKAAAJABwAX2NoYXQudHh0VVQJAAPLZ/lqy2f5anV4CwABBPUBAAAEAAAAAKXWQWoCMRTG8b2neAeoOu89tXU2Reh2xL10ESavdcCZyCSCs/MEHtKTGAqzETflC4GEwJ9sfpDcr7d9wfNC5rJ6o3VZFHnSpvqmKrQl3a+3ymJ0vxbJdZ5qdzzmXW9knZ+mMM1L3tb9cErmZ7QNFDqjcE6x8Xn9oXRoItUHl3LbUW/O5yNrZ5M96/O1u/Har8bTEM5kLn3S5cV4qhmqBaoVqhdQvYTqFVS/Q/UHVK+RmiFrDFljyBpD1hiyxpA1hqwxZI0hawxZE8iaQNYEsiaQNYGsCWRNIGsCWRPImkDWFLKmkDWFrClkTSFrCllTyJpC1hSypv+3thjrvxd0/Cdu+lOTShryD7F1kwdQSwECHgMUAAIACABwbG9d8ha4TwwBAABQCgAACQAYAAAAAAABAAAApIEAAAAAX2NoYXQudHh0VVQFAAPLZ/lqdXgLAAEE9QEAAAQAAAAAUEsFBgAAAAABAAEATwAAAE8BAAAAAA==")!
        XCTAssertTrue(MiniZip.isZip(deflated))
        let txt = try XCTUnwrap(MiniZip.extractFirst(from: deflated) { $0.hasSuffix("_chat.txt") })
        let chat = WhatsAppChatParser.parse(WhatsAppChatParser.decode(txt), calendar: utc)
        XCTAssertEqual(chat.senderCounts["Mom"], 40)
        XCTAssertEqual(chat.senderCounts["Arpit"], 1)

        let stored = Data(base64Encoded: "UEsDBAoAAAAAAHtsb10E9SwYHgAAAB4AAAAMABwAV2hhdHNBcHAudHh0VVQJAAPiZ/lq4mf5anV4CwABBPUBAAAEAAAAADE1LzExLzIwMjYsIDIxOjQxIC0gUmFodWw6IGhpClBLAQIeAwoAAAAAAHtsb10E9SwYHgAAAB4AAAAMABgAAAAAAAAAAACkgQAAAABXaGF0c0FwcC50eHRVVAUAA+Jn+Wp1eAsAAQT1AQAABAAAAABQSwUGAAAAAAEAAQBSAAAAZAAAAAAA")!
        let small = try XCTUnwrap(MiniZip.extractFirst(from: stored) { $0.hasSuffix(".txt") })
        XCTAssertEqual(String(data: small, encoding: .utf8), "15/11/2026, 21:41 - Rahul: hi\n")
    }

    func testTouchpointsKeepOnlyCountsAndDirection() {
        let text = """
        [15/11/26, 9:41:03 PM] Mom: a
        [15/11/26, 9:42:03 PM] Mom: b
        [15/11/26, 9:45:10 PM] Arpit: c
        [17/11/26, 9:45:10 AM] Arpit: d
        """
        let chat = WhatsAppChatParser.parse(text, fileName: "WhatsApp Chat - Mom.zip", calendar: utc)
        let mom = UUID()
        let plan = WhatsAppImport.Plan(chat: chat, me: "Arpit", matches: ["Mom": mom])
        let tps = WhatsAppImport.touchpoints(for: plan, now: day(2026, 12, 1), calendar: utc)
        let id = mom.uuidString.lowercased()
        XCTAssertEqual(tps.map(\.externalID).sorted(), [
            "whatsapp:\(id):2026-11-15:in", "whatsapp:\(id):2026-11-15:out", "whatsapp:\(id):2026-11-17:out",
        ], "deterministic whatsapp:<person>:<day>:<in|out> keys")
        XCTAssertEqual(tps.first { $0.externalID.hasSuffix("15:in") }?.count, 2)
        XCTAssertEqual(tps.first { $0.externalID.hasSuffix("15:out") }?.direction, .outgoing)
        XCTAssertTrue(tps.allSatisfy { $0.upsert && $0.personIDs == [mom] })
        XCTAssertTrue(tps.allSatisfy { $0.title.isEmpty && $0.summary == nil }, "no message text is carried")
    }

    func testGroupKeysNeverCollideWithOneToOne() {
        let text = """
        [01/10/26, 10:01:00 AM] Papa: Welcome all
        [01/10/26, 10:02:00 AM] Didi: hi
        [01/10/26, 10:03:00 AM] Arpit: hi
        """
        let chat = WhatsAppChatParser.parse(text, fileName: "WhatsApp Chat - Family.zip", calendar: utc)
        let papa = UUID()
        let plan = WhatsAppImport.Plan(chat: chat, me: "Arpit", matches: ["Papa": papa])
        let tps = WhatsAppImport.touchpoints(for: plan, now: day(2026, 12, 1), calendar: utc)
        XCTAssertEqual(tps.count, 1)
        XCTAssertTrue(tps[0].externalID.hasPrefix("whatsapp:\(papa.uuidString.lowercased()):2026-10-01:in:g"))
        XCTAssertEqual(tps[0].summary, WhatsAppImport.groupSummary)
    }
}

// MARK: - Calendar title matcher

final class CalendarTitleMatcherTests: XCTestCase {
    let priya = UUID(), rahulS = UUID(), rahulV = UUID(), mom = UUID(), will = UUID(), sam = UUID(), kabir = UUID()

    var matcher: CalendarTitleMatcher {
        CalendarTitleMatcher(entries: [
            .init(id: priya, givenName: "Priya", familyName: "Shah"),
            .init(id: rahulS, givenName: "Rahul", familyName: "Sharma"),
            .init(id: rahulV, givenName: "Rahul", familyName: "Verma", nickname: "Rocky"),
            .init(id: mom, givenName: "Sunita", familyName: "Bansal", aliases: ["mom", "maa"]),
            .init(id: will, givenName: "Will", familyName: "Turner"),
            .init(id: sam, givenName: "Samantha", familyName: "Lee"),
            .init(id: kabir, givenName: "Kabir", familyName: ""),
        ], selfFirstName: "Arpit")
    }

    func testMatches() {
        let m = matcher
        XCTAssertEqual(m.match("Lunch w/ Priya"), [priya])
        XCTAssertEqual(m.match("Call with Rahul S"), [rahulS], "last-name initial disambiguates")
        XCTAssertEqual(m.match("Drinks with Rahul Verma"), [rahulV])
        XCTAssertEqual(m.match("Rocky's bday drinks"), [rahulV], "unique nickname, possessive stripped")
        XCTAssertEqual(m.match("Mom bday dinner"), [mom], "a birthday you celebrated together")
        XCTAssertEqual(m.match("Dinner with Maa & Priya"), [mom, priya])
        XCTAssertEqual(m.match("kabir’s farewell"), [kabir])
    }

    func testSkipsAmbiguousAndNonNames() {
        let m = matcher
        XCTAssertEqual(m.match("Rahul's bday drinks"), [], "two Rahuls, nothing else to go on")
        XCTAssertEqual(m.match("Focus time"), [])
        XCTAssertEqual(m.match("Will do taxes"), [], "everyday words aren't matched as first names")
        XCTAssertEqual(m.match("Will Turner catch-up"), [will], "…but the full name is")
        XCTAssertEqual(m.match("Sam coffee"), [], "no partial-name matches")
        XCTAssertEqual(m.match("Priyanka sync"), [], "word boundaries")
        XCTAssertEqual(m.match("Arpit / Priya 1:1"), [priya])
    }

    func testRoutineAndChannel() {
        XCTAssertTrue(HistoryBackfill.isRoutine("Gym"))
        XCTAssertTrue(HistoryBackfill.isRoutine("Focus block"))
        XCTAssertFalse(HistoryBackfill.isRoutine("Dinner with Mom"))
        XCTAssertEqual(HistoryBackfill.channel(title: "Call Rahul", texts: []), .call)
        XCTAssertEqual(HistoryBackfill.channel(title: "Catch up with Priya", texts: ["https://zoom.us/j/1"]), .video)
        XCTAssertEqual(HistoryBackfill.channel(title: "Dinner with Mom", texts: []), .meeting)
    }
}

// MARK: - Due logic, estimates & circle suggestions

final class HistoryStoreTests: StoreTestCase {
    private var defaults: UserDefaults!

    override func setUp() async throws {
        try await super.setUp()
        defaults = UserDefaults(suiteName: "HistoryStoreTests-\(UUID().uuidString)")
        DataStore.seedDefaults(in: ctx)
    }

    private func level(_ rank: Int16) -> ContactGroup { DataStore.groups(in: ctx, kind: .accessLevel).first { $0.accessRank == rank }! }

    private func imported(_ given: String, _ family: String = "") -> Person {
        let p = makePerson(given, family)
        p.addedSource = .estimated
        return p
    }

    func testUnknownHistoryIsNeverOverdue() {
        let mom = imported("Mom")
        DataStore.setAccessLevel(level(1), for: mom)
        XCTAssertFalse(mom.hasLoggedContact)
        XCTAssertFalse(mom.isDueForReconnect)
        XCTAssertNil(mom.daysSinceKnownTouch)
        XCTAssertTrue(ReconnectEngine.suggestions(from: [mom]).isEmpty)
        XCTAssertEqual(ReconnectEngine.sinceLastContact(mom), "Not sure when you last talked")
        XCTAssertEqual(mom.warmthLabel, "Not sure yet")
        XCTAssertGreaterThanOrEqual(mom.warmth, 0.45, "unknown isn't shown as drifting")
    }

    func testLastTalkedAsksCoreFirstMaxThreeADay() {
        let people = (0..<5).map { imported("Core\($0)") }
        people.forEach { DataStore.setAccessLevel(level(1), for: $0) }
        let circle = imported("Friend"); DataStore.setAccessLevel(level(2), for: circle)
        let stranger = imported("Stranger")
        let all = people + [circle, stranger]
        let asks = ReconnectEngine.lastTalkedAsks(from: all, defaults: defaults)
        XCTAssertEqual(asks.count, 3)
        XCTAssertTrue(asks.allSatisfy { $0.accessLevel?.accessRank == 1 })
        XCTAssertFalse(asks.contains(stranger))

        LastTalked.record(.notSure, for: asks[0], defaults: defaults)
        LastTalked.record(.thisMonth, for: asks[1], defaults: defaults)
        let next = ReconnectEngine.lastTalkedAsks(from: all, defaults: defaults)
        XCTAssertEqual(next.count, 1, "three a day")
        XCTAssertFalse(next.contains(asks[0]) || next.contains(asks[1]))
    }

    func testEstimateMakesCadenceWork() {
        let mom = imported("Mom")
        DataStore.setAccessLevel(level(1), for: mom)
        LastTalked.record(.fewMonths, for: mom, defaults: defaults)
        XCTAssertTrue(mom.hasLoggedContact)
        XCTAssertTrue(mom.lastTouchIsEstimate)
        XCTAssertTrue(mom.isDueForReconnect, "Core is every 2 weeks; a few months ago is overdue")
        XCTAssertTrue(ReconnectEngine.sinceLastContact(mom).contains("estimate"))
        let estimates = mom.interactionList.filter { $0.source == ConnectorSource.estimate.rawValue }
        XCTAssertEqual(estimates.count, 1)
        XCTAssertEqual(estimates.first?.interactionKind, .catchUp)

        // Answering again replaces the estimate.
        LastTalked.record(.thisWeek, for: mom, defaults: defaults)
        XCTAssertEqual(mom.interactionList.filter { $0.source == ConnectorSource.estimate.rawValue }.count, 1)
        XCTAssertFalse(mom.isDueForReconnect)
    }

    func testFamilyGetsWarmerCopy() {
        let mom = makePerson("Mom", createdDaysAgo: 400)
        DataStore.setAccessLevel(level(1), for: mom)
        mom.lastContactedAt = daysAgo(30)
        XCTAssertTrue(mom.isFamilyMember)
        XCTAssertEqual(mom.reachOutPhrase, "Call Mom")
        XCTAssertTrue(ReconnectEngine.suggestions(from: [mom]).first?.reason.hasPrefix("Call Mom") ?? false)
    }

    func testImporterUsesPersonIDsAndCounts() {
        let p = makePerson("Priya", "Shah")
        let day = daysAgo(3)
        let tp = ImportedTouchpoint(handles: [], date: day, channel: .message, direction: .both, source: .whatsapp,
                                    externalID: "wa:test:\(UUID().uuidString)", personIDs: [p.uuid], count: 12)
        let r = InteractionImporter.ingest([tp], in: ctx)
        XCTAssertEqual(r.created, 1)
        XCTAssertEqual(r.people, [p.uuid])
        XCTAssertEqual(p.interactionList.first?.messageCount, 12)
        XCTAssertEqual(InteractionImporter.ingest([tp], in: ctx).created, 0, "re-importing is a no-op")
    }

    func testWhatsAppReimportIsIncremental() {
        let mom = makePerson("Mom")
        func plan(_ text: String) -> WhatsAppImport.Plan {
            let chat = WhatsAppChatParser.parse(text, fileName: "WhatsApp Chat - Mom.zip", dayFirst: true)
            return WhatsAppImport.Plan(chat: chat, me: "Arpit", matches: ["Mom": mom.uuid])
        }
        let first = """
        [10/11/26, 9:00:00 AM] Mom: a
        [10/11/26, 9:01:00 AM] Arpit: b
        """
        let r1 = InteractionImporter.ingest(WhatsAppImport.touchpoints(for: plan(first)), in: ctx)
        XCTAssertEqual(r1.created, 2)

        // A later export of the same chat: the same day has more messages, and there's a new day.
        let second = first + """

        [10/11/26, 9:05:00 AM] Mom: c
        [12/11/26, 8:00:00 PM] Mom: d
        """
        let r2 = InteractionImporter.ingest(WhatsAppImport.touchpoints(for: plan(second)), in: ctx)
        XCTAssertEqual(r2.created, 1, "only the new day")
        XCTAssertEqual(r2.merged, 1, "the existing day gets fresh counts")
        let wa = mom.interactionList.filter { $0.source == "whatsapp" }
        XCTAssertEqual(wa.count, 3)
        XCTAssertEqual(wa.first { ($0.externalID ?? "").contains("2026-11-10:in") }?.messageCount, 2)

        // Importing the same export again changes nothing.
        let r3 = InteractionImporter.ingest(WhatsAppImport.touchpoints(for: plan(second)), in: ctx)
        XCTAssertEqual(r3.total, 0)
        XCTAssertEqual(mom.interactionList.filter { $0.source == "whatsapp" }.count, 3)
    }

    func testWhatsAppRefreshNudge() {
        let mom = makePerson("Mom")
        DataStore.setAccessLevel(level(1), for: mom)
        let now = Date.now
        WhatsAppRefresh.recordImport(people: [mom.uuid], through: daysAgo(40), now: daysAgo(40), defaults: defaults)
        XCTAssertTrue(WhatsAppRefresh.shouldNudge(mom, all: [mom], now: now, defaults: defaults))
        XCTAssertTrue(WhatsAppRefresh.shouldOfferCard([mom], now: now, defaults: defaults))
        WhatsAppRefresh.markOffered(now: daysAgo(2), defaults: defaults)
        XCTAssertFalse(WhatsAppRefresh.shouldOfferCard([mom], now: now, defaults: defaults), "at most every ~30 days")

        // The Mac companion logged something newer than the export: no nudge.
        let i = Interaction(context: ctx)
        i.kind = "message"; i.source = "whatsapp"; i.date = daysAgo(1); i.person = mom
        XCTAssertTrue(WhatsAppRefresh.companionActive([mom], now: now, defaults: defaults))
        XCTAssertFalse(WhatsAppRefresh.shouldNudge(mom, all: [mom], now: now, defaults: defaults))

        // Not for people outside Core/Circle.
        let other = makePerson("Acquaintance")
        WhatsAppRefresh.recordImport(people: [other.uuid], through: daysAgo(40), now: daysAgo(40), defaults: defaults)
        XCTAssertTrue(WhatsAppRefresh.stale([other], now: now, defaults: defaults).isEmpty)
    }

    // CircleSuggester (pure)

    func testSuggesterFamilyFrequencyAndNetwork() {
        typealias C = CircleSuggester.Candidate
        let mom = C(id: UUID(), givenName: "Mom")
        let spouse = C(id: UUID(), givenName: "Neha", familyName: "Bansal", relationToMe: "spouse")
        let cousin = C(id: UUID(), givenName: "Rohit", familyName: "Bansal")
        let friend = C(id: UUID(), givenName: "Priya", familyName: "Shah", touches90: 10, touches365: 20)
        let buddy = C(id: UUID(), givenName: "Kabir", touches90: 3, touches365: 6)
        let colleague = C(id: UUID(), givenName: "Dana", familyName: "Ross", touches365: 1)
        let rich = C(id: UUID(), givenName: "Old", familyName: "Friend", hasPhoto: true, hasBirthday: true)
        let nobody = C(id: UUID(), givenName: "Random", familyName: "Person")
        let placed = C(id: UUID(), givenName: "Dad", currentRank: 2)

        let s = CircleSuggester.suggest([mom, spouse, cousin, friend, buddy, colleague, rich, nobody, placed], meFamilyName: "Bansal")
        func rank(_ c: C) -> Int16? { s.first { $0.id == c.id }?.rank }
        XCTAssertEqual(rank(mom), 1)
        XCTAssertEqual(s.first { $0.id == mom.id }?.cadenceDays, FamilySignals.parentCadence)
        XCTAssertEqual(rank(spouse), 1)
        XCTAssertEqual(s.first { $0.id == spouse.id }?.isFamily, true)
        XCTAssertEqual(rank(cousin), 2, "same surname: relative, Circle")
        XCTAssertEqual(rank(friend), 1)
        XCTAssertEqual(rank(buddy), 2)
        XCTAssertEqual(rank(colleague), 3)
        XCTAssertEqual(rank(rich), 3)
        XCTAssertNil(rank(nobody))
        XCTAssertNil(rank(placed), "people already in a circle are never moved")
    }

    func testCommonSurnameIsNotFamily() {
        let many = (0..<10).map { CircleSuggester.Candidate(id: UUID(), givenName: "P\($0)", familyName: "Sharma") }
        let s = CircleSuggester.suggest(many, meFamilyName: "Sharma")
        XCTAssertTrue(s.isEmpty)
    }

    func testCoreIsCapped() {
        let many = (0..<30).map { CircleSuggester.Candidate(id: UUID(), givenName: "P\($0)", touches90: Double(10 + $0)) }
        let s = CircleSuggester.suggest(many, meFamilyName: "")
        XCTAssertEqual(s.filter { $0.rank == 1 }.count, CircleSuggester.coreLimit)
        XCTAssertEqual(s.count, 30)
    }

    func testApplyRespectsExistingPlacementAndAddsFamilyGroup() {
        let mom = makePerson("Mom")
        let placed = makePerson("Dad")
        DataStore.setAccessLevel(level(3), for: placed)
        let n = CircleSuggester.apply([
            .init(id: mom.uuid, rank: 1, isFamily: true, reason: "", cadenceDays: 7),
            .init(id: placed.uuid, rank: 1, isFamily: true, reason: "", cadenceDays: 7),
        ], in: ctx)
        XCTAssertEqual(n, 1)
        XCTAssertEqual(mom.accessLevel?.accessRank, 1)
        XCTAssertEqual(mom.reconnectDays, 7)
        XCTAssertTrue(mom.customGroups.contains { $0.name == "Family" })
        XCTAssertEqual(placed.accessLevel?.accessRank, 3)
    }

    func testCandidatesFromStoreReadRelationsOnYourCard() {
        let meCard = makePerson("Arpit", "Bansal")
        let sunita = makePerson("Sunita", "Bansal")
        let r = Relationship(context: ctx); r.kind = "parent"; r.otherName = "Sunita Bansal"; r.person = meCard
        let rel = CircleSuggester.relationsToMe(people: [meCard, sunita], selfCards: [meCard])
        XCTAssertEqual(rel[sunita.uuid], "parent")
        let (cands, _) = CircleSuggester.candidates(people: [meCard, sunita], in: ctx, userName: "Arpit Bansal")
        XCTAssertEqual(cands.map(\.id), [sunita.uuid], "your own contact card isn't suggested")
        XCTAssertEqual(cands.first?.relationToMe, "parent")
    }
}
