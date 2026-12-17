import AVFoundation
import CoreImage
import UIKit
import Vision

// Business-card pipeline shared by the camera, photo and video scanners:
//   CardDetector (rectangles → perspective-corrected crops) → CardOCR (Vision text) →
//   CardTextParser (pure parsing) → CardDeduplicator (same card seen twice?) → CardSharpness (best frame).
// Everything here is UI-free and runs off the main actor.

/// One card found in an image or video frame, ready to become a `ScannedCard`.
struct FoundCard {
    var image: UIImage
    var lines: [CardTextParser.Line]
    var confidence: Double
    var signature: CardSignature
    var sharpness: Double
}

// MARK: - Detection

struct CardCrop {
    var image: CGImage
    var confidence: Float
    /// Normalised bounding box in the (oriented) source image, Vision coordinates (origin bottom-left).
    var box: CGRect
}

enum CardDetector {
    static let ciContext = CIContext(options: [.cacheIntermediates: false])

    /// Detects up to `maxCards` business-card-shaped rectangles (aspect 1.4–1.9 either way) and
    /// returns perspective-corrected crops.
    static func detect(in image: CIImage, maxCards: Int = 10, minimumSize: Float = 0.1, minimumConfidence: Float = 0.6) -> [CardCrop] {
        let request = VNDetectRectanglesRequest()
        request.maximumObservations = maxCards
        // Vision's aspect ratio is short side / long side: 1/1.9 ≈ 0.53 … 1/1.4 ≈ 0.71 (with a little slack).
        request.minimumAspectRatio = 0.5
        request.maximumAspectRatio = 0.75
        request.minimumSize = minimumSize
        request.minimumConfidence = minimumConfidence
        request.quadratureTolerance = 20
        let handler = VNImageRequestHandler(ciImage: image, options: [:])
        try? handler.perform([request])
        let observations = (request.results ?? []).sorted { area($0.boundingBox) > area($1.boundingBox) }

        // Drop rectangles nested inside or heavily overlapping a larger one (logos, text boxes).
        var kept: [VNRectangleObservation] = []
        for o in observations {
            let overlaps = kept.contains { k in
                let inter = k.boundingBox.intersection(o.boundingBox)
                guard !inter.isNull else { return false }
                return area(inter) / min(area(k.boundingBox), area(o.boundingBox)) > 0.6
            }
            if !overlaps { kept.append(o) }
        }
        return kept.compactMap { o in
            crop(image, o).map { CardCrop(image: $0, confidence: o.confidence, box: o.boundingBox) }
        }
    }

    static func detect(in cgImage: CGImage, orientation: CGImagePropertyOrientation = .up, maxCards: Int = 10, minimumSize: Float = 0.1) -> [CardCrop] {
        detect(in: CIImage(cgImage: cgImage).oriented(orientation), maxCards: maxCards, minimumSize: minimumSize)
    }

    static func crop(_ image: CIImage, _ o: VNRectangleObservation) -> CGImage? {
        let e = image.extent
        func point(_ p: CGPoint) -> CIVector { CIVector(x: e.origin.x + p.x * e.width, y: e.origin.y + p.y * e.height) }
        guard let filter = CIFilter(name: "CIPerspectiveCorrection") else { return nil }
        filter.setValue(image, forKey: kCIInputImageKey)
        filter.setValue(point(o.topLeft), forKey: "inputTopLeft")
        filter.setValue(point(o.topRight), forKey: "inputTopRight")
        filter.setValue(point(o.bottomLeft), forKey: "inputBottomLeft")
        filter.setValue(point(o.bottomRight), forKey: "inputBottomRight")
        guard let out = filter.outputImage, !out.extent.isInfinite else { return nil }
        return ciContext.createCGImage(out, from: out.extent)
    }

    static func render(_ image: CIImage) -> CGImage? { ciContext.createCGImage(image, from: image.extent) }

    static func area(_ r: CGRect) -> CGFloat { r.width * r.height }

    static func iou(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let inter = a.intersection(b)
        guard !inter.isNull else { return 0 }
        let i = area(inter)
        return i / (area(a) + area(b) - i)
    }
}

// MARK: - OCR

enum CardOCR {
    struct Output {
        var lines: [CardTextParser.Line]
        var confidence: Double
        var text: String { lines.map(\.text).joined(separator: "\n") }
    }

    /// Synchronous Vision text recognition. Call off the main thread.
    static func recognize(_ cg: CGImage, orientation: CGImagePropertyOrientation = .up, fast: Bool = false) -> Output {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = fast ? .fast : .accurate
        request.usesLanguageCorrection = !fast
        let handler = VNImageRequestHandler(cgImage: cg, orientation: orientation)
        try? handler.perform([request])
        var confidences: [Float] = []
        let lines = (request.results ?? []).compactMap { obs -> CardTextParser.Line? in
            guard let best = obs.topCandidates(1).first else { return nil }
            confidences.append(best.confidence)
            return .init(text: best.string, height: Double(obs.boundingBox.height), top: Double(obs.boundingBox.maxY))
        }
        .sorted { $0.top > $1.top }
        let conf = confidences.isEmpty ? 0 : Double(confidences.reduce(0, +)) / Double(confidences.count)
        return Output(lines: lines, confidence: conf)
    }

