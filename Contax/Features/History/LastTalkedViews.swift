import CoreData
import SwiftUI

/// One-tap answers: This week · This month · A few months · This year · Longer · Not sure.
struct LastTalkedChips: View {
    let onAnswer: (LastTalkedAnswer) -> Void

    var body: some View {
        FlowLayout(spacing: Spacing.xs) {
            ForEach(LastTalkedAnswer.allCases) { a in
                Button { onAnswer(a) } label: {
                    Chip(title: a.title, tint: a == .notSure ? .secondary : .accentColor)
                }
                .buttonStyle(.plain)
                .accessibilityHint(a == .notSure ? "Skips this person for now" : "Saves an estimate")
            }
        }
    }
}

/// For You's contextual card: up to three asks a day, one at a time. Leads to "Catch me up".
struct LastTalkedCard: View {
    let people: [Person]
    @Environment(\.managedObjectContext) private var ctx
    @Environment(AppRouter.self) private var router
    @State private var tick = 0
    @State private var showBatch = false
    @State private var thanks: String?

    var body: some View {
        let _ = tick
        let asks = ReconnectEngine.lastTalkedAsks(from: people)
        VStack(alignment: .leading, spacing: Spacing.s) {
            Label("Help Contax learn", systemImage: "sparkles").font(.caption.weight(.semibold)).foregroundStyle(.tint)
            if let p = asks.first {
                HStack(spacing: Spacing.s) {
                    Button { router.push(.person(p.objectID)) } label: { AvatarView(person: p, size: 44) }.buttonStyle(.plain)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("When did you last talk to \(p.firstName)?").font(.headline)
                        Text("iOS doesn't share your messages or calls, so a rough guess helps.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                LastTalkedChips { answer in
                    LastTalked.record(answer, for: p)
                    thanks = answer == .notSure ? nil : "Got it. Contax will remind you when it's been a while."
                    withAnimation(.smooth) { tick += 1 }
                }
                .id(p.objectID)
                .transition(.opacity)
            } else {
                Text(thanks ?? "That's all for today.").font(.headline)
            }
            Button { showBatch = true } label: {
                Label("Catch me up on everyone", systemImage: "rectangle.stack.fill")
                    .font(.subheadline.weight(.medium))
            }
            .padding(.top, 2)
        }
        .card()
        .sheet(isPresented: $showBatch, onDismiss: { tick += 1 }) { CatchMeUpSheet() }
    }
}

/// Person screen, when nothing is known about your history with them.
struct LastTalkedPrompt: View {
    @ObservedObject var person: Person
    @State private var tick = 0

    var body: some View {
        let _ = tick
        if !person.isMe, person.needsLastTalkedAsk, !LastTalked.saidNotSureRecently(person) {
            VStack(alignment: .leading, spacing: Spacing.s) {
                HStack(alignment: .top, spacing: Spacing.s) {
                    Image(systemName: "clock.badge.questionmark").font(.title3).foregroundStyle(.tint)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("When did you last talk?").font(.headline)
                        Text("Contax can't see your messages or calls. A rough answer lets it remind you at the right time.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                LastTalkedChips { answer in
                    LastTalked.record(answer, for: person)
                    withAnimation(.smooth) { tick += 1 }
                }
            }
            .card()
            .transition(.opacity)
        }
    }
}

/// "Catch me up": swipe through the 10–15 people that matter most and answer quickly.
struct CatchMeUpSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.managedObjectContext) private var ctx
    @State private var queue: [NSManagedObjectID] = []
    @State private var index = 0
    @State private var answered = 0
    @State private var loaded = false
    @State private var showSort = false

