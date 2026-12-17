import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif
#if canImport(MLXLLM)
import MLX
import MLXLLM
import MLXLMCommon
#endif

/// A fact as the model returned it, before `InsightGuard` validation.
struct RawFact: Sendable, Equatable {
    var category: String
    var value: String
    var confidence: Double
    /// "yyyy-MM-dd" of the supporting message.
    var evidenceDate: String?
    /// Who wrote the supporting line: "me" (the reader) or "them" (the contact).
    var speaker: String? = nil
    /// Who the fact is about: "me", "them", or "other" (a third person).
    var subject: String? = nil
    /// A few words copied from the supporting line. Used only to check who said it; never stored.
    var quote: String? = nil
}

enum InsightAvailability: Equatable, Sendable {
    case available
    /// Apple Intelligence is off, not supported, or the model is still downloading (Apple model, unused by default).
    case needsAppleIntelligence(String)
    /// The local model isn't downloaded yet. Nothing is extracted until it is.
    case waitingForModel(String)

    var reason: String? {
        switch self {
        case .available: nil
        case .needsAppleIntelligence(let s), .waitingForModel(let s): s
        }
    }
}

/// Why one model call failed, as the engine needs to act on it.
enum InsightExtractionError: Error, Equatable {
    /// The transcript didn't fit the context window: split it and try the halves.
    case exceededContextWindow
    /// Refused for this content (guardrails, unsupported language, undecodable output): skip the chunk.
    case rejected(String)
    /// The model is missing, busy or rate limited: stop and try again later, recording nothing.
    case unavailable(String)
}

/// What the model is told about the conversation besides its lines.
struct ExtractionContext: Sendable, Equatable {
    /// The contact's first name, as it labels their lines.
    var name: String
    /// First names of the reader's own family (partner, children, parents, siblings). Never the contact's.
    var readerFamily: [String] = []
    /// The reader's own first name (so "Arpit's baby" can become "your baby").
    var readerName: String = ""

    var preamble: String {
        var s = "Lines starting \"Me:\" are the reader. Lines starting \"\(name):\" are \(name)."
        if !readerName.isEmpty { s += " The reader is \(readerName); call the reader \"you\", never by name." }
        if !readerFamily.isEmpty {
            s += " Reader's own family (never \(name)'s family): \(readerFamily.joined(separator: ", "))."
        }
        return s
    }
}

/// Turns a conversation window into facts and a "lately" line, and checks a claim against evidence lines.
/// The real implementation is Apple's on-device model; tests use a fake. There is deliberately no cloud implementation.
protocol InsightExtractor: Sendable {
    var availability: InsightAvailability { get }
    func facts(context: ExtractionContext, transcript: String) async throws -> [RawFact]
    func lately(context: ExtractionContext, transcript: String) async throws -> String?
    /// True only when the evidence lines clearly show the claim.
    func verify(claim: String, evidence: String, context: ExtractionContext) async throws -> Bool
}

enum InsightPrompt {
    static let factInstructions = """
    You read a private chat on the reader's own Mac. Each line is "[date] Speaker: text". "Me" is the reader; \
    the other speaker is the contact, by first name. Note only clear, lasting facts about the contact, or commitments between them. \
    For every fact give speaker (who wrote the supporting line: me or them) and subject (who it is about: me, them, or other). \
    Categories: job (their current work), location (only where they live now, said plainly; plans to move are lifeEvent), \
    family (the contact's own relatives, never the reader's family), health, education, \
    interests (only something they say they enjoy or like; talking about a product is not an interest), \
    lifeEvent (a real change: new job, baby, wedding, move, graduation, surgery; never greetings like happy birthday or congrats), \
    upcomingDate, promiseMade (Me committed to do something), theyPromised (the contact committed to do something), \
    theyAsked (the contact asked Me to do something), moneyOwed. \
    For promiseMade, theyPromised and theyAsked write only the bare action as a verb phrase, with no subject or framing, \
    like "submit the app for review" or "buy sweets for Mitali's house". \
    Other facts are short notes in your own words, under 80 characters, without quoting the messages. \
    Never include phone numbers, emails, addresses, codes, card or bank numbers, or passwords. \
    Skip jokes, greetings, small talk and anything uncertain. Fewer, surer facts are better. Return an empty list when nothing qualifies.
    """

