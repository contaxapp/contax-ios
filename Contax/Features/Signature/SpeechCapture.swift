import AVFoundation
import CoreData
import Speech
import SwiftUI

/// Live speech transcription for "Speak to add".
///
/// - iOS 26+: `SpeechAnalyzer` + `SpeechTranscriber` (Apple's new on-device long-form model).
/// - iOS 18–25 (or if the new model can't be used): `SFSpeechRecognizer`, server-assisted for accuracy
///   unless the user asked for on-device only, biased towards names and companies already in Contax.
@MainActor
final class SpeechCapture: ObservableObject {
    enum State: Equatable { case idle, preparing(String), listening, finishing, denied(String), unavailable }

    @Published private(set) var state: State = .idle
    @Published var transcript = ""
    @Published var levels: [CGFloat] = Array(repeating: 0.05, count: 28)
    /// True only when audio is actually being recognised on this iPhone.
    @Published private(set) var isOnDevice = false
    @Published private(set) var localeIdentifier = ""

    /// Optional privacy preference: keep the legacy recogniser on-device even though server recognition is more accurate.
    static var prefersOnDeviceOnly: Bool { UserDefaults.standard.bool(forKey: "speechOnDeviceOnly") }

    /// Names and companies to bias recognition towards (filled from Core Data off the main thread).
    var vocabulary: [String] = []

    private let engine = AVAudioEngine()
    private var backend: SpeechBackend?
    private var committed = ""      // text from earlier holds in this sheet
    private var finalized = ""      // finalized text in the current hold
    private var volatile = ""       // best guess still being revised
    private var observers: [NSObjectProtocol] = []
    private var session = 0         // guards callbacks from a previous hold

    var isListening: Bool { state == .listening }
    var isBusy: Bool {
        switch state { case .listening, .preparing, .finishing: true; default: false }
    }

    // MARK: Vocabulary

    /// Loads the user's most common first names and companies (top ~100) on a background context.
    func loadVocabulary(from coordinator: NSPersistentStoreCoordinator?) {
        guard let coordinator else { return }
        Task.detached(priority: .utility) {
            let bg = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
            bg.persistentStoreCoordinator = coordinator
            let words: [String] = bg.performAndWait {
                let req = NSFetchRequest<NSDictionary>(entityName: "Person")
                req.resultType = .dictionaryResultType
                req.propertiesToFetch = ["givenName", "organization"]
                req.fetchLimit = 5_000
                let rows = (try? bg.fetch(req)) ?? []
                return SpeechVocabulary.rank(
                    names: rows.compactMap { $0["givenName"] as? String },
                    organizations: rows.compactMap { $0["organization"] as? String }
                )
            }
            await MainActor.run { self.vocabulary = words }
        }
    }

    // MARK: Permissions

    func requestPermissions() async -> Bool {
        let speech: SFSpeechRecognizerAuthorizationStatus = await withCheckedContinuation { cont in
            SFSpeechRecognizer.requestAuthorization { cont.resume(returning: $0) }
        }
        guard speech == .authorized else {
            state = .denied("Speech recognition is off. Turn it on in Settings to add people by voice.")
            return false
        }
        let mic = await AVAudioApplication.requestRecordPermission()
        guard mic else {
            state = .denied("Microphone access is off. Turn it on in Settings to add people by voice.")
            return false
        }
        return true
    }

    // MARK: Start / stop

    func start() async {
        guard !isBusy else { return }
        session += 1
        let token = session
        guard await requestPermissions(), session == token else { return }
        committed = transcript.isEmpty ? "" : transcript + " "
        finalized = ""
        volatile = ""

        do {
            let audio = AVAudioSession.sharedInstance()
            try audio.setCategory(.record, mode: .measurement, options: .duckOthers)
            try audio.setActive(true, options: .notifyOthersOnDeactivation)
        } catch {
            state = .unavailable
            return
        }
        let inputFormat = engine.inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            state = .unavailable
            deactivateSession()
            return
        }

        let sink = TranscriptSink(
            volatile: { [weak self] text in self?.receive(volatile: text, token: token) },
            final: { [weak self] text in self?.receive(final: text, token: token) },
            ended: { [weak self] in self?.backendEnded(token: token) }
        )

