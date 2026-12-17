import CoreData
import SwiftUI

/// The daily home: a short, ranked briefing, not a feed. Sections appear only when they have something, in
/// priority order (Waiting on you, Today, Promises, Celebrations this week, Life updates, Drifting), at most
/// eight items in all, each with a concrete reason taken from your data. No suggested message text: "Draft"
/// writes one on device, only when tapped. Setup prompts live in one collapsible row at the bottom.
struct ForYouView: View {
    @Environment(AppRouter.self) private var router
    @Environment(Preferences.self) private var prefs
    @Environment(\.managedObjectContext) private var ctx
    @Environment(\.scenePhase) private var scenePhase

    @FetchRequest(sortDescriptors: [NSSortDescriptor(key: "createdAt", ascending: true)],
                  predicate: NSPredicate(format: "isMe == YES"))
    private var mes: FetchedResults<Person>

    @State private var model = ForYouModel.shared
    @State private var stats = PersonStatsStore.shared
    @State private var setup = SetupCenter.shared
    @State private var travel = TravelMode.shared
    @State private var tray = SetupTray()
    @State private var replied: Set<String> = []
    @State private var draftItem: ForYouItem?
    @State private var dismissTick = 0
    @AppStorage("forYou.setupExpanded") private var setupExpanded = false

