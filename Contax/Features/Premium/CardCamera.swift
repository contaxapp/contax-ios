import AVFoundation
import SwiftUI
import UIKit
import Vision

// Single-card camera for Scan Cards → Camera. Uses its own AVCaptureSession (the same setup the live
// video scanner uses) with a photo output for the shutter and a video output for the live card
// outline and a last-frame fallback. Replaces VisionKit's DataScannerViewController, whose
// `capturePhoto()` could throw or never return, leaving the shutter doing nothing.

enum CardCaptureError: LocalizedError, Equatable {
    case timedOut
    case notRunning
    case noImage

    var errorDescription: String? {
        switch self {
        case .timedOut: "The camera took too long"
        case .notRunning: "The camera isn't ready yet"
        case .noImage: "The camera returned no image"
        }
    }
}

/// Timeout and fallback logic for a capture (pure, unit-tested).
enum CardCapture {
    /// Runs `operation`, failing with `CardCaptureError.timedOut` after `seconds` even if the
    /// operation never returns or ignores cancellation. Cancelling the caller cancels it too.
    static func withTimeout<T>(_ seconds: Double, _ operation: @escaping () async throws -> T) async throws -> T {
        let once = ResumeOnce<T>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<T, Error>) in
                once.set(cont)
                let work = Task {
                    do { once.resume(.success(try await operation())) } catch { once.resume(.failure(error)) }
                }
                once.onFinish = { work.cancel() }
                Task {
                    try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
                    once.resume(.failure(CardCaptureError.timedOut))
                }
            }
        } onCancel: {
            once.resume(.failure(CancellationError()))
        }
    }

    /// Takes a photo with a timeout; when that fails (but wasn't cancelled) uses `fallback`.
    static func resolve<T>(timeout: Double, photo: @escaping () async throws -> T, fallback: () -> T?) async throws -> (value: T, usedFallback: Bool) {
        do {
            return (try await withTimeout(timeout, photo), false)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if Task.isCancelled { throw CancellationError() }
            if let value = fallback() { return (value, true) }
            throw error
        }
    }

    /// Resumes a continuation exactly once, whichever of result, timeout or cancellation comes first.
    final class ResumeOnce<T> {
        private let lock = NSLock()
        private var cont: CheckedContinuation<T, Error>?
        private var pending: Result<T, Error>?
        private var done = false
        var onFinish: (() -> Void)?

        func set(_ c: CheckedContinuation<T, Error>) {
            lock.lock()
            if let pending { lock.unlock(); c.resume(with: pending); return }
            cont = c
            lock.unlock()
        }

        func resume(_ result: Result<T, Error>) {
            lock.lock()
            guard !done else { lock.unlock(); return }
            done = true
            let c = cont
            cont = nil
            if c == nil { pending = result }
            let finish = onFinish
            onFinish = nil
            lock.unlock()
            c?.resume(with: result)
            finish?()
        }
    }
}

