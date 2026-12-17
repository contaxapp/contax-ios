import ImageIO
import UIKit
import XCTest
@testable import Contax

final class CardOrientationPickerTests: XCTestCase {
    typealias Line = CardOrientationPicker.ScoredLine

    private let card: [Line] = [
        Line(text: "Jane Appleseed", confidence: 0.95),
        Line(text: "Head of Product", confidence: 0.9),
        Line(text: "jane@acme.com", confidence: 0.92),
        Line(text: "+1 415 555 0134", confidence: 0.9),
    ]
    private let sideways: [Line] = [
        Line(text: "l1 ;", confidence: 0.3),
        Line(text: "ruI", confidence: 0.3),
    ]

    func testScoreFavoursConfidentTextAndContactPoints() {
        XCTAssertGreaterThan(CardOrientationPicker.score(card), CardOrientationPicker.score(sideways) * 10)
        let plain = CardOrientationPicker.score([Line(text: "janeacmecom", confidence: 1)])
        let email = CardOrientationPicker.score([Line(text: "jane@acme.com", confidence: 1)])
        XCTAssertGreaterThan(email, plain)
        XCTAssertEqual(CardOrientationPicker.contactPoints(in: "Call +1 (415) 555-0134 or www.acme.com"), 2)
        XCTAssertEqual(CardOrientationPicker.contactPoints(in: "Jane Appleseed"), 0)
    }

    func testPicksTheRotationWithTheMostConfidentText() {
        let picked = CardOrientationPicker.pick(imageSize: CGSize(width: 600, height: 1050)) { o in
            o == .right ? self.card : self.sideways
        }
        XCTAssertEqual(picked?.orientation, .right)
    }

    func testUpsideDownCardPicksDown() {
        let picked = CardOrientationPicker.pick(imageSize: CGSize(width: 1050, height: 600)) { o in
            o == .down ? self.card : []
        }
        XCTAssertEqual(picked?.orientation, .down)
    }

    func testConvincingUprightLandscapeStopsEarly() {
        var probed: [CGImagePropertyOrientation] = []
        let picked = CardOrientationPicker.pick(imageSize: CGSize(width: 1050, height: 600)) { o in
            probed.append(o)
            return self.card
        }
        XCTAssertEqual(picked?.orientation, .up)
        XCTAssertEqual(probed, [.up])
    }

    func testPortraitCropProbesEveryOrientation() {
        var probed: [CGImagePropertyOrientation] = []
        _ = CardOrientationPicker.pick(imageSize: CGSize(width: 600, height: 1050)) { o in
            probed.append(o)
            return self.card
        }
        XCTAssertEqual(probed, [.up, .right, .left, .down])
    }

    func testTiesKeepTheImageAsCapturedAndNoTextIsNil() {
        let tie = CardOrientationPicker.pick(imageSize: CGSize(width: 600, height: 1050)) { _ in self.sideways }
        XCTAssertEqual(tie?.orientation, .up)
        XCTAssertNil(CardOrientationPicker.pick(imageSize: CGSize(width: 600, height: 1050)) { _ in [] })
    }

    /// End to end with Vision: a card photographed at 90° is rotated upright and read.
    func testSidewaysCardIsReadUpright() throws {
        let upright = Self.renderCard()
        let sideways = try XCTUnwrap(Self.rotated90(upright))
        XCTAssertGreaterThan(sideways.height, sideways.width)

        let read = try XCTUnwrap(OrientedCardReader.readUpright(sideways))
        XCTAssertNotEqual(read.orientation, .up)
        XCTAssertGreaterThan(read.image.width, read.image.height, "result should be landscape (upright)")
        let text = read.ocr.text.lowercased()
        XCTAssertTrue(text.contains("jane@acme.com"), text)
        XCTAssertEqual(CardTextParser.parse(lines: read.ocr.lines).emails.first?.value.lowercased(), "jane@acme.com")
    }

    static func renderCard() -> CGImage {
        let size = CGSize(width: 1050, height: 600)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            let lines: [(String, CGFloat)] = [("Jane Appleseed", 64), ("Head of Product", 40), ("Acme Labs Inc.", 40),
                                              ("jane@acme.com", 40), ("+1 415 555 0134", 40)]
            var y: CGFloat = 50
            for (text, fontSize) in lines {
                (text as NSString).draw(at: CGPoint(x: 60, y: y), withAttributes: [
                    .font: UIFont.systemFont(ofSize: fontSize, weight: .medium), .foregroundColor: UIColor.black,
                ])
                y += fontSize + 30
            }
        }
        return image.cgImage!
    }

    static func rotated90(_ cg: CGImage) -> CGImage? {
        CardDetector.render(CIImage(cgImage: cg).oriented(.left))
    }
}

final class CardCaptureTimeoutTests: XCTestCase {
    func testFastOperationReturnsItsValue() async throws {
        let value = try await CardCapture.withTimeout(2) { 42 }
        XCTAssertEqual(value, 42)
    }

    func testOperationErrorPropagates() async {
        do {
            _ = try await CardCapture.withTimeout(2) { () async throws -> Int in throw CardCaptureError.noImage }
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error as? CardCaptureError, .noImage)
        }
    }

    /// An operation that ignores cancellation and would return after 5 s (like a hung capturePhoto)
    /// still times out promptly.
    func testHangingOperationTimesOut() async {
        let start = Date()
        do {
            _ = try await CardCapture.withTimeout(0.2) { await Self.uncancellableValue(after: 5) }
            XCTFail("expected a timeout")
        } catch {
            XCTAssertEqual(error as? CardCaptureError, .timedOut)
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
    }

    func testTimeoutFallsBackToLatestFrame() async throws {
        let result = try await CardCapture.resolve(timeout: 0.2, photo: { await Self.uncancellableValue(after: 5) }, fallback: { 7 })
        XCTAssertEqual(result.value, 7)
        XCTAssertTrue(result.usedFallback)
    }

    func testPhotoSuccessDoesNotUseFallback() async throws {
        let result = try await CardCapture.resolve(timeout: 2, photo: { 1 }, fallback: { 7 })
        XCTAssertEqual(result.value, 1)
        XCTAssertFalse(result.usedFallback)
    }

    func testFailureWithoutFallbackThrows() async {
        do {
            _ = try await CardCapture.resolve(timeout: 2, photo: { () async throws -> Int in throw CardCaptureError.notRunning }, fallback: { nil })
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error as? CardCaptureError, .notRunning)
        }
    }

    func testCancellingTheCallerCancelsPromptly() async {
        let start = Date()
        let task = Task { try await CardCapture.withTimeout(10) { await Self.uncancellableValue(after: 5) } }
        try? await Task.sleep(nanoseconds: 100_000_000)
        task.cancel()
        let result = await task.result
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
    }

    private static func uncancellableValue(after seconds: Double) async -> Int {
        await withCheckedContinuation { cont in
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { cont.resume(returning: 99) }
        }
    }
}
