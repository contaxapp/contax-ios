import AVFoundation
import SwiftUI
import UIKit
import Vision

/// Live state reported by the bulk video scanner.
enum LiveScanStatus: Equatable {
    case starting
    case searching
    case holdSteady(Double)
    case reading
    case captured
    case paused
    case unavailable(String)

    var message: String {
        switch self {
        case .starting: "Starting camera…"
        case .searching: "Move a card into view"
        case .holdSteady: "Hold steady…"
        case .reading: "Reading…"
        case .captured: "Got it. Next card"
        case .paused: "Paused"
        case .unavailable(let m): m
        }
    }
}

/// Continuous camera scanning for a stack of cards: samples frames at ~4 fps, finds the card
/// rectangle, and auto-captures once it has been steady for ~0.6 s with readable text.
struct LiveVideoCardScanner: UIViewControllerRepresentable {
    var isPaused: Bool
    var torchOn: Bool
    var onCapture: (FoundCard) -> Void
    var onStatus: (LiveScanStatus) -> Void

    static var isAvailable: Bool { AVCaptureDevice.default(for: .video) != nil }

    func makeUIViewController(context: Context) -> LiveCardVideoController {
        let vc = LiveCardVideoController()
        vc.onCapture = onCapture
        vc.onStatus = onStatus
        return vc
    }

    func updateUIViewController(_ vc: LiveCardVideoController, context: Context) {
        vc.onCapture = onCapture
        vc.onStatus = onStatus
        vc.setPaused(isPaused)
        vc.setTorch(torchOn)
    }

    static func dismantleUIViewController(_ vc: LiveCardVideoController, coordinator: ()) {
        vc.stop()
    }
}

final class LiveCardVideoController: UIViewController, AVCaptureVideoDataOutputSampleBufferDelegate {
    var onCapture: ((FoundCard) -> Void)?
    var onStatus: ((LiveScanStatus) -> Void)?

