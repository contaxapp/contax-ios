import CoreData
import SwiftUI

// MARK: - Store

/// "Who is this to me?" set by the user: on the person screen's Relationship chip, or by confirming
/// "Is Princy your partner?". Stored on the person as a marked Relationship (never synced to their card).
@MainActor
enum RelationshipToMe {
    /// Choices on the Relationship menu: (kind, label, title).
    struct Choice: Identifiable, Hashable {
        let kind: String
        let label: String?
        let title: String
        var id: String { kind + (label ?? "") }
    }

    static let partnerChoices: [Choice] = [
        .init(kind: "spouse", label: "wife", title: "Wife"),
        .init(kind: "spouse", label: "husband", title: "Husband"),
        .init(kind: "partner", label: "partner", title: "Partner"),
    ]
    static let otherChoices: [Choice] = [
        .init(kind: "parent", label: nil, title: "Parent"),
        .init(kind: "child", label: nil, title: "Child"),
        .init(kind: "sibling", label: nil, title: "Sibling"),
        .init(kind: "family", label: nil, title: "Family"),
        .init(kind: "friend", label: nil, title: "Friend"),
        .init(kind: "colleague", label: nil, title: "Colleague"),
    ]

    /// Your own contact card in Apple Contacts (iOS doesn't expose the Me card), if write-back can reach it:
    /// your Contax card once it's linked to it, else the imported card that has your name.
    static func myLinkedCard(in ctx: NSManagedObjectContext) -> Person? {
        guard Preferences.shared.writeBackToContacts else { return nil }
        if let me = DataStore.me(in: ctx), ContactLinkStore.shared.link(for: me.uuid) != nil { return me }
        let people = DataStore.allPeople(in: ctx)
        return CircleSuggester.selfCards(in: ctx, people: people, userName: Preferences.shared.userName)
            .first { !$0.isMe && ContactLinkStore.shared.link(for: $0.uuid) != nil }
    }

    /// Sets (or clears, with nil) what this person is to you.
    ///  - Partners go in Core with no reconnect nudges, and in the Family group.
    ///  - Other family goes in the Family group; uncircled parents, children and siblings go in Core.
    ///  - `alsoOnMyCard` adds the relation to your own contact card too (only when write-back is on).
    static func set(_ choice: Choice?, for p: Person, alsoOnMyCard: Bool = false, in ctx: NSManagedObjectContext) {
        for r in p.relationshipList where r.isToMe { ctx.delete(r) }
        ctx.processPendingChanges()
        defer {
            p.modifiedAt = .now
            ctx.saveIfNeeded()
            SyncCoordinator.shared.scheduleDerivedRefresh()
        }
        guard let choice else {
            if p.reconnectDays == FamilySignals.noCadence { p.reconnectDays = 0 }
            return
        }
        let r = Relationship(context: ctx)
        r.kind = choice.kind
        r.note = Relationship.toMeMarker + (choice.label.map { ":\($0)" } ?? "")
        r.otherName = Preferences.shared.userName.isEmpty ? "Me" : Preferences.shared.userName
        r.person = p
        FamilySignals.dismissPartnerPrompt(p.uuid)

        DataStore.seedDefaults(in: ctx)
        let levels = DataStore.groups(in: ctx, kind: .accessLevel)
        let isFamily = FamilySignals.familyKinds.contains(choice.kind)
        if FamilySignals.partnerKinds.contains(choice.kind) {
            if let core = levels.first(where: { $0.accessRank == 1 }) { DataStore.setAccessLevel(core, for: p) }
            p.reconnectDays = FamilySignals.noCadence
            p.snoozedUntil = nil
        } else {
            if p.reconnectDays == FamilySignals.noCadence { p.reconnectDays = 0 }
            if ["parent", "child", "sibling"].contains(choice.kind), p.accessLevel == nil,
               let core = levels.first(where: { $0.accessRank == 1 }) { DataStore.setAccessLevel(core, for: p) }
            if choice.kind == "parent", p.reconnectDays == 0 { p.reconnectDays = FamilySignals.parentCadence }
        }
        if isFamily {
            let family = CircleSuggester.familyGroup(in: ctx)
            if !p.groupList.contains(family) { p.addToGroups(family) }
        }
        if alsoOnMyCard, let card = myLinkedCard(in: ctx), card != p, ["spouse", "partner", "parent", "child", "sibling", "friend", "colleague"].contains(choice.kind),
           !card.relationshipList.contains(where: { $0.otherPersonID == p.uuid && $0.kind == choice.kind }) {
            let mine = Relationship(context: ctx)
            mine.kind = choice.kind
            mine.otherName = p.displayName
            mine.otherPersonID = p.uuid
            mine.person = card
            card.modifiedAt = .now
            SyncCoordinator.shared.scheduleContactsSync(after: 2)
        }
    }
}

