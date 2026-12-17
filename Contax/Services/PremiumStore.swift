import Foundation
import Observation
import StoreKit

enum PremiumFeature: String, CaseIterable, Identifiable {
    case cardScanning, duplicates, history, conferenceMode, sharing, insights, enrichment, advancedAI
    var id: String { rawValue }

    var title: String {
        switch self {
        case .cardScanning: "Business card scanning"
        case .duplicates: "Duplicate cleanup"
        case .history: "Edit history"
        case .conferenceMode: "Conference Mode"
        case .sharing: "Share with your team"
        case .insights: "Detailed insights"
        case .enrichment: "Web updates"
        case .advancedAI: "Advanced AI"
        }
    }

    var symbol: String {
        switch self {
        case .cardScanning: "camera.viewfinder"
        case .duplicates: "person.2.badge.gearshape.fill"
        case .history: "clock.arrow.circlepath"
        case .conferenceMode: "ticket.fill"
        case .sharing: "person.3.sequence.fill"
        case .insights: "chart.xyaxis.line"
        case .enrichment: "globe.badge.chevron.backward"
        case .advancedAI: "brain.head.profile"
        }
    }

    var blurb: String {
        switch self {
        case .cardScanning: "Scan one or many cards. Text is read on-device and the card photo is kept with the contact."
        case .duplicates: "Find and merge duplicates across every source in a couple of taps."
        case .history: "See how each contact changed over time and restore any version."
        case .conferenceMode: "Meeting lots of people? Everyone you add is tagged with the event automatically."
        case .sharing: "Share people and groups with family or colleagues through iCloud. Updates sync for everyone."
        case .insights: "Understand how your network grows and who you're keeping up with."
        case .enrichment: "Spot new jobs, titles and moves from people's public profiles. You approve every change."
        case .advancedAI: "When on-device intelligence isn't enough, Gemini answers questions about your network, writes drafts and briefs. Only what's needed is sent."
        }
    }
}

/// StoreKit 2 subscription state for Contax Premium.
@MainActor
@Observable
final class PremiumStore {
    static let shared = PremiumStore()

    static let monthlyID = "app.contax.premium.monthly"
    static let yearlyID = "app.contax.premium.yearly"
    static let productIDs = [monthlyID, yearlyID]
    static let groupID = "C0DE7A11"

    var products: [Product] = []
    var purchasedIDs: Set<String> = []
    var isLoading = false
    var lastError: String?

    #if DEBUG
    var debugUnlock: Bool {
        get { UserDefaults.standard.bool(forKey: "debugPremium") }
        set { UserDefaults.standard.set(newValue, forKey: "debugPremium"); objectWillChangeHack.toggle() }
    }
    private var objectWillChangeHack = false
    #endif

    var isPremium: Bool {
        #if DEBUG
        _ = objectWillChangeHack
        if debugUnlock { return true }
        #endif
        return !purchasedIDs.isEmpty
    }

    private var updatesTask: Task<Void, Never>?

    func start() {
        guard updatesTask == nil else { return }
        updatesTask = Task.detached { [weak self] in
            for await result in Transaction.updates {
                if case .verified(let t) = result { await t.finish() }
                await self?.refreshEntitlements()
            }
        }
        Task {
            await loadProducts()
            await refreshEntitlements()
        }
    }

    func loadProducts() async {
        isLoading = true
        defer { isLoading = false }
        do {
            products = try await Product.products(for: Self.productIDs).sorted { $0.price < $1.price }
        } catch {
            lastError = error.localizedDescription
        }
    }

    func refreshEntitlements() async {
        var ids: Set<String> = []
        for await result in Transaction.currentEntitlements {
            if case .verified(let t) = result, t.revocationDate == nil, Self.productIDs.contains(t.productID) {
                ids.insert(t.productID)
            }
        }
        purchasedIDs = ids
    }

    @discardableResult
    func purchase(_ product: Product) async -> Bool {
        do {
            let result = try await product.purchase()
            switch result {
            case .success(let verification):
                if case .verified(let t) = verification {
                    await t.finish()
                    await refreshEntitlements()
                    return true
                }
            case .pending, .userCancelled: break
            @unknown default: break
            }
        } catch {
            lastError = error.localizedDescription
        }
        return false
    }

    func restore() async {
        try? await AppStore.sync()
        await refreshEntitlements()
    }
}