    var body: some View {
        let briefing = model.briefing
        ScrollView {
            VStack(alignment: .leading, spacing: Spacing.l) {
                header(briefing)
                QuickActionsRow()
                    .tourAnchor(.addButton)
                PlaygroundBanner()
                if tray.loaded && tray.peopleCount == 0 {
                    EmptyHomeCard()
                } else if model.loaded {
                    if briefing.isEmpty {
                        caughtUp(briefing.nextUp)
                            .tourAnchor(.forYouToday)
                    } else {
                        VStack(alignment: .leading, spacing: Spacing.l) {
                            ForEach(briefing.sections) { section in
                                sectionView(section)
                            }
                        }
                        .tourAnchor(.forYouToday)
                    }
                    footerLinks
                    setupRow
                }
            }
            .padding(.horizontal, Spacing.m)
            .padding(.bottom, Spacing.xl)
            .animation(.smooth, value: briefing)
            .animation(.smooth, value: dismissTick)
        }
        .clearTopEdge()
        .background(Color(.systemGroupedBackground))
        .navigationTitle("For You")
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button { router.push(.settings) } label: {
                    if let me = mes.first {
                        AvatarView(person: me, size: 30)
                    } else {
                        Image(systemName: "person.crop.circle")
                    }
                }
                .accessibilityLabel("Settings")
            }
        }
        .refreshable {
            await SyncCoordinator.shared.syncContacts()
            await model.refreshNow()
        }
        .task {
            ForYouContext.recordFirstSeen()
            model.start()
            await setup.refresh()
        }
        .task(id: stats.revision) { tray.refresh(in: ctx, setup: setup, travel: travel) }
        .onChange(of: dismissTick) { tray.refresh(in: ctx, setup: setup, travel: travel) }
        .onChange(of: scenePhase) { _, phase in if phase == .active { model.scheduleRefresh(after: .zero) } }
        .sheet(item: $draftItem) { item in ForYouDraftSheet(item: item) }
        .task(id: briefing.section(.promise)?.items.map(\.id) ?? []) { framePromises(briefing) }
    }

    /// Lets Apple Intelligence rewrite promise lines into clean sentences; refreshes once it has.
    private func framePromises(_ b: ForYouBriefing) {
        guard let items = b.section(.promise)?.items, !items.isEmpty else { return }
        var work: [(key: String, value: String, kind: OpenLoopKindHint, firstName: String, names: [String])] = []
        for item in items {
            guard let f = fact(item), let p = f.person, let v = f.value, !v.isEmpty else { continue }
            work.append((OpenLoops.key(f), v, f.kind == .promiseMade ? .youPromised : .theyAsked, p.firstName, RelationshipBrief.nameWords(for: p)))
        }
        PromiseFramer.frame(work) { model.scheduleRefresh(after: .zero) }
    }

    // MARK: Header

    private var greeting: String {
        switch Calendar.current.component(.hour, from: .now) {
        case 5..<12: "Good morning"
        case 12..<17: "Good afternoon"
        case 17..<22: "Good evening"
        default: "Hello"
        }
    }

    private var firstName: String {
        let typed = prefs.userName.trimmingCharacters(in: .whitespacesAndNewlines)
        if let n = typed.split(separator: " ").first { return String(n) }
        if let g = mes.first?.givenName?.trimmingCharacters(in: .whitespaces), !g.isEmpty { return g }
        return ""
    }

    private func header(_ b: ForYouBriefing) -> some View {
        VStack(alignment: .leading, spacing: Spacing.xxs) {
            Text(firstName.isEmpty ? greeting : "\(greeting), \(firstName)")
                .font(.title2.weight(.semibold))
            Text(Self.summaryLine(b, loaded: model.loaded))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .contentTransition(.opacity)
        }
        .padding(.top, Spacing.xxs)
    }

    static func summaryLine(_ b: ForYouBriefing, loaded: Bool) -> String {
        guard loaded else { return "Looking at your day…" }
        guard !b.isEmpty else { return "Nothing needs you today." }
        func n(_ k: ForYouItem.Kind) -> Int { b.section(k)?.items.count ?? 0 }
        var parts: [String] = []
        if n(.waiting) > 0 { parts.append("\(n(.waiting)) waiting on a reply") }
        let today = b.section(.meeting)?.items ?? []
        let meetings = today.filter { $0.special == nil }.count
        if meetings > 0 { parts.append("\(meetings) meeting\(meetings == 1 ? "" : "s") today") }
        if today.contains(where: { $0.special != nil }) { parts.append("an event today") }
        if n(.promise) > 0 { parts.append("\(n(.promise)) promise\(n(.promise) == 1 ? "" : "s") to keep") }
        if n(.celebration) > 0 { parts.append("\(n(.celebration)) celebration\(n(.celebration) == 1 ? "" : "s") this week") }
        if n(.lifeUpdate) > 0 { parts.append("\(n(.lifeUpdate)) life update\(n(.lifeUpdate) == 1 ? "" : "s")") }
        if n(.drifting) > 0 { parts.append("\(n(.drifting)) drifting") }
        if n(.travel) > 0 { parts.append("people you know nearby") }
        if n(.lookBack) > 0 { parts.append("your year in people") }
        return ListFormatter.localizedString(byJoining: parts).capitalizedFirst + "."
    }

    // MARK: Sections

    @ViewBuilder private func sectionView(_ section: ForYouSection) -> some View {
        let content = VStack(alignment: .leading, spacing: Spacing.xs) {
            HStack(alignment: .firstTextBaseline) {
                Text(section.title).font(.headline)
                Spacer()
                if section.kind == .celebration {
                    Button("All birthdays") { router.push(.upcoming) }.font(.subheadline.weight(.medium))
                } else if section.kind == .drifting {
                    Button("See all") { router.push(.reconnect) }.font(.subheadline.weight(.medium))
                        .accessibilityLabel("See everyone to catch up with")
                }
            }
            .padding(.horizontal, Spacing.xxs)
            .accessibilityAddTraits(.isHeader)
            VStack(spacing: 0) {
                ForEach(Array(section.items.enumerated()), id: \.element.id) { idx, item in
                    BriefingRow(item: item, brief: model.briefs[item.id], replied: replied.contains(item.id),
                                onAction: { perform($0, on: item) })
                    if idx < section.items.count - 1 { Divider().padding(.leading, 56) }
                }
            }
            .card(padding: Spacing.s)
        }
        if section.kind == .celebration {
            content.tourAnchor(.forYouComingUp)
        } else {
            content
        }
    }

    private func caughtUp(_ next: String?) -> some View {
        VStack(spacing: Spacing.s) {
            Image(systemName: "checkmark.seal").font(.system(size: 36, weight: .light)).foregroundStyle(.tint)
            Text("You're all caught up").font(.headline)
            Text(next.map { "Next up: \($0)" } ?? "No one is waiting on you, and nothing's coming up this week.")
                .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .card(padding: Spacing.l)
    }

    /// Birthdays and the catch-up list, when their sections aren't showing (those headers carry the links then).
    private var footerLinks: some View {
        HStack(spacing: Spacing.m) {
            if model.briefing.section(.celebration) == nil {
                Button { router.push(.upcoming) } label: { Label("All birthdays", systemImage: "gift") }
            }
            if model.briefing.section(.drifting) == nil {
                Button { router.push(.reconnect) } label: { Label("Catch up list", systemImage: "arrow.triangle.2.circlepath") }
            }
        }
        .font(.footnote.weight(.medium))
        .padding(.horizontal, Spacing.xxs)
    }

    // MARK: Actions

    enum Action { case open, reply, draft, done, ignore, snooze(days: Int), remind, call, message, seeCity, travelAlerts }

    private func perform(_ action: Action, on item: ForYouItem) {
        if let special = item.special {
            performSpecial(special, action, on: item)
            return
        }
        let person = try? ctx.existingObject(with: item.personID) as? Person
        switch action {
        case .open where item.kind == .travel, .seeCity:
            guard let city = item.city else { return }
            router.push(.group(travel.meetupGroup(for: city, in: ctx).objectID))
        case .travelAlerts:
            TravelMonitor.shared.setEnabled(true)
            router.show(toast: "I'll let you know who's around when you travel")
            model.reassemble()
        case .open:
            router.push(.person(item.personID))
        case .reply, .message:
            guard let phone = item.phone else { router.push(.person(item.personID)); return }
            Communicator.openChat(item.channel ?? .messages, phone: phone)
            if action == .reply || item.kind == .celebration || item.kind == .lifeUpdate { replied.insert(item.id) }
            if item.kind == .drifting { ForYouActions.shared.snooze(item.id, days: 3) }
        case .draft:
            draftItem = item
        case .done:
            if item.kind == .promise, let f = fact(item) { OpenLoops.markDone(f); ctx.saveIfNeeded() }
            ForYouActions.shared.done(item.id)
        case .ignore:
            // Not a real promise (or not one you care about): drop it for good, everywhere.
            if let f = fact(item) { f.factStatus = .dismissed; OpenLoops.markDone(f); ctx.saveIfNeeded() }
            ForYouActions.shared.done(item.id)
        case .snooze(let days):
            ForYouActions.shared.snooze(item.id, days: days)
        case .remind:
            guard let f = fact(item), let person else { return }
            let r = Reminder(context: ctx)
            r.title = OpenLoops.title(f, person: person)
            r.dueDate = Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: .now))?.addingTimeInterval(9 * 3600)
            r.person = person
            OpenLoops.markDone(f)
            ctx.saveIfNeeded()
            ForYouActions.shared.done(item.id)
            Task { _ = await NotificationScheduler.shared.requestAuthorization(); NotificationScheduler.shared.reschedule(force: true) }
            RemindersBridge.sync(in: ctx)
            router.show(toast: "I'll remind you tomorrow at 9 AM")
        case .call:
            guard let phone = item.phone else { router.push(.person(item.personID)); return }
            Communicator.call(phone, person: person)
            ForYouActions.shared.snooze(item.id, days: 3)
        }
    }

    /// Event mode and Year in People: no person behind them.
    private func performSpecial(_ special: ForYouItem.Special, _ action: Action, on item: ForYouItem) {
        switch action {
        case .open:
            switch special {
            case .eventMode(let name):
                router.requirePremium(.conferenceMode) {
                    ConferenceMode.shared.start(eventName: name, in: ctx)
                    ForYouActions.shared.done(item.id)
                    router.show(toast: "Event mode on · \(name)")
                }
            case .yearInPeople:
                router.push(.yearInPeople)
            }
        case .done, .ignore:
            ForYouActions.shared.done(item.id)
        case .snooze(let days):
            ForYouActions.shared.snooze(item.id, days: days)
        default:
            break
        }
    }

    private func fact(_ item: ForYouItem) -> Fact? {
        guard let uri = item.factURI, let oid = ctx.persistentStoreCoordinator?.managedObjectID(forURIRepresentation: uri) else { return nil }
        return try? ctx.existingObject(with: oid) as? Fact
    }

    // MARK: Finish setting up

    @ViewBuilder private var setupRow: some View {
        let _ = dismissTick
        let cards = tray.cards.filter { !ForYouContext.isDismissed($0) }
        if !cards.isEmpty {
            VStack(alignment: .leading, spacing: Spacing.s) {
                Button {
                    withAnimation(.smooth) { setupExpanded.toggle() }
                } label: {
                    HStack(spacing: Spacing.s) {
                        Image(systemName: "checklist").foregroundStyle(.tint)
                        Text("Finish setting up").font(.subheadline.weight(.medium)).foregroundStyle(.primary)
                        Text("\(cards.count)").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            .padding(.horizontal, 7).padding(.vertical, 2)
                            .background(Color(.tertiarySystemFill), in: Capsule())
                        Spacer()
                        Image(systemName: "chevron.down").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                            .rotationEffect(.degrees(setupExpanded ? 180 : 0))
                    }
                    .card(padding: Spacing.s)
                }
                .buttonStyle(.plain)
                .accessibilityHint(setupExpanded ? "Hides setup suggestions" : "Shows setup suggestions")
                if setupExpanded {
                    ForEach(cards, id: \.self) { card in
                        DismissibleCard(onDismiss: {
                            if card == .historyFound { HistoryBackfillSummary.update { $0.seen = true } }
                            ForYouContext.dismiss(card)
                            dismissTick += 1
                        }) {
                            trayCard(card)
                        }
                        .transition(.opacity.combined(with: .move(edge: .top)))
                    }
                }
            }
        }
    }

    @ViewBuilder private func trayCard(_ card: ForYouContext.Card) -> some View {
        let all = tray.people
        switch card {
        case .attention: NeedsAttentionBanner()
        case .updates: UpdatesReviewCard(count: tray.pendingUpdates)
        case .justMet: JustMetCard()
        case .partner:
            if let p = ForYouContext.likelyPartner(in: all) { PartnerConfirmCard(person: p, showsAvatar: true) { dismissTick += 1 } }
        case .setup: SetupChecklistCard()
        case .expiring: ExpiringSoonCard(people: all)
        case .historyFound:
            if let s = HistoryBackfillSummary.load() { BackfillResultCard(summary: s, offerSort: CircleSuggester.shouldOffer(people: all)) }
        case .sortEveryone: SortEveryoneCard(uncircled: all.filter { $0.accessLevel == nil }.count)
        case .lastTalked: LastTalkedCard(people: all)
        case .whatsappRefresh: WhatsAppRefreshCard(people: all)
        case .travel: TravelSuggestionsCard()
        case .openLoop, .practice, .yearInPeople: EmptyView()
        }
    }
}

