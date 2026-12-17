import CoreNFC
import XCTest
@testable import Contax

/// NFC / NameDrop support: NDEF payload routing, the write message, digital-card page extraction,
/// "just met" tracking and Me-card field filtering. Pure logic only: NFC sessions need a real device.
final class NFCTests: XCTestCase {

    // MARK: NDEF routing

    private let sampleVCard = """
    BEGIN:VCARD\r
    VERSION:3.0\r
    N:Lee;Sam;;;\r
    FN:Sam Lee\r
    ORG:Stripe\r
    TITLE:Product Manager\r
    TEL;TYPE=CELL:+1 415 555 0101\r
    EMAIL;TYPE=INTERNET,WORK:sam@stripe.com\r
    END:VCARD\r

    """

    func testMediaVCardRecordRoutesToVCard() {
        let data = Data(sampleVCard.utf8)
        let record = NFCNDEFPayload(format: .media, type: Data("text/vcard".utf8), identifier: Data(), payload: data)
        XCTAssertEqual(NFCPayloadRouter.item(from: record), .vcard(data))

        let xRecord = NFCNDEFPayload(format: .media, type: Data("TEXT/X-VCARD".utf8), identifier: Data(), payload: data)
        XCTAssertEqual(NFCPayloadRouter.item(from: xRecord), .vcard(data), "media types are matched case-insensitively")
    }

    func testWellKnownURIAndTextRecords() throws {
        let url = URL(string: "https://popl.co/card/abc123")!
        let uri = try XCTUnwrap(NFCNDEFPayload.wellKnownTypeURIPayload(url: url))
        XCTAssertEqual(NFCPayloadRouter.item(from: uri), .url(url))

        let text = try XCTUnwrap(NFCNDEFPayload.wellKnownTypeTextPayload(string: "Sam Lee 415 555 0101", locale: Locale(identifier: "en")))
        XCTAssertEqual(NFCPayloadRouter.item(from: text), .text("Sam Lee 415 555 0101"))
    }

    func testUnknownRecordIsIgnored() {
        let record = NFCNDEFPayload(format: .media, type: Data("image/png".utf8), identifier: Data(), payload: Data([0x89, 0x50]))
        XCTAssertNil(NFCPayloadRouter.item(from: record))
        let empty = NFCNDEFPayload(format: .empty, type: Data(), identifier: Data(), payload: Data())
        XCTAssertNil(NFCPayloadRouter.item(from: empty))
    }

    func testItemsAreRankedVCardThenURLThenText() throws {
        let text = try XCTUnwrap(NFCNDEFPayload.wellKnownTypeTextPayload(string: "hello", locale: Locale(identifier: "en")))
        let uri = try XCTUnwrap(NFCNDEFPayload.wellKnownTypeURIPayload(url: URL(string: "https://example.com/me")!))
        let card = NFCNDEFPayload(format: .media, type: Data("text/vcard".utf8), identifier: Data(), payload: Data(sampleVCard.utf8))
        let items = NFCPayloadRouter.items(from: [NFCNDEFMessage(records: [text, uri]), NFCNDEFMessage(records: [card])])
        XCTAssertEqual(items.count, 3)
        guard case .vcard = items[0], case .url = items[1], case .text = items[2] else {
            return XCTFail("Unexpected order: \(items)")
        }
    }

    func testURLClassification() {
        XCTAssertEqual(NFCPayloadRouter.classify(URL(string: "https://contax.app/c#abc")!), .contaxLink)
        XCTAssertEqual(NFCPayloadRouter.classify(URL(string: "https://example.com/files/sam.VCF")!), .vcardFile)
        XCTAssertEqual(NFCPayloadRouter.classify(URL(string: "https://example.com/card.vcard")!), .vcardFile)
        XCTAssertEqual(NFCPayloadRouter.classify(URL(string: "https://linktr.ee/samlee")!), .profilePage)
    }

    func testSnapshotsFromVCard() throws {
        let people = NFCPayloadRouter.snapshots(fromVCard: Data(sampleVCard.utf8))
        let sam = try XCTUnwrap(people.first)
        XCTAssertEqual(sam.givenName, "Sam")
        XCTAssertEqual(sam.familyName, "Lee")
        XCTAssertEqual(sam.organization, "Stripe")
        XCTAssertEqual(sam.jobTitle, "Product Manager")
        XCTAssertTrue(sam.emails.contains { $0.value == "sam@stripe.com" })
        XCTAssertTrue(sam.phones.contains { $0.value.filter(\.isNumber).hasSuffix("4155550101") })
    }

    func testSnapshotsFromGarbageIsEmpty() {
        XCTAssertTrue(NFCPayloadRouter.snapshots(fromVCard: Data([0xFF, 0xFE, 0x00])).isEmpty)
    }

    // MARK: Writing tags

