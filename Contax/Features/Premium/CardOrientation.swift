import CoreImage
import UIKit
import Vision

// Orientation-aware card reading. Vision's text recognizer only reads text that is roughly upright,
// so a card held at 90° (or upside down) yields a crop whose text is sideways and reads as nothing.
// We probe the crop in all four orientations with the fast recognizer, keep the orientation with the
// most confident text, then do one accurate pass on the upright image.

/// Pure scoring and selection logic (unit-tested).
enum CardOrientationPicker {
    /// One recognized line with its recognizer confidence (0…1).
    struct ScoredLine: Equatable {
        var text: String
        var confidence: Double
    }

    struct Reading: Equatable {
        var orientation: CGImagePropertyOrientation
        var lines: [ScoredLine]

        var score: Double { CardOrientationPicker.score(lines) }
        var meanConfidence: Double {
            lines.isEmpty ? 0 : lines.map(\.confidence).reduce(0, +) / Double(lines.count)
        }
    }

    /// Probe order. `.up` first so ties keep the image as captured.
    static let candidates: [CGImagePropertyOrientation] = [.up, .right, .left, .down]

    /// Confidence-weighted count of letters and digits, plus a bonus for contact points
    /// (emails, phone numbers, websites) that sideways or upside-down text never produces.
    static func score(_ lines: [ScoredLine]) -> Double {
        var total = 0.0
        for line in lines {
            let chars = line.text.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.count
            total += Double(chars) * line.confidence
            total += Double(contactPoints(in: line.text)) * 15 * line.confidence
        }
        return total
    }

    static func contactPoints(in text: String) -> Int {
        var n = 0
        if text.contains(/[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}/) { n += 1 }
        if text.filter(\.isNumber).count >= 7 { n += 1 }
        if text.lowercased().contains(/(www\.|https?:\/\/|\.(com|io|net|org|co|ai|app)\b)/) { n += 1 }
        return n
    }

    /// The best reading, or nil when no orientation produced any text. Ties keep the earlier candidate.
    static func best(_ readings: [Reading]) -> Reading? {
        var best: Reading?
        for r in readings where !r.lines.isEmpty {
            if best == nil || r.score > best!.score { best = r }
        }
        return best
    }

    /// Whether the `.up` probe is convincing enough to skip the other orientations. Only for
    /// landscape-shaped crops (business cards are landscape); a portrait crop is usually a card
    /// held sideways, so it is always probed in every orientation.
    static func canStopEarly(_ up: Reading, imageSize: CGSize) -> Bool {
        guard up.orientation == .up, imageSize.width >= imageSize.height else { return false }
        let points = up.lines.reduce(0) { $0 + contactPoints(in: $1.text) }
        return up.lines.count >= 3 && up.meanConfidence >= 0.7 && points >= 1
    }

    /// Runs `read` for each candidate (stopping early when `.up` is convincing) and returns the best.
    static func pick(imageSize: CGSize, read: (CGImagePropertyOrientation) -> [ScoredLine]) -> Reading? {
        var readings: [Reading] = []
        for o in candidates {
            let r = Reading(orientation: o, lines: read(o))
            readings.append(r)
            if o == .up, canStopEarly(r, imageSize: imageSize) { return r }
        }
        return best(readings)
    }
}

/// Finds, straightens, rotates upright and reads every card in an image. Same output as
/// `PhotoCardExtractor`, but cards held sideways or upside down are read correctly.
enum OrientedCardReader {
    struct Upright {
        var image: CGImage
        var ocr: CardOCR.Output
        var orientation: CGImagePropertyOrientation
    }

    static func extract(from image: UIImage) async -> [FoundCard] {
        guard let cg = image.cgImage else { return [] }
        let orientation = CardOCR.cgOrientation(image.imageOrientation)
        return await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: extractSync(cg: cg, orientation: orientation))
            }
        }
    }

    static func extractSync(cg: CGImage, orientation: CGImagePropertyOrientation) -> [FoundCard] {
        let oriented = CIImage(cgImage: cg).oriented(orientation)
        var results: [FoundCard] = []
        for crop in CardDetector.detect(in: oriented, maxCards: 10, minimumSize: 0.1) {
            guard let read = readUpright(crop.image), read.ocr.lines.count >= 2 else { continue }
            results.append(found(read))
        }
        if results.isEmpty, let whole = CardDetector.render(oriented), let read = readUpright(whole), !read.ocr.lines.isEmpty {
            results.append(found(read))
        }
        return results
    }

    /// Picks the orientation with the most confident text, rotates the image upright and reads it accurately.
    static func readUpright(_ cg: CGImage) -> Upright? {
        let size = CGSize(width: cg.width, height: cg.height)
        let probe = downscaled(cg, maxSide: 1600) ?? cg
        guard let best = CardOrientationPicker.pick(imageSize: size, read: { fastLines(probe, orientation: $0) }) else { return nil }
        let upright = best.orientation == .up ? cg : (CardDetector.render(CIImage(cgImage: cg).oriented(best.orientation)) ?? cg)
        let ocr = CardOCR.recognize(upright)
        return Upright(image: upright, ocr: ocr, orientation: best.orientation)
    }

    private static func found(_ r: Upright) -> FoundCard {
        FoundCard(image: UIImage(cgImage: r.image), lines: r.ocr.lines, confidence: r.ocr.confidence,
                  signature: CardSignature(lines: r.ocr.lines), sharpness: CardSharpness.laplacianVariance(r.image))
    }

    static func fastLines(_ cg: CGImage, orientation: CGImagePropertyOrientation) -> [CardOrientationPicker.ScoredLine] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .fast
        request.usesLanguageCorrection = false
        let handler = VNImageRequestHandler(cgImage: cg, orientation: orientation)
        try? handler.perform([request])
        return (request.results ?? []).compactMap { obs in
            obs.topCandidates(1).first.map { .init(text: $0.string, confidence: Double($0.confidence)) }
        }
    }

    private static func downscaled(_ cg: CGImage, maxSide: CGFloat) -> CGImage? {
        let longest = CGFloat(max(cg.width, cg.height))
        guard longest > maxSide else { return cg }
        let scale = maxSide / longest
        let image = CIImage(cgImage: cg).transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        return CardDetector.render(image)
    }
}
