import CoreData
import XCTest
@testable import Contax

private let hour: TimeInterval = 3600
private let day: TimeInterval = 86_400

// MARK: - Waiting on you

final class WaitingOnYouTests: XCTestCase {
    let now = Date()

    private func msg(_ ago: TimeInterval, _ dir: Touch.Direction, group: Bool = false, source: String = "macWhatsApp") -> Touch {
        Touch(date: now.addingTimeInterval(-ago), channel: .message, direction: dir, isGroup: group, source: source)
    }

    func testIncomingInWindowIsWaiting() {
        let t = WaitingRule.pending([msg(5 * day, .outgoing), msg(2 * day, .incoming)], now: now)
        XCTAssertNotNil(t)
        XCTAssertEqual(WaitingRule.reason(firstName: "Rahul", touch: t!, now: now), "Rahul messaged you on WhatsApp 2 days ago")
    }

    func testOutgoingAfterCancels() {
        XCTAssertNil(WaitingRule.pending([msg(2 * day, .incoming), msg(1 * day, .outgoing)], now: now))
        // WhatsApp's per-direction rows on the same day: your later reply answers it.
        XCTAssertNil(WaitingRule.pending([msg(30 * hour, .incoming), msg(29 * hour, .outgoing)], now: now))
        // A call after it counts too.
        let call = Touch(date: now.addingTimeInterval(-day), channel: .call, direction: .incoming, source: "macCalls")
        XCTAssertNil(WaitingRule.pending([msg(2 * day, .incoming), call], now: now))
        // So does "we talked" logged by hand.
        XCTAssertNil(WaitingRule.pending([msg(2 * day, .incoming)], lastContactedAt: now.addingTimeInterval(-hour), now: now))
    }

    func testOutgoingBeforeDoesNotCancel() {
        XCTAssertNotNil(WaitingRule.pending([msg(30 * hour, .outgoing), msg(29 * hour, .incoming)], now: now))
    }

    func testWindow() {
        XCTAssertNil(WaitingRule.pending([msg(5 * hour, .incoming)], now: now), "too fresh: give it a night")
        XCTAssertNil(WaitingRule.pending([msg(17 * hour, .incoming)], now: now))
        XCTAssertNotNil(WaitingRule.pending([msg(19 * hour, .incoming)], now: now))
        XCTAssertNotNil(WaitingRule.pending([msg(13 * day, .incoming)], now: now))
        XCTAssertNil(WaitingRule.pending([msg(15 * day, .incoming)], now: now), "too old to be a reply")
    }

    func testGroupOnlyTrafficIgnored() {
        XCTAssertNil(WaitingRule.pending([msg(2 * day, .incoming, group: true)], now: now))
        // A group message after your 1:1 reply doesn't reopen it.
        XCTAssertNil(WaitingRule.pending([msg(3 * day, .incoming), msg(2 * day, .outgoing), msg(1 * day, .incoming, group: true)], now: now))
    }

    func testBothRowIsNotWaitingUnlessSplit() {
        let both = msg(2 * day, .both, source: "macMessages")
        XCTAssertNil(WaitingRule.pending([both], now: now))
        let split = WaitingRule.splitBothRow(both, using: [(both.date.addingTimeInterval(-hour), true), (both.date, false)])
        let t = WaitingRule.pending(split, now: now)
        XCTAssertNotNil(t, "they spoke last that day")
        XCTAssertEqual(WaitingRule.reason(firstName: "Neha", touch: t!, now: now), "Neha texted you 2 days ago")
        let answered = WaitingRule.splitBothRow(both, using: [(both.date.addingTimeInterval(-hour), false), (both.date, true)])
        XCTAssertNil(WaitingRule.pending(answered, now: now))
    }

    func testGroupRowDetection() {
        XCTAssertTrue(Touch.isGroupRow(externalID: "whatsapp:abc:2026-11-01:in:gXYZ", summary: nil))
        XCTAssertTrue(Touch.isGroupRow(externalID: "macmessages:abc:2026-11-01:in:g12", summary: nil))
        XCTAssertTrue(Touch.isGroupRow(externalID: nil, summary: "Group chat"))
        XCTAssertFalse(Touch.isGroupRow(externalID: "whatsapp:abc:2026-11-01:in", summary: nil))
    }

