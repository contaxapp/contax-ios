import Foundation

/// Where scanned touchpoints go. Phase 2 plugs in the CloudKit-backed store (InteractionImporter);
/// until then `DryRunSink` only counts what would be imported.
protocol CompanionSink: Sendable {
    /// Whether results reach the user's iCloud (false for the dry run).
    var syncsToICloud: Bool { get }
    func store(_ touchpoints: [CompanionTouchpoint], from source: CompanionSource) async throws -> SinkResult
    /// Removes everything the Mac companion imported from a source. Returns the number removed.
    func deleteAll(from source: CompanionSource) async -> Int
    /// People with at least one interaction from this source (nil when unknown).
    func matchedPeople(from source: CompanionSource) async -> Int?
    /// Touchpoints currently stored from this source (nil when unknown).
    func importedCount(from source: CompanionSource) async -> Int?
    /// Changes when the people in Contax change; nil when unknown.
    func peopleFingerprint() async -> String?
    /// Called after a scan that reached the store.
    func didFinishScan()
}

extension CompanionSink {
    func importedCount(from source: CompanionSource) async -> Int? { nil }
    func peopleFingerprint() async -> String? { nil }
    func didFinishScan() {}
}

struct SinkResult: Sendable {
    var stored: Int
    var unmatched: Int
}

/// Counts only. Nothing is written anywhere.
struct DryRunSink: CompanionSink {
    var syncsToICloud: Bool { false }
    func store(_ touchpoints: [CompanionTouchpoint], from source: CompanionSource) async throws -> SinkResult {
        SinkResult(stored: 0, unmatched: 0)
    }
    func deleteAll(from source: CompanionSource) async -> Int { 0 }
    func matchedPeople(from source: CompanionSource) async -> Int? { nil }
}