// MARK: - Setup tray

/// The setup prompts that apply right now, evaluated once per data change (not per render).
@MainActor
@Observable
final class SetupTray {
    private(set) var cards: [ForYouContext.Card] = []
    private(set) var people: [Person] = []
    private(set) var pendingUpdates = 0
    private(set) var peopleCount = 0
    private(set) var loaded = false

    /// Setup and review prompts, in priority order. Open loops are the Promises section now.
    static let order: [ForYouContext.Card] = [.attention, .updates, .partner, .historyFound, .sortEveryone, .lastTalked,
                                              .whatsappRefresh, .justMet, .expiring, .setup]
    // Travel is a low-priority briefing item now ("You're in Mumbai · 6 people you know are here"), not a tray card.

    func refresh(in ctx: NSManagedObjectContext, setup: SetupCenter, travel: TravelMode) {
        let all = DataStore.allPeople(in: ctx)
        people = all
        peopleCount = all.count
        let req = NSFetchRequest<ProposedUpdate>(entityName: "ProposedUpdate")
        req.predicate = NSPredicate(format: "statusRaw == 0 AND person != nil AND person.isMe == NO")
        pendingUpdates = (try? ctx.count(for: req)) ?? 0
        var out: [ForYouContext.Card] = []
        for card in Self.order {
            switch card {
            case .attention: if !setup.attention.isEmpty { out.append(card) }
            case .updates: if pendingUpdates > 0 { out.append(card) }
            case .justMet: if JustMet.isEnabled, !JustMet.active().isEmpty { out.append(card) }
            case .partner: if ForYouContext.likelyPartner(in: all) != nil { out.append(card) }
            case .historyFound: if let s = HistoryBackfillSummary.load(), !s.seen, s.touchpoints > 0 { out.append(card) }
            case .sortEveryone: if CircleSuggester.shouldOffer(people: all) { out.append(card) }
            case .lastTalked: if Preferences.shared.reconnectSuggestions, !ReconnectEngine.lastTalkedAsks(from: all).isEmpty { out.append(card) }
            case .whatsappRefresh: if WhatsAppRefresh.shouldOfferCard(all) { out.append(card) }
            case .expiring: if !ExpiringContacts.expiringSoon(all).isEmpty { out.append(card) }
            case .travel: if travel.trip != nil { out.append(card) }
            case .setup: if !setup.checklistDismissed, !setup.checklistComplete, setup.lastRefresh != nil { out.append(card) }
            case .openLoop, .practice, .yearInPeople: break
            }
        }
        cards = out
        loaded = true
    }
}