        var chosen: SpeechBackend?
        if #available(iOS 26.0, *) {
            do {
                chosen = try await AnalyzerBackend.make(
                    inputFormat: inputFormat, vocabulary: vocabulary, sink: sink,
                    onDownload: { [weak self] in
                        guard let self, self.session == token else { return }
                        self.state = .preparing("Downloading speech model…")
                    })
            } catch {
                chosen = nil     // fall back to SFSpeechRecognizer below
            }
        }
        // The user may have released (or cancelled) while the model was downloading.
        guard session == token else { chosen?.cancel(); return }
        if chosen == nil {
            chosen = LegacyBackend.make(vocabulary: vocabulary, onDeviceOnly: Self.prefersOnDeviceOnly, sink: sink)
        }
        guard let backend = chosen else {
            state = .unavailable
            deactivateSession()
            return
        }
        self.backend = backend
        isOnDevice = backend.isOnDevice
        localeIdentifier = backend.localeIdentifier

        let input = engine.inputNode
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { [weak self] buffer, _ in
            backend.append(buffer)
            let level = SpeechCapture.rms(buffer)
            Task { @MainActor in self?.push(level: level) }
        }
        do {
            engine.prepare()
            try engine.start()
        } catch {
            backend.cancel()
            self.backend = nil
            teardownAudio()
            state = .unavailable
            return
        }
        observeAudioSession()
        state = .listening
    }

    /// Stops listening and keeps everything heard so far (final results arrive shortly after).
    func stop() {
        session += 1
        guard let backend else {
            if case .preparing = state { state = .idle; deactivateSession() }
            return
        }
        teardownAudio()
        self.backend = nil
        state = .finishing
        let token = session
        Task {
            await backend.finish()
            guard self.session == token else { return }
            self.commitVolatile()
            if self.state == .finishing { self.state = .idle }
            self.deactivateSession()
        }
    }

    /// Hard stop used when the sheet goes away.
    func cancel() {
        session += 1
        backend?.cancel()
        backend = nil
        teardownAudio()
        commitVolatile()
        state = .idle
        deactivateSession()
    }

    // MARK: Results

    private func receive(volatile text: String, token: Int) {
        guard token == session || state == .finishing else { return }
        volatile = text
        render()
    }

    private func receive(final text: String, token: Int) {
        guard token == session || state == .finishing else { return }
        finalized = Self.join(finalized, text)
        volatile = ""
        render()
    }

    /// The legacy recogniser can end by itself (time limit, error, silence).
    private func backendEnded(token: Int) {
        guard token == session, backend != nil else { return }
        backend = nil
        teardownAudio()
        commitVolatile()
        state = .idle
        deactivateSession()
    }

    private func commitVolatile() {
        if !volatile.isEmpty { finalized = Self.join(finalized, volatile); volatile = "" }
        render()
    }

    private func render() {
        let text = Self.join(Self.join(committed, finalized), volatile)
        if text != transcript { transcript = text }
    }

    nonisolated static func join(_ a: String, _ b: String) -> String {
        let l = a.trimmingCharacters(in: .whitespaces), r = b.trimmingCharacters(in: .whitespaces)
        if l.isEmpty { return r }
        if r.isEmpty { return l }
        return l + " " + r
    }

    // MARK: Audio plumbing

    private func teardownAudio() {
        if engine.isRunning { engine.stop() }
        engine.inputNode.removeTap(onBus: 0)
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        levels = levels.map { _ in 0.05 }
    }

    private func deactivateSession() {
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func observeAudioSession() {
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            guard raw.flatMap(AVAudioSession.InterruptionType.init) == .began else { return }
            MainActor.assumeIsolated { self?.stop() }
        })
        observers.append(nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            switch raw.flatMap(AVAudioSession.RouteChangeReason.init) {
            case .oldDeviceUnavailable?, .newDeviceAvailable?:
                // The input format changes with the route; finish cleanly and keep what was heard.
                MainActor.assumeIsolated { self?.stop() }
            default: break
            }
        })
        observers.append(nc.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.stop() }
        })
        observers.append(nc.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.cancel() }
        })
    }

    private func push(level: CGFloat) {
        guard state == .listening else { return }
        levels.removeFirst()
        levels.append(level)
    }

    nonisolated static func rms(_ buffer: AVAudioPCMBuffer) -> CGFloat {
        guard let data = buffer.floatChannelData?[0] else { return 0 }
        let n = Int(buffer.frameLength)
        guard n > 0 else { return 0 }
        var sum: Float = 0
        for i in 0..<n { sum += data[i] * data[i] }
        let rms = sqrt(sum / Float(n))
        return CGFloat(min(1, max(0.04, rms * 9)))
    }
}

// MARK: - Vocabulary

