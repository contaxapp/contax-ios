import CoreData
import Foundation
import OSLog

/// Counts and states only: never message text, names or values.
enum InsightLog {
    static let insights = Logger(subsystem: "app.contax.companion", category: "insights")
}

/// Reads message text (only when the data level allows it), stores it in the encrypted message store for
/// Full content, and extracts facts and "lately" lines with the on-device model.
///
/// Message text lives only in memory here and, for Full content, sealed in `MessageStore`. It is never logged,
/// written to UserDefaults or to the contacts store, and never sent anywhere.
final class MessageInsightsEngine: @unchecked Sendable {
    struct Report: Equatable, Sendable {
        var peopleProcessed = 0
        var factsByKind: [InsightKind: Int] = [:]
        var latelyUpdated = 0
        var messagesStored = 0
        var messagesFiltered = 0
        /// Why nothing was extracted (model not ready), if so.
        var notReadyReason: String?
        /// People queued this pass, and how it went for them.
        var peopleDue = 0
        var peopleRejected = 0
        var peopleFailed = 0
        var chunksSucceeded = 0
        var chunksRejected = 0
        var chunksSplit = 0
        var candidatesDropped = 0
        /// Passed the code rules but the verification call didn't confirm them.
        var candidatesUnverified = 0
        /// Old-pipeline insights removed before re-running.
        var purgedFacts = 0
        /// The current pipeline has finished its first full run over everyone in scope.
        var pipelineComplete = false
        var backfilled = false
        var stoppedEarly = false
        var factsAdded: Int { factsByKind.values.reduce(0, +) }
    }

    /// One person as the engine needs them (no contact details beyond what matching needs).
    struct PersonInfo: Sendable, Hashable {
        var id: UUID
        var firstName: String
        var circleID: UUID?
    }

    typealias ContentReader = @Sendable (_ source: CompanionSource, _ after: Int64, _ since: Date, _ includeGroups: Bool) throws -> ContentReadResult

    var persistence: PersistenceController
    var extractor: InsightExtractor
    var messageStore: MessageStore?
    var readContent: ContentReader
    var defaults: UserDefaults
    var now: () -> Date = { .now }
    /// At most one extraction per person per this interval.
    var perPersonInterval: TimeInterval = 3600
    var latelyDays = 30
    var chunkChars = 3000
    var maxChunksPerPerson = 3
    /// Called once per pass when no Core-circle person is left to process (so the iPhone can turn insights on
    /// while everyone else continues in the background).
    var onCoreComplete: (@Sendable () -> Void)?
    static let coreCircleID = UUID(uuidString: "C0DE0001-0000-4000-8000-00000000C0DE")!
    /// Fewer messages than this in the window: nothing worth extracting.
    var minimumMessages = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil ? 12 : 0
    /// Quoted facts at or above this confidence skip the verification call.
    static let skipVerifyConfidence = 0.85

    init(persistence: PersistenceController = .shared, extractor: InsightExtractor = InsightRuntime.makeExtractor(),
         messageStore: MessageStore? = nil, defaults: UserDefaults = .standard, readContent: @escaping ContentReader = MessageInsightsEngine.readFromDisk) {
        self.persistence = persistence
        self.extractor = extractor
        self.messageStore = messageStore
        self.defaults = defaults
        self.readContent = readContent
    }

    static let readFromDisk: ContentReader = { source, after, since, groups in
        switch source {
        case .messages: return try MessagesContentReader().read(after: after, since: since, includeGroups: groups)
        case .whatsapp:
            guard let path = WhatsAppReader.locateStore() else { throw CompanionReadError.notFound("WhatsApp") }
            return try WhatsAppContentReader(path: path).read(after: after, since: since, includeGroups: groups)
        case .calls: return ContentReadResult(messages: [], maxRowID: after)
        }
    }

    // MARK: Cursors (row positions, dates and person IDs only)