    static let latelyInstructions = """
    You read a private chat from the last month. Each line is "[date] Speaker: text". "Me" is the reader; the other speaker is the contact. \
    In one or two short sentences, describe the main topics between them, starting with "Lately you've talked about". \
    Call the reader "you" and the contact by name. People in the reader's own family belong to the reader, never to the contact. \
    Never quote the messages and never include numbers, addresses or contact details. \
    If the chat is only small talk or you're unsure, reply with exactly: none
    """

    static let verifyInstructions = """
    You check a claim against a few lines of a private chat. Each line is "[date] Speaker: text"; "Me" is the reader. \
    Answer yes only if the lines clearly and directly show the claim, said by the speaker named. \
    Answer no if it is implied, a guess, a plan, a greeting, about someone else, or said by the other person.
    """
}

#if canImport(FoundationModels)
@available(macOS 26.0, *)
@Generable
struct GeneratedFacts {
    @Guide(description: "Clear, lasting facts or commitments, at most 8", .maximumCount(8))
    var facts: [GeneratedFact]
}

@available(macOS 26.0, *)
@Generable
struct GeneratedFact {
    @Guide(description: "What the fact is about", .anyOf(InsightKind.allCases.map(\.rawValue) + ["theyPromised"]))
    var category: String
    @Guide(description: "Who wrote the line that supports it", .anyOf(["me", "them"]))
    var speaker: String
    @Guide(description: "Who the fact is about", .anyOf(["me", "them", "other"]))
    var subject: String
    @Guide(description: "For commitments and requests: only the bare action as a verb phrase. Otherwise a short note in your own words, under 80 characters, no quotes, numbers or contact details")
    var value: String
    @Guide(description: "How certain the fact is, from 0 to 1", .range(0...1))
    var confidence: Double
    @Guide(description: "Date of the message that supports it, as yyyy-MM-dd")
    var evidenceDate: String
}

@available(macOS 26.0, *)
@Generable
struct GeneratedLately {
    @Guide(description: "One or two sentences starting with \"Lately you've talked about\", or the word none")
    var summary: String
}

@available(macOS 26.0, *)
@Generable
struct GeneratedVerdict {
    @Guide(description: "yes only if the lines clearly show the claim", .anyOf(["yes", "no"]))
    var answer: String
}
#endif

/// Apple's on-device model (`SystemLanguageModel.default`, macOS 26). Nothing leaves the Mac.
/// Not used by default: it was too weak for speaker attribution. `MLXInsightExtractor` is the default.
struct OnDeviceInsightExtractor: InsightExtractor {
    var availability: InsightAvailability {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            switch SystemLanguageModel.default.availability {
            case .available: return .available
            case .unavailable(let reason):
                switch reason {
                case .appleIntelligenceNotEnabled: return .needsAppleIntelligence("Turn on Apple Intelligence in System Settings")
                case .deviceNotEligible: return .needsAppleIntelligence("This Mac doesn't support Apple Intelligence")
                case .modelNotReady: return .needsAppleIntelligence("Apple Intelligence is still getting ready")
                @unknown default: return .needsAppleIntelligence("Apple Intelligence isn't available")
                }
            }
        }
        #endif
        return .needsAppleIntelligence("Needs macOS 26 with Apple Intelligence")
    }

    func facts(context: ExtractionContext, transcript: String) async throws -> [RawFact] {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            let session = LanguageModelSession(instructions: InsightPrompt.factInstructions)
            let r = try await Self.mapErrors {
                try await session.respond(to: "\(context.preamble)\n\n\(transcript)", generating: GeneratedFacts.self,
                                          options: GenerationOptions(sampling: .greedy))
            }
            return r.content.facts.map {
                RawFact(category: $0.category, value: $0.value, confidence: $0.confidence, evidenceDate: $0.evidenceDate,
                        speaker: $0.speaker, subject: $0.subject)
            }
        }
        #endif
        return []
    }

    func lately(context: ExtractionContext, transcript: String) async throws -> String? {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            let session = LanguageModelSession(instructions: InsightPrompt.latelyInstructions)
            let r = try await Self.mapErrors {
                try await session.respond(to: "\(context.preamble)\n\n\(transcript)", generating: GeneratedLately.self,
                                          options: GenerationOptions(sampling: .greedy))
            }
            let s = r.content.summary.trimmingCharacters(in: .whitespacesAndNewlines)
            return s.lowercased().hasPrefix("none") ? nil : s
        }
        #endif
        return nil
    }

    func verify(claim: String, evidence: String, context: ExtractionContext) async throws -> Bool {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            let session = LanguageModelSession(instructions: InsightPrompt.verifyInstructions)
            let r = try await Self.mapErrors {
                try await session.respond(to: "\(context.preamble)\n\nLines:\n\(evidence)\n\nDo these lines clearly show this? \(claim)\nAnswer yes or no.",
                                          generating: GeneratedVerdict.self, options: GenerationOptions(sampling: .greedy))
            }
            return r.content.answer.lowercased().hasPrefix("yes")
        }
        #endif
        return false
    }

    #if canImport(FoundationModels)
    @available(macOS 26.0, *)
    private static func mapErrors<T>(_ body: () async throws -> T) async throws -> T {
        do {
            return try await body()
        } catch let e as LanguageModelSession.GenerationError {
            switch e {
            case .exceededContextWindowSize: throw InsightExtractionError.exceededContextWindow
            case .guardrailViolation: throw InsightExtractionError.rejected("guardrail")
            case .unsupportedLanguageOrLocale: throw InsightExtractionError.rejected("language")
            case .decodingFailure: throw InsightExtractionError.rejected("decoding")
            case .unsupportedGuide: throw InsightExtractionError.rejected("guide")
            case .refusal: throw InsightExtractionError.rejected("refusal")
            case .assetsUnavailable: throw InsightExtractionError.unavailable("assets")
            case .rateLimited: throw InsightExtractionError.unavailable("rateLimited")
            case .concurrentRequests: throw InsightExtractionError.unavailable("concurrent")
            @unknown default: throw InsightExtractionError.rejected("other")
            }
        }
    }
    #endif
}

