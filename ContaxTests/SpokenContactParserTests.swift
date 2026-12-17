import XCTest
@testable import Contax

/// Dictated ("Speak to add") sentences, including Indian-English phrasing.
final class SpokenContactParserTests: XCTestCase {
    func testDescriptiveClauseNeverBecomesTheCompany() {
        let r = ContactParser.parseWithRules(
            "Just met Arjun Mehta from Stockgrove, which is a large financial trading firm that runs a very popular stock market investment app.",
            region: "IN")
        XCTAssertEqual(r.snapshot.givenName, "Arjun")
        XCTAssertEqual(r.snapshot.familyName, "Mehta")
        XCTAssertEqual(r.snapshot.organization, "Stockgrove")
        XCTAssertTrue(r.note.localizedCaseInsensitiveContains("large financial trading firm"), r.note)
    }

    func testDescriptiveClauseWithoutPunctuation() {
        let r = ContactParser.parseWithRules("Met Arjun from Stockgrove which is a large financial trading firm", region: "IN")
        XCTAssertEqual(r.snapshot.organization, "Stockgrove")
        XCTAssertEqual(r.snapshot.givenName, "Arjun")
    }

    func testAppositiveDescriptionGoesToNote() {
        let r = ContactParser.parseWithRules("Neha Gupta at Razorpay, a payments company in Bangalore", region: "IN")
        XCTAssertEqual(r.snapshot.organization, "Razorpay")
        XCTAssertEqual(r.snapshot.city, "Bangalore")
        XCTAssertTrue(r.note.localizedCaseInsensitiveContains("payments company"), r.note)
    }

    func testWorksAtCompanyAsTitle() {
        let r = ContactParser.parseWithRules("Priya Nair works at Flipkart as a product manager", region: "IN")
        XCTAssertEqual(r.snapshot.givenName, "Priya")
        XCTAssertEqual(r.snapshot.familyName, "Nair")
        XCTAssertEqual(r.snapshot.organization, "Flipkart")
        XCTAssertEqual(r.snapshot.jobTitle, "product manager")
    }

    func testIndianEnglishSentenceWithTitleAndTenDigitNumber() {
        let r = ContactParser.parseWithRules(
            "Met Rahul Sharma from Zerodha, he's the head of growth there, number 9876543210", region: "IN")
        XCTAssertEqual(r.snapshot.givenName, "Rahul")
        XCTAssertEqual(r.snapshot.familyName, "Sharma")
        XCTAssertEqual(r.snapshot.organization, "Zerodha")
        XCTAssertEqual(r.snapshot.jobTitle, "head of growth")
        XCTAssertEqual(r.snapshot.phones.map(\.value), ["+91 98765 43210"])
        XCTAssertEqual(r.note, "")
    }

    func testSpacedAndSpokenIndianNumbers() {
        XCTAssertEqual(ContactParser.parseWithRules("Rahul 98765 43210", region: "IN").snapshot.phones.first?.value, "+91 98765 43210")
        XCTAssertEqual(ContactParser.parseWithRules("Rahul number is nine eight seven six five double four three two one", region: "IN")
            .snapshot.phones.first?.value, "+91 98765 44321")
        XCTAssertEqual(ContactParser.normalizePhone("+91 98765 43210", region: nil), "+91 98765 43210")
        XCTAssertEqual(ContactParser.normalizePhone("09876543210", region: "IN"), "+91 98765 43210")
        XCTAssertEqual(ContactParser.normalizePhone("919876543210", region: "IN"), "+91 98765 43210")
        // Outside India a bare ten-digit number is left as dictated.
        XCTAssertEqual(ContactParser.normalizePhone("9876543210", region: "US"), "9876543210")
        // Landlines/US-style numbers starting below 6 aren't treated as Indian mobiles.
        XCTAssertEqual(ContactParser.normalizePhone("4155550101", region: "IN"), "4155550101")
    }

    func testSpokenEmail() {
        let r = ContactParser.parseWithRules("Rahul Sharma, his email is rahul at gmail dot com", region: "IN")
        XCTAssertEqual(r.snapshot.emails.map(\.value), ["rahul@gmail.com"])
        XCTAssertEqual(r.snapshot.givenName, "Rahul")
        XCTAssertEqual(r.snapshot.organization, "", "\"at gmail\" is an email, not a company")

        let dotted = ContactParser.parseWithRules("Anita, email anita dot rao at the rate zerodha dot com", region: "IN")
        XCTAssertEqual(dotted.snapshot.emails.map(\.value), ["anita.rao@zerodha.com"])
    }

    func testCompanyNameIsNotMistakenForEmail() {
        XCTAssertEqual(ContactParser.normalizeSpoken("Rahul at Zerodha"), "Rahul at Zerodha")
    }

    func testSpokenBirthdayWithOrdinal() {
        let r = ContactParser.parseWithRules("Karan Shah, his birthday is on 12th March", region: "IN")
        XCTAssertEqual(r.snapshot.givenName, "Karan")
        XCTAssertEqual(r.snapshot.birthday?.day, 12)
        XCTAssertEqual(r.snapshot.birthday?.month, 3)
        XCTAssertEqual(ContactParser.parseDayMonth("3rd of March")?.day, 3)
        XCTAssertEqual(ContactParser.parseDayMonth("March 3rd")?.month, 3)
    }

