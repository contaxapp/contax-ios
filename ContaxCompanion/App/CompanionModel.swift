import AppKit
import Foundation
import ServiceManagement

/// How far back the first scan goes.
enum Lookback: String, CaseIterable, Identifiable, Codable {
    case oneYear, twoYears, everything
    var id: String { rawValue }
    var title: String {
        switch self {
        case .oneYear: "1 year"
        case .twoYears: "2 years"
        case .everything: "Everything"
        }
    }
    func cutoff(now: Date = .now) -> Date? {
        switch self {
        case .oneYear: Calendar.current.date(byAdding: .year, value: -1, to: now)
        case .twoYears: Calendar.current.date(byAdding: .year, value: -2, to: now)
        case .everything: nil
        }
    }
}

struct SourceStatus: Equatable {
    enum State: Equatable {
        case idle, scanning, ok
        case notFound, needsAccess, disabled
        /// The Mac's copy of Contax has no people yet (first iCloud sync); nothing is skipped, it retries.
        case waitingForPeople
        /// The app changed its database format; importing is stopped until a Contax update.
        case formatChanged
        case failed(String)
    }
    var state: State = .idle
    var lastScan: Date?
    /// Touchpoints from this source now in Contax (or, without a store, read so far).
    var touchpointsFound = 0
    var peopleMatched: Int?
}

/// App state: per-source status, preferences, and the scan pipeline.
@MainActor
final class CompanionModel: ObservableObject {
    static let shared = CompanionModel()

    @Published private(set) var status: [CompanionSource: SourceStatus] = [:]
    @Published private(set) var isScanning = false
    @Published private(set) var hasFullDiskAccess = FullDiskAccess.isGranted
    @Published var lookback: Lookback { didSet { lookbackChanged(from: oldValue) } }
    @Published var isPaused: Bool { didSet { defaults.set(isPaused, forKey: Keys.paused) } }
    @Published var onboardingComplete: Bool { didSet { defaults.set(onboardingComplete, forKey: Keys.onboarded) } }
    @Published private(set) var launchAtLogin = SMAppService.mainApp.status == .enabled
    @Published var enabled: Set<CompanionSource> { didSet { defaults.set(enabled.map(\.rawValue), forKey: Keys.enabled) } }

    var sink: CompanionSink = CloudKitSink()
    private let defaults: UserDefaults
    private var fdaPoll: Timer?

    // MARK: Message text (data levels)

    /// Metadata only / Insights / Full content, scope and sync. Persisted; flags mirrored to iCloud KVS for iPhones.
    @Published private(set) var messageSettings: MessageSettings
    @Published private(set) var lastInsightsReport: MessageInsightsEngine.Report?
    @Published private(set) var insightsAvailability: InsightAvailability
    @Published private(set) var storedMessageCount = 0
    @Published private(set) var isProcessingMessages = false
    /// People done / due in the insight pass that is running (nil when none is).
    @Published private(set) var insightProgress: (done: Int, total: Int)?
    /// Opens the encrypted message store (Full content). Replaced in tests.
    var makeMessageStore: (_ cloudSync: Bool) throws -> MessageStore = { sync in
        try MessageStore(cloudSync: sync, crypto: MessageCrypto(key: KeychainMessageKeyProvider.shared.key(createIfMissing: true)))
    }
    var extractor: InsightExtractor = InsightRuntime.makeExtractor() { didSet { insightsAvailability = extractor.availability } }
    /// The local insights model (download, pause, remove).
    let modelStore: InsightModelStore
    /// Set to false in tests: never start a model download.
    var downloadsModel = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil
    static let insightsVersionKey = "macCompanion.insightsVersion"
    /// iPhones hide message-derived promises and life updates until they see this version in iCloud KVS.
    static let insightsVersion = 2
    var publishesToICloud = true
    private(set) var messageStore: MessageStore?
    private var engine: MessageInsightsEngine?

