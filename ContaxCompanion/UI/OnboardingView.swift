import SwiftUI

/// Privacy first, then the Full Disk Access ask, then done. Polls until access is granted.
struct OnboardingView: View {
    @ObservedObject var model: CompanionModel
    @Environment(\.dismissWindow) private var dismissWindow
    @State private var step: Step = .privacy
    @State private var pendingLevel: DataLevel?

    enum Step { case privacy, dataLevel, access, done }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            Group {
                switch step {
                case .privacy: privacyStep
                case .dataLevel: dataLevelStep
                case .access: accessStep
                case .done: doneStep
                }
            }
            .padding(28)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(width: 520, height: 600)
        .onAppear {
            model.refreshAccess()
            if model.hasFullDiskAccess && model.onboardingComplete { step = .done }
        }
        .onChange(of: model.hasFullDiskAccess) { _, granted in
            if granted && step == .access { step = .done; finish() }
        }
        .onDisappear { model.stopPollingAccess() }
    }

    private var header: some View {
        HStack(spacing: 14) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 52, height: 52)
            VStack(alignment: .leading, spacing: 2) {
                Text("Contax for Mac").font(.title2.weight(.semibold))
                Text("Keeps “last talked” fresh from Messages, calls and WhatsApp on this Mac.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(20)
    }

    private var privacyStep: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("Your history stays yours").font(.title3.weight(.semibold))
            PrivacyPromiseList()
            SyncedExampleRow()
            Text("Encrypted in transit and at rest by Apple. End-to-end encrypted if you use Advanced Data Protection.")
                .font(.caption).foregroundStyle(.secondary)
            Spacer()
            HStack {
                Button("What Contax can see…") { openPrivacyDetail() }.buttonStyle(.link)
                Spacer()
                Button("Continue") { step = .dataLevel }
                    .keyboardShortcut(.defaultAction)
                    .tint(CompanionTheme.emerald)
            }
        }
    }

    private var dataLevelStep: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("How much should Contax read?").font(.title3.weight(.semibold))
            Text("You can change this anytime in Settings. Metadata only is the default.").font(.callout).foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    DataLevelPicker(model: model, pending: $pendingLevel)
                    if model.messageSettings.level.readsText {
                        Picker("Whose messages", selection: Binding(get: { model.messageSettings.scope }, set: { model.setScope($0) })) {
                            ForEach(InsightScope.allCases) { Text($0.title).tag($0) }
                        }
                        if InsightRuntime.hasLocalModel, model.insightsAvailability != .available {
                            Label("Insights use an open model that runs on this Mac (about 4.3 GB). The model is downloaded once; your messages never leave this Mac.", systemImage: "arrow.down.circle")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        InsightSampleRow()
                    }
                }
            }
            HStack {
                Button("Back") { step = .privacy }
                Spacer()
                Button("Continue") { step = model.hasFullDiskAccess ? .done : .access; if step == .access { model.startPollingAccess() } else { finish() } }
                    .keyboardShortcut(.defaultAction)
                    .tint(CompanionTheme.emerald)
            }
        }
        .modifier(LevelChangeConfirmation(model: model, pending: $pendingLevel))
    }

    private var accessStep: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Allow Full Disk Access").font(.title3.weight(.semibold))
            Text("macOS keeps Messages, call history and WhatsApp's data behind Full Disk Access. With Metadata only, Contax reads just when and with whom you talked; with Insights or Full content, also the text of your messages. Read-only: Contax never changes, sends, deletes or marks anything in Messages, WhatsApp or your call history.")
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 8) {
                stepRow(1, "Click “Open System Settings”.")
                stepRow(2, "Turn on Contax in the Full Disk Access list. If it isn't listed, click + and choose Contax from Applications.")
                stepRow(3, "Come back here. This screen updates by itself.")
            }
            .padding(14)
            .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Waiting for access…").foregroundStyle(.secondary)
            }
            Spacer()
            HStack {
                Button("Back") { step = .dataLevel }
                Spacer()
                Button("Open System Settings") { FullDiskAccess.openSettings() }
                    .keyboardShortcut(.defaultAction)
                    .tint(CompanionTheme.emerald)
            }
        }
        .onAppear { model.startPollingAccess() }
    }

    private var doneStep: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("You're all set", systemImage: "checkmark.seal.fill")
                .font(.title3.weight(.semibold)).foregroundStyle(CompanionTheme.emerald)
            Text("Contax scans every 30 minutes and when your Mac wakes. It lives in the menu bar; open it anytime to scan, pause or see what it found.")
                .fixedSize(horizontal: false, vertical: true)
            Picker("Look back", selection: $model.lookback) {
                ForEach(Lookback.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            Toggle("Open at login", isOn: Binding(get: { model.launchAtLogin }, set: { model.setLaunchAtLogin($0) }))
            Text("WhatsApp for Mac only has messages from around when it was linked. For older WhatsApp history, export a chat from your iPhone into Contax once.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Spacer()
            HStack {
                Spacer()
                Button("Done") { finish(); dismissWindow(id: "onboarding") }
                    .keyboardShortcut(.defaultAction)
                    .tint(CompanionTheme.emerald)
            }
        }
    }

    private func stepRow(_ n: Int, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("\(n)").font(.callout.weight(.bold)).foregroundStyle(.white)
                .frame(width: 20, height: 20).background(CompanionTheme.graphite, in: Circle())
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
    }

    @Environment(\.openWindow) private var openWindow
    private func openPrivacyDetail() { openWindow(id: "privacy"); NSApp.activate() }

    private func finish() {
        guard !model.onboardingComplete else { return }
        model.onboardingComplete = true
        Task { await model.scan(reason: "onboarding") }
    }
}