    func testSheIsFromCityIsAPlaceNotACompany() {
        let r = ContactParser.parseWithRules("Met Ananya Iyer, she is from Bangalore", region: "IN")
        XCTAssertEqual(r.snapshot.givenName, "Ananya")
        XCTAssertEqual(r.snapshot.familyName, "Iyer")
        XCTAssertEqual(r.snapshot.city, "Bangalore")
        XCTAssertEqual(r.snapshot.organization, "")

        let fromCity = ContactParser.parseWithRules("Met Vikram from Mumbai", region: "IN")
        XCTAssertEqual(fromCity.snapshot.city, "Mumbai")
        XCTAssertEqual(fromCity.snapshot.organization, "")
    }

    func testFullDictation() {
        let r = ContactParser.parseWithRules(
            "Met Rahul Sharma from Zerodha, he's the head of growth there. Number 98765 43210. Email rahul at gmail dot com. His birthday is on 12th March and he is from Bangalore.",
            region: "IN")
        XCTAssertEqual(r.snapshot.givenName, "Rahul")
        XCTAssertEqual(r.snapshot.familyName, "Sharma")
        XCTAssertEqual(r.snapshot.organization, "Zerodha")
        XCTAssertEqual(r.snapshot.jobTitle, "head of growth")
        XCTAssertEqual(r.snapshot.phones.map(\.value), ["+91 98765 43210"])
        XCTAssertEqual(r.snapshot.emails.map(\.value), ["rahul@gmail.com"])
        XCTAssertEqual(r.snapshot.birthday?.day, 12)
        XCTAssertEqual(r.snapshot.birthday?.month, 3)
        XCTAssertEqual(r.snapshot.city, "Bangalore")
    }

    func testDigitsFromWordsLeavesOrdinaryWordsAlone() {
        XCTAssertEqual(ContactParser.digitsFromWords("one of the founders"), "one of the founders")
        XCTAssertEqual(ContactParser.digitsFromWords("double check"), "double check")
        XCTAssertEqual(ContactParser.digitsFromWords("call 98765 43210, thanks"), "call 9876543210, thanks")
    }

    // MARK: Model upgrade path

    func testMergeReplacesDescriptiveModelCompanyWithRulesCompany() {
        var model = ContactParser.Result()
        model.snapshot.givenName = "Arjun"
        model.snapshot.organization = "A Large Financial Trading Firm That Runs A Very Popular Stock Market Investment App"
        let rules = ContactParser.parseWithRules("Just met Arjun from Stockgrove, which is a large financial trading firm", region: "IN")
        let out = ContactParser.merge(model: model, rules: rules)
        XCTAssertEqual(out.snapshot.organization, "Stockgrove")
        XCTAssertTrue(out.usedModel)
        XCTAssertTrue(out.note.localizedCaseInsensitiveContains("financial trading firm"), out.note)
    }

    func testMergeKeepsCleanModelCompany() {
        var model = ContactParser.Result()
        model.snapshot.givenName = "Rahul"
        model.snapshot.organization = "Zerodha"
        let rules = ContactParser.parseWithRules("Rahul from Zerodha 9876543210", region: "IN")
        let out = ContactParser.merge(model: model, rules: rules)
        XCTAssertEqual(out.snapshot.organization, "Zerodha")
        XCTAssertEqual(out.snapshot.phones.first?.value, "+91 98765 43210", "detector phones stay authoritative")
    }

    func testCleanOrganization() {
        XCTAssertNil(ContactParser.cleanOrganization("a large financial trading firm"))
        XCTAssertNil(ContactParser.cleanOrganization("which is a startup"))
        XCTAssertEqual(ContactParser.cleanOrganization("Stockgrove"), "Stockgrove")
        XCTAssertEqual(ContactParser.cleanOrganization("Tata Consultancy Services"), "Tata Consultancy Services")
    }

    // MARK: Speech vocabulary

    func testVocabularyRanksByFrequencyAndDedupes() {
        let v = SpeechVocabulary.rank(names: ["Rahul", "rahul", "Priya", "Rahul", "", "A"],
                                      organizations: ["Zerodha", "Zerodha", "Stripe"], limit: 10)
        XCTAssertEqual(v.first, "Rahul")
        XCTAssertEqual(v.filter { $0.lowercased() == "rahul" }.count, 1)
        XCTAssertTrue(v.contains("Zerodha"))
        XCTAssertFalse(v.contains("A"))
        XCTAssertLessThanOrEqual(SpeechVocabulary.rank(names: (0..<500).map { "Name\($0)" }, organizations: (0..<500).map { "Org\($0)" }).count, 100)
    }

    func testTranscriptJoin() {
        XCTAssertEqual(SpeechCapture.join("Met Rahul", " from Zerodha"), "Met Rahul from Zerodha")
        XCTAssertEqual(SpeechCapture.join("", "Hi"), "Hi")
        XCTAssertEqual(SpeechCapture.join("Hi ", ""), "Hi")
    }
}