// MARK: - Local open model (MLX)

/// The open model that reads messages for insights. It runs on this Mac with MLX; message text never leaves it.
/// Network access is only for downloading the model files from Hugging Face, once.
enum InsightModelSpec {
    static let id = "mlx-community/Qwen2.5-7B-Instruct-4bit"
    static let displayName = "Qwen2.5 7B Instruct (4-bit)"
    static let license = "Apache-2.0"
    /// Rough size for messages before the file list is known.
    static let approximateBytes: Int64 = 4_300_000_000
    static let requiredFiles = ["config.json", "model.safetensors", "model.safetensors.index.json", "tokenizer.json",
                                "tokenizer_config.json", "special_tokens_map.json", "added_tokens.json", "merges.txt", "vocab.json"]
    static let completeMarker = ".contax-complete"

    /// Shipped inside the app (Release builds): Contents/Resources/Models/<id>.
    static var bundledDirectory: URL? {
        guard let r = Bundle.main.resourceURL?.appendingPathComponent("Models/\(id)", isDirectory: true),
              isComplete(r) else { return nil }
        return r
    }

    /// Downloaded copy: ~/Library/Application Support/Contax/Models/<id>.
    static var supportDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Contax/Models/\(id)", isDirectory: true)
    }

    /// Where the model loads from: the app bundle first, then the downloaded copy.
    static var readyDirectory: URL? {
        if let b = bundledDirectory { return b }
        return isComplete(supportDirectory) ? supportDirectory : nil
    }

    static func isComplete(_ dir: URL) -> Bool {
        let fm = FileManager.default
        if fm.fileExists(atPath: dir.appendingPathComponent(completeMarker).path) { return true }
        // A bundled copy has no marker; all required files present is enough.
        return dir.path.contains(".app/") && requiredFiles.allSatisfy { fm.fileExists(atPath: dir.appendingPathComponent($0).path) }
    }

    static func directorySize(_ dir: URL) -> Int64 {
        guard let e = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var total: Int64 = 0
        for case let u as URL in e { total += Int64((try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        return total
    }
}

// MARK: - Download

/// Downloads the model into Application Support in resumable chunks (HTTP Range), with pause, cancel and remove.
@MainActor
final class InsightModelStore: ObservableObject {
    enum State: Equatable {
        case notDownloaded
        case downloading(done: Int64, total: Int64)
        case paused(done: Int64, total: Int64)
        case ready(bytes: Int64, bundled: Bool)
        case failed(String)
    }

    static let shared = InsightModelStore()

    @Published private(set) var state: State = .notDownloaded
    private var task: Task<Void, Never>?
    private let session: URLSession
    /// Bytes per Range request.
    var chunkBytes: Int64 = 32 * 1024 * 1024
    var onReady: (() -> Void)?

    init(session: URLSession = .shared) {
        self.session = session
        refresh()
    }

    var isReady: Bool { if case .ready = state { true } else { false } }
    var isDownloading: Bool { if case .downloading = state { true } else { false } }

    func refresh() {
        if let dir = InsightModelSpec.readyDirectory {
            state = .ready(bytes: InsightModelSpec.directorySize(dir), bundled: InsightModelSpec.bundledDirectory != nil)
        } else if task == nil {
            let have = InsightModelSpec.directorySize(InsightModelSpec.supportDirectory)
            state = have > 0 ? .paused(done: have, total: InsightModelSpec.approximateBytes) : .notDownloaded
        }
    }

    /// Starts or resumes the download. No-op when ready or already downloading.
    func download() {
        guard !isReady, task == nil else { return }
        let done = InsightModelSpec.directorySize(InsightModelSpec.supportDirectory)
        state = .downloading(done: done, total: max(done, InsightModelSpec.approximateBytes))
        task = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.run()
                self.task = nil
                self.refresh()
                InsightLog.insights.info("model download complete")
                self.onReady?()
            } catch is CancellationError {
                self.task = nil
            } catch {
                self.task = nil
                InsightLog.insights.error("model download failed: \(String(describing: type(of: error)), privacy: .public)")
                self.state = .failed(Self.describe(error))
            }
        }
    }

    /// Stops after the current chunk; what's downloaded is kept and resumes later.
    func pause() {
        guard let task else { return }
        task.cancel()
        self.task = nil
        if case .downloading(let d, let t) = state { state = .paused(done: d, total: t) }
    }

    /// Stops and deletes the partial download.
    func cancel() {
        task?.cancel()
        task = nil
        try? FileManager.default.removeItem(at: InsightModelSpec.supportDirectory)
        state = .notDownloaded
    }

    /// Deletes the downloaded model (a bundled copy can't be removed).
    func remove() {
        cancel()
        refresh()
    }

    struct RemoteFile: Decodable { var path: String; var size: Int64; var type: String }

    private func run() async throws {
        let dir = InsightModelSpec.supportDirectory
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var listURL = URLRequest(url: URL(string: "https://huggingface.co/api/models/\(InsightModelSpec.id)/tree/main")!)
        listURL.setValue("Contax-Companion", forHTTPHeaderField: "User-Agent")
        let (listData, _) = try await session.data(for: listURL)
        let files = try JSONDecoder().decode([RemoteFile].self, from: listData)
            .filter { $0.type == "file" && InsightModelSpec.requiredFiles.contains($0.path) }
        guard Set(files.map(\.path)) == Set(InsightModelSpec.requiredFiles) else { throw DownloadError.incompleteListing }
        let total = files.reduce(0) { $0 + $1.size }

        func have(_ f: RemoteFile) -> Int64 {
            let final = dir.appendingPathComponent(f.path), part = dir.appendingPathComponent(f.path + ".part")
            if let s = try? final.resourceValues(forKeys: [.fileSizeKey]).fileSize, Int64(s) == f.size { return f.size }
            return Int64((try? part.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        var done = files.reduce(0) { $0 + have($1) }
        // Room for what's left plus 1 GB to spare.
        let free = (try? dir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage) ?? Int64.max
        if free < (total - done) + 1_000_000_000 { throw DownloadError.notEnoughSpace(needed: total - done) }
        state = .downloading(done: done, total: total)

        for f in files {
            let final = dir.appendingPathComponent(f.path), part = dir.appendingPathComponent(f.path + ".part")
            if have(f) == f.size, FileManager.default.fileExists(atPath: final.path) { continue }
            if !FileManager.default.fileExists(atPath: part.path) { FileManager.default.createFile(atPath: part.path, contents: nil) }
            let handle = try FileHandle(forWritingTo: part)
            defer { try? handle.close() }
            var offset = Int64(try handle.seekToEnd())
            let url = URL(string: "https://huggingface.co/\(InsightModelSpec.id)/resolve/main/\(f.path)")!
            while offset < f.size {
                try Task.checkCancellation()
                let end = min(offset + chunkBytes, f.size) - 1
                var req = URLRequest(url: url)
                req.setValue("bytes=\(offset)-\(end)", forHTTPHeaderField: "Range")
                req.setValue("Contax-Companion", forHTTPHeaderField: "User-Agent")
                let (data, resp) = try await session.data(for: req)
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                guard code == 206 || (code == 200 && offset == 0 && Int64(data.count) == f.size) else { throw DownloadError.http(code) }
                try handle.write(contentsOf: data)
                offset += Int64(data.count)
                done += Int64(data.count)
                state = .downloading(done: done, total: total)
            }
            try handle.close()
            try? FileManager.default.removeItem(at: final)
            try FileManager.default.moveItem(at: part, to: final)
        }
        FileManager.default.createFile(atPath: dir.appendingPathComponent(InsightModelSpec.completeMarker).path, contents: Data())
    }

    enum DownloadError: Error { case incompleteListing, notEnoughSpace(needed: Int64), http(Int) }

    static func describe(_ e: Error) -> String {
        switch e {
        case DownloadError.notEnoughSpace(let n): "Not enough disk space: needs \(ByteCountFormatter.string(fromByteCount: n + 1_000_000_000, countStyle: .file)) free"
        case DownloadError.http(let c): "Download failed (HTTP \(c)); try again later"
        case DownloadError.incompleteListing: "Couldn't list the model files; try again later"
        default: "Download failed; check your connection and try again"
        }
    }
}

// MARK: - Extractor

/// Which extractor the companion uses: the local MLX model when the MLX packages are linked into this build,
/// else Apple's on-device model (the earlier pipeline).
enum InsightRuntime {
    #if canImport(MLXLLM)
    static let hasLocalModel = true
    static func makeExtractor() -> InsightExtractor { MLXInsightExtractor() }
    #else
    static let hasLocalModel = false
    static func makeExtractor() -> InsightExtractor { OnDeviceInsightExtractor() }
    #endif

    /// How insights are processed, for privacy copy.
    static var processingCopy: String {
        hasLocalModel ? "an open model that runs on this Mac (the model is downloaded once; your messages never leave this Mac)"
                      : "Apple's on-device model (your messages never leave this Mac)"
    }
}

#if canImport(MLXLLM)
/// Facts, "lately" and verification with the local MLX model, prompted for strict JSON.
final class MLXInsightExtractor: InsightExtractor, @unchecked Sendable {
    static let waitingReason = "Insights will start after the model downloads"

    private let lock = NSLock()
    private var container: ModelContainer?
    private var loading: Task<ModelContainer, Error>?
    private var lastUse = Date.distantPast
    /// Frees the ~5 GB of memory when no insight work has run for this long.
    var idleUnload: TimeInterval = 120
    var maxTokens = 1100

    var availability: InsightAvailability {
        InsightModelSpec.readyDirectory != nil ? .available : .waitingForModel(Self.waitingReason)
    }

    private func model() async throws -> ModelContainer {
        guard let dir = InsightModelSpec.readyDirectory else { throw InsightExtractionError.unavailable("model not downloaded") }
        let pending: Task<ModelContainer, Error> = lock.withLock {
            lastUse = .now
            if let container { return Task { container } }
            if let loading { return loading }
            let t = Task<ModelContainer, Error> {
                MLX.GPU.set(cacheLimit: 256 * 1024 * 1024)
                InsightLog.insights.info("loading local model")
                return try await LLMModelFactory.shared.loadContainer(configuration: ModelConfiguration(directory: dir))
            }
            loading = t
            return t
        }
        do {
            let c = try await pending.value
            lock.withLock { container = c; loading = nil }
            scheduleUnload()
            return c
        } catch {
            lock.withLock { loading = nil }
            InsightLog.insights.error("local model failed to load: \(String(describing: type(of: error)), privacy: .public)")
            throw InsightExtractionError.unavailable("load")
        }
    }

    private func scheduleUnload() {
        let wait = idleUnload
        Task.detached(priority: .utility) { [weak self] in
            try? await Task.sleep(for: .seconds(wait + 1))
            guard let self else { return }
            self.lock.withLock {
                if Date.now.timeIntervalSince(self.lastUse) >= wait, self.container != nil {
                    self.container = nil
                    MLX.GPU.clearCache()
                    InsightLog.insights.info("local model unloaded after idle")
                }
            }
        }
    }

    /// One deterministic completion.
    func complete(system: String, user: String, maxTokens: Int) async throws -> String {
        let c = try await model()
        defer { lock.withLock { lastUse = .now }; scheduleUnload() }
        do {
            let output = try await c.perform { context in
                let input = try await context.processor.prepare(input: UserInput(chat: [.system(system), .user(user)]))
                let result = try MLXLMCommon.generate(input: input, parameters: GenerateParameters(maxTokens: maxTokens, temperature: 0), context: context) { (_: [Int]) -> GenerateDisposition in .more }
                return result.output
            }
            return output
        } catch {
            throw InsightExtractionError.rejected("generate")
        }
    }

    func facts(context: ExtractionContext, transcript: String) async throws -> [RawFact] {
        let out = try await complete(system: LocalPrompt.factsSystem, user: LocalPrompt.factsUser(context: context, transcript: transcript), maxTokens: maxTokens)
        guard let parsed = LocalJSON.facts(out) else { throw InsightExtractionError.rejected("json") }
        return parsed
    }

    func lately(context: ExtractionContext, transcript: String) async throws -> String? {
        let out = try await complete(system: LocalPrompt.latelySystem, user: LocalPrompt.latelyUser(context: context, transcript: transcript), maxTokens: 160)
        guard let s = LocalJSON.lately(out) else { throw InsightExtractionError.rejected("json") }
        return s
    }

    func verify(claim: String, evidence: String, context: ExtractionContext) async throws -> Bool {
        let out = try await complete(system: LocalPrompt.verifySystem, user: LocalPrompt.verifyUser(claim: claim, evidence: evidence, context: context), maxTokens: 24)
        return LocalJSON.verdict(out) ?? false
    }
}

#endif

// MARK: - Prompts (strict JSON)

enum LocalPrompt {
    static let factsSystem = """
    You read a private chat between the reader ("Me") and one contact, and note only what the reader would genuinely want \
    to remember about this contact a month from now. You are careful: you never guess, never mix people up, and you \
    prefer returning nothing over returning something doubtful.

    INPUT: each line is "[yyyy-MM-dd] Speaker: text". "Me" is the reader. The contact's lines start with their first name. \
    You are also told today's date and the reader's own family. Those family members belong to the reader, never to the contact.

    OUTPUT: JSON only, no prose, exactly:
    {"facts":[{"category":"...","speaker":"me|them","subject":"me|them|other","value":"...","quote":"...","confidence":0.0,"evidence_date":"yyyy-MM-dd"}]}

    FIELDS
    - quote: 3 to 10 words copied EXACTLY from the one line that supports the fact (needed for checking; it is not shown).
    - speaker: who wrote that line. subject: who the fact is about (me = the reader, them = the contact, other = anyone else).
    - value: what to show, in your own words, under 80 characters.
    - confidence: 0.9+ only when the line states it plainly; otherwise lower. evidence_date: the date of that line.

    CATEGORIES (anything that fits none of these is skipped)
    - promiseMade: Me commits to a specific future action for/with the contact ("I'll send the deck tomorrow"). speaker=me. \
    value = bare action verb phrase ("send Neha the deck").
    - theyPromised: the contact commits to a specific future action ("I'll get you the Kendamil box"). speaker=them. value = bare action.
    - theyAsked: the contact asks Me to do something specific that Me hasn't done yet. speaker=them. value = bare action.
    - moneyOwed: an unpaid debt between Me and the contact, stated with owe / lend / pay back / settle. value says who owes whom \
    ("you owe Rahul for dinner", "Rahul owes you ₹2,000"). A transfer that already happened is NOT a debt.
    - job: the contact's own role or employer ("works at Zerodha", "started as a designer at Swiggy"). Tasks, projects and \
    favours are NOT a job.
    - location: the city the contact lives in now, stated plainly. A trip or a plan to move is not a location.
    - lifeEvent: a real, lasting change in the CONTACT's own life: new job, engagement, wedding, their own baby, a move, \
    graduation, surgery. Not greetings or wishes, not reactions or feelings ("excited about your baby"), not events of the \
    reader or the reader's family, not other people's birthdays.
    - upcomingDate: a dated future event the contact is part of and that is after today (exams, wedding date, travel).
    - family: the contact's own relatives (their spouse, kids, parents), with names if given. Never the reader's family.
    - health: the contact's own significant health news (surgery, illness, recovery).
    - education: the contact's own studies or degree.
    - interests: something the contact explicitly says they love or are into. Talking about a product is not an interest.

    NEVER OUTPUT
    - Logistics that resolve within hours ("leaving now", "on my way", "call you in 5", "reached home").
    - Status updates and past actions ("hotel is booked", "sent it", "transferred the money"), as promises or anything else.
    - Anything dated before today for upcomingDate.
    - Facts about the reader or the reader's family, credited to the contact.
    - Phone numbers, emails, addresses, codes, card or bank numbers, passwords.
    - Jokes, greetings, forwards, small talk, or anything you would have to infer.

    EXAMPLE
    Today: 2026-11-15. Reader's own family: Princy (wife), Mishika (child).
    Chat:
    [2026-11-10] Neel: Will get you the Kendamil box when I'm back next week
    [2026-11-10] Me: Thanks! Princy is going through it fast, Mishika loves it
    [2026-11-11] Me: Leaving now, see you at 8
    [2026-11-12] Neel: Btw I've joined Razorpay as head of design
    [2026-11-12] Me: Congrats!! I'll send you the intro to Ankit tomorrow
    [2026-11-13] Neel: Hotel is booked for Goa
    [2026-11-13] Neel: Can you share Ravi's number?
    [2026-11-14] Me: Transferred the 5k for the trip
    JSON:
    {"facts":[
    {"category":"theyPromised","speaker":"them","subject":"them","value":"get you the Kendamil box","quote":"Will get you the Kendamil box","confidence":0.95,"evidence_date":"2026-11-10"},
    {"category":"job","speaker":"them","subject":"them","value":"Head of design at Razorpay","quote":"joined Razorpay as head of design","confidence":0.95,"evidence_date":"2026-11-12"},
    {"category":"lifeEvent","speaker":"them","subject":"them","value":"Joined Razorpay as head of design","quote":"joined Razorpay as head of design","confidence":0.9,"evidence_date":"2026-11-12"},
    {"category":"promiseMade","speaker":"me","subject":"me","value":"send Neel the intro to Ankit","quote":"I'll send you the intro to Ankit","confidence":0.95,"evidence_date":"2026-11-12"},
    {"category":"theyAsked","speaker":"them","subject":"me","value":"share Ravi's number","quote":"Can you share Ravi's number","confidence":0.9,"evidence_date":"2026-11-13"}]}
    In that example nothing else qualifies: Princy and Mishika are the reader's family, "Leaving now" is logistics, \
    "Hotel is booked" is a status update, the transfer already happened so it is not a debt, and nothing shows Neel enjoys Kendamil.

    Output the JSON object and nothing after it. If nothing qualifies, output {"facts":[]}.
    """

    static func factsUser(context: ExtractionContext, transcript: String) -> String {
        "Today: \(today()). \(context.preamble)\n\nChat:\n\(transcript)\n\nJSON:"
    }

    static func today(_ now: Date = .now) -> String {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd"
        return f.string(from: now)
    }

    static let latelySystem = """
    You write one line that reminds the reader what they and a contact have been talking about over the last month. \
    Output JSON only: {"summary":"..."} or {"summary":"none"}.
    - "Me" is the reader; the contact's lines start with their name. The reader's own family belongs to the reader.
    - Start with "Lately you've talked about", then 2 or 3 concrete topics, joined naturally, at most 25 words. Speak to the reader as "you".
    - Topics must be specific and mutual ("Neel's new role at Razorpay and your Goa trip"), not vague ("life", "plans", "various things").
    - Credit things to the right person: the reader's baby is "your baby", the contact's job is "his/her new job".
    - No quotes, numbers, addresses or contact details. If it's mostly logistics or small talk, output {"summary":"none"}.
    Example: {"summary":"Lately you've talked about Neel's new role at Razorpay, the Goa trip and baby food for Mishika."}
    """

    static func latelyUser(context: ExtractionContext, transcript: String) -> String {
        "Today: \(today()). \(context.preamble)\n\nChat:\n\(transcript)\n\nJSON:"
    }

    static let verifySystem = """
    You check a claim against chat lines. Each line is "[date] Speaker: text"; "Me" is the reader. Output JSON only: {"answer":"yes"} or {"answer":"no"}.
    Answer yes only if the lines clearly and directly show the claim, said by the speaker named. \
    Answer no if it is implied, a guess, a plan, a greeting, a feeling, about someone else, or said by the other person.
    """

    static func verifyUser(claim: String, evidence: String, context: ExtractionContext) -> String {
        "\(context.preamble)\n\nLines:\n\(evidence)\n\nClaim: \(claim)\nDo these lines clearly show the claim? JSON:"
    }
}

/// Parses the model's JSON strictly: one object (optionally in a ```json fence), the expected keys and types, or nil.
enum LocalJSON {
    static func object(_ s: String) -> [String: Any]? {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.hasPrefix("```") {
            t = t.drop(while: { $0 != "\n" }).dropFirst().description
            if let r = t.range(of: "```", options: .backwards) { t = String(t[..<r.lowerBound]) }
            t = t.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // Local models sometimes add a note after the JSON: keep the first complete top-level object.
        if t.hasPrefix("{"), let end = firstObjectEnd(t) { t = String(t[...end]) }
        guard t.hasPrefix("{"), t.hasSuffix("}"), let data = t.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data), let dict = obj as? [String: Any] else { return nil }
        return dict
    }

    /// Index of the brace closing the object that starts at the beginning of `t` (string-aware), or nil.
    static func firstObjectEnd(_ t: String) -> String.Index? {
        var depth = 0, inString = false, escaped = false
        for i in t.indices {
            let c = t[i]
            if inString {
                if escaped { escaped = false } else if c == "\\" { escaped = true } else if c == "\"" { inString = false }
                continue
            }
            if c == "\"" { inString = true }
            else if c == "{" { depth += 1 }
            else if c == "}" { depth -= 1; if depth == 0 { return i } }
        }
        return nil
    }

    /// Complete `{...}` items from a "facts" array whose answer was cut off before it closed.
    static func salvageItems(_ s: String) -> [Any]? {
        guard let start = s.range(of: "\"facts\"")?.upperBound, let open = s[start...].firstIndex(of: "[") else { return nil }
        var rest = s[s.index(after: open)...]
        var items: [Any] = []
        while let brace = rest.firstIndex(of: "{") {
            let tail = String(rest[brace...])
            guard let end = firstObjectEnd(tail) else { break }
            let objText = String(tail[...end])
            if let data = objText.data(using: .utf8), let obj = try? JSONSerialization.jsonObject(with: data) { items.append(obj) }
            rest = rest[rest.index(brace, offsetBy: objText.count)...]
        }
        return items.isEmpty ? nil : items
    }

    static func facts(_ s: String) -> [RawFact]? {
        let list: [Any]
        if let o = object(s), let l = o["facts"] as? [Any] { list = l }
        else if s.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("{"), let salvaged = salvageItems(s) { list = salvaged }        // cut off mid-answer: keep the complete items
        else { return nil }
        var out: [RawFact] = []
        for item in list {
            // A malformed item is skipped; it doesn't throw away the rest of the answer.
            guard let f = item as? [String: Any],
                  let category = f["category"] as? String, let value = f["value"] as? String,
                  let speaker = (f["speaker"] as? String)?.lowercased(), ["me", "them"].contains(speaker),
                  let subject = (f["subject"] as? String)?.lowercased(), ["me", "them", "other"].contains(subject),
                  let confidence = (f["confidence"] as? NSNumber)?.doubleValue ?? Double(f["confidence"] as? String ?? "") else { continue }
            // The local model must quote its evidence; an unquoted fact can't be checked, so it's skipped.
            guard let quote = f["quote"] as? String, !quote.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            out.append(RawFact(category: category, value: value, confidence: confidence,
                               evidenceDate: f["evidence_date"] as? String ?? f["evidenceDate"] as? String, speaker: speaker, subject: subject,
                               quote: quote))
        }
        return out
    }

    /// The line, nil for "none"; malformed JSON is a separate failure (the outer optional).
    static func lately(_ s: String) -> String?? {
        guard let o = object(s), let v = o["summary"] as? String else { return nil }
        let t = v.trimmingCharacters(in: .whitespacesAndNewlines)
        return .some(t.lowercased().hasPrefix("none") || t.isEmpty ? nil : t)
    }

    static func verdict(_ s: String) -> Bool? {
        guard let o = object(s), let a = (o["answer"] as? String)?.lowercased() else { return nil }
        switch a { case "yes": return true; case "no": return false; default: return nil }
    }
}


/// Checks the model's claimed speaker against the transcript: the quote must appear in exactly the line it came
/// from, and that line's speaker wins. A quote that isn't in the chat means the fact was invented.
enum QuoteAnchor {
    static func anchor(_ raw: RawFact, transcript: String, name: String) -> RawFact? {
        // Extractors that don't quote (Apple's model, test fakes) keep their own attribution.
        guard let q0 = raw.quote else { return raw }
        let q = q0.trimmingCharacters(in: .whitespacesAndNewlines)
        guard q.split(separator: " ").count >= 2 else { return nil }
        let needle = normalize(q)
        guard !needle.isEmpty else { return nil }
        for line in transcript.split(separator: "\n") {
            guard let close = line.firstIndex(of: "]") else { continue }
            let rest = line[line.index(after: close)...].trimmingCharacters(in: .whitespaces)
            guard let colon = rest.firstIndex(of: ":") else { continue }
            let who = rest[..<colon].trimmingCharacters(in: .whitespaces)
            let text = normalize(String(rest[rest.index(after: colon)...]))
            if text.contains(needle) {
                var out = raw
                out.speaker = who == "Me" ? "me" : "them"
                return out
            }
        }
        return nil
    }

    static func normalize(_ s: String) -> String {
        s.lowercased()
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .components(separatedBy: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "'")).inverted)
            .filter { !$0.isEmpty }.joined(separator: " ")
    }
}
