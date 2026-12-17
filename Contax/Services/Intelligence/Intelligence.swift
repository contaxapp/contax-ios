import FirebaseAI
import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

// MARK: - Sources & tasks

/// Where a result came from — shown as a tiny badge so users always know.
enum IntelligenceSource: String, Equatable, Sendable {
    /// Apple's on-device language model (iOS 26 / Apple Intelligence).
    case onDevice
    /// Apple NaturalLanguage / Vision frameworks or Contax's own rules — also fully on-device.
    case rules
    /// Google Gemini via Firebase AI Logic (opt-in, Premium).
    case cloud

    var isOnDevice: Bool { self != .cloud }
    var badgeTitle: String { self == .cloud ? "Gemini" : "On-device" }
    var badgeSymbol: String { self == .cloud ? "cloud" : "iphone" }
}

/// A value plus where it came from.
struct Intelligent<Value> {
    let value: Value
    let source: IntelligenceSource
}

/// Every AI-backed task in Contax, with what (if anything) it may send to the cloud.
enum IntelligenceTask: String, CaseIterable, Identifiable, Sendable {
    case parseContact, conversationStarters, extractUpdates, memorySearch, profileExtraction
    case factSuggestions, noteCleanup, relationshipBrief, drafting, smartGroups, circleSuggestions
    case askContax, narrative, webQueryRewrite

    var id: String { rawValue }

    var title: String {
        switch self {
        case .parseContact: "Quick add from text"
        case .conversationStarters: "Conversation starters"
        case .extractUpdates: "Updates from your notes"
        case .memorySearch: "Ask your network (search)"
        case .profileExtraction: "Reading web profiles"
        case .factSuggestions: "Things-to-remember suggestions"
        case .noteCleanup: "Note clean-up"
        case .relationshipBrief: "Relationship briefs"
        case .drafting: "Write it for me"
        case .smartGroups: "Smart groups from a sentence"
        case .circleSuggestions: "Circle suggestions"
        case .askContax: "Ask Contax"
        case .narrative: "Year in People & insights stories"
        case .webQueryRewrite: "Web people search"
        }
    }

    /// Plain-language description of what's sent to Gemini (shown in consent + settings).
    var cloudPayload: String {
        switch self {
        case .parseContact: "The text you typed, without phone numbers or emails"
        case .conversationStarters, .relationshipBrief: "The person's first name, work, city, how you met and short note excerpts"
        case .extractUpdates, .noteCleanup, .factSuggestions: "The note you wrote, without phone numbers or emails"
        case .memorySearch: "Your question and the names of your companies, cities and groups"
        case .profileExtraction: "The public profile text already fetched from the web"
        case .drafting: "First names and the context needed for the message"
        case .smartGroups: "Your sentence and the list of available filters"
        case .circleSuggestions: "First names, how often you talk and short note excerpts"
        case .askContax: "Your question and short summaries of the most relevant people (names, work, city)"
        case .narrative: "Counts and first names from your year — never contact details"
        case .webQueryRewrite: "Your search text"
        }
    }

    /// Tasks where a bigger model clearly beats the on-device one when context is large.
    var isAdvanced: Bool { [.askContax, .narrative].contains(self) }
}

enum IntelligenceTier: Equatable { case onDeviceModel, cloud, rules }

// MARK: - Facade

enum Intelligence {
    /// Rough character budget the on-device model handles comfortably (~4k tokens context).
    static let onDeviceContextBudget = 6_000

    static var onDeviceModelAvailable: Bool { ContactParser.isModelAvailable }

    @MainActor static var cloudAvailable: Bool { CloudAI.isAvailable }

