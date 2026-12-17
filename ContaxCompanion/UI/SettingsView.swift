import SwiftUI

struct CompanionSettingsView: View {
    @ObservedObject var model: CompanionModel
    @Environment(\.openWindow) private var openWindow
    @State private var confirmDelete = false
    @State private var deletedCount: Int?
    @State private var pendingLevel: DataLevel?

    var body: some View {
        Form {
            Section("Sources") {
                ForEach(CompanionSource.allCases) { s in
                    Toggle(isOn: Binding(
                        get: { model.enabled.contains(s) },
                        set: { on in if on { model.enabled.insert(s) } else { model.enabled.remove(s) } }
                    )) {
                        SourceRow(source: s, status: model.status[s] ?? .init())
                    }
                }
                Text("WhatsApp for Mac only has messages from around when it was linked to your phone. Older history comes from a one-time chat export in Contax on iPhone.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Scanning") {
                Picker("Look back", selection: $model.lookback) {
                    ForEach(Lookback.allCases) { Text($0.title).tag($0) }
                }
                Toggle("Pause scanning", isOn: $model.isPaused)
                Toggle("Open at login", isOn: Binding(get: { model.launchAtLogin }, set: { model.setLaunchAtLogin($0) }))
                LabeledContent("Schedule", value: "Every 30 minutes and when your Mac wakes")
                LabeledContent("Full Disk Access") {
                    if model.hasFullDiskAccess {
                        Label("Allowed", systemImage: "checkmark.circle.fill").foregroundStyle(CompanionTheme.emerald)
                    } else {
                        Button("Open System Settings") { FullDiskAccess.openSettings() }
                    }
                }
            }

            Section {
                DataLevelPicker(model: model, pending: $pendingLevel)
                MessageLevelDetails(model: model)
            } header: {
                Text("Message insights")
            } footer: {
                Text("Runs after each scan, at most once an hour per person, closest people first. Uses " + InsightRuntime.processingCopy + ".")
            }

            Section("Privacy") {
                PrivacyPromiseList()
                Text(PrivacyCopy.storage).font(.caption).foregroundStyle(.secondary)
                Button("What Contax can see…") { openWindow(id: "privacy"); NSApp.activate() }
                Button("Delete Mac-imported history…", role: .destructive) { confirmDelete = true }
                if let deletedCount {
                    Text("Removed \(deletedCount.formatted()) touchpoints.").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 520, height: 720)
        .modifier(LevelChangeConfirmation(model: model, pending: $pendingLevel))
        .onAppear { model.refreshAccess() }
        .confirmationDialog("Delete everything imported from this Mac?", isPresented: $confirmDelete) {
            Button("Delete Mac-imported history", role: .destructive) {
                Task { deletedCount = await model.deleteImportedHistory() }
            }
        } message: {
            Text("Removes every touchpoint that came from Messages, Calls and WhatsApp on a Mac, on all your devices. Your Messages, call history and WhatsApp are not touched. Notes and touchpoints you logged yourself stay. Scanning is paused afterwards; resume it to start again.")
        }
    }
}