    func testTransactionalSenders() {
        XCTAssertTrue(ForYouText.looksTransactional(given: "", family: "", nickname: "", organization: "HDFC", phones: ["56161"]))
        XCTAssertTrue(ForYouText.looksTransactional(given: "VM-HDFCBK", family: "", nickname: "", organization: "", phones: []))
        XCTAssertTrue(ForYouText.looksTransactional(given: "Swiggy", family: "Support", nickname: "", organization: "", phones: ["9876543210"]))
        XCTAssertFalse(ForYouText.looksTransactional(given: "Rahul", family: "Mehta", nickname: "", organization: "", phones: ["+91 98765 43210"]))
    }
}

final class WaitingOnYouStoreTests: StoreTestCase {
    private func touch(_ p: Person, ago: TimeInterval, dir: String, source: String = "macWhatsApp", externalID: String = "") {
        let i = Interaction(context: ctx)
        i.kind = InteractionKind.message.rawValue
        i.date = Date().addingTimeInterval(-ago)
        i.direction = dir
        i.source = source
        i.externalID = externalID
        i.person = p
    }

    func testBuilderFindsWaitingAndSkipsTransactional() async throws {
        let rahul = makePerson("Rahul", "Mehta", phones: ["+919876543210"])
        touch(rahul, ago: 2 * day, dir: "in")
        let bank = makePerson("", phones: ["56161"], company: "HDFC Bank")
        touch(bank, ago: 2 * day, dir: "in", source: "macMessages")
        let replied = makePerson("Asha", "Rao", phones: ["+919000000001"])
        touch(replied, ago: 3 * day, dir: "in")
        touch(replied, ago: 1 * day, dir: "out")
        ctx.saveIfNeeded()

        let stats = PersonStatsIndex.compute(in: ctx)
        let out = ForYouBuilder.build(in: ctx, inputs: .init(stats: stats, useMessageStore: false))
        let waiting = out.candidates[.waiting] ?? []
        XCTAssertEqual(waiting.map(\.firstName), ["Rahul"])
        XCTAssertEqual(waiting.first?.reason, "Rahul messaged you on WhatsApp 2 days ago")
        XCTAssertEqual(waiting.first?.channel, .whatsapp)
    }
}

// MARK: - Celebrations: would you actually wish them?

final class CelebrationRuleTests: XCTestCase {
    let cal = Calendar.current
    let now = Date()

    /// An occurrence 3 days from now.
    private var occurrence: Date { cal.startOfDay(for: now.addingTimeInterval(3 * day)) }
    private var md: (month: Int, day: Int) { (cal.component(.month, from: occurrence), cal.component(.day, from: occurrence)) }

    private func reason(_ closeness: Closeness = .other, always: Bool = false, _ touches: [Touch] = []) -> CelebrationReason? {
        CelebrationRule.reason(firstName: "Rahul", month: md.month, day: md.day, occurrence: occurrence, closeness: closeness,
                               alwaysRemind: always, touches: touches, now: now, calendar: cal)
    }

    private func onDate(yearsAgo: Int, dayOffset: Int = 0, dir: Touch.Direction = .outgoing, group: Bool = false, channel: Touch.Channel = .message) -> Touch {
        let d = cal.date(byAdding: .day, value: dayOffset, to: cal.date(byAdding: .year, value: -yearsAgo, to: occurrence)!)!.addingTimeInterval(14 * hour)
        return Touch(date: d, channel: channel, direction: dir, isGroup: group, source: "macWhatsApp")
    }

    func testStrangerWithNothingIsNotWished() {
        XCTAssertNil(reason())
        // Old contact (two years ago) isn't enough on its own.
        XCTAssertNil(reason(.other, [Touch(date: now.addingTimeInterval(-700 * day), channel: .message, direction: .incoming)]))
    }