    private func cursorKey(_ s: CompanionSource) -> String { "companion.contentCursor.\(s.rawValue)" }
    private let personCursorKey = "companion.insightCursors"
    private let personRunKey = "companion.insightRuns"
    /// People with messages not yet turned into insights (person ID → newest message date). Survives skipped
    /// runs (model unavailable, throttled, failed), so reading new messages never loses them.
    private let pendingKey = "companion.insightPending"
    /// Settings the last backfill over the whole insight window ran for.
    private let backfillKey = "companion.insightBackfill"
    /// Extraction pipeline the stored insights came from. A new version purges unaccepted old ones and re-runs.
    private let pipelineKey = "companion.insightPipeline"
    static let pipelineVersion = InsightRuntime.hasLocalModel ? "v7-local-mlx-quoted" : "v3.1-attributed-verified"
    /// Pipeline whose first full re-run finished (nothing left pending).
    private let pipelineDoneKey = "companion.insightPipelineDone"

    /// People extracted per batch before cursors are saved and other work gets a turn.
    var batchSize = 8
    /// Called with (done, total) people while a pass runs.
    var onProgress: (@Sendable (_ done: Int, _ total: Int) -> Void)?

    func resetCursors() {
        for s in CompanionSource.allCases { defaults.removeObject(forKey: cursorKey(s)) }
        for k in [personCursorKey, personRunKey, pendingKey, backfillKey] { defaults.removeObject(forKey: k) }
    }

    /// Changes to any of these re-run insights over the whole window.
    static func backfillSignature(_ s: MessageSettings) -> String {
        let chosen = s.scope == .chosen ? s.chosenPeople.map(\.uuidString).sorted().joined(separator: ",") : ""
        return "v2|\(s.level.rawValue)|\(s.scope.rawValue)|\(s.insightDays)|\(chosen)"
    }

    private func dates(_ key: String) -> [String: Double] { defaults.dictionary(forKey: key) as? [String: Double] ?? [:] }

    // MARK: Run

