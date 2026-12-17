import CoreData
import XCTest
@testable import Contax

final class IMAPParserTests: XCTestCase {
    func testParsesEnvelopesWithLiteralsAndNIL() {
        let reply = """
        * 1 FETCH (UID 101 INTERNALDATE "14-Nov-2026 10:00:00 +0000" ENVELOPE ("Fri, 14 Nov 2026 10:00:00 +0000" "Hi" (("Priya Shah" NIL "priya" "stripe.com")) (("Priya Shah" NIL "priya" "stripe.com")) NIL (("Alex" NIL "alex" "example.com")) NIL NIL NIL "<abc@stripe.com>"))\r
        * 2 FETCH (UID 102 ENVELOPE ("Sat, 15 Nov 2026 09:00:00 -0800" {11}\r
        Hello world (({4}\r
        Gabe NIL "gabe" "BlueAshva.com")) NIL NIL (("Me" NIL "me" "x.com")) (("Kyle" NIL "kyle" "x.com")) NIL NIL "<m2@x>"))\r
        C3 OK FETCH completed\r

        """
        let envs = IMAPParser.parseFetch(reply)
        XCTAssertEqual(envs.count, 2)
        XCTAssertEqual(envs[0].uid, 101)
        XCTAssertEqual(envs[0].from.first?.email, "priya@stripe.com")
        XCTAssertEqual(envs[0].from.first?.name, "Priya Shah")
        XCTAssertEqual(envs[0].to.first?.email, "alex@example.com")
        XCTAssertTrue(envs[0].cc.isEmpty)
        XCTAssertEqual(envs[0].messageID, "<abc@stripe.com>")
        XCTAssertNotNil(envs[0].date)
        XCTAssertEqual(envs[1].uid, 102)
        XCTAssertEqual(envs[1].from.first?.name, "Gabe")
        XCTAssertEqual(envs[1].from.first?.email, "gabe@blueashva.com")
        XCTAssertEqual(envs[1].cc.first?.email, "kyle@x.com")
    }

    func testParsesListForSentFolder() {
        let reply = "* LIST (\\HasNoChildren) \"/\" \"INBOX\"\r\n* LIST (\\HasNoChildren \\Sent) \"/\" \"Sent Messages\"\r\nC2 OK LIST done\r\n"
        let list = IMAPParser.parseList(reply)
        XCTAssertEqual(list.count, 2)
        XCTAssertEqual(list[1].name, "Sent Messages")
        XCTAssertTrue(list[1].attributes.contains("\\Sent"))
    }

    func testDatesAndQuoting() {
        XCTAssertNotNil(IMAPParser.parseRFC2822("Fri, 14 Nov 2026 10:00:00 +0000 (UTC)"))
        XCTAssertNotNil(IMAPParser.parseInternalDate("14-Nov-2026 10:00:00 +0000"))
        XCTAssertEqual(IMAPParser.quote("pa\"ss\\"), "\"pa\\\"ss\\\\\"")
    }
}

final class EmailMappingTests: XCTestCase {
    func testAddressHeaderParsing() {
        let a = EmailAddressParser.parse("\"Ruiz, Gabe\" <Gabe@X.com>, sam@y.io, Priya <priya@stripe.com>")
        XCTAssertEqual(a.map(\.email), ["gabe@x.com", "sam@y.io", "priya@stripe.com"])
        XCTAssertEqual(a.first?.name, "Ruiz, Gabe")
    }