    func testWriteMessageIncludesVCardWhenItFits() throws {
        let link = URL(string: "https://contax.app/c#token")!
        let card = Data(sampleVCard.utf8)
        let msg = try XCTUnwrap(NFCPayloadRouter.message(link: link, vcard: card, capacity: 8_000))
        XCTAssertEqual(msg.records.count, 2)
        XCTAssertEqual(NFCPayloadRouter.item(from: msg.records[0]), .url(link), "the link comes first so phones open the App Clip")
        XCTAssertEqual(NFCPayloadRouter.item(from: msg.records[1]), .vcard(card))
    }

    func testWriteMessageDropsVCardWhenTagIsSmall() throws {
        let link = URL(string: "https://contax.app/c#token")!
        let card = Data(sampleVCard.utf8)
        let linkOnly = NFCNDEFMessage(records: [try XCTUnwrap(NFCNDEFPayload.wellKnownTypeURIPayload(url: link))])
        // Room for the link but not the vCard (e.g. a 137-byte NTAG213).
        let msg = try XCTUnwrap(NFCPayloadRouter.message(link: link, vcard: card, capacity: linkOnly.length + 10))
        XCTAssertEqual(msg.records.count, 1)
        XCTAssertEqual(NFCPayloadRouter.item(from: msg.records[0]), .url(link))
    }

    func testWriteMessageIsNilWhenEvenTheLinkDoesNotFit() {
        let link = URL(string: "https://contax.app/c#" + String(repeating: "x", count: 400))!
        XCTAssertNil(NFCPayloadRouter.message(link: link, vcard: nil, capacity: 137))
    }

    // MARK: Digital card pages (Popl, Linq, Linktree, personal sites)

    func testExtractsJSONLDPerson() {
        let html = """
        <html><head><title>Sam Lee</title>
        <script type="application/ld+json">
        {"@context":"https://schema.org","@type":"Person","name":"Sam Lee","jobTitle":"Product Manager",
         "worksFor":{"@type":"Organization","name":"Stripe"},"email":"mailto:sam@stripe.com","telephone":"+14155550101",
         "address":{"@type":"PostalAddress","addressLocality":"San Francisco"},
         "sameAs":["https://www.linkedin.com/in/samlee"]}
        </script></head><body></body></html>
        """
        let r = ProfilePageExtractor.extract(html: html, url: URL(string: "https://samlee.dev")!)
        XCTAssertEqual(r.snapshot.givenName, "Sam")
        XCTAssertEqual(r.snapshot.familyName, "Lee")
        XCTAssertEqual(r.snapshot.jobTitle, "Product Manager")
        XCTAssertEqual(r.snapshot.organization, "Stripe")
        XCTAssertEqual(r.snapshot.emails.first?.value, "sam@stripe.com")
        XCTAssertEqual(r.snapshot.phones.first?.value, "+14155550101")
        XCTAssertEqual(r.snapshot.city, "San Francisco")
        XCTAssertTrue(r.snapshot.socials.contains { $0.service == "linkedin" })
    }

    func testExtractsFromOpenGraphAndLinks() {
        let html = """
        <html><head>
        <meta property="og:title" content="Sam Lee | Popl">
        <meta property="og:description" content="Product Manager at Stripe. Coffee, climbing, payments.">
        </head><body>
        <a href="/download/sam.vcf">Save contact</a>
        <a href="mailto:sam@stripe.com?subject=hi">Email</a>
        <a href="tel:+14155550101">Call</a>
        <a href="https://twitter.com/samlee">Twitter</a>
        <a href="https://github.com/samlee">GitHub</a>
        </body></html>
        """
        let page = URL(string: "https://popl.co/samlee")!
        let r = ProfilePageExtractor.extract(html: html, url: page)
        XCTAssertEqual(r.snapshot.givenName, "Sam")
        XCTAssertEqual(r.snapshot.familyName, "Lee")
        XCTAssertEqual(r.snapshot.jobTitle, "Product Manager")
        XCTAssertEqual(r.snapshot.organization, "Stripe")
        XCTAssertEqual(r.vcardURL?.absoluteString, "https://popl.co/download/sam.vcf", "relative .vcf links resolve against the page")
        XCTAssertEqual(r.snapshot.emails.map(\.value), ["sam@stripe.com"], "mailto query strings are stripped")
        XCTAssertEqual(r.snapshot.phones.map(\.value), ["+14155550101"])
        XCTAssertTrue(r.snapshot.socials.contains { $0.service == "twitter" })
        XCTAssertTrue(r.snapshot.socials.contains { $0.service == "github" })
        XCTAssertEqual(r.snapshot.socials.first?.url, page.absoluteString, "the card page itself is kept first as the website")
        XCTAssertTrue(r.headline.contains("Product Manager at Stripe"))
    }

    func testCompanyNameStopsAtSentenceBreaksButKeepsDottedNames() {
        XCTAssertEqual(ProfilePageExtractor.companyName("Stripe. Coffee, climbing"), "Stripe")
        XCTAssertEqual(ProfilePageExtractor.companyName("Acme Inc."), "Acme Inc.")
        XCTAssertEqual(ProfilePageExtractor.companyName("Booking.com"), "Booking.com")
        XCTAssertEqual(ProfilePageExtractor.companyName("Linear | Remote"), "Linear")
    }

