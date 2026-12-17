import SwiftUI

/// The menu bar popover.
struct MenuBarView: View {
    @ObservedObject var model: CompanionModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 28, height: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Contax").font(.headline)
                    Text(subtitle).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if model.isScanning { ProgressView().controlSize(.small) }
            }

            if !model.hasFullDiskAccess {
                Button { open("onboarding") } label: {
                    Label("Allow Full Disk Access to start", systemImage: "exclamationmark.lock.fill")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.borderedProminent).tint(CompanionTheme.emerald)
            }

            VStack(spacing: 8) {
                ForEach(CompanionSource.allCases) { s in SourceRow(source: s, status: model.status[s] ?? .init()) }
            }

            if model.messageSettings.level.readsText {
                InsightsStatusRow(model: model, store: model.modelStore)
            }

            HStack {
                Button { Task { await model.scan() } } label: { Label("Scan now", systemImage: "arrow.clockwise") }
                    .disabled(model.isScanning || model.isPaused || !model.hasFullDiskAccess)
                Button { model.isPaused.toggle() } label: {
                    Label(model.isPaused ? "Resume" : "Pause", systemImage: model.isPaused ? "play.fill" : "pause.fill")
                }
                Spacer()
                Menu {
                    Button("Settings…") { openSettings(); NSApp.activate() }
                    Button("Set up again…") { open("onboarding") }
                    Divider()
                    Button("Quit Contax") { NSApp.terminate(nil) }
                } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            }
            .controlSize(.regular)

            Divider()
            PrivacyFooter { open("privacy") }
        }
        .padding(14)
        .frame(width: 340)
        .onAppear { model.refreshAccess() }
    }

    private var subtitle: String {
        if model.isPaused { return "Paused" }
        if model.isScanning { return "Scanning…" }
        if let d = model.lastScan { return "Last scan \(d.formatted(.relative(presentation: .named)))" }
        return "Not scanned yet"
    }

    private func open(_ id: String) { openWindow(id: id); NSApp.activate() }
}

struct SourceRow: View {
    let source: CompanionSource
    let status: SourceStatus

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: source.symbol)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 24, height: 24)
                .background(tint, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(source.title).font(.callout.weight(.medium))
                    Spacer()
                    stateIcon
                }
                Text(status.headline(for: source)).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let d = status.detail { Text(d).font(.caption2).foregroundStyle(.tertiary) }
            }
        }
    }

    private var tint: Color {
        switch status.state {
        case .ok, .scanning, .idle: CompanionTheme.emerald
        default: CompanionTheme.graphite
        }
    }

    @ViewBuilder private var stateIcon: some View {
        switch status.state {
        case .ok: Image(systemName: "checkmark.circle.fill").foregroundStyle(CompanionTheme.emerald)
        case .needsAccess, .formatChanged, .failed: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        default: EmptyView()
        }
    }
}

/// "Insights: 12 of 80 people", the model download, or what the last pass did.
struct InsightsStatusRow: View {
    @ObservedObject var model: CompanionModel
    @ObservedObject var store: InsightModelStore

    var body: some View {
        if let line {
            HStack(spacing: 8) {
                Image(systemName: "sparkles").foregroundStyle(CompanionTheme.emerald).frame(width: 24)
                Text(line).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Spacer()
                if let p = model.insightProgress, p.total > 0 {
                    ProgressView(value: Double(p.done), total: Double(p.total)).frame(width: 60).controlSize(.small)
                } else if case .downloading(let d, let t) = store.state, t > 0 {
                    ProgressView(value: Double(d), total: Double(t)).frame(width: 60).controlSize(.small)
                }
                if InsightRuntime.hasLocalModel { ModelDownloadControls(store: store) }
            }
        }
    }

    static func gb(_ b: Int64) -> String { String(format: "%.1f GB", Double(b) / 1_000_000_000) }

    private var line: String? {
        if let p = model.insightProgress { return "Insights: \(p.done) of \(p.total) people" }
        if case .waitingForModel = model.insightsAvailability {
            switch store.state {
            case .downloading(let d, let t): return "Downloading insights model… \(Self.gb(d)) of \(Self.gb(t))"
            case .paused(let d, let t): return "Insights model paused at \(Self.gb(d)) of \(Self.gb(t))"
            case .failed(let why): return why
            default: return "Insights will start after the model downloads"
            }
        }
        if let why = model.insightsAvailability.reason { return "Insights: \(why)" }
        if model.isProcessingMessages { return "Insights: reading messages…" }
        guard let r = model.lastInsightsReport else { return nil }
        if r.peopleDue == 0 { return "Insights: up to date" }
        var s = "Insights: \(r.peopleProcessed) of \(r.peopleDue) people · \(r.factsAdded) new notes"
        if r.peopleFailed > 0 { s += " · \(r.peopleFailed) to retry" }
        return s
    }
}

/// Download / pause / resume / cancel buttons for the insights model.
struct ModelDownloadControls: View {
    @ObservedObject var store: InsightModelStore

    var body: some View {
        switch store.state {
        case .downloading:
            Button { store.pause() } label: { Image(systemName: "pause.circle") }.buttonStyle(.borderless).help("Pause download")
            Button { store.cancel() } label: { Image(systemName: "xmark.circle") }.buttonStyle(.borderless).help("Cancel and delete the partial download")
        case .paused, .failed:
            Button { store.download() } label: { Image(systemName: "arrow.down.circle") }.buttonStyle(.borderless).help("Resume download")
            Button { store.cancel() } label: { Image(systemName: "xmark.circle") }.buttonStyle(.borderless).help("Cancel and delete the partial download")
        case .notDownloaded:
            Button { store.download() } label: { Image(systemName: "arrow.down.circle") }.buttonStyle(.borderless).help("Download the insights model")
        case .ready:
            EmptyView()
        }
    }
}