/// Owns the capture session for the single-card camera.
final class CardCamera: NSObject, ObservableObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    enum State: Equatable {
        case idle, starting, running, denied
        case unavailable(String)
    }

    @Published private(set) var state: State = .idle

    let session = AVCaptureSession()
    /// Card outline for the preview: Vision box in the portrait frame, and that frame's size. Main thread.
    var onOverlay: ((CGRect?, CGSize) -> Void)?

    static var isAvailable: Bool { AVCaptureDevice.default(for: .video) != nil }

    private let sessionQueue = DispatchQueue(label: "contax.cardcamera.session", qos: .userInitiated)
    private let videoQueue = DispatchQueue(label: "contax.cardcamera.video", qos: .userInitiated)
    private let photoOutput = AVCapturePhotoOutput()
    private let videoOutput = AVCaptureVideoDataOutput()
    private var device: AVCaptureDevice?
    private var configured = false
    private var wantsRunning = false
    private var zoomStart: CGFloat = 1

    private let frameLock = NSLock()
    private var latestFrame: CVPixelBuffer?
    private var lastOverlay: CFTimeInterval = 0
    private var delegates: [Int64: PhotoDelegate] = [:]

    // MARK: Lifecycle

    func start() {
        wantsRunning = true
        guard state != .running, state != .starting else { return }
        state = .starting
        Task { @MainActor in
            let status = AVCaptureDevice.authorizationStatus(for: .video)
            var granted = status == .authorized
            if status == .notDetermined { granted = await AVCaptureDevice.requestAccess(for: .video) }
            guard granted else { state = .denied; return }
            guard wantsRunning else { state = .idle; return }
            sessionQueue.async { [weak self] in self?.startOnQueue() }
        }
    }

    func stop() {
        wantsRunning = false
        if state == .running || state == .starting { state = .idle }
        onOverlay?(nil, .zero)
        setTorch(false)
        sessionQueue.async { [weak self] in
            guard let self, !wantsRunning, session.isRunning else { return }
            session.stopRunning()
        }
    }

    private func startOnQueue() {
        if !configured {
            guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) ?? AVCaptureDevice.default(for: .video),
                  let input = try? AVCaptureDeviceInput(device: device) else {
                DispatchQueue.main.async { self.state = .unavailable("This device has no camera") }
                return
            }
            session.beginConfiguration()
            session.sessionPreset = session.canSetSessionPreset(.photo) ? .photo : .high
            if session.canAddInput(input) { session.addInput(input) }
            if session.canAddOutput(photoOutput) { session.addOutput(photoOutput) }
            videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            videoOutput.alwaysDiscardsLateVideoFrames = true
            videoOutput.setSampleBufferDelegate(self, queue: videoQueue)
            if session.canAddOutput(videoOutput) { session.addOutput(videoOutput) }
            photoOutput.maxPhotoQualityPrioritization = .balanced
            session.commitConfiguration()
            if (try? device.lockForConfiguration()) != nil {
                if device.isFocusModeSupported(.continuousAutoFocus) { device.focusMode = .continuousAutoFocus }
                if device.isAutoFocusRangeRestrictionSupported { device.autoFocusRangeRestriction = .near }
                device.unlockForConfiguration()
            }
            self.device = device
            configured = true
        }
        guard wantsRunning else { return }
        if !session.isRunning { session.startRunning() }
        let running = session.isRunning
        DispatchQueue.main.async {
            guard self.wantsRunning else { return }
            self.state = running ? .running : .unavailable("The camera couldn't start. Close other camera apps and try again.")
        }
    }

    // MARK: Controls

    func setTorch(_ on: Bool) {
        sessionQueue.async { [weak self] in
            guard let device = self?.device, device.hasTorch, device.isTorchAvailable, (device.torchMode == .on) != on else { return }
            if (try? device.lockForConfiguration()) != nil {
                device.torchMode = on ? .on : .off
                device.unlockForConfiguration()
            }
        }
    }

    var hasTorch: Bool { (device ?? AVCaptureDevice.default(for: .video))?.hasTorch ?? false }

    func beginZoom() { zoomStart = device?.videoZoomFactor ?? 1 }

    func zoom(by scale: CGFloat) {
        let start = zoomStart
        sessionQueue.async { [weak self] in
            guard let device = self?.device, (try? device.lockForConfiguration()) != nil else { return }
            let upper = min(device.activeFormat.videoMaxZoomFactor, 6)
            device.videoZoomFactor = min(max(start * scale, device.minAvailableVideoZoomFactor), upper)
            device.unlockForConfiguration()
        }
    }

    // MARK: Capture

    /// A full-resolution photo, or the latest preview frame if the photo fails or takes over 3 s.
    func capture() async throws -> UIImage {
        guard state == .running else { throw CardCaptureError.notRunning }
        return try await CardCapture.resolve(timeout: 3, photo: { [weak self] in
            guard let self else { throw CardCaptureError.notRunning }
            return try await self.capturePhoto()
        }, fallback: { [weak self] in self?.latestFrameImage() }).value
    }

    private func capturePhoto() async throws -> UIImage {
        try await withCheckedThrowingContinuation { cont in
            sessionQueue.async { [weak self] in
                guard let self else { cont.resume(throwing: CardCaptureError.notRunning); return }
                guard session.isRunning, let connection = photoOutput.connection(with: .video), connection.isActive, connection.isEnabled else {
                    cont.resume(throwing: CardCaptureError.notRunning)
                    return
                }
                if connection.isVideoRotationAngleSupported(90) { connection.videoRotationAngle = 90 }
                let settings = AVCapturePhotoSettings()
                settings.flashMode = .off
                settings.photoQualityPrioritization = .balanced
                let id = settings.uniqueID
                let delegate = PhotoDelegate { [weak self] result in
                    self?.sessionQueue.async { self?.delegates[id] = nil }
                    cont.resume(with: result)
                }
                delegates[id] = delegate
                photoOutput.capturePhoto(with: settings, delegate: delegate)
            }
        }
    }

    /// The most recent video frame, upright (portrait, back camera).
    func latestFrameImage() -> UIImage? {
        frameLock.lock()
        let buffer = latestFrame
        frameLock.unlock()
        guard let buffer, let cg = CardDetector.render(CIImage(cvPixelBuffer: buffer).oriented(.right)) else { return nil }
        return UIImage(cgImage: cg)
    }

    // MARK: Frames

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        frameLock.lock()
        latestFrame = buffer
        frameLock.unlock()

        let now = CACurrentMediaTime()
        guard now - lastOverlay >= 0.25 else { return }
        lastOverlay = now
        let image = CIImage(cvPixelBuffer: buffer).oriented(.right)
        let size = image.extent.size
        let box = CardDetector.detect(in: image, maxCards: 1, minimumSize: 0.2, minimumConfidence: 0.6).first?.box
        DispatchQueue.main.async { [weak self] in self?.onOverlay?(box, size) }
    }

    private final class PhotoDelegate: NSObject, AVCapturePhotoCaptureDelegate {
        private var completion: ((Result<UIImage, Error>) -> Void)?
        init(completion: @escaping (Result<UIImage, Error>) -> Void) { self.completion = completion }

        func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
            if let error { finish(.failure(error)); return }
            guard let data = photo.fileDataRepresentation(), let image = UIImage(data: data) else {
                finish(.failure(CardCaptureError.noImage))
                return
            }
            finish(.success(image))
        }

        func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
            // Only reached without a processed photo when capture failed outright.
            finish(.failure(error ?? CardCaptureError.noImage))
        }

        private func finish(_ result: Result<UIImage, Error>) {
            guard let completion else { return }
            self.completion = nil
            completion(result)
        }
    }
}