// MARK: - A briefing row

private struct BriefingRow: View {
    let item: ForYouItem
    let brief: String?
    let replied: Bool
    let onAction: (ForYouView.Action) -> Void
    @Environment(\.managedObjectContext) private var ctx

    var body: some View {
        HStack(alignment: .top, spacing: Spacing.s) {
            Button { onAction(.open) } label: {
                Group {
                    if item.kind == .travel || item.special != nil {
                        let tint: Color = item.kind == .travel ? .indigo : .purple
                        Image(systemName: item.symbol).font(.title3).foregroundStyle(tint)
                            .frame(width: 40, height: 40)
                            .background(tint.opacity(0.14), in: Circle())
                    } else if let p = try? ctx.existingObject(with: item.personID) as? Person, !p.isDeleted {
                        AvatarView(person: p, size: 40)
                    } else {
                        Image(systemName: item.symbol).frame(width: 40, height: 40)
                    }
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Open \(item.name)")
            VStack(alignment: .leading, spacing: Spacing.xxs) {
                Button { onAction(.open) } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.title).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                            .multilineTextAlignment(.leading).lineLimit(3)
                        Text(item.reason).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.leading)
                        if let brief {
                            Text(brief).font(.footnote).foregroundStyle(.secondary).italic().lineLimit(2).multilineTextAlignment(.leading)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                actions.padding(.top, 2)
            }
        }
        .padding(.vertical, Spacing.xs)
        .contextMenu { menu }
    }

    @ViewBuilder private var actions: some View {
        GlassGroup(spacing: Spacing.xs) {
            HStack(spacing: Spacing.xs) {
                switch item.kind {
                case .waiting:
                    if replied {
                        small("Done", "checkmark", prominent: true) { onAction(.done) }
                        small("Snooze 1 day", "moon.zzz") { onAction(.snooze(days: 1)) }
                    } else {
                        small("Reply", item.channel == .whatsapp ? "bubble.left.fill" : "message.fill", prominent: true) { onAction(.reply) }
                        small("Draft", "wand.and.stars") { onAction(.draft) }
                    }
                case .meeting:
                    if case .eventMode = item.special {
                        small("Turn on event mode", "ticket", prominent: true) { onAction(.open) }
                        small("Not now", "xmark") { onAction(.done) }
                    } else {
                        small("Open", "person.crop.circle") { onAction(.open) }
                    }
                case .lookBack:
                    small("Open", "sparkles", prominent: true) { onAction(.open) }
                    small("Not now", "xmark") { onAction(.done) }
                case .promise:
                    small("Done", "checkmark", prominent: true) { onAction(.done) }
                    small("Remind me", "bell") { onAction(.remind) }
                    small("Ignore", "xmark") { onAction(.ignore) }
                case .celebration:
                    if replied {
                        small("Done", "checkmark", prominent: true) { onAction(.done) }
                    } else {
                        small("Wish", "gift", prominent: true) { onAction(.message) }
                        small("Draft", "wand.and.stars") { onAction(.draft) }
                    }
                case .lifeUpdate:
                    if replied {
                        small("Done", "checkmark", prominent: true) { onAction(.done) }
                    } else {
                        small("Congratulate", "hands.clap", prominent: true) { onAction(.message) }
                        small("Draft", "wand.and.stars") { onAction(.draft) }
                        small("Dismiss", "xmark") { onAction(.done) }
                    }
                case .travel:
                    small("See who's there", "person.3.fill", prominent: true) { onAction(.seeCity) }
                    if !TravelMonitor.isEnabled {
                        small("Alert me when I travel", "bell.badge") { onAction(.travelAlerts) }
                    }
                    small("Not now", "xmark") { onAction(.done) }
                case .drifting:
                    small("Message", "message", prominent: true) { onAction(.message) }
                    small("Call", "phone") { onAction(.call) }
                    small("Snooze", "moon.zzz") { onAction(.snooze(days: 14)) }
                }
            }
        }
        .controlSize(.small)
        .font(.footnote.weight(.medium))
    }

    @ViewBuilder private func small(_ title: String, _ symbol: String, prominent: Bool = false, action: @escaping () -> Void) -> some View {
        let b = Button(action: action) { Label(title, systemImage: symbol).labelStyle(.titleOnly).lineLimit(1) }
        if prominent { b.prominentButtonStyle() } else { b.glassButtonStyle() }
    }

    @ViewBuilder private var menu: some View {
        if item.isAboutAPerson {
            Button { onAction(.open) } label: { Label("Open \(item.firstName)", systemImage: "person.crop.circle") }
        }
        switch item.kind {
        case .waiting:
            Button { onAction(.done) } label: { Label("Done", systemImage: "checkmark") }
            Button { onAction(.snooze(days: 1)) } label: { Label("Snooze 1 day", systemImage: "moon.zzz") }
        case .drifting:
            Button { onAction(.snooze(days: 14)) } label: { Label("Snooze 2 weeks", systemImage: "moon.zzz") }
        case .travel:
            Button { onAction(.seeCity) } label: { Label("See who's there", systemImage: "person.3") }
            Button { onAction(.done) } label: { Label("Not now", systemImage: "xmark") }
        case .lookBack:
            Button { onAction(.done) } label: { Label("Not now", systemImage: "xmark") }
        case .meeting where item.special != nil:
            Button { onAction(.done) } label: { Label("Not now", systemImage: "xmark") }
        case .meeting, .celebration, .lifeUpdate, .promise:
            Button { onAction(.done) } label: { Label(item.kind == .lifeUpdate ? "Dismiss" : "Done", systemImage: "checkmark") }
        }
    }
}

extension ForYouView.Action: Equatable {}

// MARK: - Contextual card bookkeeping

enum ForYouContext {
    /// In priority order.
    enum Card: String, CaseIterable, Hashable {
        case attention, updates, justMet, partner, openLoop, historyFound, sortEveryone, lastTalked, whatsappRefresh, setup, travel, expiring, practice, yearInPeople
    }

