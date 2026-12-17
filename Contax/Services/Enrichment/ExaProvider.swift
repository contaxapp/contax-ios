import Foundation
import Security

// MARK: - Provider abstraction

struct EnrichmentCandidate: Identifiable, Hashable {
    var id: String { url }
    let title: String
    let url: String
    let text: String
    let highlights: [String]
    var image: String? = nil
}

enum EnrichmentError: Error, Equatable {
    case notConfigured
    case quotaExceeded
    case notPremium
    case deviceCheckFailed
    case upstream
    case network(String)
    case badResponse

    var friendlyMessage: String {
        switch self {
        case .notConfigured: "Web updates aren't set up yet."
        case .quotaExceeded: "You've used today's web lookups. More tomorrow."
        case .notPremium: "Web updates are part of Contax Premium."
        case .deviceCheckFailed: "We couldn't verify this device. Try again in a moment."
        case .upstream: "The people search service is having trouble. Try again soon."
        case .network(let m): "Couldn't reach the web lookup service. \(m)"
        case .badResponse: "Got an unexpected answer from the web lookup service."
        }
    }
}

protocol EnrichmentProvider {
    func searchPeople(query: String, numResults: Int) async throws -> [EnrichmentCandidate]
}

// MARK: - Wire formats

struct ExaSearchResponse: Decodable {
    struct Result: Decodable {
        let title: String?
        let url: String
        let text: String?
        let highlights: [String]?
        let author: String?
    }
    let results: [Result]
}

struct EnrichmentErrorBody: Decodable {
    let error: String?
    let code: String?
}

enum ExaResponseParser {
    /// Parses a proxy/Exa response body. Error bodies (`{"error","code"}`) map to `EnrichmentError`.
    static func parse(data: Data, status: Int) throws -> [EnrichmentCandidate] {
        if !(200..<300).contains(status) || (try? JSONDecoder().decode(ExaSearchResponse.self, from: data)) == nil {
            if let body = try? JSONDecoder().decode(EnrichmentErrorBody.self, from: data), body.code != nil || body.error != nil {
                throw error(forCode: body.code, status: status)
            }
            if !(200..<300).contains(status) { throw error(forCode: nil, status: status) }
            throw EnrichmentError.badResponse
        }
        let decoded = try JSONDecoder().decode(ExaSearchResponse.self, from: data)
        return decoded.results.map {
            EnrichmentCandidate(title: $0.title ?? $0.author ?? "", url: $0.url, text: $0.text ?? "", highlights: $0.highlights ?? [])
        }
    }

    static func error(forCode code: String?, status: Int) -> EnrichmentError {
        switch code {
        case "quota_exceeded": return .quotaExceeded
        case "not_premium": return .notPremium
        case "device_check_failed": return .deviceCheckFailed
        case "upstream": return .upstream
        default:
            switch status {
            case 402: return .notPremium
            case 429: return .quotaExceeded
            case 403: return .deviceCheckFailed
            default: return .upstream
            }
        }
    }
}

// MARK: - Exa via the Contax Worker (release) or a developer key (DEBUG only)

/// Release path: `ContaxCloud.peopleSearch` (Cloudflare Worker: DeviceCheck + Premium transaction + daily quota;
/// the Worker pins category=people and contents). DEBUG builds can call Exa directly with a personal key.
struct ExaProvider: EnrichmentProvider {
    func searchPeople(query: String, numResults: Int = 5) async throws -> [EnrichmentCandidate] {
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "enrichmentUseOwnKey"), let key = Keychain.read("exaAPIKey"), !key.isEmpty {
            return try await Self.direct(query: query, numResults: numResults, key: key)
        }
        #endif
        do {
            let response = try await ContaxCloud.peopleSearch(query: query, numResults: numResults)
            return response.results.compactMap { r in
                guard let url = r.url else { return nil }
                return EnrichmentCandidate(title: r.title ?? "", url: url, text: r.text ?? "", highlights: r.highlights ?? [], image: r.image)
            }
        } catch let e as ContaxCloud.CloudError {
            throw Self.map(e)
        } catch {
            throw EnrichmentError.network(error.localizedDescription)
        }
    }

    static func map(_ e: ContaxCloud.CloudError) -> EnrichmentError {
        switch e {
        case .notConfigured: .notConfigured
        case .notPremium: .notPremium
        case .quotaExceeded: .quotaExceeded
        case .deviceNotVerified: .deviceCheckFailed
        case .upstream: .upstream
        case .badRequest: .badResponse
        case .other(let m): .network(m)
        }
    }

    #if DEBUG
    /// Developer fallback straight to `https://api.exa.ai/search`.
    static func direct(query: String, numResults: Int, key: String) async throws -> [EnrichmentCandidate] {
        var request = URLRequest(url: URL(string: "https://api.exa.ai/search")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 25
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(key, forHTTPHeaderField: "x-api-key")
        let body: [String: Any] = [
            "query": query, "category": "people", "type": "auto", "numResults": numResults,
            "contents": ["text": ["maxCharacters": 4000], "highlights": true],
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            return try ExaResponseParser.parse(data: data, status: (response as? HTTPURLResponse)?.statusCode ?? 0)
        } catch let e as EnrichmentError {
            throw e
        } catch {
            throw EnrichmentError.network(error.localizedDescription)
        }
    }
    #endif
}

// MARK: - Keychain

enum Keychain {
    static let service = "app.contax.ios"

    static func save(_ value: String, for key: String) {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: key]
        SecItemDelete(base as CFDictionary)
        guard !value.isEmpty else { return }
        var add = base
        add[kSecValueData as String] = Data(value.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }

    static func read(_ key: String) -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: key, kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