enum SpeechVocabulary {
    /// Most frequent first names and company names, deduplicated, at most `limit` in total.
    static func rank(names: [String], organizations: [String], limit: Int = 100) -> [String] {
        func top(_ values: [String], _ n: Int) -> [String] {
            var counts: [String: (display: String, count: Int)] = [:]
            for v in values {
                let t = v.trimmingCharacters(in: .whitespacesAndNewlines)
                guard t.count >= 2, t.count <= 40 else { continue }
                let key = t.lowercased()
                counts[key] = (counts[key]?.display ?? t, (counts[key]?.count ?? 0) + 1)
            }
            return counts.values.sorted { $0.count != $1.count ? $0.count > $1.count : $0.display < $1.display }.prefix(n).map(\.display)
        }
        let orgs = top(organizations, limit * 2 / 5)
        let people = top(names, limit - orgs.count)
        var seen = Set<String>()
        return (people + orgs).filter { seen.insert($0.lowercased()).inserted }
    }
}

// MARK: - Backends

/// Callbacks from a backend, always delivered on the main actor.
struct TranscriptSink: Sendable {
    let volatile: @MainActor @Sendable (String) -> Void
    let final: @MainActor @Sendable (String) -> Void
    let ended: @MainActor @Sendable () -> Void
}

protocol SpeechBackend: AnyObject, Sendable {
    var isOnDevice: Bool { get }
    var localeIdentifier: String { get }
    /// Called on the audio thread with microphone buffers.
    func append(_ buffer: AVAudioPCMBuffer)
    /// Ends audio and waits for the final transcription.
    func finish() async
    func cancel()
}

/// iOS 18–25 fallback.
final class LegacyBackend: SpeechBackend, @unchecked Sendable {
    let isOnDevice: Bool
    let localeIdentifier: String
    private let request: SFSpeechAudioBufferRecognitionRequest
    private var task: SFSpeechRecognitionTask?
    private let recognizer: SFSpeechRecognizer
    private var finishContinuation: CheckedContinuation<Void, Never>?
    private let lock = NSLock()
    private var done = false

    /// `Locale.current`, then en-IN, then en-US — whichever the recogniser supports and is available.
    static func recognizer() -> SFSpeechRecognizer? {
        let supported = SFSpeechRecognizer.supportedLocales()
        var candidates: [Locale] = []
        let current = Locale.current
        if let lang = current.language.languageCode?.identifier {
            if let region = current.region?.identifier { candidates.append(Locale(identifier: "\(lang)-\(region)")) }
            candidates.append(Locale(identifier: lang))
        }
        candidates += [Locale(identifier: "en-IN"), Locale(identifier: "en-US")]
        for locale in candidates {
            let id = locale.identifier.replacingOccurrences(of: "_", with: "-")
            guard supported.contains(where: { $0.identifier.replacingOccurrences(of: "_", with: "-") == id }) else { continue }
            if let r = SFSpeechRecognizer(locale: locale), r.isAvailable { return r }
        }
        return nil
    }

    static func make(vocabulary: [String], onDeviceOnly: Bool, sink: TranscriptSink) -> LegacyBackend? {
        guard let recognizer = recognizer() else { return nil }
        return LegacyBackend(recognizer: recognizer, vocabulary: vocabulary, onDeviceOnly: onDeviceOnly, sink: sink)
    }

    private init(recognizer: SFSpeechRecognizer, vocabulary: [String], onDeviceOnly: Bool, sink: TranscriptSink) {
        self.recognizer = recognizer
        localeIdentifier = recognizer.locale.identifier
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.taskHint = .dictation
        req.addsPunctuation = true
        req.contextualStrings = vocabulary
        // Server recognition is noticeably more accurate; only force on-device when asked to.
        let local = onDeviceOnly && recognizer.supportsOnDeviceRecognition
        req.requiresOnDeviceRecognition = local
        isOnDevice = local
        request = req

        task = recognizer.recognitionTask(with: req) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            Task { @MainActor in
                if let text {
                    if isFinal { sink.final(text) } else { sink.volatile(text) }
                }
                if error != nil || isFinal {
                    self?.complete()
                    sink.ended()
                }
            }
        }
    }

    func append(_ buffer: AVAudioPCMBuffer) { request.append(buffer) }

    func finish() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            lock.lock()
            if done { lock.unlock(); cont.resume(); return }
            finishContinuation = cont
            lock.unlock()
            request.endAudio()
            // Don't hang if the recogniser never reports a final result.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in self?.complete() }
        }
    }

    func cancel() {
        request.endAudio()
        task?.cancel()
        complete()
    }

    private func complete() {
        lock.lock()
        done = true
        let cont = finishContinuation
        finishContinuation = nil
        lock.unlock()
        cont?.resume()
    }
}