    /// Ordered plan of tiers to try. Pure and testable.
    static func plan(for task: IntelligenceTask, modelAvailable: Bool, cloudAvailable: Bool, contextChars: Int = 0) -> [IntelligenceTier] {
        var tiers: [IntelligenceTier] = []
        let tooBigForDevice = contextChars > onDeviceContextBudget
        if task.isAdvanced && tooBigForDevice && cloudAvailable {
            tiers = [.cloud, .onDeviceModel]
        } else {
            tiers = [.onDeviceModel, .cloud]
        }
        tiers.removeAll { ($0 == .onDeviceModel && !modelAvailable) || ($0 == .cloud && !cloudAvailable) }
        tiers.append(.rules)
        return tiers
    }

    /// Runs a task through its tiers. `onDevice`/`cloud` may be nil when a tier doesn't apply;
    /// failures fall through to the next tier, and `rules` always answers.
    @MainActor
    static func run<T>(
        _ task: IntelligenceTask,
        contextChars: Int = 0,
        onDevice: (() async throws -> T)? = nil,
        cloud: (() async throws -> T)? = nil,
        accept: (T) -> Bool = { _ in true },
        rules: () -> T
    ) async -> Intelligent<T> {
        for tier in plan(for: task, modelAvailable: onDeviceModelAvailable && onDevice != nil, cloudAvailable: cloudAvailable && cloud != nil, contextChars: contextChars) {
            switch tier {
            case .onDeviceModel:
                if let onDevice, let v = try? await onDevice(), accept(v) { return Intelligent(value: v, source: .onDevice) }
            case .cloud:
                if let cloud, let v = try? await cloud(), accept(v) { return Intelligent(value: v, source: .cloud) }
            case .rules:
                return Intelligent(value: rules(), source: .rules)
            }
        }
        return Intelligent(value: rules(), source: .rules)
    }
}

// MARK: - On-device model helpers

enum OnDeviceLLM {
    enum LLMError: Error { case unavailable }

    /// Free-text generation with Apple's on-device model (iOS 26+). Throws when unavailable.
    static func text(instructions: String, prompt: String) async throws -> String {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, macOS 26.0, *), ContactParser.isModelAvailable {
            let session = LanguageModelSession(instructions: instructions)
            let r = try await session.respond(to: prompt)
            let out = r.content.trimmingCharacters(in: .whitespacesAndNewlines)
            if out.isEmpty { throw LLMError.unavailable }
            return out
        }
        #endif
        throw LLMError.unavailable
    }
}

// MARK: - Cloud helpers (Gemini via Firebase AI Logic)

enum CloudLLM {
    /// Free text; the prompt is always redacted first.
    @MainActor
    static func text(system: String, prompt: String, redact: Bool = true) async throws -> String {
        try await CloudAI.text(system: system, prompt: redact ? Redactor.redact(prompt) : prompt)
    }

    /// A JSON array of strings, e.g. openers or drafts.
    @MainActor
    static func strings(system: String, prompt: String, redact: Bool = true) async throws -> [String] {
        struct Box: Decodable { let items: [String] }
        let schema = Schema.object(properties: ["items": .array(items: .string())])
        return try await CloudAI.json(Box.self, system: system, prompt: redact ? Redactor.redact(prompt) : prompt, schema: schema).items
    }
}

// MARK: - Redaction

/// Strips contact details before anything is sent to the cloud.
enum Redactor {
    private static let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.phoneNumber.rawValue | NSTextCheckingResult.CheckingType.address.rawValue)

    static func redact(_ text: String) -> String {
        var out = text.replacing(/[A-Z0-9a-z._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}/, with: "[email]")
        if let detector {
            let ns = out as NSString
            let matches = detector.matches(in: out, range: NSRange(location: 0, length: ns.length))
            for m in matches.reversed() {
                let replacement = m.resultType == .phoneNumber ? "[phone]" : "[address]"
                out = (out as NSString).replacingCharacters(in: m.range, with: replacement)
            }
        }
        // Long digit runs the detector may miss (international numbers without separators).
        out = out.replacing(/\+?\d[\d\s\-().]{7,}\d/, with: "[phone]")
        return out
    }
}
