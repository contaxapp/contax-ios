import DeviceCheck
import FirebaseAppCheck
import FirebaseCore
import Foundation
import StoreKit

/// Contax's only cloud touchpoints:
///  - **Gemini** via Firebase AI Logic, protected by Firebase App Check (App Attest). Firebase is used for nothing else.
///  - **Backend functions** (Exa people search, future ones) on the Contax Cloudflare Worker, which verifies
///    Apple DeviceCheck + the signed Premium transaction and holds third-party API keys.
/// Without GoogleService-Info.plist / a Worker URL, Contax runs fully on-device and these report unavailable.
enum ContaxCloud {
    private(set) static var firebaseConfigured = false

    /// Worker base URL; overridable for development via UserDefaults "contaxWorkerURL".
    static var workerURL: URL {
        URL(string: UserDefaults.standard.string(forKey: "contaxWorkerURL") ?? "https://contax-enrich.arpitbansal.workers.dev")!
    }

    static func configure() {
        guard !firebaseConfigured, Bundle.main.path(forResource: "GoogleService-Info", ofType: "plist") != nil else { return }
        AppCheck.setAppCheckProviderFactory(ContaxAppCheckFactory())
        FirebaseApp.configure()
        firebaseConfigured = true
    }

    enum CloudError: LocalizedError {
        case notConfigured, notPremium, quotaExceeded, deviceNotVerified, upstream, badRequest, other(String)
        var errorDescription: String? {
            switch self {
            case .notConfigured: "Cloud features aren't set up in this build."
            case .notPremium: "Web lookups are part of Contax Premium."
            case .quotaExceeded: "You've used today's web lookups. More tomorrow."
            case .deviceNotVerified: "Couldn't verify this device. Try again later."
            case .upstream: "The search service is having trouble. Try again soon."
            case .badRequest: "That search couldn't be run."
            case .other(let m): m
            }
        }
    }

    // MARK: Exa people search (Cloudflare Worker)

    struct PeopleSearchResponse: Decodable {
        struct Result: Decodable, Hashable {
            let title: String?
            let url: String?
            let text: String?
            let highlights: [String]?
            let image: String?
        }
        let results: [Result]
        let remainingToday: Int?
    }

    private struct WorkerError: Decodable { let error: String; let code: String }

    static func peopleSearch(query: String, numResults: Int = 5) async throws -> PeopleSearchResponse {
        // Pre-launch (no App Store products yet): development builds call the Worker without a Premium
        // transaction; the Worker decides via PREMIUM_REQUIRED. Release builds always need one.
        #if DEBUG
        let jws = await premiumTransactionJWS() ?? ""
        #else
        guard let jws = await premiumTransactionJWS() else { throw CloudError.notPremium }
        #endif
        var req = URLRequest(url: workerURL.appendingPathComponent("v1/people"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.setValue(jws, forHTTPHeaderField: "x-app-transaction")
        req.setValue(await deviceToken(), forHTTPHeaderField: "x-device-token")
        req.setValue(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "", forHTTPHeaderField: "x-app-version")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["query": query, "numResults": numResults])
        req.timeoutInterval = 20

        let (data, response) = try await URLSession.shared.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            switch (try? JSONDecoder().decode(WorkerError.self, from: data))?.code {
            case "not_premium": throw CloudError.notPremium
            case "quota_exceeded": throw CloudError.quotaExceeded
            case "device_check_failed": throw CloudError.deviceNotVerified
            case "upstream": throw CloudError.upstream
            case "bad_request": throw CloudError.badRequest
            default: throw CloudError.other("Search failed (\(status))")
            }
        }
        return try JSONDecoder().decode(PeopleSearchResponse.self, from: data)
    }

    /// Apple DeviceCheck token proving a genuine device ("simulator" where unsupported).
    static func deviceToken() async -> String {
        guard DCDevice.current.isSupported, let token = try? await DCDevice.current.generateToken() else { return "simulator" }
        return token.base64EncodedString()
    }

    /// The signed App Store transaction proving an active Premium subscription.
    static func premiumTransactionJWS() async -> String? {
        for await result in Transaction.currentEntitlements {
            if case .verified(let t) = result, PremiumStore.productIDs.contains(t.productID), t.revocationDate == nil {
                return result.jwsRepresentation
            }
        }
        return nil
    }
}

/// Firebase App Check for Gemini: App Attest on real devices (development builds use Apple's App Attest
/// development environment), debug provider only on the simulator.
final class ContaxAppCheckFactory: NSObject, AppCheckProviderFactory {
    func createProvider(with app: FirebaseApp) -> AppCheckProvider? {
        #if targetEnvironment(simulator)
        return AppCheckDebugProvider(app: app)
        #else
        return AppAttestProvider(app: app)
        #endif
    }
}