    private let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "contax.cardscan.video", qos: .userInitiated)
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private let overlay = CAShapeLayer()
    private var device: AVCaptureDevice?

    // Frame-processing state (only touched on `queue`).
    private var lastSample: CFTimeInterval = 0
    private var lastBox: CGRect?
    private var steadySince: CFTimeInterval?
    private var cooldownBox: CGRect?
    private var lastSeenCard: CFTimeInterval = 0
    private var busy = false
    private var paused = false
    private var imageSize = CGSize(width: 1080, height: 1920)

    private let sampleInterval: CFTimeInterval = 0.25
    private let steadyDuration: CFTimeInterval = 0.6

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        overlay.strokeColor = UIColor.systemYellow.cgColor
        overlay.fillColor = UIColor.systemYellow.withAlphaComponent(0.12).cgColor
        overlay.lineWidth = 3
        overlay.lineJoin = .round
        Task { await configure() }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer?.frame = view.bounds
        overlay.frame = view.bounds
    }

    private func configure() async {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        var granted = status == .authorized
        if status == .notDetermined { granted = await AVCaptureDevice.requestAccess(for: .video) }
        guard granted else { report(.unavailable("Allow camera access in Settings to scan cards")); return }
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) ?? AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device) else {
            report(.unavailable("Live scanning needs a camera"))
            return
        }
        self.device = device
        queue.async { [weak self] in
            guard let self else { return }
            session.beginConfiguration()
            session.sessionPreset = session.canSetSessionPreset(.hd1920x1080) ? .hd1920x1080 : .high
            if session.canAddInput(input) { session.addInput(input) }
            let output = AVCaptureVideoDataOutput()
            output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            output.alwaysDiscardsLateVideoFrames = true
            output.setSampleBufferDelegate(self, queue: queue)
            if session.canAddOutput(output) { session.addOutput(output) }
            session.commitConfiguration()
            if (try? device.lockForConfiguration()) != nil {
                if device.isFocusModeSupported(.continuousAutoFocus) { device.focusMode = .continuousAutoFocus }
                if device.isAutoFocusRangeRestrictionSupported { device.autoFocusRangeRestriction = .near }
                device.unlockForConfiguration()
            }
            session.startRunning()
            DispatchQueue.main.async {
                let layer = AVCaptureVideoPreviewLayer(session: self.session)
                layer.videoGravity = .resizeAspectFill
                layer.frame = self.view.bounds
                self.view.layer.insertSublayer(layer, at: 0)
                self.view.layer.addSublayer(self.overlay)
                self.previewLayer = layer
            }
            self.report(.searching)
        }
    }

    func setPaused(_ value: Bool) {
        queue.async { [weak self] in
            guard let self, paused != value else { return }
            paused = value
            steadySince = nil
            report(value ? .paused : .searching)
            if value { DispatchQueue.main.async { self.overlay.path = nil } }
        }
    }

    func setTorch(_ on: Bool) {
        guard let device, device.hasTorch, (device.torchMode == .on) != on else { return }
        if (try? device.lockForConfiguration()) != nil {
            device.torchMode = on ? .on : .off
            device.unlockForConfiguration()
        }
    }

    func stop() {
        setTorch(false)
        queue.async { [session] in if session.isRunning { session.stopRunning() } }
    }

    private func report(_ status: LiveScanStatus) {
        DispatchQueue.main.async { [weak self] in self?.onStatus?(status) }
    }

    // MARK: Frames

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard !paused, !busy, let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let now = CACurrentMediaTime()
        guard now - lastSample >= sampleInterval else { return }
        lastSample = now

        let image = CIImage(cvPixelBuffer: pixelBuffer).oriented(.right) // portrait, back camera
        imageSize = image.extent.size
        let crops = CardDetector.detect(in: image, maxCards: 1, minimumSize: 0.25, minimumConfidence: 0.7)
        guard let card = crops.first else {
            lastBox = nil
            steadySince = nil
            if now - lastSeenCard > 0.4 { cooldownBox = nil }
            drawOverlay(nil)
            report(.searching)
            return
        }
        lastSeenCard = now
        drawOverlay(card.box)

        // After a capture, wait until a different card (or a moved card) is in view.
        if let cool = cooldownBox {
            if CardDetector.iou(cool, card.box) > 0.5 { lastBox = card.box; return }
            cooldownBox = nil
        }

        if let last = lastBox, CardDetector.iou(last, card.box) > 0.85 {
            if steadySince == nil { steadySince = now }
        } else {
            steadySince = now
        }
        lastBox = card.box
        let held = now - (steadySince ?? now)
        guard held >= steadyDuration else {
            report(.holdSteady(min(held / steadyDuration, 1)))
            return
        }

        busy = true
        report(.reading)
        let ocr = CardOCR.recognize(card.image)
        let signature = CardSignature(lines: ocr.lines)
        if ocr.lines.count >= 2, ocr.confidence >= 0.5, signature.isUsable {
            let found = FoundCard(image: UIImage(cgImage: card.image), lines: ocr.lines, confidence: ocr.confidence,
                                  signature: signature, sharpness: CardSharpness.laplacianVariance(card.image))
            cooldownBox = card.box
            steadySince = nil
            DispatchQueue.main.async { [weak self] in self?.onCapture?(found) }
            report(.captured)
        } else {
            // Not readable yet; keep trying on the next steady window.
            steadySince = now
        }
        busy = false
    }

    /// Maps a Vision box in the oriented frame to the aspect-fill preview.
    private func drawOverlay(_ box: CGRect?) {
        let size = imageSize
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard let box else { overlay.path = nil; return }
            let bounds = view.bounds
            let scale = max(bounds.width / size.width, bounds.height / size.height)
            let drawn = CGSize(width: size.width * scale, height: size.height * scale)
            let offset = CGPoint(x: (bounds.width - drawn.width) / 2, y: (bounds.height - drawn.height) / 2)
            let rect = CGRect(x: offset.x + box.minX * drawn.width,
                              y: offset.y + (1 - box.maxY) * drawn.height,
                              width: box.width * drawn.width,
                              height: box.height * drawn.height)
            overlay.path = UIBezierPath(roundedRect: rect, cornerRadius: 10).cgPath
        }
    }
}