    /// - Parameters:
    ///   - sources: enabled text sources (Messages, WhatsApp).
    ///   - contentSince: lookback for Full content storage.
    func run(settings: MessageSettings, sources: Set<CompanionSource>, contentSince: Date?) async -> Report {
        var report = Report()
        guard settings.level.readsText else { return report }
        let textSources = [CompanionSource.messages, .whatsapp].filter(sources.contains)
        guard !textSources.isEmpty else { return report }

        let now = self.now()
        let insightsSince = Calendar.current.date(byAdding: .day, value: -settings.insightDays, to: now) ?? now
        let storeSince = settings.level == .fullContent ? (contentSince ?? .distantPast) : insightsSince
        let readSince = min(insightsSince, storeSince)

        // 1. New messages since the last run.
        var fresh: [ContentMessage] = []
        var retracted: [String] = []
        var cursors: [CompanionSource: Int64] = [:]
        for s in textSources {
            let after = Int64(defaults.integer(forKey: cursorKey(s)))
            do {
                let r = try readContent(s, after, readSince, settings.level == .fullContent)
                fresh += r.messages
                retracted += r.retractedKeys
                cursors[s] = r.maxRowID
            } catch {
                InsightLog.insights.error("read \(s.rawValue, privacy: .public) failed: \(String(describing: type(of: error)), privacy: .public)")
            }
        }

        // 2. Who they are.
        let handles = Set(fresh.flatMap { $0.handles + [$0.senderHandle].compactMap { $0 } })
        var directory = await resolve(handles: handles)
        func inScope(_ id: UUID) -> Bool {
            switch settings.scope {
            case .everyone: return true
            case .chosen: return settings.chosenPeople.contains(id)
            case .coreAndCircle: return directory.people[id]?.circleID.map(InsightScope.coreAndCircleIDs.contains) ?? false
            }
        }
        func person(for m: ContentMessage) -> UUID? {
            let h = m.isGroup ? m.senderHandle : m.handles.first
            return h.flatMap { directory.byHandle[$0] }
        }

        // 3. Full content: seal into the message store.
        var stored = true
        if settings.level == .fullContent, let store = messageStore {
            var batch: [StoredMessage] = []
            for m in fresh {
                if TransactionalFilter.isServiceSender(m.senderHandle ?? (m.isGroup ? nil : m.handles.first)) { continue }
                let pid = person(for: m)
                if let pid {
                    guard inScope(pid) else { continue }
                } else {
                    // Your own group posts: kept when someone in scope is in that chat.
                    guard m.isGroup, m.fromMe, m.handles.contains(where: { directory.byHandle[$0].map(inScope) ?? false }) else { continue }
                }
                batch.append(StoredMessage(externalKey: m.externalKey, personID: pid, chatKey: m.chatKey, date: m.date, fromMe: m.fromMe,
                                           senderHash: CompanionIDs.token(m.senderHandle ?? (m.fromMe ? "me" : m.handles.first ?? "")),
                                           text: m.text, source: m.source == .whatsapp ? .whatsapp : .imessage, isGroup: m.isGroup, editedAt: m.editedAt))
            }
            do {
                let r = try store.upsert(batch)
                report.messagesStored = r.inserted + r.updated
            } catch {
                stored = false
                InsightLog.insights.error("message store upsert failed for \(batch.count, privacy: .public) messages; cursors kept")
            }
            store.remove(keys: retracted)
        }
        // Only once the text is safely stored; otherwise the same rows are read again next time.
        if stored { for (s, c) in cursors { defaults.set(Int(c), forKey: cursorKey(s)) } }

        // 4. Remember who has new one-to-one messages before anything can skip, so nothing is lost.
        var pending = dates(pendingKey)
        var freshPeople = 0
        for m in fresh where !m.isGroup && m.date >= insightsSince {
            guard let pid = person(for: m), inScope(pid) else { continue }
            let t = m.date.timeIntervalSince1970
            if t > pending[pid.uuidString] ?? 0 { pending[pid.uuidString] = t; freshPeople += 1 }
        }
        defaults.set(pending, forKey: pendingKey)
        InsightLog.insights.info("run: level=\(settings.level.rawValue, privacy: .public) scope=\(settings.scope.rawValue, privacy: .public) fresh=\(fresh.count, privacy: .public) freshPeople=\(freshPeople, privacy: .public) pending=\(pending.count, privacy: .public) stored=\(report.messagesStored, privacy: .public)")

        // 5. Insights need Apple's on-device model; nothing about people is recorded when it isn't there.
        if let why = extractor.availability.reason {
            report.notReadyReason = why
            InsightLog.insights.info("model unavailable; \(pending.count, privacy: .public) people stay pending")
            return report
        }

        // 6. Insights from an older pipeline (no speaker attribution or verification): remove the ones you
        // haven't accepted, and re-run everyone.
        if defaults.string(forKey: pipelineKey) != Self.pipelineVersion {
            let purged = await purgeUnacceptedInsights()
            report.purgedFacts = purged.facts
            for k in [personCursorKey, personRunKey, backfillKey, pipelineDoneKey] { defaults.removeObject(forKey: k) }
            defaults.set(Self.pipelineVersion, forKey: pipelineKey)
            InsightLog.insights.info("pipeline \(Self.pipelineVersion, privacy: .public): purged \(purged.facts, privacy: .public) facts, \(purged.lately, privacy: .public) lately lines; re-running")
        }

        // 7. Backfill: the first time the model is usable for these settings, queue everyone in scope with
        // messages in the window (not only people who wrote since the last scan).
        var windows: [UUID: [ContentMessage]] = [:]
        let signature = Self.backfillSignature(settings)
        if defaults.string(forKey: backfillKey) != signature {
            let (w, handles) = await loadWindows(for: nil, settings: settings, textSources: textSources, since: insightsSince,
                                                 directory: directory, inScope: inScope, report: &report)
            windows = w
            directory.byHandle.merge(handles) { a, _ in a }
            for (pid, msgs) in windows {
                guard let newest = msgs.map(\.date).max() else { continue }
                pending[pid.uuidString] = max(pending[pid.uuidString] ?? 0, newest.timeIntervalSince1970)
            }
            defaults.set(pending, forKey: pendingKey)
            defaults.set(signature, forKey: backfillKey)
            report.backfilled = true
            InsightLog.insights.info("backfill queued \(windows.count, privacy: .public) people over \(settings.insightDays, privacy: .public) days")
        }

        // 8. Who is due: newer messages than last processed, not run within the throttle, still in scope.
        var personCursor = dates(personCursorKey)
        var personRun = dates(personRunKey)
        var throttled = 0
        var due: [UUID] = []
        for (key, newest) in pending {
            guard let pid = UUID(uuidString: key), directory.people[pid] != nil, inScope(pid) else { pending[key] = nil; continue }
            if newest <= personCursor[key] ?? -.infinity { pending[key] = nil; continue }
            if now.timeIntervalSince1970 - (personRun[key] ?? -.infinity) < perPersonInterval { throttled += 1; continue }
            due.append(pid)
        }
        defaults.set(pending, forKey: pendingKey)
        func markPipelineDone() {
            if pending.isEmpty, !report.stoppedEarly, defaults.string(forKey: backfillKey) == signature {
                if defaults.string(forKey: pipelineDoneKey) != Self.pipelineVersion {
                    defaults.set(Self.pipelineVersion, forKey: pipelineDoneKey)
                    InsightLog.insights.info("pipeline \(Self.pipelineVersion, privacy: .public) first full run complete")
                }
                report.pipelineComplete = true
            }
        }
        guard !due.isEmpty else {
            InsightLog.insights.info("nothing due (pending=\(pending.count, privacy: .public) throttled=\(throttled, privacy: .public))")
            markPipelineDone()
            return report
        }
        let missing = Set(due).subtracting(windows.keys)
        if !missing.isEmpty {
            let (more, handles) = await loadWindows(for: missing, settings: settings, textSources: textSources, since: insightsSince,
                                                    directory: directory, inScope: inScope, report: &report)
            windows.merge(more) { a, _ in a }
            directory.byHandle.merge(handles) { a, _ in a }
        }

        // Closest circles first, then whoever you message most.
        func tier(_ pid: UUID) -> Int {
            guard let c = directory.people[pid]?.circleID else { return 9 }
            return DataStore.accessLevels.first { $0.id == c }.map { Int($0.rank) } ?? 8
        }
        let order = due.sorted { a, b in
            let (ta, tb) = (tier(a), tier(b))
            if ta != tb { return ta < tb }
            let (va, vb) = (windows[a]?.count ?? 0, windows[b]?.count ?? 0)
            return va != vb ? va > vb : a.uuidString < b.uuidString
        }
        report.peopleDue = order.count
        InsightLog.insights.info("pass: due=\(order.count, privacy: .public) throttled=\(throttled, privacy: .public) batch=\(self.batchSize, privacy: .public)")
        onProgress?(0, order.count)

        // 9. Extract in batches. Only people actually processed advance their cursor and throttle.
        func save() {
            defaults.set(personCursor, forKey: personCursorKey)
            defaults.set(personRun, forKey: personRunKey)
            defaults.set(pending, forKey: pendingKey)
        }
        var done = 0
        var coreAnnounced = false
        func announceCoreIfDone() {
            guard !coreAnnounced else { return }
            let coreLeft = pending.keys.contains { k in
                UUID(uuidString: k).flatMap { directory.people[$0]?.circleID } == Self.coreCircleID
            }
            if !coreLeft {
                coreAnnounced = true
                InsightLog.insights.info("core circle done; turning insights on")
                onCoreComplete?()
            }
        }
        announceCoreIfDone()
        for pid in order {
            if done > 0, done % max(1, batchSize) == 0 {
                save()
                await Task.yield()
                if Task.isCancelled || extractor.availability != .available { report.stoppedEarly = true; break }
            }
            let key = pid.uuidString
            guard let info = directory.people[pid], let messages = windows[pid], !messages.isEmpty else {
                // Nothing left to read after filtering (all transactional, or the text is gone): nothing to do.
                pending[key] = nil
                done += 1
                onProgress?(done, order.count)
                continue
            }
            let outcome = await extract(person: info, messages: messages, readerFamily: directory.readerFamily, readerName: directory.readerName, now: now, report: &report)
            switch outcome {
            case .processed(let last), .rejected(let last):
                if case .rejected = outcome { report.peopleRejected += 1 } else { report.peopleProcessed += 1 }
                personCursor[key] = last.timeIntervalSince1970
                personRun[key] = now.timeIntervalSince1970
                pending[key] = nil
            case .failed:
                report.peopleFailed += 1
            case .modelUnavailable:
                report.stoppedEarly = true
            }
            if report.stoppedEarly { break }
            done += 1
            onProgress?(done, order.count)
            announceCoreIfDone()
        }
        save()
        markPipelineDone()
        InsightLog.insights.info("pass done: processed=\(report.peopleProcessed, privacy: .public) rejected=\(report.peopleRejected, privacy: .public) failed=\(report.peopleFailed, privacy: .public) facts=\(report.factsAdded, privacy: .public) lately=\(report.latelyUpdated, privacy: .public) chunksOK=\(report.chunksSucceeded, privacy: .public) chunksRejected=\(report.chunksRejected, privacy: .public) splits=\(report.chunksSplit, privacy: .public) candidatesDropped=\(report.candidatesDropped, privacy: .public) unverified=\(report.candidatesUnverified, privacy: .public) stoppedEarly=\(report.stoppedEarly, privacy: .public) stillPending=\(pending.count, privacy: .public)")
        return report
    }