    static let firstSeenKey = "forYou.firstSeen"

    static func recordFirstSeen() {
        if UserDefaults.standard.object(forKey: firstSeenKey) == nil {
            UserDefaults.standard.set(Date.now, forKey: firstSeenKey)
        }
    }

    /// The setup checklist only appears during the first week.
    static var isFirstWeek: Bool {
        guard let first = UserDefaults.standard.object(forKey: firstSeenKey) as? Date else { return true }
        return Date.now.timeIntervalSince(first) < 7 * 86_400
    }

    /// Dismissing hides a card until tomorrow, letting the next one rotate in.
    static func dismiss(_ card: Card) {
        UserDefaults.standard.set(Date.now, forKey: "forYou.dismissed.\(card.rawValue)")
    }

    static func isDismissed(_ card: Card) -> Bool {
        guard let d = UserDefaults.standard.object(forKey: "forYou.dismissed.\(card.rawValue)") as? Date else { return false }
        return Calendar.current.isDateInToday(d)
    }

    /// Someone saved with hearts or a pet name ("Princy ❤️", "Bacchu") you haven't confirmed yet, closest first.
    static func likelyPartner(in people: [Person]) -> Person? {
        // Once anyone is confirmed as your partner, stop asking about others.
        guard !people.contains(where: \.isPartner) else { return nil }
        return people.filter(\.isLikelyPartnerUnconfirmed).min { a, b in
            let ra = a.accessLevel?.accessRank ?? 9, rb = b.accessLevel?.accessRank ?? 9
            if ra != rb { return ra < rb }
            if a.isFavorite != b.isFavorite { return a.isFavorite }
            return a.sortKey < b.sortKey
        }
    }

