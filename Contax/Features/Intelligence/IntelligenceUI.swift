import SwiftUI

/// Tiny "On-device" / "Gemini" provenance badge.
struct IntelligenceBadge: View {
    let source: IntelligenceSource

    var body: some View {
        Label(source.badgeTitle, systemImage: source.badgeSymbol)
            .font(.caption2.weight(.semibold))
            .labelStyle(.titleAndIcon)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .foregroundStyle(source == .cloud ? Color.blue : Color.secondary)
            .background((source == .cloud ? Color.blue : Color.secondary).opacity(0.12), in: Capsule())
            .accessibilityLabel(source == .cloud ? "Written with Gemini" : "Made on this iPhone")
    }
}

/// Placeholder lines that shimmer while the model thinks.
struct ThinkingShimmer: View {
    var lines = 2
    @State private var phase: CGFloat = -1
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(0..<lines, id: \.self) { i in
                RoundedRectangle(cornerRadius: 5)
                    .fill(Color(.tertiarySystemFill))
                    .frame(height: 12)
                    .frame(maxWidth: i == lines - 1 ? 180 : .infinity, alignment: .leading)
            }
        }
        .overlay {
            if !reduceMotion {
                GeometryReader { g in
                    LinearGradient(colors: [.clear, .white.opacity(0.45), .clear], startPoint: .leading, endPoint: .trailing)
                        .frame(width: g.size.width * 0.5)
                        .offset(x: phase * g.size.width)
                }
                .mask(VStack(alignment: .leading, spacing: 8) {
                    ForEach(0..<lines, id: \.self) { _ in RoundedRectangle(cornerRadius: 5).frame(height: 12) }
                })
            }
        }
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.linear(duration: 1.3).repeatForever(autoreverses: false)) { phase = 1.5 }
        }
        .accessibilityLabel("Thinking")
    }
}

/// First-use consent for sending a task's context to Gemini.
struct GeminiConsentSheet: View {
    var task: IntelligenceTask? = nil
    var onEnable: () -> Void = {}
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 40, weight: .semibold))
                        .foregroundStyle(.tint)
                        .symbolEffect(.bounce, value: true)
                    Text("Advanced AI with Gemini").font(.title2.weight(.bold))
                    Text("Contax does as much as possible on your iPhone. For tasks it can't do well on-device, it can ask Google's Gemini. Turn it off anytime.")
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 10) {
                        Label("Phone numbers, emails and addresses are removed before anything is sent.", systemImage: "eye.slash")
                        Label("Only the context a task needs is sent — never your whole address book.", systemImage: "scope")
                        Label("Nothing is stored by Contax. Requests are verified by Apple App Attest.", systemImage: "checkmark.shield")
                    }
                    .font(.subheadline)
                    if let task {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("For \(task.title.lowercased())").font(.footnote.weight(.semibold))
                            Text("Sent: \(task.cloudPayload).").font(.footnote).foregroundStyle(.secondary)
                        }
                        .card(padding: 12, radius: 14)
                    }
                    if !PremiumStore.shared.isPremium {
                        Label("Advanced AI is part of Contax Premium.", systemImage: "crown.fill").font(.footnote).foregroundStyle(.orange)
                    }
                }
                .padding(24)
            }
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 10) {
                    Button {
                        if PremiumStore.shared.isPremium {
                            CloudAI.userEnabled = true
                            onEnable()
                            dismiss()
                        } else {
                            dismiss()
                            AppRouter.shared.sheet = .paywall(.advancedAI)
                        }
                    } label: {
                        Text(PremiumStore.shared.isPremium ? "Turn on Advanced AI" : "See Premium").frame(maxWidth: .infinity)
                    }
                    .prominentButtonStyle()
                    .controlSize(.large)
                    Button("Not now") { dismiss() }
                }
                .padding()
            }
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .presentationDetents([.large])
    }
}

/// "Write it for me" — drafts with the best available tier and hands the text back.
struct WriteItForMeButton: View {
    let kind: DraftKind
    let person: Person
    var title = "Write it for me"
    let onDraft: (String) -> Void
    @State private var working = false
    @State private var source: IntelligenceSource?

    var body: some View {
        HStack(spacing: 8) {
            Button {
                working = true
                Task {
                    let r = await Drafter.draft(kind, for: person, me: DataStore.me(in: PersistenceController.shared.viewContext))
                    source = r.source
                    onDraft(r.value)
                    working = false
                }
            } label: {
                if working {
                    HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Writing…") }
                } else {
                    Label(title, systemImage: "wand.and.stars")
                }
            }
            .glassButtonStyle()
            .disabled(working)
            .sensoryFeedback(.success, trigger: source)
            if let source { IntelligenceBadge(source: source) }
        }
    }
}

