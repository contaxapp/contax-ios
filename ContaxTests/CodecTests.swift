import XCTest
@testable import Contax

final class VCardCodecTests: XCTestCase {
    private func sample() -> PersonSnapshot {
        var s = PersonSnapshot()
        s.givenName = "Sam"
        s.middleName = "J"
        s.familyName = "Lee"
        s.nickname = "Sammy"
        s.organization = "Acme; Inc"
        s.department = "R&D, Labs"
        s.jobTitle = "PM"
        s.phones = [.init(label: "mobile", value: "+1 415 555 0134"), .init(label: "work", value: "+44 20 7946 0958")]
        s.emails = [.init(label: "work", value: "sam@acme.com")]
        s.addresses = [.init(label: "home", street: "1 Main St", city: "Boston", state: "MA", postalCode: "02110", country: "USA")]
        s.socials = [.init(service: "linkedin", username: "samlee", url: "https://linkedin.com/in/samlee"),
                     .init(service: "website", username: "", url: "https://sam.dev")]
        s.birthday = .init(label: "birthday", day: 31, month: 10)
        s.notes = ["Likes coffee; hates tea,\nmet at YC"]
        return s
    }

    func testRoundTripPreservesFields() throws {
        let original = sample()
        let decoded = try XCTUnwrap(VCardCodec.decode(VCardCodec.encode(original)).first)
        XCTAssertEqual(decoded.givenName, "Sam")
        XCTAssertEqual(decoded.middleName, "J")
        XCTAssertEqual(decoded.familyName, "Lee")
        XCTAssertEqual(decoded.nickname, "Sammy")
        XCTAssertEqual(decoded.organization, "Acme; Inc")
        XCTAssertEqual(decoded.department, "R&D, Labs")
        XCTAssertEqual(decoded.jobTitle, "PM")
        XCTAssertEqual(decoded.phones, original.phones)
        XCTAssertEqual(decoded.emails, original.emails)
        XCTAssertEqual(decoded.addresses.first?.city, "Boston")
        XCTAssertEqual(decoded.addresses.first?.postalCode, "02110")
        XCTAssertEqual(decoded.socials.count, 2)
        XCTAssertEqual(decoded.socials.first { $0.service == "linkedin" }?.username, "samlee")
        XCTAssertEqual(decoded.notes, original.notes, "escaped ; , and newlines survive")
    }

    func testBirthdayWithoutYear() throws {
        let text = VCardCodec.encode(sample())
        XCTAssertTrue(text.contains("BDAY:--10-31"))
        let b = try XCTUnwrap(VCardCodec.decode(text).first?.birthday)
        XCTAssertEqual(b.day, 31)
        XCTAssertEqual(b.month, 10)
        XCTAssertEqual(b.year, 0)
    }

    func testBirthdayWithYearAndMultipleCards() {
        var a = sample(); a.birthday = .init(label: "birthday", day: 2, month: 3, year: 1990)
        var b = PersonSnapshot(); b.givenName = "Kai"
        let decoded = VCardCodec.decode(VCardCodec.encode([a, b]))
        XCTAssertEqual(decoded.count, 2)
        XCTAssertEqual(decoded[0].birthday, .init(label: "birthday", day: 2, month: 3, year: 1990))
        XCTAssertEqual(decoded[1].givenName, "Kai")
    }

    func testLongLinesAreFoldedAndUnfolded() throws {
        var s = PersonSnapshot(); s.givenName = "Long"
        s.notes = [String(repeating: "abcdefghij", count: 30)]
        let text = VCardCodec.encode(s)
        XCTAssertTrue(text.components(separatedBy: "\r\n").allSatisfy { $0.utf8.count <= 75 })
        XCTAssertEqual(VCardCodec.decode(text).first?.notes.first, s.notes.first)
    }
}

final class ContactLinkCodecTests: XCTestCase {
    func testRoundTrip() throws {
        var s = PersonSnapshot()
        s.givenName = "Priya"; s.familyName = "Shah"; s.organization = "Stripe"
        s.phones = [.init(label: "mobile", value: "+1 415 555 0134")]
        s.notes = ["private note"]
        s.groups = ["Core"]
        let url = try XCTUnwrap(ContactLinkCodec.url(for: s))
        XCTAssertEqual(url.host, "contax.app")
        XCTAssertNotNil(url.fragment, "payload lives in the fragment, never sent to servers")
        let decoded = try XCTUnwrap(ContactLinkCodec.snapshot(from: url))
        XCTAssertEqual(decoded.displayName, "Priya Shah")
        XCTAssertEqual(decoded.phones, s.phones)
        XCTAssertEqual(decoded.notes, [], "notes are stripped from share links")
        XCTAssertEqual(decoded.groups, [])
    }

    func testQueryParameterFallbackAndGarbage() throws {
        var s = PersonSnapshot(); s.givenName = "Q"
        let url = try XCTUnwrap(ContactLinkCodec.url(for: s))
        let token = try XCTUnwrap(url.fragment)
        XCTAssertEqual(ContactLinkCodec.snapshot(from: URL(string: "https://contax.app/c?d=\(token)")!)?.givenName, "Q")
        XCTAssertNil(ContactLinkCodec.snapshot(from: URL(string: "https://contax.app/c#notbase64!!")!))
        XCTAssertNil(ContactLinkCodec.snapshot(from: URL(string: "https://contax.app/c")!))
    }
}
