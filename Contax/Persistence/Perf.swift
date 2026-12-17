import Foundation
import os

/// Lightweight timing for on-device profiling. Shows up in Instruments (Points of Interest / os_signpost)
/// and in Console under subsystem `app.contax.ios`, category `perf`.
///
/// ```swift
/// let result = Perf.measure("ForYou.refresh") { compute() }
/// let state = Perf.begin("People.load"); …; Perf.end(state)
/// ```
enum Perf {
    static let signposter = OSSignposter(subsystem: "app.contax.ios", category: .pointsOfInterest)
    static let logger = Logger(subsystem: "app.contax.ios", category: "perf")

    struct Interval {
        fileprivate let name: StaticString
        fileprivate let state: OSSignpostIntervalState
        fileprivate let start: ContinuousClock.Instant
    }

    static func begin(_ name: StaticString) -> Interval {
        Interval(name: name, state: signposter.beginInterval(name, id: signposter.makeSignpostID()), start: .now)
    }

    @discardableResult
    static func end(_ interval: Interval, _ detail: @autoclosure () -> String = "") -> Duration {
        signposter.endInterval(interval.name, interval.state)
        let elapsed = ContinuousClock.now - interval.start
        let ms = Double(elapsed.components.attoseconds) / 1e15 + Double(elapsed.components.seconds) * 1000
        let d = detail()
        logger.debug("\(String(describing: interval.name), privacy: .public): \(ms, format: .fixed(precision: 1), privacy: .public) ms \(d, privacy: .public)")
        return elapsed
    }

    @discardableResult
    static func measure<T>(_ name: StaticString, _ work: () throws -> T) rethrows -> T {
        let i = begin(name)
        defer { end(i) }
        return try work()
    }

    static func event(_ name: StaticString) {
        signposter.emitEvent(name)
        logger.debug("\(String(describing: name), privacy: .public)")
    }

    /// Launch → first root view appearance. Begun in `AppDelegate`, ended by `RootView.onAppear`.
    nonisolated(unsafe) static var launch: Interval?

    static func endLaunch() {
        guard let l = launch else { return }
        launch = nil
        end(l)
    }
}
