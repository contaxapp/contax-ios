import Foundation

/// Current Focus filter, readable from anywhere (nonisolated, UserDefaults-backed).
enum FocusFilterState {
    private static let namesKey = "focusCircleNames"
    private static let pauseKey = "focusPauseNudges"

    /// Circle names to limit nudges to, or nil when no Focus filter is active.
    static var activeCircleNames: [String]? {
        guard let names = UserDefaults.standard.stringArray(forKey: namesKey), !names.isEmpty else { return nil }
        return names
    }

    static var pauseNudges: Bool { UserDefaults.standard.bool(forKey: pauseKey) }

    static func store(circleNames: [String]?, pauseNudges: Bool) {
        UserDefaults.standard.set(circleNames, forKey: namesKey)
        UserDefaults.standard.set(pauseNudges, forKey: pauseKey)
    }

    /// Whether a person passes the active filter (people with no circle pass only without a filter).
    static func allows(_ person: Person) -> Bool {
        guard let names = activeCircleNames else { return true }
        guard let level = person.accessLevel?.displayName else { return false }
        return names.contains(level)
    }
}