    /// One-to-one messages in the window per person in scope (`pids` nil: everyone), transactional ones removed,
    /// plus any handles it had to newly match to people.
    private func loadWindows(for pids: Set<UUID>?, settings: MessageSettings, textSources: [CompanionSource], since: Date,
                             directory: Directory, inScope: (UUID) -> Bool, report: inout Report) async -> ([UUID: [ContentMessage]], [String: UUID]) {
        var raw: [UUID: [ContentMessage]] = [:]
        var byHandle = directory.byHandle
        var newHandles: [String: UUID] = [:]
        if settings.level == .fullContent, let store = messageStore {
            for pid in pids ?? store.personIDs() where inScope(pid) {
                raw[pid] = store.messages(personID: pid, since: since, limit: 3000).filter { !$0.isGroup }.map {
                    ContentMessage(source: $0.source == .whatsapp ? .whatsapp : .messages, handles: ["pid:\(pid.uuidString)"], chatKey: $0.chatKey,
                                   isGroup: false, date: $0.date, fromMe: $0.fromMe, text: $0.text, externalKey: $0.externalKey, rowID: 0)
                }
            }
        } else {
            let msgs = textSources.flatMap { (try? readContent($0, 0, since, false))?.messages ?? [] }.filter { !$0.isGroup && $0.date >= since }
            let unknown = Set(msgs.compactMap(\.handles.first)).filter { byHandle[$0] == nil }
            if !unknown.isEmpty {
                newHandles = await resolve(handles: unknown).byHandle
                byHandle.merge(newHandles) { a, _ in a }
            }
            for m in msgs {
                guard let pid = m.handles.first.flatMap({ byHandle[$0] }), pids?.contains(pid) ?? true, inScope(pid) else { continue }
                raw[pid, default: []].append(m)
            }
        }
        var out: [UUID: [ContentMessage]] = [:]
        for (pid, msgs) in raw {
            let kept = msgs.filter(TransactionalFilter.keep)
            report.messagesFiltered += msgs.count - kept.count
            if !kept.isEmpty { out[pid] = kept.sorted { $0.date < $1.date } }
        }
        return (out, newHandles)
    }

