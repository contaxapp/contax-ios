import CoreData
import CryptoKit
import XCTest
@testable import ContaxCompanion

/// Records what it was asked and answers with canned facts. The real model is never called in tests.
final class FakeExtractor: InsightExtractor, @unchecked Sendable {
    var availability: InsightAvailability = .available
    var factsToReturn: [RawFact] = []
    var latelyToReturn: String?
    /// Thrown for a transcript instead of answering (context overflow, guardrails, model gone).
    var failure: ((String) -> Error?)?
    /// The verification pass: yes unless this says otherwise.
    var verdict: ((_ claim: String, _ evidence: String) -> Bool)?
    private(set) var transcripts: [String] = []
    private(set) var names: [String] = []
    private(set) var contexts: [ExtractionContext] = []
    private(set) var claims: [String] = []
    private let lock = NSLock()

    func facts(context: ExtractionContext, transcript: String) async throws -> [RawFact] {
        if let e = failure?(transcript) { throw e }
        lock.withLock { transcripts.append(transcript); names.append(context.name); contexts.append(context) }
        return factsToReturn
    }
    func lately(context: ExtractionContext, transcript: String) async throws -> String? {
        if let e = failure?(transcript) { throw e }
        return latelyToReturn
    }
    func verify(claim: String, evidence: String, context: ExtractionContext) async throws -> Bool {
        lock.withLock { claims.append(claim) }
        return verdict?(claim, evidence) ?? true
    }
    var callCount: Int { lock.withLock { transcripts.count } }
}

@MainActor
final class MessageInsightsTests: XCTestCase {
    var pc: PersistenceController!
    var ctx: NSManagedObjectContext { pc.viewContext }
    var tempDir: URL!