    func testGraphMapping() {
        let inbox = """
        {"value":[{"id":"m1","receivedDateTime":"2026-11-10T09:00:00Z","from":{"emailAddress":{"name":"Priya","address":"Priya@Stripe.com"}}},
                  {"id":"m2","receivedDateTime":"2026-11-10T10:00:00Z","from":{"emailAddress":{"name":"Me","address":"me@x.com"}}}]}
        """.data(using: .utf8)!
        let tps = OutlookConnector.touchpoints(fromGraph: inbox, folder: .inbox, selfEmail: "me@x.com")
        XCTAssertEqual(tps.count, 1)
        XCTAssertEqual(tps[0].handles, ["priya@stripe.com"])
        XCTAssertEqual(tps[0].direction, .incoming)
        XCTAssertEqual(tps[0].source, .outlook)

        let sent = """
        {"value":[{"id":"s1","sentDateTime":"2026-11-11T09:00:00.123Z","toRecipients":[{"emailAddress":{"name":"Gabe","address":"gabe@x.com"}}],"ccRecipients":[{"emailAddress":{"name":"Kyle","address":"kyle@x.com"}}]}]}
        """.data(using: .utf8)!
        let out = OutlookConnector.touchpoints(fromGraph: sent, folder: .sentitems, selfEmail: "me@x.com")
        XCTAssertEqual(out.first?.handles, ["gabe@x.com", "kyle@x.com"])
        XCTAssertEqual(out.first?.direction, .outgoing)
    }

    func testGmailMapping() {
        let sent = """
        {"id":"g1","labelIds":["SENT"],"internalDate":"1794600000000","payload":{"headers":[
          {"name":"From","value":"Me <me@x.com>"},{"name":"To","value":"Priya <priya@stripe.com>, \\"Ruiz, Gabe\\" <gabe@x.com>"}]}}
        """.data(using: .utf8)!
        let tps = GmailConnector.touchpoints(fromGmailMessage: sent, selfEmail: "me@x.com")
        XCTAssertEqual(tps.first?.handles, ["priya@stripe.com", "gabe@x.com"])
        XCTAssertEqual(tps.first?.direction, .outgoing)

        let promo = """
        {"id":"g2","labelIds":["INBOX","CATEGORY_PROMOTIONS"],"internalDate":"1794600000000","payload":{"headers":[{"name":"From","value":"deals@shop.com"}]}}
        """.data(using: .utf8)!
        XCTAssertTrue(GmailConnector.touchpoints(fromGmailMessage: promo, selfEmail: nil).isEmpty)
    }