/// iOS 26+: SpeechAnalyzer with the long-form SpeechTranscriber model, fully on-device.
@available(iOS 26.0, *)
final class AnalyzerBackend: SpeechBackend, @unchecked Sendable {
    let isOnDevice = true
    let localeIdentifier: String
    private let analyzer: SpeechAnalyzer
    private let transcriber: SpeechTranscriber
    private let format: AVAudioFormat
    private let input: AsyncStream<AnalyzerInput>.Continuation
    private var resultsTask: Task<Void, Never>?
    private var converter: AVAudioConverter?     // audio thread only

    enum SetupError: Error { case unsupportedLocale, noAudioFormat }

    /// `Locale.current` if the transcriber supports it, else en-IN, else en-US.
    static func locale() async -> Locale? {
        for candidate in [Locale.current, Locale(identifier: "en-IN"), Locale(identifier: "en-US")] {
            if let l = await SpeechTranscriber.supportedLocale(equivalentTo: candidate) { return l }
        }
        return nil
    }

    static func make(inputFormat: AVAudioFormat, vocabulary: [String], sink: TranscriptSink,
                     onDownload: @MainActor @escaping () -> Void) async throws -> AnalyzerBackend {
        guard SpeechTranscriber.isAvailable, let locale = await locale() else { throw SetupError.unsupportedLocale }
        let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [],
                                            reportingOptions: [.volatileResults], attributeOptions: [])
        let modules: [any SpeechModule] = [transcriber]
        switch await AssetInventory.status(forModules: modules) {
        case .unsupported: throw SetupError.unsupportedLocale
        case .installed: break
        case .supported, .downloading:
            if let request = try await AssetInventory.assetInstallationRequest(supporting: modules) {
                await onDownload()
                try await request.downloadAndInstall()
            }
        @unknown default: break
        }
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: modules, considering: inputFormat) else {
            throw SetupError.noAudioFormat
        }
        let analyzer = SpeechAnalyzer(modules: modules, options: .init(priority: .userInitiated, modelRetention: .lingering))
        if !vocabulary.isEmpty {
            let context = AnalysisContext()
            context.contextualStrings[.general] = vocabulary
            try? await analyzer.setContext(context)
        }
        try await analyzer.prepareToAnalyze(in: format)
        let backend = AnalyzerBackend(analyzer: analyzer, transcriber: transcriber, format: format,
                                      localeIdentifier: locale.identifier, sink: sink)
        try await backend.begin()
        return backend
    }

    private let stream: AsyncStream<AnalyzerInput>
    private let sink: TranscriptSink

    private init(analyzer: SpeechAnalyzer, transcriber: SpeechTranscriber, format: AVAudioFormat,
                 localeIdentifier: String, sink: TranscriptSink) {
        self.analyzer = analyzer
        self.transcriber = transcriber
        self.format = format
        self.localeIdentifier = localeIdentifier
        self.sink = sink
        let (stream, input) = AsyncStream.makeStream(of: AnalyzerInput.self, bufferingPolicy: .unbounded)
        self.stream = stream
        self.input = input
    }

    private func begin() async throws {
        let transcriber = transcriber, sink = sink
        resultsTask = Task {
            do {
                for try await result in transcriber.results {
                    let text = String(result.text.characters)
                    if result.isFinal { await sink.final(text) } else { await sink.volatile(text) }
                }
            } catch {}
        }
        try await analyzer.start(inputSequence: stream)
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        guard let converted = convert(buffer) else { return }
        input.yield(AnalyzerInput(buffer: converted))
    }

    func finish() async {
        input.finish()
        try? await analyzer.finalizeAndFinishThroughEndOfInput()
        await resultsTask?.value
    }

    func cancel() {
        input.finish()
        resultsTask?.cancel()
        let analyzer = analyzer
        Task { await analyzer.cancelAndFinishNow() }
    }

    /// Converts microphone audio to the analyzer's preferred format.
    private func convert(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let from = buffer.format
        if from == format { return buffer }
        if converter == nil || converter?.inputFormat != from {
            converter = AVAudioConverter(from: from, to: format)
            converter?.primeMethod = .none
        }
        guard let converter else { return nil }
        let ratio = format.sampleRate / from.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 16
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }
        var consumed = false
        var error: NSError?
        let status = converter.convert(to: out, error: &error) { _, outStatus in
            if consumed { outStatus.pointee = .noDataNow; return nil }
            consumed = true
            outStatus.pointee = .haveData
            return buffer
        }
        guard status != .error, error == nil, out.frameLength > 0 else { return nil }
        return out
    }
}