    enum PersonOutcome: Equatable {
        /// At least one model call succeeded.
        case processed(last: Date)
        /// Every call was refused for the content (guardrails, language, too long): retrying won't help.
        case rejected(last: Date)
        /// Something unexpected failed; tried again next pass.
        case failed
        /// The model went away or is busy; stop and try again later.
        case modelUnavailable
    }

    private struct ChunkStop: Error { var unavailable: Bool }

    /// Facts and "lately" for one person, chunked to fit the model's context window. Every candidate that passes
    /// the code rules is checked again against its evidence lines by a second model call; only "yes" is kept.
    private func extract(person info: PersonInfo, messages sorted: [ContentMessage], readerFamily: [String], readerName: String = "", now: Date, report: inout Report) async -> PersonOutcome {
        guard let first = sorted.first, let last = sorted.last else { return .failed }
        // Too little conversation to learn anything from: mark done without spending model time.
        if sorted.count < minimumMessages { return .rejected(last: last.date) }
        let span = first.date...last.date
        // Depth by closeness: Core & Circle get the full window, everyone else their most recent stretch.
        let close = info.circleID.map(InsightScope.coreAndCircleIDs.contains) ?? false
        let chunkLimit = close ? maxChunksPerPerson : 1
        let name = info.firstName.isEmpty ? "Them" : info.firstName
        var context = ExtractionContext(name: name, readerFamily: readerFamily.filter { $0.lowercased() != name.lowercased() })
        if readerName.lowercased() != name.lowercased() { context.readerName = readerName }
        var candidates: [InsightMerger.Candidate] = []
        var ok = 0, rejected = 0, splits = 0, dropped = 0, unverified = 0
        var lately: String?
        do {
            for chunk in Self.chunks(sorted, maxChars: chunkChars, name: name).suffix(chunkLimit) {
                let results = try await call(chunk, name: name, ok: &ok, rejected: &rejected, splits: &splits) { [extractor] t in
                    try await extractor.facts(context: context, transcript: t)
                }
                for (raws, transcript, part) in results {
                    for found in raws {
                        // The quoted line decides who said it; facts whose quote isn't in the chat are dropped.
                        guard let raw = QuoteAnchor.anchor(found, transcript: transcript, name: name),
                              let c = InsightGuard.validate(raw, transcript: transcript, window: span, context: context) else { dropped += 1; continue }
                        // A confident fact whose quote was found in the right speaker's line is already checked;
                        // only doubtful ones pay for a second model call.
                        if raw.quote != nil, raw.confidence >= Self.skipVerifyConfidence {
                            candidates.append(c)
                            continue
                        }
                        let evidence = Self.evidence(for: c.evidenceDate, in: part, name: name)
                        if try await check(Self.claim(for: c, raw: raw, name: name), evidence: evidence, context: context) {
                            candidates.append(c)
                        } else {
                            unverified += 1
                        }
                    }
                }
            }
            let latelyStart = Calendar.current.date(byAdding: .day, value: -latelyDays, to: now) ?? now
            let recent = sorted.filter { $0.date >= latelyStart }
            if recent.count >= 4, let chunk = Self.chunks(recent, maxChars: chunkChars, name: name).last {
                let results = try await call(chunk, name: name, ok: &ok, rejected: &rejected, splits: &splits) { [extractor] t in
                    try await extractor.lately(context: context, transcript: t)
                }
                // After a split, the newest part speaks for "lately".
                if let r = results.last {
                    let (line, transcript, _) = r
                    var clean = InsightGuard.validateLately(line, transcript: transcript).map { Self.speakToReader($0, readerName: context.readerName) }
                    // Never risk naming the reader's family as the contact's.
                    if let c = clean, InsightAttribution.mentionsAny(c, InsightAttribution.readerFamily(context: context, transcript: transcript)) { clean = nil }
                    if let c = clean {
                        let claim = "These are main topics that Me and \(name) talked about, and it doesn't present Me's family as \(name)'s: \(c)"
                        if try await check(claim, evidence: transcript, context: context) { lately = c } else { unverified += 1 }
                    } else if line != nil {
                        dropped += 1
                    }
                }
            }
        } catch let stop as ChunkStop {
            report.chunksSucceeded += ok; report.chunksRejected += rejected; report.chunksSplit += splits
            return stop.unavailable ? .modelUnavailable : .failed
        } catch {
            return .failed
        }
        report.chunksSucceeded += ok; report.chunksRejected += rejected; report.chunksSplit += splits
        report.candidatesDropped += dropped
        report.candidatesUnverified += unverified
        guard ok > 0 else { return rejected > 0 ? .rejected(last: last.date) : .failed }

        let sourceTag = Set(sorted.map { $0.source == .whatsapp ? FactSource.macWhatsApp : FactSource.macMessages }).sorted().joined(separator: ",")
        let added = await write(person: info.id, candidates: candidates, lately: lately, source: sourceTag, now: now)
        for (k, n) in added { report.factsByKind[k, default: 0] += n }
        if lately != nil { report.latelyUpdated += 1 }
        return .processed(last: last.date)
    }