    func testClosePeopleAreWished() {
        XCTAssertEqual(reason(.partner)?.kind, .close)
        XCTAssertEqual(reason(.family)?.text, "Family")
        XCTAssertEqual(reason(.core)?.text, "In your Core circle")
        XCTAssertEqual(reason(.circle)?.text, "In your Circle")
    }

    func testContactInLastYear() {
        let r = reason(.other, [Touch(date: now.addingTimeInterval(-100 * day), channel: .call, direction: .incoming, source: "macCalls")])
        XCTAssertEqual(r?.kind, .recentContact)
        XCTAssertTrue(r?.text.hasPrefix("You last talked") ?? false)
        // Group traffic doesn't count as talking.
        XCTAssertNil(reason(.other, [Touch(date: now.addingTimeInterval(-10 * day), channel: .message, direction: .incoming, isGroup: true)]))
    }

    func testFrequentContact() {
        let weekly = (1...45).map { Touch(date: now.addingTimeInterval(-Double($0) * 7 * day / 6), channel: .message, direction: .both) }
        XCTAssertEqual(reason(.other, weekly)?.text, "You talk most weeks")
    }

    func testWishedLastYear() {
        let r = reason(.other, [onDate(yearsAgo: 1)])
        XCTAssertEqual(r?.kind, .wishedBefore(year: cal.component(.year, from: occurrence) - 1))
        XCTAssertEqual(r?.text, "You wished Rahul last year")
    }

    func testWishedWithinADayAndEarlierYears() {
        XCTAssertNotNil(reason(.other, [onDate(yearsAgo: 2, dayOffset: 1)]))
        XCTAssertNotNil(reason(.other, [onDate(yearsAgo: 2, dayOffset: -1, channel: .call)]))
        let y = cal.component(.year, from: occurrence) - 3
        XCTAssertEqual(reason(.other, [onDate(yearsAgo: 3)])?.text, "You wished Rahul in \(y)")
        XCTAssertNil(reason(.other, [onDate(yearsAgo: 2, dayOffset: 3)]), "three days off isn't a wish")
    }

    func testWishMustBeOutgoingAndDirect() {
        XCTAssertNil(reason(.other, [onDate(yearsAgo: 2, dir: .incoming)]))
        XCTAssertNil(reason(.other, [onDate(yearsAgo: 2, group: true)]))
    }

    func testAlwaysRemind() {
        XCTAssertEqual(reason(.other, always: true)?.kind, .alwaysRemind)
    }

    func testLeapDay() {
        let y = CelebrationRule.wishedYear(month: 2, day: 29, before: cal.date(from: DateComponents(year: 2028, month: 2, day: 29))!,
                                          touches: [Touch(date: cal.date(from: DateComponents(year: 2027, month: 2, day: 28, hour: 10))!,
                                                          channel: .message, direction: .outgoing)], calendar: cal)
        XCTAssertEqual(y, 2027)
    }
}

final class CelebrationStoreTests: StoreTestCase {
    func testUpcomingAppliesTheRule() throws {
        let cal = Calendar.current
        let soon = cal.date(byAdding: .day, value: 2, to: .now)!
        func bday(_ p: Person) { p.birthday = .init(label: "birthday", day: cal.component(.day, from: soon), month: cal.component(.month, from: soon), year: 1990) }
        let wished = makePerson("Rahul", "Mehta")
        bday(wished)
        let i = Interaction(context: ctx)
        i.kind = InteractionKind.message.rawValue
        i.direction = "out"
        i.source = "macWhatsApp"
        i.date = cal.date(byAdding: .year, value: -1, to: soon)!.addingTimeInterval(10 * hour)
        i.person = wished
        let stranger = makePerson("Old", "Classmate")
        bday(stranger)
        let pinned = makePerson("Pinned", "Person")
        bday(pinned)
        pinned.alwaysRemindDates = true
        ctx.saveIfNeeded()

        let all = CelebrationRule.upcoming(in: ctx, within: 7)
        XCTAssertEqual(all.count, 3)
        XCTAssertEqual(all.first { $0.firstName == "Rahul" }?.reason?.text, "You wished Rahul last year")
        XCTAssertNil(all.first { $0.firstName == "Old" }?.reason)
        XCTAssertEqual(all.first { $0.firstName == "Pinned" }?.reason?.kind, .alwaysRemind)
        XCTAssertEqual(all.first?.turning, cal.component(.year, from: soon) - 1990)

        let out = ForYouBuilder.build(in: ctx, inputs: .init(stats: PersonStatsIndex.compute(in: ctx), useMessageStore: false))
        XCTAssertEqual(Set((out.candidates[.celebration] ?? []).map(\.firstName)), ["Rahul", "Pinned"])
    }
}

