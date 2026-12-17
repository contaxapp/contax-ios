import CoreData
import SwiftUI

/// The Updates inbox: every proposed change (new job, new number, a move…) with where it came from.
/// Nothing changes until you accept it.
struct UpdatesView: View {
    @Environment(\.managedObjectContext) private var ctx
    @Environment(AppRouter.self) private var router
    @FetchRequest(sortDescriptors: [NSSortDescriptor(key: "createdAt", ascending: false)],
                  predicate: NSPredicate(format: "statusRaw == 0 AND person != nil"))
    private var pending: FetchedResults<ProposedUpdate>
    @State private var editing: ProposedUpdate?
    @State private var editText = ""
    @State private var lastAction = 0

    private var groups: [(Person, [ProposedUpdate])] {
        let byPerson = Dictionary(grouping: pending.filter { $0.person != nil }, by: { $0.person!.objectID })
        return byPerson.compactMap { _, updates in updates.first?.person.map { ($0, updates) } }
            .sorted { ($0.1.first?.createdAt ?? .distantPast) > ($1.1.first?.createdAt ?? .distantPast) }
    }

    var body: some View {
        List {
            if groups.isEmpty {
                ContentUnavailableView {
                    Label("You're up to date", systemImage: "checkmark.seal.fill")
                } description: {
                    Text("When someone's job, number or city looks like it changed, it shows up here for you to approve. Ask people for an update from their page, or tell Contax what's new after you talk.")
                }
                .listRowBackground(Color.clear)
            } else {
                Section {
                    Text("\(pending.count) suggested \(pending.count == 1 ? "change" : "changes"). Nothing is applied until you say so.")
                        .font(.subheadline).foregroundStyle(.secondary)
                        .listRowBackground(Color.clear)
                }
                ForEach(groups, id: \.0.objectID) { person, updates in
                    Section {
                        ForEach(updates) { u in
                            UpdateRow(update: u,
                                      onAccept: { accept(u) },
                                      onEdit: { editText = u.suggestedValue ?? ""; editing = u },
                                      onDismiss: { dismiss(u) })
                        }
                    } header: {
                        Button { router.push(.person(person.objectID)) } label: {
                            HStack(spacing: 10) {
                                AvatarView(person: person, size: 30)
                                Text(person.displayName).font(.headline).foregroundStyle(.primary)
                                Spacer()
                                if updates.count > 1 {
                                    Button("Accept all") { updates.forEach { UpdateEngine.accept($0) }; save() }
                                        .font(.subheadline.weight(.semibold))
                                        .buttonStyle(.borderless)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                        .textCase(nil)
                    }
                }
            }
        }
        .navigationTitle("Updates")
        .navigationBarTitleDisplayMode(.inline)
        .sensoryFeedback(.success, trigger: lastAction)
        .alert("Edit before accepting", isPresented: Binding(get: { editing != nil }, set: { if !$0 { editing = nil } })) {
            TextField("Value", text: $editText)
            Button("Accept") {
                if let u = editing { UpdateEngine.accept(u, newValue: editText); save() }
                editing = nil
            }
            Button("Cancel", role: .cancel) { editing = nil }
        }
    }

    private func accept(_ u: ProposedUpdate) {
        withAnimation(.snappy) { UpdateEngine.accept(u) }
        save()
    }

    private func dismiss(_ u: ProposedUpdate) {
        withAnimation(.snappy) { UpdateEngine.dismiss(u) }
        save()
    }

    private func save() {
        ctx.saveIfNeeded()
        lastAction += 1
    }
}

struct UpdateRow: View {
    @ObservedObject var update: ProposedUpdate
    var onAccept: () -> Void
    var onEdit: () -> Void
    var onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: update.updateField.symbol)
                    .foregroundStyle(.tint)
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: 4) {
                    Text(update.updateField.title).font(.caption).foregroundStyle(.secondary)
                    if update.updateField == .lifeEvent {
                        Text(update.suggestedValue ?? "").font(.body)
                    } else if let old = update.previousValue, !old.isEmpty {
                        HStack(spacing: 6) {
                            Text(old).strikethrough().foregroundStyle(.secondary)
                            Image(systemName: "arrow.right").font(.caption).foregroundStyle(.secondary)
                            Text(update.suggestedValue ?? "").fontWeight(.semibold)
                        }
                        .lineLimit(2)
                    } else {
                        Text(update.suggestedValue ?? "").fontWeight(.semibold)
                    }
                }
            }
            HStack(spacing: 8) {
                SourceBadge(source: update.updateSource, detail: update.sourceDetail ?? "")
                Spacer(minLength: 0)
                Button("Dismiss", action: onDismiss).buttonStyle(.bordered).tint(.secondary)
                if update.updateField != .lifeEvent {
                    Button("Edit", action: onEdit).buttonStyle(.bordered)
                }
                Button("Accept", action: onAccept).buttonStyle(.borderedProminent)
            }
            .controlSize(.small)
            .font(.subheadline.weight(.medium))
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
        .accessibilityAction(named: "Accept", onAccept)
        .accessibilityAction(named: "Dismiss", onDismiss)
    }
}

struct SourceBadge: View {
    let source: UpdateSource
    let detail: String

    var body: some View {
        let isLink = detail.hasPrefix("http")
        Group {
            if isLink, let url = URL(string: detail) {
                Link(destination: url) { label(host: url.host) }
            } else {
                label(host: nil)
            }
        }
        .accessibilityLabel("Source: \(source.title)")
    }

    private func label(host: String?) -> some View {
        Label(host.map { "\(source.title) · \($0.replacingOccurrences(of: "www.", with: ""))" } ?? source.title, systemImage: source.symbol)
            .font(.caption.weight(.medium))
            .lineLimit(1)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Color.accentColor.opacity(0.12), in: Capsule())
            .foregroundStyle(.tint)
            .help(detail)
    }
}