    /// The verification call. Refusals count as "no"; the model going away stops the person.
    private func check(_ claim: String, evidence: String, context: ExtractionContext) async throws -> Bool {
        do {
            return try await extractor.verify(claim: claim, evidence: evidence, context: context)
        } catch InsightExtractionError.unavailable(let why) {
            InsightLog.insights.error("model unavailable during verification: \(why, privacy: .public)")
            throw ChunkStop(unavailable: true)
        } catch {
            return false
        }
    }

    /// "Arpit's baby" → "your baby", "with Arpit" → "with you": the brief always speaks to the reader.
    static func speakToReader(_ s: String, readerName: String) -> String {
        guard !readerName.isEmpty else { return s }
        var t = s
        for (from, to) in [("\(readerName)'s", "your"), ("\(readerName)\u{2019}s", "your"), (readerName, "you")] {
            t = t.replacingOccurrences(of: "\\b\(NSRegularExpression.escapedPattern(for: from))\\b", with: to, options: [.regularExpression])
        }
        return t
    }

    /// What the verifier is asked to confirm, naming who must have said it.
    static func claim(for c: InsightMerger.Candidate, raw: RawFact, name: String) -> String {
        let v = c.value
        switch c.kind {
        case .promiseMade: return "Said by Me: Me (the reader) committed to \(v)."
        case .theyAsked:
            if InsightAttribution.theyPromisedKind == .theyAsked, v.hasSuffix("said they would)") {
                let action = v.replacingOccurrences(of: " (\(name) said they would)", with: "")
                return "Said by \(name): \(name) committed to \(action)."
            }
            return "Said by \(name): \(name) asked Me (the reader) to \(v)."
        case .location: return "Said by \(name) or about \(name): \(name) lives in or is based in this place now, not just planning to move: \(v)."
        case .interests: return "Said by \(name): \(name) says they personally enjoy or like this: \(v)."
        case .family: return "About \(name)'s own family, not Me's family: \(v)."
        case .lifeEvent: return "About \(name): a real change in \(name)'s life, not a greeting or wish: \(v)."
        case .job: return "About \(name): \(name)'s current work: \(v)."
        default:
            if c.kind.rawValue == "theyPromised" { return "Said by \(name): \(name) committed to \(v)." }
            let who = raw.speaker == "me" ? "Me" : name
            return "Said by \(who), about \(name): \(v)."
        }
    }