    override func setUp() async throws {
        pc = PersistenceController(inMemory: true)
        DataStore.seedDefaults(in: ctx)
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("msgtests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: tempDir) }

    @discardableResult
    func person(_ given: String, phone: String, circle: String? = "Core") -> Person {
        var s = PersonSnapshot()
        s.givenName = given
        s.familyName = "Test"
        s.phones = [.init(label: "mobile", value: phone)]
        let p = DataStore.createPerson(from: s, in: ctx)
        if let circle, let g = DataStore.groups(in: ctx, kind: .accessLevel).first(where: { $0.displayName == circle }) { p.addToGroups(g) }
        ctx.saveIfNeeded()
        return p
    }

    nonisolated func msg(_ text: String, from handle: String, fromMe: Bool = false, daysAgo: Double = 1, key: String? = nil, group: Bool = false) -> ContentMessage {
        ContentMessage(source: .messages, handles: [handle], senderHandle: group && !fromMe ? handle : nil, chatKey: CompanionIDs.token(handle),
                       isGroup: group, date: Date.now.addingTimeInterval(-daysAgo * 86_400), fromMe: fromMe, text: text,
                       externalKey: key ?? "imsg:" + CompanionIDs.token(text + handle), rowID: 1)
    }

    func store(sync: Bool = false, key: SymmetricKey = SymmetricKey(size: .bits256)) throws -> MessageStore {
        try MessageStore(url: tempDir.appendingPathComponent("Contax-messages-\(UUID().uuidString).sqlite"), cloudSync: sync, crypto: MessageCrypto(key: key))
    }

    func engine(_ extractor: FakeExtractor, messages: [ContentMessage], store: MessageStore? = nil,
                defaults: UserDefaults = UserDefaults(suiteName: "msgtests-\(UUID().uuidString)")!) -> MessageInsightsEngine {
        MessageInsightsEngine(persistence: pc, extractor: extractor, messageStore: store, defaults: defaults) { source, after, _, groups in
            guard source == .messages else { return ContentReadResult(messages: [], maxRowID: 0) }
            let out = messages.enumerated().filter { Int64($0.offset + 1) > after && (groups || !$0.element.isGroup) }.map { var m = $0.element; m.rowID = Int64($0.offset + 1); return m }
            return ContentReadResult(messages: out, maxRowID: Int64(messages.count))
        }
    }

    // MARK: Filters

    func testTransactionalMessagesAreFiltered() {
        for t in ["Your OTP is 482913. Do not share it with anyone.", "482913 is your verification code",
                  "Rs. 2,500 debited from A/c XX1234 on 12-Nov. Avl bal Rs 10,000", "Your order #1234 is out for delivery",
                  "Use code 5521 to log in", "Txn of INR 499 at AMAZON"] {
            XCTAssertTrue(TransactionalFilter.isTransactional(t), t)
        }
        for t in ["Started at Acme this week!", "Let's plan Goa in December", "I'll send you the deck tomorrow", "Happy birthday!! 🎉"] {
            XCTAssertFalse(TransactionalFilter.isTransactional(t), t)
        }
        XCTAssertTrue(TransactionalFilter.isServiceSender("VM-HDFCBK"))
        XCTAssertTrue(TransactionalFilter.isServiceSender("56161"))
        XCTAssertTrue(TransactionalFilter.isServiceSender("noreply@bank.com"))
        XCTAssertFalse(TransactionalFilter.isServiceSender("+15551234567"))
        XCTAssertFalse(TransactionalFilter.isServiceSender("priya@example.com"))
    }

    // MARK: PII / quotes / confidence

    func testPIIAndQuotesAndLowConfidenceAreRejected() {
        let window = Date.now.addingTimeInterval(-86_400 * 30)...Date.now
        let transcript = "[2026-11-01] Them: honestly I cannot believe they finally gave me the job at Acme"
        func ok(_ v: String, _ c: Double = 0.9, _ cat: String = "job") -> Bool {
            InsightGuard.validate(RawFact(category: cat, value: v, confidence: c, evidenceDate: "2026-11-01"), transcript: transcript, window: window) != nil
        }
        XCTAssertTrue(ok("Started a new job at Acme"))
        XCTAssertTrue(ok("Graduating in 2027", 0.8, "education"), "years are fine")
        XCTAssertFalse(ok("Call her on +91 98765 43210"), "phone")
        XCTAssertFalse(ok("Email is priya@example.com"), "email")
        XCTAssertFalse(ok("Code 482913 for login"), "OTP")
        XCTAssertFalse(ok("Lives at 221B Baker Street", 0.9, "location"), "address")
        XCTAssertFalse(ok("Card 4111 1111 1111 1111"), "card")
        XCTAssertFalse(ok("IFSC HDFC0001234 for transfer"), "bank")
        XCTAssertFalse(ok("Wifi password is sunshine"), "password")
        XCTAssertFalse(ok("they finally gave me the job at Acme"), "verbatim quote over 5 words")
        XCTAssertFalse(ok("Started a new job at Acme", 0.5), "low confidence")
        XCTAssertFalse(ok(String(repeating: "x", count: 81)), "too long")
        XCTAssertFalse(ok("Something", 0.9, "astrology"), "unknown category")
        XCTAssertNil(InsightGuard.validateLately("Lately you've talked about \"the job at Acme\".", transcript: transcript))
        XCTAssertNil(InsightGuard.validateLately("I think she is busy.", transcript: transcript))
        XCTAssertNotNil(InsightGuard.validateLately("Lately you've talked about her new job and planning a Goa trip in December.", transcript: transcript))
    }

    // MARK: Merge

    func testDedupeSupersedeAndDeterministicKeys() {
        let pid = UUID()
        let d1 = Date(timeIntervalSince1970: 1_750_000_000), d2 = d1.addingTimeInterval(86_400 * 40)
        XCTAssertEqual(InsightKeys.key(person: pid, kind: .job, value: "Works at Acme!"), InsightKeys.key(person: pid, kind: .job, value: "works at  ACME"))
        XCTAssertNotEqual(InsightKeys.key(person: pid, kind: .job, value: "Acme"), InsightKeys.key(person: UUID(), kind: .job, value: "Acme"))

        let first = InsightMerger.plan(person: pid, candidates: [.init(kind: .job, value: "Works at Acme", confidence: 0.7, evidenceDate: d1)], existing: [])
        guard case .insert(let key, _) = first.first else { return XCTFail("insert") }
        let existing = [InsightMerger.Existing(key: key, kind: .job, value: "Works at Acme", confidence: 0.7, evidenceDate: d1, status: .suggested, isManual: false)]

        // Same fact, said again later: refreshed, not added.
        let again = InsightMerger.plan(person: pid, candidates: [.init(kind: .job, value: "works at acme", confidence: 0.9, evidenceDate: d2)], existing: existing)
        XCTAssertEqual(again, [.refresh(key: key, confidence: 0.9, evidenceDate: d2)])

        // Newer job supersedes the older one.
        let moved = InsightMerger.plan(person: pid, candidates: [.init(kind: .job, value: "Joined Globex as CTO", confidence: 0.8, evidenceDate: d2)], existing: existing)
        XCTAssertEqual(moved.first, .supersede(key: key))
        XCTAssertEqual(moved.count, 2)

        // An older job than the one known is stale.
        let stale = InsightMerger.plan(person: pid, candidates: [.init(kind: .job, value: "Intern at Initech", confidence: 0.8, evidenceDate: d1.addingTimeInterval(-86_400))], existing: existing)
        XCTAssertTrue(stale.isEmpty)

        // Manual facts are never touched and block look-alikes; dismissed stays dismissed.
        let manual = [InsightMerger.Existing(key: "manual:1", kind: nil, value: "Acme", confidence: 0, evidenceDate: nil, status: .accepted, isManual: true)]
        XCTAssertTrue(InsightMerger.plan(person: pid, candidates: [.init(kind: .job, value: "Works at Acme", confidence: 0.9, evidenceDate: d2)], existing: manual).isEmpty)
        var dismissed = existing; dismissed[0].status = .dismissed
        XCTAssertTrue(InsightMerger.plan(person: pid, candidates: [.init(kind: .job, value: "Works at Acme", confidence: 0.95, evidenceDate: d2)], existing: dismissed).isEmpty)

        // Multi-valued kinds accumulate.
        let interests = InsightMerger.plan(person: pid, candidates: [.init(kind: .interests, value: "Bouldering", confidence: 0.8, evidenceDate: d1),
                                                                     .init(kind: .interests, value: "Jazz piano", confidence: 0.8, evidenceDate: d2)], existing: [])
        XCTAssertEqual(interests.count, 2)
    }

    func testApplyKeepsManualFactsAndRemovesCrossMacDuplicates() {
        let p = person("Asha", phone: "+15551230001")
        DataStore.addFact(category: .work, label: "Company", value: "Acme", to: p)
        let c = InsightMerger.Candidate(kind: .interests, value: "Bouldering", confidence: 0.9, evidenceDate: .now)
        let key = InsightKeys.key(person: p.uuid, kind: .interests, value: "Bouldering")
        // Two Macs inserted the same key before syncing.
        InsightMerger.apply([.insert(key: key, c)], to: p, source: FactSource.macMessages)
        InsightMerger.apply([.insert(key: key, c)], to: p, source: FactSource.macWhatsApp)
        XCTAssertEqual(p.messageSuggestions.count, 2)
        InsightMerger.removeDuplicates(for: p)
        ctx.saveIfNeeded()
        XCTAssertEqual(p.messageSuggestions.count, 1)
        XCTAssertEqual(p.factList.map(\.value), ["Acme"], "suggestions aren't in Things to remember until accepted")
        p.deleteMessageInsights()
        ctx.saveIfNeeded()
        XCTAssertEqual(p.allFacts.map(\.value), ["Acme"], "manual facts survive deleting insights")
    }

    // MARK: Engine (fake model)

    func testEngineExtractsForScopedPeopleFiltersOTPAndThrottles() async throws {
        let asha = person("Asha", phone: "+15551230001", circle: "Core")
        person("Nina", phone: "+15551230002", circle: "Network")
        let fake = FakeExtractor()
        fake.factsToReturn = [
            RawFact(category: "job", value: "Started a new job at Acme", confidence: 0.9, evidenceDate: nil),
            RawFact(category: "promiseMade", value: "Send her the deck", confidence: 0.85, evidenceDate: nil, speaker: "me", subject: "them"),
            RawFact(category: "location", value: "Lives at 12 MG Road", confidence: 0.9, evidenceDate: nil),
            RawFact(category: "interests", value: "Maybe likes jazz", confidence: 0.4, evidenceDate: nil),
        ]
        fake.latelyToReturn = "Lately you've talked about her new job and a Goa trip in December."
        let messages = [
            msg("Got the job at Acme!", from: "+15551230001", daysAgo: 3),
            msg("Amazing, I'll send you the deck", from: "+15551230001", fromMe: true, daysAgo: 3),
            msg("Your OTP is 482913. Do not share it", from: "+15551230001", daysAgo: 2),
            msg("Goa in December?", from: "+15551230001", daysAgo: 2),
            msg("yes!!", from: "+15551230001", fromMe: true, daysAgo: 1),
            msg("Nina news", from: "+15551230002", daysAgo: 1),
        ]
        let e = engine(fake, messages: messages)
        let settings = MessageSettings(level: .insights, scope: .coreAndCircle)
        let report = await e.run(settings: settings, sources: [.messages], contentSince: nil)
        XCTAssertEqual(report.peopleProcessed, 1, "Network isn't in Core & Circle")
        XCTAssertEqual(report.factsByKind, [.job: 1, .promiseMade: 1])
        XCTAssertEqual(report.messagesFiltered, 1)
        XCTAssertFalse(fake.transcripts.joined().contains("482913"), "OTP never reaches the model")
        XCTAssertFalse(fake.transcripts.joined().contains("Nina news"))

        ctx.refreshAllObjects()
        XCTAssertEqual(Set(asha.messageSuggestions.compactMap(\.value)), ["Started a new job at Acme", "send her the deck"])
        XCTAssertEqual(asha.latelySummary, fake.latelyToReturn)
        XCTAssertTrue(asha.allFacts.allSatisfy { $0.source == FactSource.macMessages && $0.factStatus == .suggested })

        // No new messages: nothing runs. Throttled even if there were.
        let calls = fake.callCount
        _ = await e.run(settings: settings, sources: [.messages], contentSince: nil)
        XCTAssertEqual(fake.callCount, calls)
    }

    func testNeedsAppleIntelligenceDoesNothing() async {
        person("Asha", phone: "+15551230001")
        let fake = FakeExtractor()
        fake.availability = .needsAppleIntelligence("off")
        let r = await engine(fake, messages: [msg("hello there", from: "+15551230001")]).run(settings: .init(level: .insights), sources: [.messages], contentSince: nil)
        XCTAssertEqual(r.notReadyReason, "off")
        XCTAssertEqual(fake.callCount, 0)
    }

    func testSkippedRunDoesNotAdvanceCursorOrThrottle() async {
        let asha = person("Asha", phone: "+15551230001")
        let fake = FakeExtractor()
        fake.availability = .needsAppleIntelligence("off")
        fake.factsToReturn = [RawFact(category: "job", value: "Started a new job at Acme", confidence: 0.9, evidenceDate: nil)]
        let defaults = UserDefaults(suiteName: "skip-\(UUID().uuidString)")!
        let e = engine(fake, messages: [msg("Got the job at Acme!", from: "+15551230001", daysAgo: 2)], defaults: defaults)
        let settings = MessageSettings(level: .insights, scope: .everyone)

        // Model off: the new message is read (content cursor moves) but the person stays pending.
        let skipped = await e.run(settings: settings, sources: [.messages], contentSince: nil)
        XCTAssertEqual(skipped.notReadyReason, "off")
        XCTAssertNil(defaults.dictionary(forKey: "companion.insightCursors"), "no person cursor recorded")
        XCTAssertNil(defaults.dictionary(forKey: "companion.insightRuns"), "no throttle recorded")
        XCTAssertEqual(defaults.dictionary(forKey: "companion.insightPending")?.count, 1)

        // Model on, nothing new to read: the pending person is still processed, without waiting an hour.
        fake.availability = .available
        let r = await e.run(settings: settings, sources: [.messages], contentSince: nil)
        XCTAssertEqual(r.peopleProcessed, 1)
        XCTAssertEqual(r.factsByKind, [.job: 1])
        ctx.refreshAllObjects()
        XCTAssertEqual(asha.messageSuggestions.count, 1)
        XCTAssertEqual(defaults.dictionary(forKey: "companion.insightPending")?.count ?? 0, 0)
    }

    func testFailedRunDoesNotAdvanceAndRetries() async {
        person("Asha", phone: "+15551230001")
        let fake = FakeExtractor()
        fake.factsToReturn = [RawFact(category: "job", value: "Started a new job at Acme", confidence: 0.9, evidenceDate: nil)]
        fake.failure = { _ in InsightExtractionError.unavailable("rateLimited") }
        let defaults = UserDefaults(suiteName: "fail-\(UUID().uuidString)")!
        let e = engine(fake, messages: [msg("Got the job at Acme!", from: "+15551230001")], defaults: defaults)
        let settings = MessageSettings(level: .insights, scope: .everyone)
        let failed = await e.run(settings: settings, sources: [.messages], contentSince: nil)
        XCTAssertEqual(failed.peopleProcessed, 0)
        XCTAssertTrue(failed.stoppedEarly)
        XCTAssertTrue((defaults.dictionary(forKey: "companion.insightRuns") ?? [:]).isEmpty, "a failed run isn't throttled")
        XCTAssertTrue((defaults.dictionary(forKey: "companion.insightCursors") ?? [:]).isEmpty, "nor its cursor advanced")

        fake.failure = nil
        let retried = await e.run(settings: settings, sources: [.messages], contentSince: nil)
        XCTAssertEqual(retried.peopleProcessed, 1)
        XCTAssertEqual(retried.factsAdded, 1)
    }

    /// Messages that were read before the model was usable (old behaviour) are picked up by the backfill,
    /// closest circle first, then by message volume.
    func testBackfillProcessesEveryoneInWindowClosestFirst() async {
        person("Nina", phone: "+15551230002", circle: "Network")
        person("Omar", phone: "+15551230003", circle: "Network")
        person("Asha", phone: "+15551230001", circle: "Core")
        let fake = FakeExtractor()
        let defaults = UserDefaults(suiteName: "backfill-\(UUID().uuidString)")!
        let messages = [msg("hi", from: "+15551230002"), msg("hello", from: "+15551230003"), msg("hey there", from: "+15551230003"),
                        msg("yo", from: "+15551230001"), msg("old news", from: "+15551230001", daysAgo: 200)]
        // The content cursor is already past every row.
        defaults.set(messages.count, forKey: "companion.contentCursor.messages")
        let e = engine(fake, messages: messages, defaults: defaults)
        e.batchSize = 2
        var progress: [Int] = []
        let lock = NSLock()
        e.onProgress = { done, _ in lock.withLock { progress.append(done) } }
        let r = await e.run(settings: MessageSettings(level: .insights, scope: .everyone), sources: [.messages], contentSince: nil)
        XCTAssertTrue(r.backfilled)
        XCTAssertEqual(r.peopleDue, 3)
        XCTAssertEqual(r.peopleProcessed, 3)
        XCTAssertEqual(fake.names, ["Asha", "Omar", "Nina"])
        XCTAssertFalse(fake.transcripts.joined().contains("old news"), "only the insight window")
        XCTAssertEqual(lock.withLock { progress }, [0, 1, 2, 3])

        // Done once per settings; a scope change backfills again.
        let again = await e.run(settings: MessageSettings(level: .insights, scope: .everyone), sources: [.messages], contentSince: nil)
        XCTAssertFalse(again.backfilled)
        XCTAssertEqual(again.peopleDue, 0)
    }

    // MARK: Chunking

    func testChunksFitTheLimitAndKeepOrder() {
        let texts = (0..<60).map { i in String(repeating: "w\(i) ", count: 20 + i * 7) }
        let messages = texts.enumerated().map { i, t in msg(t, from: "+15551230001", fromMe: i % 2 == 0, daysAgo: Double(60 - i), key: "k\(i)") }
        let chunks = MessageInsightsEngine.chunks(messages, maxChars: 3000)
        XCTAssertGreaterThan(chunks.count, 1)
        XCTAssertEqual(chunks.flatMap { $0 }.map(\.externalKey), messages.map(\.externalKey), "nothing dropped or reordered")
        for c in chunks { XCTAssertLessThanOrEqual(MessageInsightsEngine.transcript(c).count, 3000) }
    }

    func testContextOverflowSplitsAndGuardrailSkipsChunk() async {
        person("Asha", phone: "+15551230001")
        let fake = FakeExtractor()
        fake.factsToReturn = [RawFact(category: "interests", value: "Into bouldering on weekends", confidence: 0.9, evidenceDate: nil)]
        // The "model" only fits ~1,000 characters and refuses anything mentioning "blocked".
        fake.failure = { t in
            if t.contains("blocked") { return InsightExtractionError.rejected("guardrail") }
            return t.count > 1000 ? InsightExtractionError.exceededContextWindow : nil
        }
        let messages = (0..<20).map { i in
            msg((i == 19 ? "blocked " : "") + String(repeating: "climbing chat \(i) ", count: 8), from: "+15551230001", daysAgo: Double(40 - i), key: "c\(i)")
        }
        let e = engine(fake, messages: messages)
        e.chunkChars = 3000
        let r = await e.run(settings: MessageSettings(level: .insights, scope: .everyone), sources: [.messages], contentSince: nil)
        XCTAssertGreaterThan(r.chunksSplit, 0)
        XCTAssertGreaterThan(r.chunksRejected, 0)
        XCTAssertGreaterThan(r.chunksSucceeded, 0)
        XCTAssertTrue(fake.transcripts.allSatisfy { $0.count <= 1000 })
        XCTAssertEqual(r.peopleProcessed, 1)
        XCTAssertEqual(r.factsByKind, [.interests: 1])
    }

    func testAllChunksRejectedAdvancesWithoutRetryLoop() async {
        person("Asha", phone: "+15551230001")
        let fake = FakeExtractor()
        fake.failure = { _ in InsightExtractionError.rejected("guardrail") }
        let defaults = UserDefaults(suiteName: "rej-\(UUID().uuidString)")!
        let e = engine(fake, messages: [msg("something", from: "+15551230001")], defaults: defaults)
        let settings = MessageSettings(level: .insights, scope: .everyone)
        let r = await e.run(settings: settings, sources: [.messages], contentSince: nil)
        XCTAssertEqual(r.peopleRejected, 1)
        XCTAssertEqual(defaults.dictionary(forKey: "companion.insightCursors")?.count, 1)
    }

    // MARK: Attribution (Neel's chat)

    /// The reader's wife Princy (a contact marked "wife") and child Mishika (only a related name on the reader's own
    /// card, not a contact) come up in a chat with Neel. Neither may become Neel's family, and Neel's promise isn't the reader's.
    func testReaderFamilyAndSpeakerAttributionInNeelsChat() async throws {
        let me = person("Arpit", phone: "+15551239999", circle: nil)
        me.isMe = true
        let mishika = Relationship(context: ctx)
        mishika.kind = "child"; mishika.otherName = "Mishika"; mishika.person = me
        let princy = person("Princy", phone: "+15551230007", circle: "Core")
        let wife = Relationship(context: ctx)
        wife.kind = "spouse"; wife.note = Relationship.toMeMarker + ":wife"; wife.person = princy
        let neel = person("Neel", phone: "+15551230005", circle: "Circle")
        ctx.saveIfNeeded()

        let fake = FakeExtractor()
        fake.factsToReturn = [
            RawFact(category: "family", value: "Princy is doing well", confidence: 0.9, evidenceDate: nil, speaker: "them", subject: "them"),
            RawFact(category: "family", value: "Has a daughter named Mishika", confidence: 0.9, evidenceDate: nil, speaker: "me", subject: "them"),
            RawFact(category: "promiseMade", value: "Arrange a Kendamil box for you", confidence: 0.9, evidenceDate: nil, speaker: "them", subject: "them"),
            RawFact(category: "interests", value: "Enjoys Kendamil formula", confidence: 0.9, evidenceDate: nil, speaker: "me", subject: "them"),
            RawFact(category: "location", value: "Planning to move to India", confidence: 0.9, evidenceDate: nil, speaker: "them", subject: "them"),
            RawFact(category: "lifeEvent", value: "Happy Birthday", confidence: 0.9, evidenceDate: nil, speaker: "them", subject: "them"),
            RawFact(category: "lifeEvent", value: "Happy birthday wishes from friends", confidence: 0.9, evidenceDate: nil, speaker: "them", subject: "them"),
            RawFact(category: "promiseMade", value: "You promised to send the photos tonight", confidence: 0.9, evidenceDate: nil, speaker: "me", subject: "me"),
            RawFact(category: "promiseMade", value: "send x reply opportunities", confidence: 0.9, evidenceDate: nil, speaker: "me", subject: "me"),
            RawFact(category: "job", value: "Works at Globex as a designer", confidence: 0.9, evidenceDate: nil, speaker: "them", subject: "them"),
        ]
        fake.latelyToReturn = "Lately you've talked about the health of Neel's children, Princy and Mishika."
        let messages = [
            msg("How are Princy and Mishika?", from: "+15551230005", daysAgo: 6),
            msg("Princy is doing well, my daughter Mishika started school", from: "+15551230005", fromMe: true, daysAgo: 6),
            msg("I'll get you a Kendamil box when I'm back", from: "+15551230005", daysAgo: 5),
            msg("Happy birthday!!", from: "+15551230005", daysAgo: 4),
            msg("Thinking of moving to India next year", from: "+15551230005", daysAgo: 3),
            msg("I'll send the photos tonight", from: "+15551230005", fromMe: true, daysAgo: 2),
        ]
        let r = await engine(fake, messages: messages).run(settings: MessageSettings(level: .insights, scope: .everyone), sources: [.messages], contentSince: nil)

        XCTAssertEqual(fake.contexts.first?.readerFamily, ["Mishika", "Princy"], "reader's family reaches the model")
        XCTAssertTrue(fake.transcripts.first?.contains("] Me: Princy is doing well") ?? false, "reader's lines are labelled Me")
        XCTAssertTrue(fake.transcripts.first?.contains("] Neel: I'll get you a Kendamil box") ?? false, "contact's lines carry their name")

        ctx.refreshAllObjects()
        let facts = neel.messageSuggestions
        let byKind = Dictionary(grouping: facts, by: { $0.kind?.rawValue ?? "?" }).mapValues { $0.compactMap(\.value) }
        XCTAssertNil(byKind["family"], "neither Princy nor Mishika is Neel's family")
        XCTAssertEqual(byKind["promiseMade"], ["send the photos tonight"], "only the reader's own commitment, as a bare action")
        let theirs = InsightAttribution.theyPromisedKind.rawValue
        XCTAssertEqual(byKind[theirs]?.count, 1, "Neel's offer is his commitment")
        XCTAssertTrue(byKind[theirs]?.first?.hasPrefix("arrange a Kendamil box") ?? false)
        XCTAssertNil(byKind["interests"], "the reader talking about a product isn't Neel's interest")
        XCTAssertNil(byKind["location"], "a plan isn't where he lives")
        XCTAssertEqual(byKind["lifeEvent"], ["Planning to move to India"], "the plan is kept as a life event")
        XCTAssertEqual(byKind["job"], ["Works at Globex as a designer"])
        XCTAssertFalse(facts.contains { ($0.value ?? "").lowercased().contains("birthday") }, "greetings aren't life events")
        XCTAssertNil(neel.latelySummary, "a lately line naming the reader's family is dropped")
        XCTAssertGreaterThan(r.candidatesDropped, 0)
    }

    func testVerificationPassKeepsOnlyConfirmedFacts() async {
        let asha = person("Asha", phone: "+15551230001")
        let fake = FakeExtractor()
        fake.factsToReturn = [
            RawFact(category: "job", value: "Started a new job at Acme", confidence: 0.9, evidenceDate: nil, speaker: "them", subject: "them"),
            RawFact(category: "interests", value: "Into bouldering on weekends", confidence: 0.9, evidenceDate: nil, speaker: "them", subject: "them"),
        ]
        fake.verdict = { claim, evidence in
            XCTAssertTrue(evidence.contains("] Asha: "), "evidence lines are labelled")
            return !claim.contains("bouldering")
        }
        let r = await engine(fake, messages: [msg("Got the job at Acme!", from: "+15551230001")])
            .run(settings: MessageSettings(level: .insights, scope: .everyone), sources: [.messages], contentSince: nil)
        XCTAssertEqual(r.candidatesUnverified, 1)
        XCTAssertTrue(fake.claims.contains { $0.hasPrefix("About Asha") })
        ctx.refreshAllObjects()
        XCTAssertEqual(asha.messageSuggestions.compactMap(\.value), ["Started a new job at Acme"])
    }

    func testPhrasingAndGreetingRules() {
        XCTAssertEqual(InsightAttribution.bareAction("You promised to buy Rasgulla for Sunit and Mitali's house", name: "Sunit"),
                       "buy Rasgulla for Sunit and Mitali's house")
        XCTAssertEqual(InsightAttribution.bareAction("Satyam will submit the app for review", name: "Satyam"), "submit the app for review")
        XCTAssertEqual(InsightAttribution.bareAction("They asked you to share the deck", name: "Neel"), "share the deck")
        XCTAssertFalse(InsightAttribution.isClearAction("send x reply opportunities"))
        XCTAssertFalse(InsightAttribution.isClearAction("call"))
        XCTAssertTrue(InsightAttribution.isClearAction("submit the app for review"))
        let ctx = ExtractionContext(name: "Satyam")
        let theirs = InsightAttribution.resolve(RawFact(category: "promiseMade", value: "Satyam will submit the app for review", confidence: 0.9, speaker: "them"),
                                                value: "Satyam will submit the app for review", context: ctx, transcript: "")
        XCTAssertEqual(theirs?.kind, InsightAttribution.theyPromisedKind)
        XCTAssertNotEqual(theirs?.kind, .promiseMade)
        for g in ["Happy Birthday", "Congrats on the news", "Good morning everyone"] {
            XCTAssertNil(InsightAttribution.resolve(RawFact(category: "lifeEvent", value: g, confidence: 0.9), value: g, context: ctx, transcript: ""), g)
        }
        XCTAssertNotNil(InsightAttribution.resolve(RawFact(category: "lifeEvent", value: "Had a baby girl in October", confidence: 0.9),
                                                   value: "Had a baby girl in October", context: ctx, transcript: ""))
    }

    func testLifeEventsMustBeTheContactsOwnAndPromisesNeedOwnerAndFutureAction() {
        let ctx = ExtractionContext(name: "Chanchal", readerFamily: ["Princy", "Mishika"])
        func r(_ cat: String, _ v: String, speaker: String? = "them", subject: String? = "them") -> InsightAttribution.Resolved? {
            InsightAttribution.resolve(RawFact(category: cat, value: v, confidence: 0.9, speaker: speaker, subject: subject), value: v, context: ctx, transcript: "")
        }
        // The reader's baby; her being excited isn't her life event.
        XCTAssertNil(r("lifeEvent", "Is excited about the baby"))
        XCTAssertNil(r("lifeEvent", "Missing Atharv's birthday"))
        XCTAssertNil(r("lifeEvent", "Celebrating Riya's wedding next week"), "someone else's event")
        XCTAssertNil(r("lifeEvent", "Had a baby girl", subject: "me"), "about the reader")
        XCTAssertNotNil(r("lifeEvent", "Had a baby girl in October"))
        XCTAssertNotNil(r("lifeEvent", "Started a new job at Acme"))
        // Status lines and missing owners aren't promises.
        XCTAssertNil(r("promiseMade", "Hotel is booked for Friday", speaker: "me"))
        XCTAssertNil(r("promiseMade", "booked the hotel for Friday", speaker: "me"), "past tense")
        XCTAssertNil(r("promiseMade", "send the slides tomorrow", speaker: nil), "no owner")
        XCTAssertEqual(r("promiseMade", "I will send the slides tomorrow", speaker: "me"), .init(kind: .promiseMade, value: "send the slides tomorrow"))
        XCTAssertEqual(r("theyPromised", "Chanchal will share the venue details", speaker: "them")?.kind, InsightAttribution.theyPromisedKind)
        XCTAssertNil(r("theyAsked", "share the venue details", speaker: "me"), "the reader asking isn't they asked")
        XCTAssertNil(r("family", "Daughter Mishika started school"), "reader's family")
        XCTAssertNil(r("moneyOwed", "transferred 5L to Satyam", speaker: "me"), "a past transfer isn't a debt")
        XCTAssertEqual(r("moneyOwed", "Rahul owes you for dinner", speaker: "me")?.kind, .moneyOwed)
    }

    func testStrictJSONParsing() {
        let good = #"{"facts":[{"category":"job","speaker":"them","subject":"them","value":"Works at Acme as CTO","quote":"I'm CTO at Acme now","confidence":0.9,"evidence_date":"2026-11-01"}]}"#
        XCTAssertEqual(LocalJSON.facts(good)?.first, RawFact(category: "job", value: "Works at Acme as CTO", confidence: 0.9, evidenceDate: "2026-11-01", speaker: "them", subject: "them", quote: "I'm CTO at Acme now"))
        XCTAssertEqual(LocalJSON.facts("```json\n" + good + "\n```")?.count, 1, "fenced JSON is fine")
        XCTAssertEqual(LocalJSON.facts(#"{"facts":[]}"#)?.count, 0)
        XCTAssertNil(LocalJSON.facts("Sure! Here are the facts: " + good), "prose before JSON is rejected")
        XCTAssertEqual(LocalJSON.facts(good + "\n(Skipped: small talk)")?.count, 1, "a note after the JSON is ignored")
        XCTAssertEqual(LocalJSON.facts(#"{"facts":[{"category":"job","value":"x","confidence":0.9}]}"#)?.count, 0, "missing speaker/subject: item skipped")
        XCTAssertEqual(LocalJSON.facts(#"{"facts":[{"category":"job","speaker":"bob","subject":"them","value":"x","confidence":0.9}]}"#)?.count, 0, "bad speaker: item skipped")
        XCTAssertNil(LocalJSON.facts(#"{"facts": [ {"category": "job""#), "truncated")
        XCTAssertEqual(LocalJSON.verdict(#"{"answer":"yes"}"#), true)
        XCTAssertEqual(LocalJSON.verdict(#"{"answer":"no"}"#), false)
        XCTAssertNil(LocalJSON.verdict("yes"))
        XCTAssertEqual(LocalJSON.lately(#"{"summary":"none"}"#), .some(nil))
        XCTAssertEqual(LocalJSON.lately(#"{"summary":"Lately you've talked about her new job."}"#), .some("Lately you've talked about her new job."))
        XCTAssertNil(LocalJSON.lately("Lately you've talked about work"))
    }

    func testMetadataLevelReadsNothing() async {
        person("Asha", phone: "+15551230001")
        var read = false
        let e = MessageInsightsEngine(persistence: pc, extractor: FakeExtractor(), defaults: UserDefaults(suiteName: UUID().uuidString)!) { _, _, _, _ in
            read = true
            return ContentReadResult(messages: [], maxRowID: 0)
        }
        _ = await e.run(settings: .init(level: .metadata), sources: [.messages, .whatsapp], contentSince: nil)
        XCTAssertFalse(read)
    }

    // MARK: Encrypted message store

    func testEncryptionRoundTripAndCiphertextOnDisk() throws {
        let key = SymmetricKey(size: .bits256)
        let crypto = MessageCrypto(key: key)
        let sealed = try crypto.seal("Meet at the café 🎉")
        XCTAssertEqual(try crypto.open(sealed), "Meet at the café 🎉")
        XCTAssertThrowsError(try MessageCrypto(key: SymmetricKey(size: .bits256)).open(sealed), "wrong key")
        XCTAssertNotEqual(try crypto.seal("same"), try crypto.seal("same"), "fresh nonce per message")

        let s = try store(key: key)
        let m = StoredMessage(externalKey: "imsg:1", personID: UUID(), chatKey: "c", date: .now, fromMe: false, senderHash: "h",
                              text: "PLAINTEXT-CANARY planning Goa", source: .imessage, isGroup: false)
        try s.upsert([m])
        XCTAssertEqual(s.allMessages().map(\.text), [m.text])
        try? s.container.viewContext.save()
        let bytes = try ["", "-wal"].compactMap { try? Data(contentsOf: URL(fileURLWithPath: s.url.path + $0)) }.reduce(Data(), +)
        XCTAssertFalse(bytes.isEmpty)
        XCTAssertNil(bytes.range(of: Data("PLAINTEXT-CANARY".utf8)), "only ciphertext on disk")
    }

    func testStoreDedupeAndEdits() throws {
        let s = try store()
        let pid = UUID()
        var m = StoredMessage(externalKey: "wa:abc", personID: pid, chatKey: "c", date: .now, fromMe: true, senderHash: "h", text: "v1", source: .whatsapp, isGroup: false)
        XCTAssertEqual(try s.upsert([m, m]), .init(inserted: 1, updated: 0))
        XCTAssertEqual(try s.upsert([m]), .init(inserted: 0, updated: 0))
        m.text = "v2 edited"
        XCTAssertEqual(try s.upsert([m]), .init(inserted: 0, updated: 1))
        XCTAssertEqual(s.messages(personID: pid).map(\.text), ["v2 edited"])
        s.remove(keys: ["wa:abc"])
        XCTAssertEqual(s.count(), 0)
    }

    func testMainStoreNeverHoldsMessageText() async throws {
        XCTAssertNil(PersistenceController.model.entitiesByName[MessageStore.entityName], "contacts model has no message entity")
        XCTAssertTrue(MessageStore.model.entitiesByName.keys.elementsEqual([MessageStore.entityName]))
        person("Asha", phone: "+15551230001")
        let fake = FakeExtractor()
        fake.factsToReturn = [RawFact(category: "job", value: "Started a new job at Acme", confidence: 0.9, evidenceDate: nil)]
        let s = try store()
        let text = "CANARY-MAINSTORE the new role at Acme starts monday"
        let e = engine(fake, messages: [msg(text, from: "+15551230001"), msg("CANARY-MAINSTORE congrats", from: "+15551230001", fromMe: true)], store: s)
        let r = await e.run(settings: .init(level: .fullContent, scope: .everyone), sources: [.messages], contentSince: nil)
        XCTAssertEqual(r.messagesStored, 2)
        XCTAssertEqual(r.factsAdded, 1, "\(r)")
        XCTAssertEqual(s.count(), 2)
        let mainURL = try XCTUnwrap(pc.container.persistentStoreCoordinator.persistentStores.first?.url)
        try? ctx.save()
        let mainBytes = ["", "-wal"].compactMap { try? Data(contentsOf: URL(fileURLWithPath: mainURL.path + $0)) }.reduce(Data(), +)
        XCTAssertFalse(mainBytes.isEmpty)
        XCTAssertNil(mainBytes.range(of: Data("CANARY-MAINSTORE".utf8)), "message text never reaches the contacts store")
        XCTAssertNotNil(mainBytes.range(of: Data("Started a new job at Acme".utf8)), "derived facts do")
    }

    func testMessageContextRanking() {
        let now = Date.now
        func m(_ t: String, _ days: Double) -> StoredMessage {
            StoredMessage(externalKey: t, personID: nil, chatKey: "", date: now.addingTimeInterval(-days * 86_400), fromMe: false, senderHash: "", text: t, source: .imessage, isGroup: false)
        }
        let msgs = [m("lunch tomorrow maybe", 1), m("booked the goa trip for december", 20), m("ok", 0), m("random chat about football", 2)]
        let hits = MessageContext.rank(msgs, query: "goa trip", limit: 2, now: now, embedding: nil)
        XCTAssertEqual(hits.first?.text, "booked the goa trip for december")
        XCTAssertFalse(MessageContext.rank(msgs, query: "", limit: 5, now: now, embedding: nil).contains { $0.text == "ok" })
    }

    // MARK: Level switching

    func testDowngradingFromFullContentDeletesStoredTextAfterConfirmation() async throws {
        let defaults = UserDefaults(suiteName: "level-\(UUID().uuidString)")!
        let model = CompanionModel(defaults: defaults)
        model.publishesToICloud = false
        model.sink = CloudKitSink(persistence: pc)
        model.extractor = FakeExtractor()
        let url = tempDir.appendingPathComponent("Contax-messages.sqlite")
        let key = SymmetricKey(size: .bits256)
        model.makeMessageStore = { sync in try MessageStore(url: url, cloudSync: false, crypto: MessageCrypto(key: key)) }
        person("Asha", phone: "+15551230001")
        let fixture = [msg("stored text one", from: "+15551230001"), msg("stored text two", from: "+15551230001", fromMe: true)]
        model.setContentReader { source, after, _, _ in
            guard source == .messages, after == 0 else { return ContentReadResult(messages: [], maxRowID: after) }
            return ContentReadResult(messages: fixture, maxRowID: 2)
        }
        // Mac only: no iCloud estimate needed (and this test never reads the real Messages database).
        await model.setKeepOnMacOnly(true)
        // Enable Full content (confirmation is the UI's job; the model just applies it).
        XCTAssertEqual(model.changeRequirement(to: .fullContent), .confirmFullContent(estimatedBytes: nil))
        await model.setLevel(.fullContent)
        XCTAssertEqual(model.storedMessageCount, 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))

        // Insights → metadata needs nothing; leaving Full content needs confirmation and deletes the text.
        XCTAssertEqual(LevelChange.required(from: .insights, to: .metadata, storedMessages: 0, estimate: nil), .none)
        XCTAssertEqual(model.changeRequirement(to: .metadata), .confirmDeleteStoredText(count: 2))
        await model.setLevel(.metadata)
        XCTAssertEqual(model.messageSettings.level, .metadata)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "stored text is gone")
        XCTAssertEqual(MessageSettings.load(defaults).level, .metadata)
    }
}

final class QuoteAnchorTests: XCTestCase {
    let transcript = """
    [2026-11-10] Neel: Will get you the Kendamil box when I'm back next week
    [2026-11-12] Me: I’ll send you the intro to Ankit tomorrow
    """

    func testQuoteDecidesSpeaker() {
        var r = RawFact(category: "promiseMade", value: "get you the Kendamil box", confidence: 0.9, evidenceDate: nil, speaker: "me", subject: "me")
        r.quote = "get you the Kendamil box"
        XCTAssertEqual(QuoteAnchor.anchor(r, transcript: transcript, name: "Neel")?.speaker, "them", "Neel wrote it, whatever the model said")
        r.quote = "I'll send you the intro"
        XCTAssertEqual(QuoteAnchor.anchor(r, transcript: transcript, name: "Neel")?.speaker, "me", "curly apostrophes still match")
    }

    func testInventedQuoteIsDropped() {
        var r = RawFact(category: "job", value: "works at Google", confidence: 0.9, evidenceDate: nil, speaker: "them", subject: "them")
        r.quote = "joined Google as a PM"
        XCTAssertNil(QuoteAnchor.anchor(r, transcript: transcript, name: "Neel"))
    }

    func testUnquotedFactsFromOtherExtractorsPassThrough() {
        let r = RawFact(category: "job", value: "works at Google", confidence: 0.9, evidenceDate: nil, speaker: "them", subject: "them")
        XCTAssertEqual(QuoteAnchor.anchor(r, transcript: transcript, name: "Neel"), r)
    }

    func testParserSkipsUnquotedLocalFacts() {
        let json = #"{"facts":[{"category":"job","speaker":"them","subject":"them","value":"works at X","confidence":0.9},{"category":"job","speaker":"them","subject":"them","value":"works at Y","quote":"I work at Y now","confidence":0.9}]}"#
        XCTAssertEqual(LocalJSON.facts(json)?.map(\.value), ["works at Y"])
    }
}

final class InsightPolishTests: XCTestCase {
    func testEphemeralCommitmentsAreDropped() {
        for v in ["call Waseem back", "call Waseem in 10 minutes", "call Shubham later", "leave for home now", "call Neel"] {
            XCTAssertTrue(InsightAttribution.isEphemeral(v, name: "Waseem"), v)
        }
        for v in ["send Neha the deck", "submit the app for review", "check for high chair refund"] {
            XCTAssertFalse(InsightAttribution.isEphemeral(v, name: "Neha"), v)
        }
    }

    func testLatelySpeaksToTheReader() {
        XCTAssertEqual(MessageInsightsEngine.speakToReader("Lately you've talked about Arpit's baby and meeting Arpit in November.", readerName: "Arpit"),
                       "Lately you've talked about your baby and meeting you in November.")
    }

    func testTruncatedAnswerKeepsCompleteItems() {
        let cut = #"{"facts":[{"category":"job","speaker":"them","subject":"them","value":"Works at Acme","quote":"I work at Acme","confidence":0.9},{"category":"promiseMade","speaker":"me","subj"#
        XCTAssertEqual(LocalJSON.facts(cut)?.map(\.value), ["Works at Acme"])
        let stringConfidence = #"{"facts":[{"category":"job","speaker":"them","subject":"them","value":"Works at Acme","quote":"I work at Acme","confidence":"0.9"}]}"#
        XCTAssertEqual(LocalJSON.facts(stringConfidence)?.first?.confidence, 0.9)
    }
}
