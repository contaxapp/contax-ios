import CoreData
import SwiftUI
import UIKit

// MARK: - Draft (on tap only)

/// Writes a message in your own voice with Apple's on-device model, from your last ~20 messages with them.
/// Says so plainly when it can't, instead of writing something generic. Copy or open the chat with it
/// prefilled; Contax never sends it.
struct ForYouDraftSheet: View {
    let item: ForYouItem
    @Environment(\.dismiss) private var dismiss
    @Environment(\.managedObjectContext) private var ctx
    @State private var text = ""
    @State private var refusal: ReplyDrafter.Refusal?
    @State private var working = true
    @State private var copied = false

    private var purpose: ReplyDrafter.Purpose {
        switch item.kind {
        case .celebration: .celebrate(occasion: item.occasion ?? "day")
        case .lifeUpdate: .congratulate(news: item.reason.components(separatedBy: " · ").first ?? item.reason)
        default: .reply
        }
    }

    private var heading: String {
        switch item.kind {
        case .celebration: "Wish \(item.firstName)"
        case .lifeUpdate: "Congratulate \(item.firstName)"
        default: "Reply to \(item.firstName)"
        }
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: Spacing.m) {
                Text(item.reason).font(.subheadline).foregroundStyle(.secondary)
                if working {
                    HStack(spacing: Spacing.s) {
                        ProgressView()
                        Text("Writing on this iPhone…").foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 120)
                } else if let refusal {
                    Label(refusal.text(item.firstName), systemImage: "hand.raised")
                        .font(.callout)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .card()
                } else {
                    TextEditor(text: $text)
                        .font(.body)
                        .frame(minHeight: 120)
                        .scrollContentBackground(.hidden)
                        .padding(Spacing.xs)
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
                    GlassGroup {
                        HStack(spacing: Spacing.s) {
                            Button {
                                UIPasteboard.general.string = text
                                copied = true
                            } label: { Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc") }
                            .glassButtonStyle()
                            if let phone = item.phone {
                                let channel = item.channel ?? .messages
                                Button {
                                    Communicator.openChat(channel, phone: phone, text: text)
                                    dismiss()
                                } label: { Label("Open in \(channel.title)", systemImage: "arrow.up.forward.app") }
                                .prominentButtonStyle()
                            }
                        }
                    }
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                Spacer()
                Label("Written on device from your messages with \(item.firstName). Nothing is sent until you send it.", systemImage: "lock.fill")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(Spacing.m)
            .background(Color(.systemGroupedBackground))
            .navigationTitle(heading)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                if !working, refusal == nil || refusal == .ungrounded {
                    ToolbarItem(placement: .primaryAction) {
                        Button { Task { await generate() } } label: { Image(systemName: "arrow.clockwise") }
                            .accessibilityLabel("Try again")
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .task { await generate() }
    }

    private func generate() async {
        working = true
        copied = false
        defer { working = false }
        var names = [item.firstName, item.name]
        if let p = try? ctx.existingObject(with: item.personID) as? Person { names += RelationshipBrief.nameWords(for: p) }
        if let me = Preferences.shared.userName.split(separator: " ").first { names.append(String(me)) }
        switch await ReplyDrafter.draft(purpose: purpose, personID: item.personUUID, firstName: item.firstName, names: names) {
        case .draft(let t):
            text = t
            refusal = nil
        case .refused(let r):
            refusal = r
        }
    }
}

// MARK: - All birthdays

/// Every birthday and date in the next year, with whether Contax will remind you and why.
struct AllBirthdaysView: View {
    @Environment(AppRouter.self) private var router
    @Environment(\.managedObjectContext) private var ctx
    @State private var items: [UpcomingCelebration] = []
    @State private var loaded = false
    @State private var showAll = false

    var body: some View {
        let shown = showAll ? items : items.filter { $0.reason != nil }
        let byMonth = Dictionary(grouping: shown) { Calendar.current.dateInterval(of: .month, for: $0.date)?.start ?? $0.date }
        List {
            Section {
                Toggle("Include people you wouldn't wish", isOn: $showAll)
            } footer: {
                Text("Contax reminds you about people you're close to, talked to this year, or wished before. Turn on “Always remind me” on anyone's page to add them.")
            }
            ForEach(byMonth.keys.sorted(), id: \.self) { month in
                Section(month.formatted(.dateTime.month(.wide).year())) {
                    ForEach(byMonth[month] ?? []) { c in
                        Button { router.push(.person(c.personID)) } label: { row(c) }
                            .buttonStyle(.plain)
                    }
                }
            }
        }
        .overlay {
            if loaded && shown.isEmpty {
                ContentUnavailableView("Nothing coming up", systemImage: "gift", description: Text("Add birthdays and anniversaries to people you'd wish."))
            } else if !loaded {
                ProgressView()
            }
        }
        .navigationTitle("Birthdays")
        .task { await load() }
    }

    private func row(_ c: UpcomingCelebration) -> some View {
        HStack(spacing: Spacing.s) {
            if let p = try? ctx.existingObject(with: c.personID) as? Person { AvatarView(person: p, size: 36) }
            VStack(alignment: .leading, spacing: 2) {
                Text(c.displayName).font(.subheadline.weight(.medium))
                Text(c.reason?.text ?? "No reminder").font(.caption).foregroundStyle(c.reason == nil ? .tertiary : .secondary)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                Text(c.date.formatted(.dateTime.day().month(.abbreviated))).font(.subheadline.weight(.medium))
                Text([c.label, c.turning.flatMap { $0 > 0 && $0 < 120 ? "turns \($0)" : nil }].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .contentShape(Rectangle())
    }

    private func load() async {
        let pc = PersistenceController.shared
        items = await Task.detached(priority: .userInitiated) {
            let bg = pc.container.newBackgroundContext()
            return await bg.perform { CelebrationRule.upcoming(in: bg, within: 366) }
        }.value
        loaded = true
    }
}

// MARK: - Person screen: "Always remind me"

/// The dates section's per-person override of the "would you actually wish them?" rule.
struct AlwaysRemindToggle: View {
    @ObservedObject var person: Person
    @Environment(\.managedObjectContext) private var ctx

    var body: some View {
        Toggle(isOn: Binding(get: { person.alwaysRemindDates }, set: { on in
            person.alwaysRemindDates = on
            ctx.saveIfNeeded()
            NotificationScheduler.shared.reschedule(force: true)
        })) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Always remind me").font(.subheadline)
                Text("Even if you haven't talked in a while").font(.caption).foregroundStyle(.secondary)
            }
        }
        .tint(.accentColor)
    }
}