// MARK: - Drifting

final class DriftingTests: XCTestCase {
    func testThresholds() {
        XCTAssertEqual(DriftRule.threshold(gap: 7), 17.5)
        XCTAssertFalse(DriftRule.isDrifting(daysSince: 17, gap: 7))
        XCTAssertTrue(DriftRule.isDrifting(daysSince: 18, gap: 7))
        // At least a week, even for daily people.
        XCTAssertEqual(DriftRule.threshold(gap: 1), 7)
        XCTAssertFalse(DriftRule.isDrifting(daysSince: 7, gap: 1))
        XCTAssertTrue(DriftRule.isDrifting(daysSince: 8, gap: 1))
        XCTAssertFalse(DriftRule.isDrifting(daysSince: 400, gap: nil), "no known rhythm, no drift")
        XCTAssertFalse(DriftRule.isDrifting(daysSince: nil, gap: 7))
    }

    func testWhoQualifies() {
        XCTAssertFalse(DriftRule.qualifies(closeness: .partner, contactDaysLastYear: 300))
        XCTAssertTrue(DriftRule.qualifies(closeness: .family, contactDaysLastYear: 0))
        XCTAssertTrue(DriftRule.qualifies(closeness: .core, contactDaysLastYear: 0))
        XCTAssertTrue(DriftRule.qualifies(closeness: .circle, contactDaysLastYear: 0))
        XCTAssertTrue(DriftRule.qualifies(closeness: .other, contactDaysLastYear: 12))
        XCTAssertFalse(DriftRule.qualifies(closeness: .other, contactDaysLastYear: 11))
        XCTAssertFalse(DriftRule.qualifies(closeness: .core, contactDaysLastYear: 50, neverNudge: true))
    }

    func testReason() {
        XCTAssertEqual(DriftRule.reason(firstName: "Rahul", gap: 7, daysSince: 35), "You usually talk to Rahul every week; it's been 5 weeks")
        XCTAssertEqual(DriftRule.reason(firstName: "Mom", gap: 1, daysSince: 9), "You usually talk to Mom every day; it's been 9 days")
    }
}

// MARK: - Cap and ordering

final class ForYouAssemblyTests: XCTestCase {
    private var ctx: NSManagedObjectContext!

    override func setUp() {
        super.setUp()
        ctx = PersistenceController(inMemory: true).viewContext
    }

    private func item(_ kind: ForYouItem.Kind, _ n: Int, closeness: Closeness = .other, days: Int = 0, ago: TimeInterval = 0,
                      person: UUID = UUID(), reason: String = "because") -> ForYouItem {
        let p = Person(context: ctx)
        var i = ForYouItem(id: "\(kind.rawValue):\(n)", kind: kind, personID: p.objectID, personUUID: person, firstName: "P\(n)",
                           name: "P\(n)", title: "P\(n)", reason: reason, date: Date().addingTimeInterval(-ago))
        i.closeness = closeness
        i.contactDaysLastYear = days
        return i
    }

    func testCapIsEightInPriorityOrder() {
        var c: [ForYouItem.Kind: [ForYouItem]] = [:]
        for k in ForYouItem.Kind.allCases { c[k] = (0..<5).map { item(k, $0) } }
        let b = ForYouEngine.assemble(c)
        XCTAssertEqual(b.items.count, ForYouEngine.maxItems)
        XCTAssertEqual(b.sections.map(\.kind), [.waiting, .meeting, .promise], "sections fill in priority order")
        XCTAssertEqual(b.sections.map(\.items.count), [3, 3, 2])
        XCTAssertNil(b.nextUp)
    }

