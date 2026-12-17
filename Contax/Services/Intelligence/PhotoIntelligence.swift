import UIKit
import Vision

/// On-device photo smarts with Vision: centre contact photos on the face, and pick the best shot.
enum PhotoIntelligence {
    /// Returns a square crop centred on the largest face (with headroom), or a centre square crop.
    static func faceCentered(_ image: UIImage) async -> UIImage {
        guard let cg = image.cgImage else { return image }
        let faces = await detectFaces(cg, orientation: image.imageOrientation)
        let w = CGFloat(cg.width), h = CGFloat(cg.height)
        let side = min(w, h)
        var center = CGPoint(x: w / 2, y: h / 2)
        var cropSide = side
        if let face = faces.max(by: { $0.boundingBox.width * $0.boundingBox.height < $1.boundingBox.width * $1.boundingBox.height }) {
            // Vision is normalised with a bottom-left origin.
            let box = face.boundingBox
            center = CGPoint(x: box.midX * w, y: (1 - box.midY) * h - box.height * h * 0.12)
            cropSide = min(side, max(box.width * w, box.height * h) * 2.4)
        }
        var rect = CGRect(x: center.x - cropSide / 2, y: center.y - cropSide / 2, width: cropSide, height: cropSide)
        rect.origin.x = min(max(0, rect.origin.x), w - cropSide)
        rect.origin.y = min(max(0, rect.origin.y), h - cropSide)
        guard let cropped = cg.cropping(to: rect.integral) else { return image }
        return UIImage(cgImage: cropped, scale: image.scale, orientation: image.imageOrientation)
    }

    /// Index of the best photo for a contact: a single, large, well-captured face wins.
    static func bestPhotoIndex(_ images: [UIImage]) async -> Int? {
        guard !images.isEmpty else { return nil }
        var best: (Int, Double) = (0, -1)
        for (i, img) in images.enumerated() {
            guard let cg = img.cgImage else { continue }
            let faces = await detectFaceQuality(cg, orientation: img.imageOrientation)
            let score: Double
            if let top = faces.max(by: { ($0.faceCaptureQuality ?? 0) < ($1.faceCaptureQuality ?? 0) }) {
                let area = Double(top.boundingBox.width * top.boundingBox.height)
                score = Double(top.faceCaptureQuality ?? 0.3) + min(area * 2, 0.5) - Double(max(0, faces.count - 1)) * 0.15
            } else {
                score = 0
            }
            if score > best.1 { best = (i, score) }
        }
        return best.0
    }

    private static func detectFaces(_ cg: CGImage, orientation: UIImage.Orientation) async -> [VNFaceObservation] {
        await Task.detached(priority: .userInitiated) {
            let req = VNDetectFaceRectanglesRequest()
            let handler = VNImageRequestHandler(cgImage: cg, orientation: CGImagePropertyOrientation(orientation))
            try? handler.perform([req])
            return req.results ?? []
        }.value
    }

    private static func detectFaceQuality(_ cg: CGImage, orientation: UIImage.Orientation) async -> [VNFaceObservation] {
        await Task.detached(priority: .userInitiated) {
            let req = VNDetectFaceCaptureQualityRequest()
            let handler = VNImageRequestHandler(cgImage: cg, orientation: CGImagePropertyOrientation(orientation))
            try? handler.perform([req])
            return req.results ?? []
        }.value
    }
}

extension CGImagePropertyOrientation {
    init(_ o: UIImage.Orientation) {
        switch o {
        case .up: self = .up
        case .down: self = .down
        case .left: self = .left
        case .right: self = .right
        case .upMirrored: self = .upMirrored
        case .downMirrored: self = .downMirrored
        case .leftMirrored: self = .leftMirrored
        case .rightMirrored: self = .rightMirrored
        @unknown default: self = .up
        }
    }
}