    func testLinqStyleTitleIsCleaned() {
        let html = #"<html><head><meta property="og:title" content="Priya Shah's Linq"></head></html>"#
        let r = ProfilePageExtractor.extract(html: html, url: URL(string: "https://linqapp.com/priya")!)
        XCTAssertEqual(r.snapshot.givenName, "Priya")
        XCTAssertEqual(r.snapshot.familyName, "Shah")
    }

    func testDoesNotInventANameFromAGenericTitle() {
        let html = "<html><head><title>Welcome to my corner of the internet where I write about many things</title></head></html>"
        let r = ProfilePageExtractor.extract(html: html, url: URL(string: "https://example.com")!)
        XCTAssertTrue(r.snapshot.givenName.isEmpty, "long titles aren't treated as names")
    }

    // MARK: Just met (people newly added through NameDrop / Contacts)

    private func scratchDefaults() -> UserDefaults {
        let name = "contax.nfc.tests.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        return d
    }

    @MainActor
    func testJustMetRecordsNewPeopleOnceAndOrdersNewestFirst() {
        let d = scratchDefaults()
        let a = UUID(), b = UUID()
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertEqual(JustMet.record(newlyDetected: [a], now: t0, defaults: d, notify: false).map(\.id), [a])
        XCTAssertEqual(JustMet.record(newlyDetected: [a, b], now: t0.addingTimeInterval(60), defaults: d, notify: false).map(\.id), [b],
                       "already-tracked people aren't added twice")
        XCTAssertEqual(JustMet.active(d, now: t0.addingTimeInterval(120)).map(\.id), [b, a])
        XCTAssertTrue(JustMet.record(newlyDetected: [], now: t0, defaults: d, notify: false).isEmpty)
    }

    @MainActor
    func testJustMetExpiresAfterTheWindowAndHonoursDone() {
        let d = scratchDefaults()
        let a = UUID(), b = UUID()
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        JustMet.record(newlyDetected: [a, b], now: t0, defaults: d, notify: false)
        JustMet.markDone(a, defaults: d)
        XCTAssertEqual(JustMet.active(d, now: t0.addingTimeInterval(3600)).map(\.id), [b])
        XCTAssertTrue(JustMet.active(d, now: t0.addingTimeInterval(JustMet.window + 1)).isEmpty, "entries expire after 48 hours")

        JustMet.record(newlyDetected: [a], now: t0.addingTimeInterval(JustMet.window + 10), defaults: d, notify: false)
        XCTAssertEqual(JustMet.active(d, now: t0.addingTimeInterval(JustMet.window + 20)).map(\.id), [a],
                       "after expiry the same person can be tracked again")
        JustMet.markAllDone(defaults: d)
        XCTAssertTrue(JustMet.active(d, now: t0.addingTimeInterval(JustMet.window + 30)).isEmpty)
    }

    // MARK: Me card for NameDrop

    @MainActor
    func testMyCardFilteringKeepsOnlyTheProfileFields() {
        var me = PersonSnapshot()
        me.givenName = "Alex"; me.familyName = "Morgan"; me.nickname = "Lex"
        me.organization = "Contax"; me.jobTitle = "Founder"
        me.phones = [.init(label: "mobile", value: "+1 555 0100"), .init(label: "work", value: "+1 555 0199")]
        me.emails = [.init(label: "home", value: "alex@home.me"), .init(label: "work", value: "alex@contax.app")]
        me.birthday = .init(label: "birthday", day: 1, month: 2, year: 1990)
        me.socials = [.init(service: "website", username: "", url: "https://contax.app"), .init(service: "linkedin", username: "alex", url: "https://linkedin.com/in/alex")]

        let pro = MyCardSync.filtered(me, fields: [.name, .work, .workPhone, .workEmail, .website])
        XCTAssertEqual(pro.givenName, "Alex")
        XCTAssertEqual(pro.organization, "Contax")
        XCTAssertTrue(pro.nickname.isEmpty)
        XCTAssertEqual(pro.phones.map(\.value), ["+1 555 0199"])
        XCTAssertEqual(pro.emails.map(\.value), ["alex@contax.app"])
        XCTAssertNil(pro.birthday)
        XCTAssertEqual(pro.socials.map(\.service), ["website"])

        let personal = MyCardSync.filtered(me, fields: [.name, .nickname, .personalPhone, .personalEmail, .birthday, .socials])
        XCTAssertTrue(personal.organization.isEmpty)
        XCTAssertEqual(personal.phones.map(\.value), ["+1 555 0100"])
        XCTAssertEqual(personal.emails.map(\.value), ["alex@home.me"])
        XCTAssertNotNil(personal.birthday)
        XCTAssertEqual(personal.socials.map(\.service), ["linkedin"])
    }
}
