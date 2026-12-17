import CoreData
import Foundation

/// Automatic weekly backups of everyone to iCloud Drive (Files › Contax › Backups), as vCard
/// (readable anywhere) plus Contax JSON (lossless restore). Keeps the newest 8.
@MainActor
enum ICloudBackup {
    static let containerID = "iCloud.app.contax"
    static let keep = 8

    struct Backup: Identifiable, Hashable {
        var id: URL { folder }
        let folder: URL
        let date: Date
        let count: Int
    }

    enum BackupError: LocalizedError {
        case iCloudUnavailable, nothingToRestore
        var errorDescription: String? {
            switch self {
            case .iCloudUnavailable: "iCloud Drive isn't available. Check that you're signed in and iCloud Drive is on."
            case .nothingToRestore: "This backup doesn't contain any people."
            }
        }
    }

    static var isEnabled: Bool {
        get { UserDefaults.standard.object(forKey: "iCloudBackupEnabled") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "iCloudBackupEnabled") }
    }

    static var lastBackup: Date? {
        get { UserDefaults.standard.object(forKey: "iCloudBackupLast") as? Date }
        set { UserDefaults.standard.set(newValue, forKey: "iCloudBackupLast") }
    }

    private static var running = false

    /// Runs a backup if one hasn't happened in the last 7 days.
    static func runIfDue(in ctx: NSManagedObjectContext) {
        guard isEnabled, !running, FileManager.default.ubiquityIdentityToken != nil else { return }
        if let last = lastBackup, Date.now.timeIntervalSince(last) < 7 * 86_400 { return }
        Task { try? await backUpNow(in: ctx) }
    }

    nonisolated static func backupsFolder() async -> URL? {
        await Task.detached(priority: .utility) {
            guard let root = FileManager.default.url(forUbiquityContainerIdentifier: containerID) else { return nil }
            let folder = root.appendingPathComponent("Documents", isDirectory: true).appendingPathComponent("Backups", isDirectory: true)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            return folder
        }.value
    }

    static func backUpNow(in ctx: NSManagedObjectContext) async throws {
        guard !running else { return }
        running = true
        defer { running = false }
        guard let folder = await backupsFolder() else { throw BackupError.iCloudUnavailable }
        let people = DataStore.allPeople(in: ctx)
        let snapshots = people.map { $0.snapshot() }
        let vcard = VCardCodec.encode(snapshots)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let json = try encoder.encode(snapshots)
        let stamp = Date.now
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd HH.mm"
        let name = "Contax \(df.string(from: stamp))"
        try await Task.detached(priority: .utility) {
            let dir = folder.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data(vcard.utf8).write(to: dir.appendingPathComponent("People.vcf"), options: .atomic)
            try json.write(to: dir.appendingPathComponent("people.contax.json"), options: .atomic)
            // Prune old backups.
            let all = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.creationDateKey])) ?? []
            let sorted = all.filter(\.hasDirectoryPath).sorted { $0.lastPathComponent > $1.lastPathComponent }
            for old in sorted.dropFirst(keep) { try? FileManager.default.removeItem(at: old) }
        }.value
        lastBackup = stamp
    }

    static func backups() async -> [Backup] {
        guard let folder = await backupsFolder() else { return [] }
        return await Task.detached(priority: .utility) {
            let dirs = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.creationDateKey])) ?? []
            return dirs.filter(\.hasDirectoryPath).compactMap { dir -> Backup? in
                let json = dir.appendingPathComponent("people.contax.json")
                let date = (try? dir.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
                var count = 0
                if let data = try? Data(contentsOf: json), let s = try? JSONDecoder().decode([PersonSnapshot].self, from: data) { count = s.count }
                return Backup(folder: dir, date: date, count: count)
            }
            .sorted { $0.date > $1.date }
        }.value
    }

    /// Restores a backup: matching people get missing details filled in, everyone else is re-created.
    @discardableResult
    static func restore(_ backup: Backup, in ctx: NSManagedObjectContext) async throws -> (added: Int, updated: Int) {
        let url = backup.folder.appendingPathComponent("people.contax.json")
        let snapshots: [PersonSnapshot] = try await Task.detached {
            let data = try Data(contentsOf: url)
            return try JSONDecoder().decode([PersonSnapshot].self, from: data)
        }.value
        guard !snapshots.isEmpty else { throw BackupError.nothingToRestore }
        let people = DataStore.allPeople(in: ctx)
        let byID = Dictionary(people.compactMap { p in p.id.map { ($0, p) } }, uniquingKeysWith: { a, _ in a })
        let matcher = ContactMatcher(people: people)
        var added = 0, updated = 0
        for s in snapshots {
            if let existing = byID[s.id] ?? matcher.bestMatch(for: s) {
                let before = existing.snapshot()
                var merged = before
                AppleContactsSync.fillGaps(&merged, from: s)
                if merged != before {
                    existing.apply(merged)
                    DataStore.recordRevision(for: existing, previous: before, summary: "Filled in from iCloud backup")
                    updated += 1
                }
            } else {
                var copy = s
                copy.groups = []
                let p = DataStore.createPerson(from: copy, in: ctx, source: "backup")
                p.addedSource = .manual
                added += 1
            }
        }
        ctx.saveIfNeeded()
        return (added, updated)
    }
}