/// Live preview with the detected card outlined and pinch-to-zoom.
struct CardCameraPreview: UIViewRepresentable {
    let camera: CardCamera

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.previewLayer.session = camera.session
        view.previewLayer.videoGravity = .resizeAspectFill
        view.addGestureRecognizer(UIPinchGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.pinch(_:))))
        camera.onOverlay = { [weak view] box, size in view?.draw(box, frameSize: size) }
        return view
    }

    func updateUIView(_ view: PreviewView, context: Context) {
        context.coordinator.camera = camera
    }

    static func dismantleUIView(_ view: PreviewView, coordinator: Coordinator) {
        coordinator.camera.onOverlay = nil
    }

    func makeCoordinator() -> Coordinator { Coordinator(camera: camera) }

    final class Coordinator: NSObject {
        var camera: CardCamera
        init(camera: CardCamera) { self.camera = camera }

        @objc func pinch(_ g: UIPinchGestureRecognizer) {
            switch g.state {
            case .began: camera.beginZoom()
            case .changed: camera.zoom(by: g.scale)
            default: break
            }
        }
    }

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
        private let outline = CAShapeLayer()

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .black
            outline.strokeColor = UIColor.systemYellow.cgColor
            outline.fillColor = UIColor.systemYellow.withAlphaComponent(0.12).cgColor
            outline.lineWidth = 3
            outline.lineJoin = .round
            layer.addSublayer(outline)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func layoutSubviews() {
            super.layoutSubviews()
            outline.frame = bounds
        }

        /// Maps a Vision box in the portrait frame to the aspect-fill preview.
        func draw(_ box: CGRect?, frameSize size: CGSize) {
            guard let box, size.width > 0, size.height > 0 else { outline.path = nil; return }
            let scale = max(bounds.width / size.width, bounds.height / size.height)
            let drawn = CGSize(width: size.width * scale, height: size.height * scale)
            let offset = CGPoint(x: (bounds.width - drawn.width) / 2, y: (bounds.height - drawn.height) / 2)
            let rect = CGRect(x: offset.x + box.minX * drawn.width,
                              y: offset.y + (1 - box.maxY) * drawn.height,
                              width: box.width * drawn.width,
                              height: box.height * drawn.height)
            outline.path = UIBezierPath(roundedRect: rect, cornerRadius: 10).cgPath
        }
    }
}

// State is confined to the session/video queues (guarded by `frameLock`) or the main thread.
extension CardCamera: @unchecked Sendable {}