    static func recognize(_ image: UIImage) async -> [CardTextParser.Line] {
        guard let cg = image.cgImage else { return [] }
        let orientation = cgOrientation(image.imageOrientation)
        return await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: recognize(cg, orientation: orientation).lines)
            }
        }
    }

    /// Parses lines into a contact, refined with Apple's on-device model on iOS 26 when available.
    static func parse(_ lines: [CardTextParser.Line]) async -> (PersonSnapshot, Bool) {
        var snap = CardTextParser.parse(lines: lines)
        guard ContactParser.isModelAvailable, !lines.isEmpty else { return (snap, false) }
        let result = await ContactParser.parse(lines.map(\.text).joined(separator: "\n"))
        guard result.usedModel else { return (snap, false) }
        let m = result.snapshot
        if !m.givenName.isEmpty { snap.givenName = m.givenName; snap.familyName = m.familyName }
        if !m.organization.isEmpty { snap.organization = m.organization }
        if !m.jobTitle.isEmpty { snap.jobTitle = m.jobTitle }
        if snap.city.isEmpty { snap.city = m.city }
        return (snap, true)
    }

    static func read(_ image: UIImage) async -> (PersonSnapshot, Bool) {
        await parse(await recognize(image))
    }

    static func cgOrientation(_ o: UIImage.Orientation) -> CGImagePropertyOrientation {
        switch o {
        case .up: .up
        case .down: .down
        case .left: .left
        case .right: .right
        case .upMirrored: .upMirrored
        case .downMirrored: .downMirrored
        case .leftMirrored: .leftMirrored
        case .rightMirrored: .rightMirrored
        @unknown default: .up
        }
    }
}

// MARK: - Sharpness

enum CardSharpness {
    /// Variance of the Laplacian on a downscaled grayscale copy. Higher = sharper.
    static func laplacianVariance(_ cg: CGImage, maxSide: Int = 320) -> Double {
        let scale = min(1, Double(maxSide) / Double(max(cg.width, cg.height, 1)))
        let w = max(3, Int(Double(cg.width) * scale))
        let h = max(3, Int(Double(cg.height) * scale))
        var pixels = [UInt8](repeating: 0, count: w * h)
        let drawn: Bool = pixels.withUnsafeMutableBytes { buf in
            guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return 0 }
        var sum = 0.0, sumSq = 0.0, n = 0.0
        for y in 1..<(h - 1) {
            for x in 1..<(w - 1) {
                let i = y * w + x
                let v = Double(pixels[i - w]) + Double(pixels[i + w]) + Double(pixels[i - 1]) + Double(pixels[i + 1]) - 4 * Double(pixels[i])
                sum += v
                sumSq += v * v
                n += 1
            }
        }
        guard n > 0 else { return 0 }
        let mean = sum / n
        return sumSq / n - mean * mean
    }
}

// MARK: - Deduplication

/// Fingerprint of a card's text, used to recognise the same card across frames and photos.
struct CardSignature: Equatable {
    var tokens: Set<String>
    /// Normalised phones (last 10 digits) and emails.
    var points: Set<String>
    /// Folded "given family" name key.
    var name: String

    init(tokens: Set<String>, points: Set<String>, name: String) {
        self.tokens = tokens
        self.points = points
        self.name = name
    }

    init(lines: [CardTextParser.Line]) {
        let text = lines.map(\.text).joined(separator: "\n")
        tokens = Set(text.lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
            .filter { $0.count >= 2 })
        var pts = Set<String>()
        for m in text.matches(of: /[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}/) { pts.insert(String(m.output).lowercased()) }
        let runs = text.split(whereSeparator: { !($0.isNumber || " -().+".contains($0)) })
            .map { $0.filter(\.isNumber) }
            .filter { $0.count >= 7 }
        pts.formUnion(runs.map { String($0.suffix(10)) })
        points = pts
        let parsed = CardTextParser.parse(lines: lines)
        name = ContactMatcher.nameKey(parsed.givenName, parsed.familyName)
    }

    /// Enough text to be worth keeping.
    var isUsable: Bool { tokens.count >= 3 }

    func matches(_ other: CardSignature) -> Bool {
        let namesCompatible = name.isEmpty || other.name.isEmpty || name == other.name
        if !points.isDisjoint(with: other.points) && namesCompatible { return true }
        if !name.isEmpty, name == other.name, points.isEmpty || other.points.isEmpty { return true }
        return CardDeduplicator.jaccard(tokens, other.tokens) > 0.7
    }
}

