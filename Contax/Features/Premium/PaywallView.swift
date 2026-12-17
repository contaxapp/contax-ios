import StoreKit
import SwiftUI

/// Contax Premium paywall (StoreKit 2 subscription store).
struct PaywallView: View {
    let feature: PremiumFeature?
    @Environment(\.dismiss) private var dismiss
    @State private var showManage = false
    private var premium: PremiumStore { .shared }

    var body: some View {
        NavigationStack {
            Group {
                if premium.isPremium {
                    PremiumActiveView(showManage: $showManage)
                } else if premium.products.isEmpty && !premium.isLoading {
                    // Products couldn't load (offline, unsupported storefront, or no StoreKit config):
                    // keep the pitch and give a way forward instead of StoreKit's blank "Unavailable" page.
                    ScrollView {
                        VStack(spacing: 20) {
                            PaywallMarketing(feature: feature)
                            VStack(spacing: 10) {
                                Label("Subscriptions can't load right now", systemImage: "wifi.exclamationmark")
                                    .font(.headline)
                                Text("Check your connection and try again. If you've subscribed before, you can restore it.")
                                    .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                                HStack {
                                    Button("Try again") { Task { await premium.loadProducts() } }
                                        .prominentButtonStyle()
                                    Button("Restore") { Task { await premium.restore() } }
                                        .glassButtonStyle()
                                }
                            }
                            .card()
                        }
                        .padding()
                    }
                    .background(Color(.systemGroupedBackground))
                } else {
                    SubscriptionStoreView(productIDs: PremiumStore.productIDs) {
                        PaywallMarketing(feature: feature)
                    }
                    .subscriptionStoreControlStyle(.prominentPicker)
                    .subscriptionStoreButtonLabel(.multiline)
                    .storeButton(.visible, for: .restorePurchases)
                    .storeButton(.hidden, for: .cancellation)
                    .subscriptionStorePolicyDestination(url: URL(string: "https://www.apple.com/legal/internet-services/itunes/dev/stdeula/")!, for: .termsOfService)
                    .subscriptionStorePolicyDestination(url: URL(string: "https://www.apple.com/legal/privacy/")!, for: .privacyPolicy)
                    .onInAppPurchaseCompletion { _, _ in
                        await premium.refreshEntitlements()
                    }
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("Close")
                }
            }
            .manageSubscriptionsSheet(isPresented: $showManage)
        }
    }
}

private struct PaywallMarketing: View {
    let feature: PremiumFeature?

    var body: some View {
        VStack(spacing: 18) {
            ZStack {
                Circle().fill(LinearGradient(colors: [.orange, .pink], startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: 76, height: 76)
                Image(systemName: feature?.symbol ?? "crown.fill")
                    .font(.system(size: 32, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .padding(.top, 12)
            .accessibilityHidden(true)

            VStack(spacing: 6) {
                Text("Contax Premium").font(.largeTitle.weight(.bold))
                Text(feature.map { "\($0.title) is part of Premium." } ?? "Powerful tools for people who live by their relationships.")
                    .font(.headline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            if let feature {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: feature.symbol).font(.title2).foregroundStyle(.orange).frame(width: 32)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(feature.title).font(.headline)
                        Text(feature.blurb).font(.subheadline).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                .padding(16)
                .glassSurface(in: RoundedRectangle(cornerRadius: 20, style: .continuous), tint: .orange)
            }

            VStack(alignment: .leading, spacing: 14) {
                ForEach(PremiumFeature.allCases.filter { $0 != feature }) { f in
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: f.symbol).font(.title3).foregroundStyle(.tint).frame(width: 32)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(f.title).font(.subheadline.weight(.semibold))
                            Text(f.blurb).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .padding(.horizontal, 4)

            Label("Your contacts never leave your iCloud.", systemImage: "lock.shield")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 24)
        .padding(.bottom, 8)
    }
}

private struct PremiumActiveView: View {
    @Binding var showManage: Bool

    var body: some View {
        List {
            Section {
                VStack(spacing: 10) {
                    Image(systemName: "crown.fill")
                        .font(.system(size: 44))
                        .foregroundStyle(LinearGradient(colors: [.orange, .pink], startPoint: .top, endPoint: .bottom))
                    Text("You're Premium").font(.title.weight(.bold))
                    Text("Thank you for supporting Contax.").foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .listRowBackground(Color.clear)
            }
            Section("Included") {
                ForEach(PremiumFeature.allCases) { f in
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(f.title)
                            Text(f.blurb).font(.caption).foregroundStyle(.secondary)
                        }
                    } icon: {
                        Image(systemName: f.symbol).foregroundStyle(.orange)
                    }
                }
            }
            Section {
                Button("Manage subscription") { showManage = true }
                Button("Restore purchases") { Task { await PremiumStore.shared.restore() } }
            }
        }
        .navigationTitle("Premium")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Inline lock shown on pushed premium screens (Duplicates, History…).
struct PremiumFeatureLockView: View {
    let feature: PremiumFeature

    var body: some View {
        ContentUnavailableView {
            Label(feature.title, systemImage: feature.symbol)
        } description: {
            Text(feature.blurb)
        } actions: {
            Button {
                AppRouter.shared.sheet = .paywall(feature)
            } label: {
                Label("Unlock with Premium", systemImage: "crown.fill")
            }
            .prominentButtonStyle()
            .controlSize(.large)
        }
    }
}