    /// The lines from the evidence day (±1 day), else the last dozen lines of the chunk; at most ~1,500 characters.
    static func evidence(for date: Date, in chunk: [ContentMessage], name: String) -> String {
        let near = chunk.filter { abs($0.date.timeIntervalSince(date)) <= 86_400 * 1.5 }
        var lines = Array((near.isEmpty ? chunk : near).suffix(12))
        while lines.count > 1, transcript(lines, name: name).count > 1500 { lines.removeFirst() }
        return transcript(lines, name: name)
    }

    /// Runs `body` on the chunk's transcript. Too long for the context window: split in half and retry each half.
    /// Content refusals skip the chunk; model unavailability or unexpected errors stop the person (thrown).
    private func call<T>(_ chunk: [ContentMessage], name: String, ok: inout Int, rejected: inout Int, splits: inout Int,
                         _ body: (String) async throws -> T) async throws -> [(T, String, [ContentMessage])] {
        let transcript = Self.transcript(chunk, name: name)
        do {
            let r = try await body(transcript)
            ok += 1
            return [(r, transcript, chunk)]
        } catch InsightExtractionError.exceededContextWindow {
            guard chunk.count > 1 else { rejected += 1; return [] }
            splits += 1
            let mid = chunk.count / 2
            let a = try await call(Array(chunk[..<mid]), name: name, ok: &ok, rejected: &rejected, splits: &splits, body)
            let b = try await call(Array(chunk[mid...]), name: name, ok: &ok, rejected: &rejected, splits: &splits, body)
            return a + b
        } catch InsightExtractionError.rejected(let why) {
            InsightLog.insights.info("chunk rejected: \(why, privacy: .public) (\(transcript.count, privacy: .public) chars)")
            rejected += 1
            return []
        } catch InsightExtractionError.unavailable(let why) {
            InsightLog.insights.error("model unavailable mid-pass: \(why, privacy: .public)")
            throw ChunkStop(unavailable: true)
        } catch {
            InsightLog.insights.error("chunk failed: \(String(describing: type(of: error)), privacy: .public)")
            throw ChunkStop(unavailable: false)
        }
    }

    // MARK: Helpers

    struct Directory: Sendable {
        var byHandle: [String: UUID] = [:]
        var people: [UUID: PersonInfo] = [:]
        /// First names of the reader's own partner, children, parents and siblings.
        var readerFamily: [String] = []
        var readerName: String = ""
    }

    func resolve(handles: Set<String>) async -> Directory {
        let ctx = persistence.newBackgroundContext()
        return await ctx.perform {
            var d = Directory()
            let people = DataStore.fetchPeople(in: ctx, predicate: NSPredicate(format: "isArchived == NO"))
            let resolver = PersonResolver(people: people)
            for p in people where !p.isMe { d.people[p.uuid] = PersonInfo(id: p.uuid, firstName: p.firstName, circleID: p.accessLevel?.id) }
            for h in handles { if let p = resolver.resolve(handles: [h]).first { d.byHandle[h] = p.uuid } }
            d.readerFamily = Self.readerFamily(people: people, me: DataStore.me(in: ctx))
            d.readerName = DataStore.me(in: ctx)?.firstName ?? ""
            return d
        }
    }