    static func hasRecentEvent(_ groups: [ContactGroup]) -> Bool {
        let weekAgo = Calendar.current.date(byAdding: .day, value: -7, to: .now)!
        return groups.contains { g in
            g.kind == .event && g.memberList.filter { $0.isAddedDateKnown && ($0.createdAt ?? .distantPast) > weekAgo }.count >= 2
        }
    }
}

/// Wraps a contextual card with a quiet "Not now" below it (cards keep their own top-right controls).
private struct DismissibleCard<Content: View>: View {
    let onDismiss: () -> Void
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .trailing, spacing: Spacing.xxs) {
            content
            Button("Not now", action: onDismiss)
                .font(.footnote.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, Spacing.xxs)
                .accessibilityHint("Hides this until tomorrow")
        }
    }
}

private struct UpdatesReviewCard: View {
    let count: Int
    @Environment(AppRouter.self) private var router

    var body: some View {
        Button { router.push(.updates) } label: {
            HStack(spacing: Spacing.s) {
                Image(systemName: "sparkles").font(.title2).foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(count) \(count == 1 ? "update" : "updates") to review")
                        .font(.headline).foregroundStyle(.primary)
                        .contentTransition(.numericText())
                    Text("New jobs, numbers and moves, with where they came from")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .card()
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Add menu

/// The single + on For You. Every way to add someone lives here.
struct AddMenu: View {
    @Environment(AppRouter.self) private var router

    var body: some View {
        Menu {
            Button { router.sheet = .quickAdd(prefill: nil) } label: { Label("Add someone", systemImage: "person.badge.plus") }
            Button { router.sheet = .speakToAdd } label: { Label("Speak to add", systemImage: "waveform") }
            Divider()
            Button { router.requirePremium(.cardScanning) { router.sheet = .scanCards } } label: { Label("Scan a business card", systemImage: "camera.viewfinder") }
            Button { router.sheet = .nfcScan } label: { Label("Tap an NFC card", systemImage: "wave.3.right") }
            Button { router.sheet = .nearbySwap } label: { Label("Swap cards nearby", systemImage: "iphone.radiowaves.left.and.right") }
            Divider()
            Button { router.requirePremium(.conferenceMode) { router.sheet = .conference } } label: { Label("At an event…", systemImage: "ticket") }
        } label: {
            Image(systemName: "plus")
        }
        .accessibilityLabel("Add someone")
    }
}

/// The ways to add someone, laid out at the top of For You instead of hidden behind a +.
struct QuickActionsRow: View {
    @Environment(AppRouter.self) private var router

    private let columns = Array(repeating: GridItem(.flexible(), spacing: Spacing.xs), count: 3)

    var body: some View {
        LazyVGrid(columns: columns, spacing: Spacing.xs) {
            tile("Add", "person.badge.plus") { router.sheet = .quickAdd(prefill: nil) }
            tile("Scan card", "camera.viewfinder") { router.requirePremium(.cardScanning) { router.sheet = .scanCards } }
            tile("Speak", "waveform") { router.sheet = .speakToAdd }
            tile("Swap nearby", "iphone.radiowaves.left.and.right") { router.sheet = .nearbySwap }
            tile("Tap NFC", "wave.3.right") { router.sheet = .nfcScan }
            tile("At an event", "ticket") { router.requirePremium(.conferenceMode) { router.sheet = .conference } }
        }
    }

    private func tile(_ title: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { tileLabel(title, symbol) }
            .buttonStyle(.plain)
            .accessibilityLabel(title == "Add" ? "Add someone" : title)
    }

    private func tileLabel(_ title: String, _ symbol: String) -> some View {
        VStack(spacing: 6) {
            Image(systemName: symbol)
                .font(.title3.weight(.medium))
                .foregroundStyle(.tint)
                .frame(height: 24)
            Text(title)
                .font(.caption.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, Spacing.s)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

// MARK: - Empty state

/// New users get one clear action.
private struct EmptyHomeCard: View {
    @Environment(AppRouter.self) private var router
    @Environment(SyncCoordinator.self) private var sync
    @State private var hasContactsAccess = AppleContactsSync.hasAccess

    var body: some View {
        VStack(spacing: Spacing.m) {
            Image(systemName: "person.2.wave.2.fill").font(.system(size: 42)).foregroundStyle(.tint)
            VStack(spacing: Spacing.xs) {
                Text("Your people will show up here").font(.headline)
                Text(hasContactsAccess
                     ? "Add someone you met recently. Just type “Sam, Stripe, met at the YC dinner”."
                     : "Bring in your contacts and Contax will suggest who to catch up with and what's coming up.")
                    .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            if hasContactsAccess {
                Button { router.sheet = .quickAdd(prefill: nil) } label: {
                    Text("Add someone").frame(maxWidth: .infinity)
                }
                .prominentButtonStyle().controlSize(.large)
            } else {
                Button {
                    Task {
                        if await AppleContactsSync.shared.requestAccess() {
                            hasContactsAccess = true
                            sync.start(persistence: .shared)
                            await sync.syncContacts()
                        }
                    }
                } label: {
                    Text("Bring in my contacts").frame(maxWidth: .infinity)
                }
                .prominentButtonStyle().controlSize(.large)
            }
        }
        .frame(maxWidth: .infinity)
        .card(padding: Spacing.l)
    }
}