    private enum Keys {
        static let lookback = "companion.lookback"
        static let paused = "companion.paused"
        static let onboarded = "companion.onboarded"
        static let enabled = "companion.enabledSources"
        static func cursor(_ s: CompanionSource) -> String { "companion.cursor.\(s.rawValue)" }
        static func found(_ s: CompanionSource) -> String { "companion.found.\(s.rawValue)" }
        static func lastScan(_ s: CompanionSource) -> String { "companion.lastScan.\(s.rawValue)" }
        static func formatChanged(_ s: CompanionSource) -> String { "companion.formatChangedInBuild.\(s.rawValue)" }
        static let peopleFingerprint = "companion.peopleFingerprint"
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        lookback = defaults.string(forKey: Keys.lookback).flatMap(Lookback.init(rawValue:)) ?? .oneYear
        isPaused = defaults.bool(forKey: Keys.paused)
        onboardingComplete = defaults.bool(forKey: Keys.onboarded)
        let stored = defaults.stringArray(forKey: Keys.enabled)?.compactMap(CompanionSource.init(rawValue:))
        enabled = Set(stored ?? CompanionSource.allCases)
        let loadedSettings = MessageSettings.load(defaults)
        messageSettings = loadedSettings
        // Re-publish the level to iCloud key-value storage on every launch so the iPhone always knows
        // whether to open the synced message store (also covers settings written outside the UI).
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil { loadedSettings.publish() }
        insightsAvailability = InsightRuntime.makeExtractor().availability
        modelStore = InsightModelStore.shared
        for s in CompanionSource.allCases {
            var st = SourceStatus()
            st.touchpointsFound = defaults.integer(forKey: Keys.found(s))
            st.lastScan = defaults.object(forKey: Keys.lastScan(s)) as? Date
            if formatChangedInThisBuild(s) { st.state = .formatChanged }
            status[s] = st
        }
    }

    // MARK: Full Disk Access

    func refreshAccess() { hasFullDiskAccess = FullDiskAccess.isGranted }