// MARK: - Partner confirmation

/// "Is Princy your partner?  Wife · Husband · Partner · No" — hearts and pet names are only a hint.
struct PartnerConfirmCard: View {
    @ObservedObject var person: Person
    var showsAvatar = false
    var onDone: (() -> Void)? = nil
    @Environment(\.managedObjectContext) private var ctx
    @Environment(AppRouter.self) private var router
    @State private var alsoOnMyCard = false

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            HStack(alignment: .top, spacing: Spacing.s) {
                if showsAvatar {
                    Button { router.push(.person(person.objectID)) } label: { AvatarView(person: person, size: 44) }.buttonStyle(.plain)
                } else {
                    Image(systemName: "heart.fill").font(.title3).foregroundStyle(.pink)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("Is \(person.firstName) your partner?").font(.headline)
                    Text("Contax won't nudge you to reconnect with your partner, and keeps them in Core.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            FlowLayout(spacing: Spacing.xs) {
                ForEach(RelationshipToMe.partnerChoices) { c in
                    Button { confirm(c) } label: { Chip(title: c.title, tint: .pink) }.buttonStyle(.plain)
                }
                Button {
                    FamilySignals.dismissPartnerPrompt(person.uuid)
                    person.objectWillChange.send()
                    onDone?()
                } label: { Chip(title: "No", tint: .secondary) }
                .buttonStyle(.plain)
            }
            if RelationshipToMe.myLinkedCard(in: ctx) != nil {
                Toggle("Also add to my contact card", isOn: $alsoOnMyCard).font(.subheadline)
            }
        }
        .card()
    }

    private func confirm(_ c: RelationshipToMe.Choice) {
        withAnimation(.smooth) {
            RelationshipToMe.set(c, for: person, alsoOnMyCard: alsoOnMyCard, in: ctx)
        }
        router.show(toast: "\(person.firstName) is your \(c.title.lowercased())")
        onDone?()
    }
}

// MARK: - Relationship chip

/// Header chip on the person screen: "Wife", "Parent", "Friend"… or "Relationship" when unset.
struct RelationshipChipMenu: View {
    @ObservedObject var person: Person
    @Environment(\.managedObjectContext) private var ctx

    var body: some View {
        Menu {
            Menu("Partner") {
                ForEach(RelationshipToMe.partnerChoices) { c in button(c) }
            }
            ForEach(RelationshipToMe.otherChoices) { c in button(c) }
            if person.relationToMeRecord != nil {
                Divider()
                Button("Not set", role: .destructive) { RelationshipToMe.set(nil, for: person, in: ctx) }
            }
        } label: {
            if let t = person.relationToMeTitle {
                Chip(title: t, symbol: person.relationToMeRecord?.relationshipKind.symbol ?? "person.2.fill", tint: .pink, selected: true)
            } else {
                Chip(title: "Relationship", symbol: "person.2", tint: .secondary)
            }
        }
        .accessibilityLabel("Relationship to you: \(person.relationToMeTitle ?? "not set")")
    }

    private func button(_ c: RelationshipToMe.Choice) -> some View {
        let current = person.relationToMeRecord
        let selected = current?.kind == c.kind && (c.label == nil || current?.toMeLabel == c.label)
        return Button {
            RelationshipToMe.set(c, for: person, in: ctx)
        } label: {
            if selected { Label(c.title, systemImage: "checkmark") } else { Text(c.title) }
        }
    }
}

// MARK: - Where history comes from

/// One quiet line when Contax has no message history for someone: iPhone can't read Messages or WhatsApp.
struct HistorySourceNote: View {
    @ObservedObject var person: Person
    @State private var whatsapp = false

    var body: some View {
        if !person.isMe, !person.interactionList.contains(where: \.isMessageTouchpoint) {
            HStack(alignment: .firstTextBaseline, spacing: Spacing.xs) {
                Image(systemName: "laptopcomputer").font(.caption).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 4) {
                    Text("WhatsApp and iMessage history comes from Contax for Mac.")
                        .font(.caption).foregroundStyle(.secondary)
                    HStack(spacing: Spacing.s) {
                        NavigationLink { MacCompanionView() } label: { Text("Set up on Mac").font(.caption.weight(.semibold)) }
                        Button("Import a WhatsApp export") { whatsapp = true }.font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.borderless)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Spacing.xs)
            .sheet(isPresented: $whatsapp) { WhatsAppRefreshSheet(personName: person.firstName) }
        }
    }
}