    var body: some View {
        NavigationStack {
            VStack(spacing: Spacing.l) {
                if !loaded {
                    ProgressView()
                } else if index < queue.count, let p = try? ctx.existingObject(with: queue[index]) as? Person {
                    Text("\(index + 1) of \(queue.count)").font(.footnote.weight(.medium)).foregroundStyle(.secondary)
                        .contentTransition(.numericText())
                    VStack(spacing: Spacing.m) {
                        AvatarView(person: p, size: 96)
                        VStack(spacing: Spacing.xxs) {
                            Text(p.displayName).font(.title2.weight(.semibold)).multilineTextAlignment(.center)
                            if !p.subtitle.isEmpty { Text(p.subtitle).font(.subheadline).foregroundStyle(.secondary) }
                        }
                        Text("When did you last talk?").font(.headline).padding(.top, Spacing.xs)
                        VStack(spacing: Spacing.xs) {
                            ForEach(LastTalkedAnswer.allCases) { a in
                                Button {
                                    LastTalked.record(a, for: p)
                                    if a != .notSure { answered += 1 }
                                    withAnimation(.spring(duration: 0.35)) { index += 1 }
                                } label: {
                                    Text(a.title).frame(maxWidth: .infinity).padding(.vertical, 4)
                                }
                                .modifier(AnswerButtonStyle(prominent: a != .notSure))
                            }
                        }
                    }
                    .padding(Spacing.l)
                    .frame(maxWidth: 420)
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: Radius.hero, style: .continuous))
                    .id(queue[index])
                    .transition(.asymmetric(insertion: .move(edge: .trailing).combined(with: .opacity), removal: .move(edge: .leading).combined(with: .opacity)))
                    .gesture(DragGesture().onEnded { v in
                        if v.translation.width < -80 { withAnimation(.spring(duration: 0.35)) { index += 1 } }
                    })
                    Text("Swipe left to skip").font(.caption).foregroundStyle(.tertiary)
                } else {
                    done
                }
            }
            .padding(Spacing.m)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Catch me up")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .task {
                guard !loaded else { return }
                let people = DataStore.allPeople(in: ctx)
                queue = LastTalked.uncertainPeople(people, includeLikely: true, userName: Preferences.shared.userName).prefix(15).map(\.objectID)
                loaded = true
            }
            .sheet(isPresented: $showSort) { SortEveryoneSheet() }
        }
    }

    private var done: some View {
        VStack(spacing: Spacing.m) {
            Image(systemName: "checkmark.circle.fill").font(.system(size: 48)).foregroundStyle(.green)
            Text(queue.isEmpty ? "Nothing to catch up on" : "All caught up").font(.title3.weight(.semibold))
            Text(queue.isEmpty ? "Everyone important already has some history in Contax."
                               : "You answered \(answered) of \(queue.count). Contax will remind you when it's been a while.")
                .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
            if CircleSuggester.shouldOffer(people: DataStore.allPeople(in: ctx)) {
                Button("Sort everyone into circles") { showSort = true }.prominentButtonStyle()
            }
            Button("Done") { dismiss() }.glassButtonStyle()
        }
        .frame(maxWidth: 420)
    }
}

private struct AnswerButtonStyle: ViewModifier {
    let prominent: Bool
    func body(content: Content) -> some View {
        if prominent { content.glassButtonStyle() } else { content.buttonStyle(.borderless).foregroundStyle(.secondary) }
    }
}

/// Shown once after a history import found something.
struct BackfillResultCard: View {
    let summary: HistoryBackfillSummary
    let offerSort: Bool
    @Environment(\.managedObjectContext) private var ctx
    @State private var showSort = false
    @State private var liveText: String?
    private let stats = PersonStatsStore.shared

    init(summary: HistoryBackfillSummary, offerSort: Bool) {
        self.summary = summary
        self.offerSort = offerSort
    }

    var body: some View {
        HStack(alignment: .top, spacing: Spacing.s) {
            Image(systemName: "clock.arrow.circlepath").font(.title2).foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: Spacing.xs) {
                Text("Your history is in").font(.headline)
                Text(liveText ?? summary.text).font(.subheadline).foregroundStyle(.secondary)
                if offerSort {
                    Button("Sort everyone into circles") { showSort = true }
                        .prominentButtonStyle().controlSize(.small)
                }
            }
        }
        .card()
        .sheet(isPresented: $showSort) { SortEveryoneSheet() }
        // Two grouped fetches over every interaction: off the main thread, once per data refresh (this ran
        // on every render before).
        .task(id: stats.revision) { liveText = await LiveHistoryTotals.text(coordinator: ctx.persistentStoreCoordinator) }
    }
}

