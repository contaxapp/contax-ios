import CoreData
import SwiftUI

/// Conference Mode (premium): everyone added while it's on is tagged with the event.
struct ConferenceSheet: View {
    var body: some View {
        if PremiumStore.shared.isPremium {
            ConferenceModeView()
        } else {
            PaywallView(feature: .conferenceMode)
        }
    }
}

private struct ConferenceModeView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.managedObjectContext) private var ctx
    @State private var name = ""
    @State private var date = Date.now
    @FocusState private var nameFocused: Bool

    @FetchRequest(
        sortDescriptors: [NSSortDescriptor(key: "eventDate", ascending: false), NSSortDescriptor(key: "createdAt", ascending: false)],
        predicate: NSPredicate(format: "kindRaw == %d", GroupKind.event.rawValue))
    private var events: FetchedResults<ContactGroup>

    private var conference: ConferenceMode { .shared }
    private var router: AppRouter { .shared }

    var body: some View {
        NavigationStack {
            List {
                if let active = conference.activeGroup {
                    activeSection(active)
                } else {
                    startSection
                }
                let past = events.filter { $0.objectID != conference.activeGroup?.objectID }
                if !past.isEmpty {
                    Section("Past events") {
                        ForEach(past) { g in
                            HStack(spacing: 12) {
                                GroupIcon(group: g, size: 36)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(g.displayName).font(.body.weight(.medium))
                                    Text(eventDetail(g)).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("Resume") {
                                    conference.resume(g)
                                    router.show(toast: "Conference Mode on · \(g.displayName)")
                                }
                                .glassButtonStyle()
                                .controlSize(.small)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Conference Mode")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .presentationDetents([.medium, .large])
    }

    @ViewBuilder
    private func activeSection(_ group: ContactGroup) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    GroupIcon(group: group, size: 48)
                    VStack(alignment: .leading, spacing: 2) {
                        Label("Active", systemImage: "dot.radiowaves.left.and.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.purple)
                        Text(group.displayName).font(.title3.weight(.semibold))
                        Text("\(group.memberCount) \(group.memberCount == 1 ? "person" : "people") added").font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                GlassGroup {
                    HStack(spacing: 10) {
                        Button { router.sheet = .quickAdd(prefill: nil) } label: {
                            Label("Add person", systemImage: "person.badge.plus").frame(maxWidth: .infinity)
                        }
                        .prominentButtonStyle()
                        Button { router.sheet = .scanCards } label: {
                            Label("Scan card", systemImage: "camera.viewfinder").frame(maxWidth: .infinity)
                        }
                        .glassButtonStyle()
                    }
                    .controlSize(.large)
                }
            }
            .padding(.vertical, 6)
        } footer: {
            Text("Everyone you add is placed in “\(group.displayName)” and remembered as met there. You'll get a nudge to fill in details later.")
        }

        let recent = group.memberList.sorted { ($0.createdAt ?? .distantPast) > ($1.createdAt ?? .distantPast) }
        if !recent.isEmpty {
            Section("Met so far") {
                ForEach(recent.prefix(8)) { p in
                    PersonRow(person: p, detail: p.isIncomplete ? "Needs details" : p.subtitle)
                }
            }
        }

        Section {
            Button(role: .destructive) {
                conference.stop()
                router.show(toast: "Conference Mode ended")
            } label: {
                Label("End Conference Mode", systemImage: "stop.circle")
            }
        }
    }

    private var startSection: some View {
        Section {
            TextField("Event name, e.g. Code Conference", text: $name)
                .focused($nameFocused)
                .submitLabel(.go)
                .onSubmit(start)
            DatePicker("Date", selection: $date, displayedComponents: .date)
            Button(action: start) {
                Label("Start Conference Mode", systemImage: "ticket.fill").frame(maxWidth: .infinity)
            }
            .prominentButtonStyle()
            .controlSize(.large)
            .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets())
        } header: {
            Text("Meeting lots of people?")
        } footer: {
            Text("Contax creates a group for the event and tags everyone you add or scan until you end it.")
        }
        .onAppear { nameFocused = true }
    }

    private func start() {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        conference.start(eventName: trimmed, date: date, in: ctx)
        name = ""
        router.show(toast: "Conference Mode on · \(trimmed)")
    }

    private func eventDetail(_ g: ContactGroup) -> String {
        let date = (g.eventDate ?? g.createdAt)?.formatted(date: .abbreviated, time: .omitted) ?? ""
        return [date, "\(g.memberCount) people"].filter { !$0.isEmpty }.joined(separator: " · ")
    }
}
