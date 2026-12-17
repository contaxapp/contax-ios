import AppKit
import Foundation

/// Runs an incremental scan at launch, every 30 minutes, and shortly after the Mac wakes.
@MainActor
final class ScanScheduler {
    static let interval: TimeInterval = 30 * 60
    /// Give the network and iCloud a moment after wake before writing.
    static let wakeDelay: TimeInterval = 20

    private let model: CompanionModel
    private var timer: Timer?
    private var wakeObserver: NSObjectProtocol?
    private var availabilityTimer: Timer?

    init(model: CompanionModel) { self.model = model }

    func start() {
        timer?.invalidate()
        let t = Timer(timeInterval: Self.interval, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.model.scan(reason: "timer") }
        }
        t.tolerance = 120
        RunLoop.main.add(t, forMode: .common)
        timer = t

        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(Self.wakeDelay))
                await self?.model.scan(reason: "wake")
            }
        }
        let a = Timer(timeInterval: 5 * 60, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.model.checkInsightsAvailability() }
        }
        a.tolerance = 60
        RunLoop.main.add(a, forMode: .common)
        availabilityTimer = a
        Task { await model.scan(reason: "launch") }
    }

    func stop() {
        timer?.invalidate(); timer = nil
        availabilityTimer?.invalidate(); availabilityTimer = nil
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        wakeObserver = nil
    }
}