/// When most people aren't in a circle yet.
struct SortEveryoneCard: View {
    let uncircled: Int
    @State private var showSort = false

    var body: some View {
        Button { showSort = true } label: {
            HStack(spacing: Spacing.s) {
                Image(systemName: "circle.hexagongrid.fill").font(.title2).foregroundStyle(.pink)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Sort everyone into circles").font(.headline).foregroundStyle(.primary)
                    Text("\(uncircled) people aren't in a circle. Contax has suggestions from your family, calendar and chats.")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .card()
        }
        .buttonStyle(.plain)
        .sheet(isPresented: $showSort) { SortEveryoneSheet() }
    }
}

/// Live totals of imported history across every source, including touchpoints that arrived from
/// other devices (the Mac companion) through iCloud. The stored backfill summary only knows what this
/// iPhone imported itself.
enum LiveHistoryTotals {
    /// Computes on a private background context.
    static func text(coordinator: NSPersistentStoreCoordinator?) async -> String? {
        guard let coordinator else { return nil }
        let bg = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        bg.persistentStoreCoordinator = coordinator
        return await bg.perform { text(in: bg) }
    }

    /// Synchronous; call on `ctx`'s queue (prefer the async variant from views).
    static func text(in ctx: NSManagedObjectContext) -> String? {
        let req = NSFetchRequest<NSDictionary>(entityName: "Interaction")
        req.resultType = .dictionaryResultType
        req.predicate = NSPredicate(format: "source != nil AND source != '' AND source != %@", "estimate")
        req.propertiesToFetch = ["source", NSExpressionDescription.countOf("source")]
        req.propertiesToGroupBy = ["source"]
        guard let rows = try? ctx.fetch(req), !rows.isEmpty else { return nil }
        var bySource: [String: Int] = [:]
        for r in rows { if let s = r["source"] as? String { bySource[s, default: 0] += (r["n"] as? Int) ?? 0 } }
        let total = bySource.values.reduce(0, +)
        guard total > 0 else { return nil }

        let peopleReq = NSFetchRequest<NSDictionary>(entityName: "Interaction")
        peopleReq.resultType = .dictionaryResultType
        peopleReq.predicate = req.predicate
        peopleReq.propertiesToFetch = ["person"]
        peopleReq.returnsDistinctResults = true
        let people = (try? ctx.fetch(peopleReq))?.count ?? 0

        func n(_ keys: [String]) -> Int { keys.reduce(0) { $0 + (bySource[$1] ?? 0) } }
        var parts: [String] = []
        if n(["calendar"]) > 0 { parts.append("your calendar") }
        if n(["macMessages"]) > 0 { parts.append("iMessage") }
        if n(["whatsapp", "macWhatsApp"]) > 0 { parts.append("WhatsApp") }
        if n(["macCalls", "calls"]) > 0 { parts.append("calls") }
        if n(["gmail", "outlook", "imap"]) > 0 { parts.append("mail") }
        let from = parts.isEmpty ? "" : " from " + ListFormatter.localizedString(byJoining: parts)
        let peopleText = people > 0 ? " with \(people.formatted()) \(people == 1 ? "person" : "people")" : ""
        return "Found \(total.formatted()) past touchpoints\(peopleText)\(from)."
    }
}

private extension NSExpressionDescription {
    static func countOf(_ key: String) -> NSExpressionDescription {
        let d = NSExpressionDescription()
        d.name = "n"
        d.expression = NSExpression(forFunction: "count:", arguments: [NSExpression(forKeyPath: key)])
        d.expressionResultType = .integer64AttributeType
        return d
    }
}