    func testPKCEChallengeMatchesRFC7636() {
        XCTAssertEqual(OAuthPKCE.codeChallenge(for: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"), "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
        let v = OAuthPKCE.codeVerifier()
        XCTAssertGreaterThanOrEqual(v.count, 43)
        XCTAssertFalse(v.contains("="))
    }

    func testVideoCallDetection() {
        XCTAssertTrue(CalendarConnector.isVideoCall(texts: [nil, "Join: https://us02web.zoom.us/j/123", nil]))
        XCTAssertTrue(CalendarConnector.isVideoCall(texts: ["https://meet.google.com/abc-defg-hij"]))
        XCTAssertTrue(CalendarConnector.isVideoCall(texts: [nil, nil, "https://teams.microsoft.com/l/meetup-join/x"]))
        XCTAssertFalse(CalendarConnector.isVideoCall(texts: ["Blue Bottle, Hayes Valley", "Bring the deck"]))
    }
}

final class InteractionImporterTests: StoreTestCase {
    private func tp(_ handles: [String], names: [String] = [], channel: ImportedTouchpoint.Channel = .email,
                    direction: ImportedTouchpoint.Direction = .incoming, date: Date = .now, id: String = UUID().uuidString) -> ImportedTouchpoint {
        ImportedTouchpoint(handles: handles, names: names, date: date, channel: channel, direction: direction, source: .imap, externalID: id)
    }

    func testCollapsesEmailsPerDayAndDedupes() {
        let priya = makePerson("Priya", "Shah", emails: ["priya@stripe.com"])
        ctx.saveIfNeeded()
        let id = UUID().uuidString
        let r = InteractionImporter.ingest([
            tp(["Priya@Stripe.com"], id: id),
            tp(["priya@stripe.com"], direction: .outgoing),
            tp(["priya@stripe.com"], id: id),          // duplicate message ID
            tp(["stranger@nowhere.com"]),               // unmatched
        ], in: ctx)
        XCTAssertEqual(r.created, 1)
        XCTAssertEqual(r.merged, 1)
        XCTAssertEqual(r.duplicates, 1)
        XCTAssertEqual(r.unmatched, 1)
        let emails = priya.interactionList.filter { $0.interactionKind == .email }
        XCTAssertEqual(emails.count, 1)
        XCTAssertEqual(emails.first?.messageCount, 2)
        XCTAssertEqual(emails.first?.direction, "both")
        XCTAssertEqual(emails.first?.source, "imap")
        XCTAssertNotNil(priya.lastContactedAt)
    }

    func testResolvesPhonesNamesAndSkipsSelf() {
        let priya = makePerson("Priya", "Shah", phones: ["+1 415 555 0134"])
        let gabe = makePerson("Gabe", "Ruiz")
        let me = makePerson("Alex", "Morgan", emails: ["me@x.com"])
        me.isMe = true
        ctx.saveIfNeeded()
        let resolver = PersonResolver(people: DataStore.fetchPeople(in: ctx))
        XCTAssertEqual(resolver.resolve(sender: "(415) 555-0134"), priya)
        XCTAssertEqual(resolver.resolve(sender: "Gabe Ruiz"), gabe)
        XCTAssertEqual(resolver.resolve(sender: "Priya Shah <unknown@x.com>"), priya, "unknown address falls back to a unique name")
        XCTAssertNil(resolver.resolve(sender: "me@x.com"))
        XCTAssertEqual(resolver.resolve(handles: [], names: ["Gabe Ruiz"]), [gabe])
    }

    func testMeetingsAreOnePerEventAndPersonAndSkipOldLoggerDuplicates() {
        let gabe = makePerson("Gabe", "Ruiz", emails: ["gabe@x.com"])
        ctx.saveIfNeeded()
        let start = daysAgo(2)
        let eventID = "evt-\(UUID().uuidString)" // the seen-ID store persists between runs
        var meeting = tp(["gabe@x.com"], channel: .meeting, date: start, id: eventID)
        meeting.title = "Coffee"
        meeting.source = .calendar
        XCTAssertEqual(InteractionImporter.ingest([meeting], in: ctx).created, 1)
        var again = meeting
        again.externalID = eventID + "-other-device"
        XCTAssertEqual(InteractionImporter.ingest([again], in: ctx).created, 0, "same person, day and title is treated as the same meeting")
        XCTAssertEqual(gabe.interactionList.filter { $0.interactionKind == .meeting }.count, 1)
    }

    func testDeleteImportedRecomputesLastContacted() {
        let priya = makePerson("Priya", "Shah", emails: ["priya@stripe.com"])
        ctx.saveIfNeeded()
        DataStore.logInteraction(.call, with: priya, date: daysAgo(30))
        InteractionImporter.ingest([tp(["priya@stripe.com"], date: daysAgo(1))], in: ctx)
        XCTAssertGreaterThan(priya.lastContactedAt ?? .distantPast, daysAgo(2))
        InteractionImporter.deleteImported(from: .imap, in: ctx)
        XCTAssertEqual(priya.interactionList.filter { $0.source == "imap" }.count, 0)
        XCTAssertLessThan(priya.lastContactedAt ?? .distantPast, daysAgo(29))
    }

    func testTimelineDetailFormatting() {
        let priya = makePerson("Priya", "Shah", emails: ["priya@stripe.com"])
        ctx.saveIfNeeded()
        InteractionImporter.ingest([tp(["priya@stripe.com"]), tp(["priya@stripe.com"], direction: .outgoing)], in: ctx)
        let i = priya.interactionList.first { $0.source == "imap" }!
        XCTAssertEqual(TouchpointFormat.detail(for: i), "2 emails · both ways · iCloud Mail & IMAP")
    }
}
