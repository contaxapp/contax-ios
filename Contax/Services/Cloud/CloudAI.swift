import FirebaseAI
import FirebaseCore
import Foundation

/// Gemini via Firebase AI Logic — the *fallback* tier of Contax intelligence.
/// Used only when on-device intelligence can't do the job (no Apple Intelligence on this device,
/// or a task too large for the on-device model), and only after the user opts in.
/// Requests are protected by Firebase App Check (App Attest), so no API key ships in the app.
enum CloudAI {
    /// Model is overridable for testing via UserDefaults "geminiModel".
    static var modelName: String { UserDefaults.standard.string(forKey: "geminiModel") ?? "gemini-3.8-flash" }

    /// User consent for sending minimal context to Gemini (Settings → Intelligence).
    static var userEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: "cloudAIEnabled") }
        set { UserDefaults.standard.set(newValue, forKey: "cloudAIEnabled") }
    }

    @MainActor
    static var isAvailable: Bool {
        ContaxCloud.firebaseConfigured && userEnabled && PremiumStore.shared.isPremium
    }

    enum AIError: LocalizedError {
        case unavailable, emptyResponse, decoding
        var errorDescription: String? {
            switch self {
            case .unavailable: "Advanced AI is off. Turn it on in Settings → Intelligence."
            case .emptyResponse: "The AI didn't return anything. Try again."
            case .decoding: "The AI's answer couldn't be read. Try again."
            }
        }
    }

    private static func model(system: String, schema: Schema?) -> GenerativeModel {
        let ai = FirebaseAI.firebaseAI(backend: .googleAI())
        let config: GenerationConfig = if let schema {
            GenerationConfig(temperature: 0.4, responseMIMEType: "application/json", responseSchema: schema)
        } else {
            GenerationConfig(temperature: 0.6)
        }
        return ai.generativeModel(modelName: modelName, generationConfig: config, systemInstruction: ModelContent(role: "system", parts: system))
    }

    /// Free-text generation.
    @MainActor
    static func text(system: String, prompt: String) async throws -> String {
        guard isAvailable else { throw AIError.unavailable }
        let response = try await model(system: system, schema: nil).generateContent(prompt)
        guard let text = response.text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { throw AIError.emptyResponse }
        return text
    }

    /// Structured generation decoded into `T` using a JSON response schema.
    @MainActor
    static func json<T: Decodable>(_ type: T.Type, system: String, prompt: String, schema: Schema) async throws -> T {
        guard isAvailable else { throw AIError.unavailable }
        let response = try await model(system: system, schema: schema).generateContent(prompt)
        guard let text = response.text, let data = text.data(using: .utf8) else { throw AIError.emptyResponse }
        do { return try JSONDecoder().decode(T.self, from: data) } catch { throw AIError.decoding }
    }
}