/// Tracks the unique cards seen in a session.
final class CardDeduplicator {
    struct Entry {
        var id: UUID
        var signature: CardSignature
    }

    private(set) var entries: [Entry] = []

    /// The id of an already-seen card matching `signature`, if any.
    func existing(for signature: CardSignature) -> UUID? {
        entries.first { $0.signature.matches(signature) }?.id
    }

    @discardableResult
    func insert(_ signature: CardSignature, id: UUID = UUID()) -> UUID {
        entries.append(Entry(id: id, signature: signature))
        return id
    }

    func remove(_ id: UUID) { entries.removeAll { $0.id == id } }

    func reset() { entries = [] }

    static func jaccard(_ a: Set<String>, _ b: Set<String>) -> Double {
        guard !a.isEmpty || !b.isEmpty else { return 0 }
        return Double(a.intersection(b).count) / Double(a.union(b).count)
    }
}

// MARK: - Extractors

enum PhotoCardExtractor {
    /// Finds every card in a photo (e.g. several cards laid on a table). Falls back to the whole
    /// image as one card when no card-shaped rectangle is found.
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
            let ocr = CardOCR.recognize(crop.image)
            guard ocr.lines.count >= 2 else { continue }
            results.append(FoundCard(image: UIImage(cgImage: crop.image), lines: ocr.lines, confidence: ocr.confidence,
                                     signature: CardSignature(lines: ocr.lines), sharpness: CardSharpness.laplacianVariance(crop.image)))
        }
        if results.isEmpty, let upright = CardDetector.render(oriented) {
            let ocr = CardOCR.recognize(upright)
            if !ocr.lines.isEmpty {
                results.append(FoundCard(image: UIImage(cgImage: upright), lines: ocr.lines, confidence: ocr.confidence,
                                         signature: CardSignature(lines: ocr.lines), sharpness: CardSharpness.laplacianVariance(upright)))
            }
        }
        return results
    }
}

enum VideoCardExtractor {
    struct Candidate {
        var crop: CGImage
        var signature: CardSignature
        var sharpness: Double
        var score: Double
    }

    /// Samples a recorded video every `interval` seconds, finds cards in each frame and keeps
    /// the sharpest frame of each unique card. Quick OCR is used for matching; the kept crops get
    /// an accurate pass at the end.
    static func extract(from url: URL, interval: Double = 0.33, progress: @escaping @Sendable (Double) -> Void) async throws -> [FoundCard] {
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration).seconds
        guard duration.isFinite, duration > 0 else { return [] }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 1920, height: 1920)
        let tolerance = CMTime(seconds: interval / 2, preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance

        var clusters: [Candidate] = []
        let times = Array(stride(from: 0.0, to: duration, by: interval).prefix(1800))
        for (i, t) in times.enumerated() {
            try Task.checkCancellation()
            guard let frame = try? await generator.image(at: CMTime(seconds: t, preferredTimescale: 600)).image else { continue }
            for crop in CardDetector.detect(in: frame, maxCards: 4, minimumSize: 0.15) {
                let quick = CardOCR.recognize(crop.image, fast: true)
                guard quick.lines.count >= 2, quick.confidence >= 0.3 else { continue }
                let sig = CardSignature(lines: quick.lines)
                guard sig.isUsable else { continue }
                let sharp = CardSharpness.laplacianVariance(crop.image)
                let score = sharp * Double(crop.confidence) * (0.5 + quick.confidence)
                if let idx = clusters.firstIndex(where: { $0.signature.matches(sig) }) {
                    if score > clusters[idx].score {
                        clusters[idx].crop = crop.image
                        clusters[idx].sharpness = sharp
                        clusters[idx].score = score
                    }
                    // Richer text helps later frames match.
                    clusters[idx].signature.tokens.formUnion(sig.tokens)
                    clusters[idx].signature.points.formUnion(sig.points)
                    if clusters[idx].signature.name.isEmpty { clusters[idx].signature.name = sig.name }
                } else {
                    clusters.append(Candidate(crop: crop.image, signature: sig, sharpness: sharp, score: score))
                }
            }
            progress(Double(i + 1) / Double(times.count) * 0.9)
        }

        var found: [FoundCard] = []
        for (i, c) in clusters.enumerated() {
            try Task.checkCancellation()
            let ocr = CardOCR.recognize(c.crop)
            if ocr.lines.count >= 2 {
                found.append(FoundCard(image: UIImage(cgImage: c.crop), lines: ocr.lines, confidence: ocr.confidence,
                                       signature: CardSignature(lines: ocr.lines), sharpness: c.sharpness))
            }
            progress(0.9 + 0.1 * Double(i + 1) / Double(max(clusters.count, 1)))
        }
        return found
    }
}