    func testEmptySectionsSkippedAndSectionCaps() {
        let b = ForYouEngine.assemble([.drifting: (0..<6).map { item(.drifting, $0) }, .lifeUpdate: (0..<4).map { item(.lifeUpdate, $0) }])
        XCTAssertEqual(b.sections.map(\.kind), [.lifeUpdate, .drifting])
        XCTAssertEqual(b.sections.map(\.items.count), [2, 3])
    }

    func testHiddenReasonlessAndRepeatedPeopleDropped() {
        let shared = UUID()
        let b = ForYouEngine.assemble([
            .waiting: [item(.waiting, 0, person: shared), item(.waiting, 1), item(.waiting, 2, reason: " ")],
            .drifting: [item(.drifting, 3, person: shared), item(.drifting, 4)],
        ], hidden: ["waiting:1"])
        XCTAssertEqual(b.items.map(\.id), ["waiting:0", "drifting:4"])
    }

    func testWaitingRanking() {
        let ranked = ForYouEngine.rank([
            item(.waiting, 0, closeness: .other, days: 50, ago: 100),
            item(.waiting, 1, closeness: .other, days: 3, ago: 10),
            item(.waiting, 2, closeness: .circle, ago: 500),
            item(.waiting, 3, closeness: .partner, ago: 900),
            item(.waiting, 4, closeness: .circle, ago: 50),
        ], kind: .waiting)
        XCTAssertEqual(ranked.map(\.id), ["waiting:3", "waiting:4", "waiting:2", "waiting:0", "waiting:1"])
    }

    func testEmptyBriefingKeepsNextUp() {
        let b = ForYouEngine.assemble([:], nextUp: "Rahul's birthday · Tue 3 Dec")
        XCTAssertTrue(b.isEmpty)
        XCTAssertEqual(b.nextUp, "Rahul's birthday · Tue 3 Dec")
    }
}

// MARK: - Draft

final class ReplyDraftTests: XCTestCase {
    private func s(_ text: String, me: Bool, ago: TimeInterval, group: Bool = false) -> MessageContext.Snippet {
        .init(date: Date().addingTimeInterval(-ago), fromMe: me, text: text, source: .whatsapp, isGroup: group, score: 0)
    }

    private var convo: [MessageContext.Snippet] {
        [s("haan bhai kal milte hai", me: true, ago: 9 * hour), s("kya scene hai weekend ka", me: false, ago: 8 * hour),
         s("bas ghar pe hu yaar", me: true, ago: 7 * hour), s("chal goa chalte hai", me: false, ago: 6 * hour),
         s("acha sochta hu", me: true, ago: 5 * hour), s("bata dena jaldi", me: false, ago: 4 * hour)]
    }

    func testRefusesWithoutModel() {
        XCTAssertEqual(ReplyDrafter.prepare(purpose: .reply, firstName: "Rahul", snippets: convo, modelAvailable: false), .refuse(.noModel))
    }

    func testRefusesWithoutMessages() {
        XCTAssertEqual(ReplyDrafter.prepare(purpose: .reply, firstName: "Rahul", snippets: [], modelAvailable: true), .refuse(.noMessages))
        XCTAssertEqual(ReplyDrafter.prepare(purpose: .reply, firstName: "Rahul", snippets: convo, modelAvailable: true, storeAvailable: false), .refuse(.noMessages))
    }

    func testRefusesWithThinContext() {
        XCTAssertEqual(ReplyDrafter.prepare(purpose: .reply, firstName: "Rahul", snippets: Array(convo.prefix(3)), modelAvailable: true), .refuse(.notEnough))
        let theirs = convo.filter { !$0.fromMe }
        XCTAssertEqual(ReplyDrafter.prepare(purpose: .reply, firstName: "Rahul", snippets: theirs + theirs, modelAvailable: true), .refuse(.notEnough),
                       "needs your own messages to learn your style")
        let groups = convo.map { s($0.text, me: $0.fromMe, ago: 1, group: true) }
        XCTAssertEqual(ReplyDrafter.prepare(purpose: .reply, firstName: "Rahul", snippets: groups, modelAvailable: true), .refuse(.noMessages))
    }

