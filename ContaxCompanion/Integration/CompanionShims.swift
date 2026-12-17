import Foundation

/// The companion has no derived UI state (widgets, smart groups, notifications) to refresh; the iPhone
/// recomputes those when the imported interactions arrive through iCloud.
@MainActor
final class SyncCoordinator {
    static let shared = SyncCoordinator()
    func scheduleDerivedRefresh() {}
}

/// Contacts write-back lives on the iPhone; the companion never merges people, so this is never reached.
final class AppleContactsSync: Sendable {
    static let shared = AppleContactsSync()
    func deleteLinked(_ ids: [UUID]) {}
}

extension String {
    /// Same as the app's `String.folded` (SmartGroupEngine.swift, not compiled here).
    var folded: String {
        folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