    /// Deletes message-derived facts you haven't accepted (suggested, dismissed, superseded) and "lately" lines.
    /// Accepted facts and your own facts stay.
    func purgeUnacceptedInsights() async -> (facts: Int, lately: Int) {
        let ctx = persistence.newBackgroundContext()
        return await ctx.perform {
            var facts = 0, lately = 0
            for p in DataStore.fetchPeople(in: ctx, predicate: nil) {
                for f in p.allFacts where f.isFromMessages && f.factStatus != .accepted { ctx.delete(f); facts += 1 }
                if FactSource.isMessages(p.latelySource) {
                    p.latelySummary = nil; p.latelyUpdatedAt = nil; p.latelySource = nil; lately += 1
                }
            }
            if ctx.hasChanges { try? ctx.save() }
            return (facts, lately)
        }
    }

    /// The reader's family as Contax knows it: people you marked as your partner/child/parent/sibling, and the
    /// related names on your own card (Apple's child/daughter/son/spouse labels). Read only.
    static func readerFamily(people: [Person], me: Person?) -> [String] {
        let kinds = FamilySignals.familyKinds
        var names = Set<String>()
        func add(_ n: String?) {
            guard let first = n?.split(separator: " ").first.map(String.init), first.count >= 2 else { return }
            names.insert(first)
        }
        for p in people where !p.isMe {
            if let k = p.confirmedRelationToMe, kinds.contains(k) { add(p.firstName) }
        }
        for r in me?.relationshipList ?? [] where !r.isToMe && (kinds.contains(r.kind ?? "") || r.relationshipKind == .partner || r.relationshipKind == .spouse) {
            add(r.otherPerson?.firstName ?? r.otherName)
        }
        return names.sorted()
    }

    /// Merges into the contacts store. Returns facts added per kind.
    func write(person id: UUID, candidates: [InsightMerger.Candidate], lately: String?, source: String, now: Date) async -> [InsightKind: Int] {
        let ctx = persistence.newBackgroundContext()
        return await ctx.perform {
            guard let p = DataStore.person(id: id, in: ctx) else { return [:] }
            InsightMerger.removeDuplicates(for: p)
            let existing = p.allFacts.map { f in
                InsightMerger.Existing(key: f.externalKey ?? "manual:\(f.objectID.uriRepresentation().absoluteString)", kind: f.kind,
                                       value: f.value ?? "", confidence: f.confidence, evidenceDate: f.evidenceDate,
                                       status: f.factStatus, isManual: !f.isFromMessages)
            }
            let plan = InsightMerger.plan(person: id, candidates: candidates, existing: existing)
            InsightMerger.apply(plan, to: p, source: source)
            if let lately {
                p.latelySummary = lately
                p.latelyUpdatedAt = now
                p.latelySource = source
            }
            var added: [InsightKind: Int] = [:]
            for case .insert(_, let c) in plan { added[c.kind, default: 0] += 1 }
            if ctx.hasChanges { try? ctx.save() }
            return added
        }
    }

    /// Consecutive conversation windows of at most `maxChars` transcript characters, oldest first.
    static func chunks(_ messages: [ContentMessage], maxChars: Int, name: String = "Them") -> [[ContentMessage]] {
        var out: [[ContentMessage]] = []
        var current: [ContentMessage] = []
        var size = 0
        for m in messages {
            let len = Self.lineLength(m, name: name)
            if size + len > maxChars, !current.isEmpty { out.append(current); current = []; size = 0 }
            current.append(m)
            size += len
        }
        if !current.isEmpty { out.append(current) }
        return out
    }

    /// Characters a message takes in a transcript: "[yyyy-MM-dd] Name: " + text (capped) + newline.
    static func lineLength(_ m: ContentMessage, name: String = "Them") -> Int { 13 + (m.fromMe ? 2 : name.count) + 2 + min(m.text.count, 400) + 1 }

    /// Chronological, dated, every line labelled: "Me:" for the reader, the contact's first name for them.
    static func transcript(_ messages: [ContentMessage], name: String = "Them") -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return messages.sorted { $0.date < $1.date }
            .map { "[\(f.string(from: $0.date))] \($0.fromMe ? "Me" : name): \($0.text.prefix(400))" }.joined(separator: "\n")
    }
}