    func testReadyMirrorsStyle() throws {
        guard case let .ready(_, prompt, context, style) = ReplyDrafter.prepare(purpose: .reply, firstName: "Rahul", snippets: convo, modelAvailable: true) else {
            return XCTFail("should be ready")
        }
        XCTAssertTrue(style.hinglish)
        XCTAssertTrue(style.lowercase)
        XCTAssertTrue(prompt.contains("Hinglish"))
        XCTAssertTrue(prompt.contains("Rahul: bata dena jaldi"))
        XCTAssertTrue(ReplyDrafter.accept("haan goa chalte hai, bata deta hu", context: context, names: ["Rahul"], style: style))
        XCTAssertFalse(ReplyDrafter.accept("haan, Priya bhi aayegi", context: context, names: ["Rahul"], style: style), "invented name")
        XCTAssertFalse(ReplyDrafter.accept("chal 25 ko milte hai", context: context, names: ["Rahul"], style: style), "invented number")
    }

    func testCleanStripsLabels() {
        XCTAssertEqual(ReplyDrafter.clean("User: \"haan bhai\""), "haan bhai")
    }
}

// MARK: - Save observer key filter

final class SaveObserverFilterTests: StoreTestCase {
    private func changes(_ edit: () -> Void) -> (edited: Set<UUID>, deletedPerson: Bool) {
        edit()
        let c = SyncCoordinator.contactChanges(in: ctx)
        ctx.saveIfNeeded()
        return c
    }

    func testViewTrackingAndDerivedFieldsDontPush() {
        let p = makePerson("Princy", phones: ["9876543210"])
        ctx.saveIfNeeded()
        XCTAssertTrue(changes { p.lastViewedAt = .now }.edited.isEmpty, "opening a person isn't a contact edit")
        XCTAssertTrue(changes { p.lastInteractionAt = .now; p.modifiedAt = .now }.edited.isEmpty)
        XCTAssertTrue(changes { p.snoozedUntil = .now; p.latelySummary = "x"; p.alwaysRemindDates = true }.edited.isEmpty)
        XCTAssertTrue(changes {
            let i = Interaction(context: ctx); i.kind = "message"; i.person = p
        }.edited.isEmpty, "a new interaction isn't a contact edit")
    }

    func testRealEditsStillPush() {
        let p = makePerson("Princy", phones: ["9876543210"])
        ctx.saveIfNeeded()
        XCTAssertEqual(changes { p.jobTitle = "Designer" }.edited, [p.uuid])
        XCTAssertEqual(changes { p.lastViewedAt = .now; p.organization = "Acme" }.edited, [p.uuid])
        XCTAssertEqual(changes {
            let ph = PhoneNumber(context: ctx); ph.value = "9123456789"; ph.person = p
        }.edited, [p.uuid])
        XCTAssertEqual(changes { p.phoneList.first?.value = "9000000000" }.edited, [p.uuid])
        let deleted = changes { ctx.delete(p) }
        XCTAssertTrue(deleted.deletedPerson)
    }

    func testKeySets() {
        XCTAssertFalse(SyncCoordinator.isContactChange(["lastViewedAt", "lastInteractionAt"]))
        XCTAssertTrue(SyncCoordinator.isContactChange(["lastViewedAt", "givenName"]))
    }

    func testRemoteChangeAuthors() {
        XCTAssertTrue(SyncCoordinator.includesCloudKitImport(["NSCloudKitMirroringDelegate.import"]))
        XCTAssertFalse(SyncCoordinator.includesCloudKitImport(["derived", "background", "app", nil]))
        XCTAssertFalse(SyncCoordinator.includesCloudKitImport(["NSCloudKitMirroringDelegate.export"]))
        XCTAssertTrue(SyncCoordinator.includesCloudKitImport(["background", "NSCloudKitMirroringDelegate.import"]))
    }
}
