@testable import Contax
import XCTest

final class PromisePhrasingTests: XCTestCase {
    func testStripsModelFraming() {
        XCTAssertEqual(PromisePhrasing.title(value: "you promised to buy Rasgulla for Sunit Mitali's house", kind: .youPromised,
                                             firstName: "Princy", nameWords: ["Princy"]),
                       "You promised Princy you'd buy Rasgulla for Sunit Mitali's house")
    }

    func testTheirCommitmentIsAttributedToThem() {
        XCTAssertEqual(PromisePhrasing.title(value: "Satyam will submit the app for review", kind: .youPromised,
                                             firstName: "Satyam", nameWords: ["Satyam", "Goyal"]),
                       "Satyam said they'd submit the app for review")
    }

    func testPlainVerbPhrase() {
        XCTAssertEqual(PromisePhrasing.title(value: "Send x reply opportunities.", kind: .youPromised,
                                             firstName: "Stanley", nameWords: ["Stanley"]),
                       "You promised Stanley you'd send x reply opportunities")
        XCTAssertEqual(PromisePhrasing.title(value: "I'll share the deck", kind: .youPromised, firstName: "Neha", nameWords: ["Neha"]),
                       "You promised Neha you'd share the deck")
        XCTAssertEqual(PromisePhrasing.title(value: "asked you to call back", kind: .theyAsked, firstName: "Ankit", nameWords: ["Ankit"]),
                       "Ankit asked you to call back")
    }
}