    /// Polls once a second while onboarding is showing, so the screen moves on as soon as access is granted.
    func startPollingAccess() {
        fdaPoll?.invalidate()
        fdaPoll = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.refreshAccess()
                if self.hasFullDiskAccess { self.stopPollingAccess() }
            }
        }
    }

    func stopPollingAccess() { fdaPoll?.invalidate(); fdaPoll = nil }

    // MARK: Preferences

    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            NSLog("Contax Companion: launch at login change failed: \(error.localizedDescription)")
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    private func lookbackChanged(from old: Lookback) {
        defaults.set(lookback.rawValue, forKey: Keys.lookback)
        guard old != lookback else { return }
        // A wider window needs a fresh read; a narrower one just limits future reads.
        if lookback == .everything || (old == .oneYear && lookback == .twoYears) {
            for s in CompanionSource.allCases { defaults.removeObject(forKey: Keys.cursor(s)) }
            Task { await scan(reason: "lookback changed") }
        }
    }

    // MARK: Scanning

    var lastScan: Date? { status.values.compactMap(\.lastScan).max() }

    func scan(reason: String = "manual") async {
        guard !isScanning, !isPaused else { return }
        refreshAccess()
        isScanning = true
        defer { isScanning = false }
        refreshStoredMessageCount()
        // People added (or given a new number) since the last scan: re-read the lookback window so their
        // earlier history is picked up. Re-reads are idempotent (deterministic keys, upserts).
        if let fp = await sink.peopleFingerprint(), fp != defaults.string(forKey: Keys.peopleFingerprint) {
            for s in CompanionSource.allCases { defaults.removeObject(forKey: Keys.cursor(s)) }
            defaults.set(fp, forKey: Keys.peopleFingerprint)
        }
        var reachedStore = false
        for source in CompanionSource.allCases {
            guard enabled.contains(source) else { status[source]?.state = .disabled; continue }
            if formatChangedInThisBuild(source) { status[source]?.state = .formatChanged; continue }
            await scan(source)
            if status[source]?.state == .ok { reachedStore = true }
        }
        if reachedStore { sink.didFinishScan() }
        // A long insight pass (e.g. the first backfill) shouldn't look like scanning or block the next scan.
        isScanning = false
        if reachedStore || !sink.syncsToICloud { await processMessages() }
    }

    // MARK: Message text

    /// Runs after each scan: Full content storage and on-device insights (throttled per person inside the engine).
    func processMessages() async {
        guard messageSettings.level.readsText, hasFullDiskAccess || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil else { return }
        guard !isProcessingMessages else { return }
        // Insights need the local model: fetch it on first use (resumes a paused or partial download).
        if InsightRuntime.hasLocalModel, downloadsModel, !modelStore.isReady, !modelStore.isDownloading {
            if case .paused = modelStore.state {} else {
                modelStore.onReady = { [weak self] in Task { await self?.checkInsightsAvailability() } }
                modelStore.download()
            }
        }
        isProcessingMessages = true
        defer { isProcessingMessages = false }
        insightsAvailability = extractor.availability
        let engine = currentEngine()
        storedMessageCount = messageStore?.count() ?? 0
        let settings = messageSettings
        let sources = enabled
        let since = lookback.cutoff()
        engine.onProgress = { [weak self] done, total in
            Task { @MainActor in self?.insightProgress = (done, total) }
        }
        let publish = publishesToICloud && InsightRuntime.hasLocalModel
        engine.onCoreComplete = {
            // Your closest people are done: the iPhone can show insights now; everyone else continues.
            guard publish else { return }
            let kvs = NSUbiquitousKeyValueStore.default
            if kvs.longLong(forKey: CompanionModel.insightsVersionKey) < CompanionModel.insightsVersion {
                kvs.set(Int64(CompanionModel.insightsVersion), forKey: CompanionModel.insightsVersionKey)
                kvs.synchronize()
            }
        }
        let report = await Task.detached(priority: .utility) { await engine.run(settings: settings, sources: sources, contentSince: since) }.value
        insightProgress = nil
        lastInsightsReport = report
        insightsAvailability = extractor.availability
        if report.pipelineComplete, InsightRuntime.hasLocalModel, publishesToICloud {
            let kvs = NSUbiquitousKeyValueStore.default
            if kvs.longLong(forKey: Self.insightsVersionKey) < Self.insightsVersion {
                kvs.set(Int64(Self.insightsVersion), forKey: Self.insightsVersionKey)
                kvs.synchronize()
            }
        }
        storedMessageCount = messageStore?.count() ?? 0
    }

    private func currentEngine() -> MessageInsightsEngine {
        if messageSettings.level == .fullContent && messageStore == nil { messageStore = try? makeMessageStore(messageSettings.syncsMessages) }
        if messageSettings.level != .fullContent { messageStore = nil }
        let e = engine ?? MessageInsightsEngine(persistence: (sink as? CloudKitSink)?.persistence ?? .shared, extractor: extractor, defaults: defaults)
        e.extractor = extractor
        e.messageStore = messageStore
        engine = e
        return e
    }

    /// While Apple Intelligence isn't ready, checks again every few minutes and runs insights as soon as it is,
    /// instead of waiting for the next scan.
    func checkInsightsAvailability() async {
        let was = insightsAvailability
        insightsAvailability = extractor.availability
        if was != .available, insightsAvailability == .available, messageSettings.level.readsText, !isPaused {
            await processMessages()
        }
    }

    /// The real number of messages in the encrypted store (a count fetch; no text is decrypted). Runs at launch
    /// (first scan) and around each insight pass, so the figure never shows 0 just because the app restarted.
    func refreshStoredMessageCount() {
        guard messageSettings.level == .fullContent else { storedMessageCount = 0; return }
        if messageStore == nil, FileManager.default.fileExists(atPath: MessageStore.defaultURL.path) {
            _ = currentEngine()
        }
        storedMessageCount = messageStore?.count() ?? 0
    }

    /// Replaced in tests: e.g. a fixture reader.
    func setContentReader(_ reader: @escaping MessageInsightsEngine.ContentReader) {
        let e = currentEngine()
        e.readContent = reader
    }

    /// What switching to `level` needs confirmed first (estimated iCloud space, or deleting stored text).
    func changeRequirement(to level: DataLevel) -> LevelChange {
        let estimate: Int64? = level == .fullContent && !messageSettings.keepOnMacOnly ? estimateCloudBytes() : nil
        return LevelChange.required(from: messageSettings.level, to: level, storedMessages: storedMessages(), estimate: estimate)
    }

    private func storedMessages() -> Int {
        if let messageStore { return messageStore.count() }
        guard FileManager.default.fileExists(atPath: MessageStore.defaultURL.path) else { return 0 }
        return (try? makeMessageStore(false))?.count() ?? 0
    }

    /// Roughly what Full content would take in iCloud, from counts and lengths only (no text is read).
    func estimateCloudBytes() -> Int64? {
        let since = lookback.cutoff() ?? .distantPast
        var count = 0, bytes: Int64 = 0
        if enabled.contains(.messages), let e = try? MessagesContentReader().estimate(since: since) { count += e.count; bytes += e.bytes }
        if enabled.contains(.whatsapp), let path = WhatsAppReader.locateStore(), let e = try? WhatsAppContentReader(path: path).estimate(since: since) {
            count += e.count; bytes += e.bytes
        }
        guard count > 0 else { return nil }
        // Only people in Contax are kept; assume about half the history is with them.
        return MessageStore.estimatedCloudBytes(count: count, totalTextBytes: bytes) / 2
    }

    /// Applies a level change the user confirmed. Leaving Full content deletes the stored text.
    func setLevel(_ level: DataLevel) async {
        let old = messageSettings.level
        guard old != level else { return }
        if old == .fullContent { await deleteStoredMessages() }
        messageSettings.level = level
        saveMessageSettings()
        if level == .fullContent { engine?.resetCursors() }
        if level.readsText { await processMessages() }
    }

    func setScope(_ scope: InsightScope) { messageSettings.scope = scope; saveMessageSettings(); engine?.resetCursors() }
    func setChosen(_ id: UUID, _ on: Bool) {
        if on { messageSettings.chosenPeople.insert(id) } else { messageSettings.chosenPeople.remove(id) }
        saveMessageSettings()
        engine?.resetCursors()
    }

    /// "Keep on this Mac only": stops syncing and removes the iCloud copy; off syncs again.
    func setKeepOnMacOnly(_ on: Bool) async {
        guard messageSettings.keepOnMacOnly != on else { return }
        if on, let store = messageStore, store.cloudSync {
            await store.purgeCloudCopy()
            store.destroy()
            engine?.resetCursors()
        }
        messageStore = nil
        messageSettings.keepOnMacOnly = on
        saveMessageSettings()
        if messageSettings.level == .fullContent { await processMessages() }
    }

    /// Deletes every stored message on this Mac and, when syncing, in iCloud.
    @discardableResult
    func deleteStoredMessages() async -> Int {
        let store = messageStore ?? (FileManager.default.fileExists(atPath: MessageStore.defaultURL.path) ? try? makeMessageStore(messageSettings.syncsMessages) : nil)
        var n = 0
        if let store {
            n = store.deleteAll()
            await store.purgeCloudCopy()
            store.destroy()
        }
        messageStore = nil
        engine?.resetCursors()
        storedMessageCount = 0
        return n
    }

    /// Deletes every fact and "lately" line derived from messages, on all devices. Your own facts stay.
    @discardableResult
    func deleteMessageInsights() async -> Int {
        let pc = (sink as? CloudKitSink)?.persistence ?? .shared
        let ctx = pc.newBackgroundContext()
        let n = await ctx.perform { MessageInsightsStore.deleteAll(in: ctx) }
        engine?.resetCursors()
        lastInsightsReport = nil
        return n
    }

    private func saveMessageSettings() {
        messageSettings.save(defaults)
        if publishesToICloud { messageSettings.publish() }
    }

    private func scan(_ source: CompanionSource) async {
        status[source]?.state = .scanning
        let cursor = loadCursor(source)
        let since = lookback.cutoff()
        let result: Result<ReaderResult, Error> = await Task.detached(priority: .utility) {
            Result { try Self.read(source, after: cursor, since: since) }
        }.value

        switch result {
        case .success(let r):
            do {
                if !r.touchpoints.isEmpty { _ = try await sink.store(r.touchpoints, from: source) }
                saveCursor(r.cursor, for: source)
                status[source]?.touchpointsFound += r.touchpoints.count
                status[source]?.state = .ok
            } catch CompanionSinkError.waitingForPeople {
                // Cursor isn't advanced: everything is read again once people have synced.
                status[source]?.state = .waitingForPeople
            } catch {
                // Cursor isn't advanced, so the same rows are retried next time.
                status[source]?.state = .failed(error.localizedDescription)
            }
            status[source]?.peopleMatched = await sink.matchedPeople(from: source)
            if let stored = await sink.importedCount(from: source) { status[source]?.touchpointsFound = stored }
            status[source]?.lastScan = .now
            defaults.set(status[source]?.touchpointsFound ?? 0, forKey: Keys.found(source))
            defaults.set(Date.now, forKey: Keys.lastScan(source))
        case .failure(let error as CompanionReadError):
            switch error {
            case .notFound: status[source]?.state = .notFound
            case .permissionDenied: status[source]?.state = .needsAccess
            case .unsupportedSchema(let detail):
                NSLog("Contax Companion: \(source.rawValue) format not recognised: \(detail)")
                defaults.set(Self.buildNumber, forKey: Keys.formatChanged(source))
                status[source]?.state = .formatChanged
            case .sqlite(let msg): status[source]?.state = .failed(msg)
            }
        case .failure(let error):
            status[source]?.state = .failed(error.localizedDescription)
        }
    }

    nonisolated static func read(_ source: CompanionSource, after cursor: ReaderCursor, since: Date?) throws -> ReaderResult {
        switch source {
        case .messages: return try MessagesReader().read(after: cursor, since: since)
        case .calls: return try CallHistoryReader().read(after: cursor, since: since)
        case .whatsapp:
            guard let path = WhatsAppReader.locateStore() else { throw CompanionReadError.notFound("WhatsApp") }
            return try WhatsAppReader(path: path).read(after: cursor, since: since)
        }
    }

    /// Deletes everything imported from the Mac sources, pauses scanning and starts the cursors over.
    func deleteImportedHistory() async -> Int {
        // Otherwise the next scan would add it all back.
        isPaused = true
        var removed = 0
        for s in CompanionSource.allCases {
            removed += await sink.deleteAll(from: s)
            defaults.removeObject(forKey: Keys.cursor(s))
            defaults.removeObject(forKey: Keys.found(s))
            status[s]?.touchpointsFound = 0
            status[s]?.peopleMatched = await sink.matchedPeople(from: s)
        }
        return removed
    }

    // MARK: Persistence of cursors / format flags

    private func loadCursor(_ s: CompanionSource) -> ReaderCursor {
        guard let data = defaults.data(forKey: Keys.cursor(s)),
              let c = try? JSONDecoder().decode(ReaderCursor.self, from: data) else { return ReaderCursor() }
        return c
    }

    private func saveCursor(_ c: ReaderCursor, for s: CompanionSource) {
        defaults.set(try? JSONEncoder().encode(c), forKey: Keys.cursor(s))
    }

    static var buildNumber: String { Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0" }

    /// A format problem stops a source until the app is updated (a new build number clears it).
    private func formatChangedInThisBuild(_ s: CompanionSource) -> Bool {
        defaults.string(forKey: Keys.formatChanged(s)) == Self.buildNumber
    }
}

extension SourceStatus {
    func headline(for source: CompanionSource) -> String {
        switch state {
        case .idle: "Not scanned yet"
        case .scanning: "Scanning…"
        case .ok, .failed:
            if case .failed(let m) = state { "Couldn't read: \(m)" } else { "Up to date" }
        case .notFound:
            source == .whatsapp
                ? "Install WhatsApp for Mac and link it to your phone to keep WhatsApp history up to date"
                : "\(source.title) has no history on this Mac"
        case .needsAccess: "Needs Full Disk Access"
        case .waitingForPeople: "Waiting for your people to arrive from iCloud"
        case .disabled: "Off"
        case .formatChanged: "\(source.title) format changed — waiting for a Contax update"
        }
    }

    var detail: String? {
        guard lastScan != nil || touchpointsFound > 0 else { return nil }
        var parts: [String] = []
        if let lastScan { parts.append("Scanned \(lastScan.formatted(.relative(presentation: .named)))") }
        parts.append("\(touchpointsFound.formatted()) touchpoints")
        if let peopleMatched { parts.append("\(peopleMatched.formatted()) people") }
        return parts.joined(separator: " · ")
    }
}
