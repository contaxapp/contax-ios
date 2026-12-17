import SwiftUI

/// Settings → Intelligence. A set of Sections for the Settings screen to embed.
struct IntelligenceSettingsSection: View {
    @State private var cloudEnabled = CloudAI.userEnabled
    @State private var showConsent = false
    @State private var cacheSize = SemanticIndex.shared.cacheSizeDescription
    @Environment(PremiumStore.self) private var premium

    private var appleIntelligenceStatus: (String, String, Color) {
        if Intelligence.onDeviceModelAvailable { return ("Apple Intelligence is on", "checkmark.circle.fill", .green) }
        if #available(iOS 26.0, *) { return ("Apple Intelligence is off or still downloading", "exclamationmark.circle", .orange) }
        return ("This iPhone uses Contax's on-device language tools", "iphone", .secondary)
    }

    private var cloudTitle: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Advanced AI")
            Text("Powered by Gemini").font(.caption).foregroundStyle(.secondary)
        }
    }

    var body: some View {
        Section {
            let status = appleIntelligenceStatus
            Label(status.0, systemImage: status.1).foregroundStyle(status.2)
            Label("Semantic search, entity recognition and photo smarts always run on your iPhone.", systemImage: "cpu")
                .font(.footnote).foregroundStyle(.secondary)
        } header: {
            Text("On-device intelligence")
        }

        Section {
            if !ContaxCloud.firebaseConfigured {
                // Not configured in this version: no toggle to tease, just a clear explanation.
                HStack(spacing: 12) {
                    cloudTitle
                    Spacer(minLength: 8)
                    Text("Coming soon")
                        .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(Color(.tertiarySystemFill), in: Capsule())
                }
            } else if !premium.isPremium {
                HStack(spacing: 12) {
                    cloudTitle
                    Spacer(minLength: 8)
                    PremiumBadge()
                }
                Button("Unlock with Premium") { AppRouter.shared.sheet = .paywall(.advancedAI) }
            } else {
                Toggle(isOn: Binding(get: { cloudEnabled }, set: { on in
                    if on { showConsent = true } else { CloudAI.userEnabled = false; cloudEnabled = false }
                })) { cloudTitle }
            }
            DisclosureGroup("What would be sent, by feature") {
                ForEach(IntelligenceTask.allCases.filter { $0 != .webQueryRewrite }) { t in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(t.title).font(.subheadline.weight(.medium))
                        Text(t.cloudPayload).font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)
                }
            }
        } header: {
            Text("Cloud fallback")
        } footer: {
            Text(ContaxCloud.firebaseConfigured
                 ? "Used only when on-device intelligence can't do the job. Phone numbers, emails and addresses are always removed first."
                 : "Advanced AI is on its way. Smart search, suggestions and drafting already work on your iPhone.")
        }

        Section {
            Button("Rebuild semantic search") {
                SemanticIndex.shared.deleteCache()
                SemanticIndex.shared.refresh(people: DataStore.allPeople(in: PersistenceController.shared.viewContext))
                cacheSize = SemanticIndex.shared.cacheSizeDescription
            }
            Button("Delete cached embeddings (\(cacheSize))", role: .destructive) {
                SemanticIndex.shared.deleteCache()
                cacheSize = SemanticIndex.shared.cacheSizeDescription
            }
        } footer: {
            Text("Search vectors are computed on this iPhone and never synced.")
        }
        .sheet(isPresented: $showConsent, onDismiss: { cloudEnabled = CloudAI.userEnabled }) {
            GeminiConsentSheet { cloudEnabled = true }
        }
    }
}
