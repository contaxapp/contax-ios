import XCTest
@testable import Contax

final class SearchQueryTests: XCTestCase {
    func testShortcutTokens() {
        let q = SearchQuery.parse("#Boston $Acme !Family @conference hello")
        XCTAssertEqual(q.tokens.map(\.field), [.location, .company, .group, .notes])
        XCTAssertEqual(q.tokens.map(\.value), ["Boston", "Acme", "Family", "conference"])
        XCTAssertEqual(q.freeText, ["hello"])
    }

    func testKeyValueAndQuotes() {
        let q = SearchQuery.parse(#"met:"Code Conf" company:Stripe title:PM arpit"#)
        XCTAssertEqual(q.tokens.count, 3)
        XCTAssertEqual(q.tokens[0].field, .met)
        XCTAssertEqual(q.tokens[0].value, "Code Conf")
        XCTAssertEqual(q.tokens[1].field, .company)
        XCTAssertEqual(q.tokens[2].field, .title)
        XCTAssertEqual(q.freeText, ["arpit"])
    }

    func testUnknownKeyIsFreeTextAndEmpty() {
        XCTAssertEqual(SearchQuery.parse("foo:bar").freeText, ["foo:bar"])
        XCTAssertTrue(SearchQuery.parse("   ").isEmpty)
        XCTAssertTrue(SearchQuery.parse("#").tokens.isEmpty, "a lone shortcut char isn't a token")
    }

    func testLevenshtein() {
        XCTAssertEqual(SearchEngine.levenshtein("kitten", "sitting"), 3)
        XCTAssertEqual(SearchEngine.levenshtein("", "abc"), 3)
        XCTAssertEqual(SearchEngine.levenshtein("same", "same"), 0)
    }

    func testMatchScoreTiers() {
        XCTAssertEqual(SearchEngine.matchScore("acme", in: ["acme corp"]), 10)
        XCTAssertEqual(SearchEngine.matchScore("ac", in: ["acme corp"]), 8)
        XCTAssertEqual(SearchEngine.matchScore("cme", in: ["acme corp"]), 6)
        XCTAssertEqual(SearchEngine.matchScore("acne", in: ["acme corp"]), 3, "one typo still matches")
        XCTAssertEqual(SearchEngine.matchScore("zzzz", in: ["acme corp"]), 0)
    }
}

@MainActor
final class SearchEngineTests: StoreTestCase {
    func testRankingAndTokens() {
        let arpit = makePerson("Arpit", "Bansal", phones: ["+91 98200 12345"], company: "Blue Ashva Capital", city: "Boston")
        makePerson("Gabe", "Ruiz", company: "Blue Ashva Capital", city: "New York")
        makePerson("Priya", "Shah", company: "Stripe", city: "Boston")
        let docs = DataStore.allPeople(in: ctx).map(SearchDocument.init)

        let byName = SearchEngine.search(SearchQuery.parse("arpit"), in: docs)
        XCTAssertEqual(byName.first?.person, arpit)
        XCTAssertEqual(byName.count, 1)

        let company = SearchEngine.search(SearchQuery.parse("$blue"), in: docs)
        XCTAssertEqual(Set(company.map(\.person.displayName)), ["Arpit Bansal", "Gabe Ruiz"])

        let narrowed = SearchEngine.search(SearchQuery.parse("$blue #boston"), in: docs)
        XCTAssertEqual(narrowed.map(\.person), [arpit], "tokens AND together")

        let fuzzy = SearchEngine.search(SearchQuery.parse("arpot"), in: docs)
        XCTAssertEqual(fuzzy.first?.person, arpit, "a one-letter typo still finds the person")

        let phone = SearchEngine.search(SearchQuery.parse("98200"), in: docs)
        XCTAssertEqual(phone.first?.person, arpit)

        XCTAssertTrue(SearchEngine.search(SearchQuery.parse("nobody"), in: docs).isEmpty)
    }

    func testSuggestions() {
        makePerson("A", company: "Acme"); makePerson("B", company: "Acme"); makePerson("C", company: "Apple")
        let docs = DataStore.allPeople(in: ctx).map(SearchDocument.init)
        XCTAssertEqual(SearchEngine.suggestions(for: .company, prefix: "a", in: docs), ["Acme", "Apple"])
    }
}

final class ContactParserTests: XCTestCase {
    func testTerseShorthand() {
        let r = ContactParser.parseWithRules("Arpit 9876543210 bday 31.10 cmpy Acme")
        XCTAssertEqual(r.snapshot.givenName, "Arpit")
        XCTAssertEqual(r.snapshot.organization, "Acme")
        // A ten-digit Indian mobile may be shown as +91 on devices in India.
        XCTAssertTrue(r.snapshot.phones.first?.value.filter(\.isNumber).hasSuffix("9876543210") == true)
        XCTAssertEqual(r.snapshot.birthday?.day, 31)
        XCTAssertEqual(r.snapshot.birthday?.month, 10)
    }

    func testSentenceWithEmailEventAndHashtag() {
        let r = ContactParser.parseWithRules("Sam Lee sam@x.com met at YC dinner #founders")
        XCTAssertEqual(r.snapshot.givenName, "Sam")
        XCTAssertEqual(r.snapshot.familyName, "Lee")
        XCTAssertEqual(r.snapshot.emails.map(\.value), ["sam@x.com"])
        XCTAssertEqual(r.snapshot.metEvent, "YC dinner")
        XCTAssertEqual(r.groupNames, ["founders"])
        XCTAssertTrue(r.snapshot.socials.isEmpty, "the email isn't also saved as a website")
    }

    func testParseDayMonth() {
        XCTAssertEqual(ContactParser.parseDayMonth("31.10"), .init(label: "birthday", day: 31, month: 10))
        XCTAssertEqual(ContactParser.parseDayMonth("31/10/1990"), .init(label: "birthday", day: 31, month: 10, year: 1990))
        XCTAssertEqual(ContactParser.parseDayMonth("Oct 31")?.month, 10)
        XCTAssertEqual(ContactParser.parseDayMonth("Oct 31")?.day, 31)
        XCTAssertEqual(ContactParser.parseDayMonth("31 October")?.day, 31)
        XCTAssertNil(ContactParser.parseDayMonth("13.25"))
        XCTAssertNil(ContactParser.parseDayMonth("soon"))
    }

    func testSocialProfileDetection() {
        let s = ContactParser.socialProfile(for: URL(string: "https://www.linkedin.com/in/samlee")!)
        XCTAssertEqual(s.service, "linkedin")
        XCTAssertEqual(s.username, "samlee")
        XCTAssertEqual(ContactParser.socialProfile(for: URL(string: "https://x.com/sam")!).service, "twitter")
    }
}
