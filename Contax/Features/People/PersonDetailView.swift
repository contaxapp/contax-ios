import Charts
import CoreData
import MapKit
import SwiftUI
import TipKit

struct PersonDetailView: View {
    @ObservedObject var person: Person

    @Environment(\.managedObjectContext) private var ctx
    @Environment(\.dismiss) private var dismiss
    @Environment(AppRouter.self) private var router
    @Environment(Preferences.self) private var prefs
    @Environment(PremiumStore.self) private var premium

    @FetchRequest(sortDescriptors: [NSSortDescriptor(key: "accessRank", ascending: true)],
                  predicate: NSPredicate(format: "kindRaw == 1"))
    private var circles: FetchedResults<ContactGroup>

    @State private var confirmDelete = false
    @State private var confirmThisIsMe = false
    @State private var showLayoutEditor = false
    @State private var mail: MailDraft?
    @State private var zoomImage: ZoomImage?
    @State private var showTemplates = false

    @State private var lateCallNumber: String?
    @State private var callTick = 0
    @State private var actionTick = 0
    @Environment(\.dynamicTypeSize) private var typeSize

    struct MailDraft: Identifiable { let id = UUID(); let to: String }
    struct ZoomImage: Identifiable { let id = UUID(); let data: Data }

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                header
                actionBar.tourAnchor(.personActions)
                ContactsWriteIssueRow(personID: person.uuid)
                if !person.isMe { MeCardSuggestionCard(personID: person.uuid) { confirmThisIsMe = true } }
                if person.isArchived { archivedBanner }
                if !person.isMe, !person.pendingUpdates.isEmpty { updatesBanner }
                if person.isLikelyPartnerUnconfirmed { PartnerConfirmCard(person: person) }
                if person.isDueForReconnect { reconnectBanner }
                LastTalkedPrompt(person: person)
                WhatsAppRefreshPrompt(person: person)
                RelationshipBriefCard(person: person)
                MessageInsightsSection(person: person)
                ConversationStartersCard(person: person)
                FreshnessSection(person: person)
                if person.isIncomplete || person.completeness.score < 0.75 { completenessNudge }
                FactsSection(person: person)
                NoteSuggestionsCard(person: person)
                ConnectionsSection(person: person)
                ForEach(prefs.visibleSections) { section in
                    sectionView(section)
                }
                HistorySourceNote(person: person)
                footer
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 32)
            .animation(.spring(duration: 0.4), value: person.isDueForReconnect)
        }
        .clearTopEdge()
        .personHandoff(person)
        .sheet(isPresented: $showLayoutEditor) { LayoutEditorSheet() }
        .sheet(isPresented: $showTemplates) { MessageTemplateSheet(person: person) }
        .background(alignment: .top) {
            PersonHeroBackground(seed: person.displayName).frame(height: 420)
        }
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        .modifier(PeopleZoomDestination(id: person.objectID))
        .sensoryFeedback(.impact(weight: .medium), trigger: callTick)
        .sensoryFeedback(.selection, trigger: actionTick)
        .confirmationDialog(lateCallTitle, isPresented: Binding(get: { lateCallNumber != nil }, set: { if !$0 { lateCallNumber = nil } }), titleVisibility: .visible) {
            Button("Call anyway") { if let n = lateCallNumber { placeCall(n) }; lateCallNumber = nil }
            if person.nextGoodTimeToCall != nil {
                Button("Remind me at 9 AM their time") { remindToCall(); lateCallNumber = nil }
            }
            Button("Cancel", role: .cancel) { lateCallNumber = nil }
        } message: {
            Text("They're probably asleep. Contax can remind you when it's a good time.")
        }
        .navigationTitle(person.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { toolbar }
        .onAppear {
            person.lastViewedAt = .now
            ctx.saveIfNeeded()
        }
        .userActivity(SpotlightIndexer.viewPersonActivity) { activity in
            activity.title = person.displayName
            activity.userInfo = ["id": person.uuid.uuidString]
            activity.isEligibleForSearch = true
            activity.isEligibleForPrediction = true
        }
        .confirmationDialog("Is \(person.displayName) you?", isPresented: $confirmThisIsMe, titleVisibility: .visible) {
            Button("This Is Me") { makeThisMe() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Their details, history and notes merge into your contact card, and the card in Apple Contacts becomes yours. It's kept, not deleted.")
        }
        .confirmationDialog("Delete \(person.displayName)?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                let p = person
                dismiss()
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(350))
                    PeopleActions.delete([p], in: ctx)
                    router.show(toast: "Deleted")
                }
            }
        } message: {
            Text("This removes them from Contax on all your devices\(prefs.writeBackToContacts && prefs.propagateDeletes ? " and from Apple Contacts" : "").")
        }
        .sheet(item: $mail) { draft in
            MailComposer(to: [draft.to], subject: "", body: "") { result in
                if result == .sent {
                    DataStore.logInteraction(.email, with: person, summary: "Sent an email")
                    ctx.saveIfNeeded()
                }
            }
            .ignoresSafeArea()
        }
        .fullScreenCover(item: $zoomImage) { z in
            ZoomedImageView(data: z.data)
        }
    }

    // MARK: Header

    private var header: some View {
        VStack(spacing: 10) {
            WarmthAvatar(person: person, size: 124)
                .shadow(color: .black.opacity(0.12), radius: 16, y: 8)
                .padding(.top, 8)
            // Solid material pill so the label stays legible over the mesh gradient in light and dark.
            HStack(spacing: 5) {
                Circle().fill(Warmth.color(person.warmth)).frame(width: 7, height: 7)
                Text(person.warmthLabel)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
            }
            .padding(.horizontal, 10).padding(.vertical, 4)
            .background(.regularMaterial, in: Capsule())
            .accessibilityElement(children: .combine)
            VStack(spacing: 4) {
                HStack(spacing: 8) {
                    Text(person.displayName)
                        .font(.largeTitle.weight(.bold))
                        .multilineTextAlignment(.center)
                    if person.isFavorite {
                        Image(systemName: "star.fill").foregroundStyle(.yellow).font(.title3)
                            .symbolEffect(.bounce, value: person.isFavorite)
                    }
                    PronunciationButton(person: person)
                }
                let phonetic = [person.phoneticGivenName ?? "", person.phoneticFamilyName ?? ""].filter { !$0.isEmpty }.joined(separator: " ")
                if !phonetic.isEmpty || person.pronunciationAudio != nil {
                    HStack(spacing: 8) {
                        if !phonetic.isEmpty {
                            Text(phonetic.lowercased()).font(.subheadline.smallCaps()).foregroundStyle(.secondary)
                                .accessibilityLabel("Pronounced \(phonetic)")
                        }
                        Button { router.push(.namePracticeFrom(.person(person.objectID))) } label: {
                            Label("Practice", systemImage: "brain.head.profile")
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 9).padding(.vertical, 4)
                                .background(.regularMaterial, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.tint)
                        .accessibilityLabel("Practice \(person.firstName)'s name")
                    }
                }
                if let nick = person.nickname, !nick.isEmpty, nick != person.displayName {
                    Text("“\(nick)”").font(.subheadline).foregroundStyle(.secondary)
                }
                if !person.subtitle.isEmpty {
                    Text(person.subtitle).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
            }
            // One row when it fits; the Relationship chip drops to its own line on narrow screens.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    LocalTimeChip(person: person)
                    if prefs.showAccessLevels { circleMenu }
                    if !person.isMe { RelationshipChipMenu(person: person) }
                }
                VStack(spacing: 8) {
                    HStack(spacing: 8) {
                        LocalTimeChip(person: person)
                        if prefs.showAccessLevels { circleMenu }
                    }
                    if !person.isMe { RelationshipChipMenu(person: person) }
                }
            }
            if !person.customGroups.isEmpty {
                FlowLayout(spacing: 6) {
                    ForEach(person.customGroups) { g in
                        Button { router.push(.group(g.objectID)) } label: {
                            Chip(title: g.displayName, symbol: g.symbol, tint: g.color)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .frame(maxWidth: .infinity)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var circleMenu: some View {
        Menu {
            ForEach(circles) { c in
                Button {
                    DataStore.setAccessLevel(c, for: person)
                    ctx.saveIfNeeded()
                } label: {
                    if person.accessLevel == c { Label(c.displayName, systemImage: "checkmark") } else { Label(c.displayName, systemImage: c.symbol) }
                }
            }
            Divider()
            Button("No Circle") {
                DataStore.setAccessLevel(nil, for: person)
                ctx.saveIfNeeded()
            }
        } label: {
            if let level = person.accessLevel {
                Chip(title: level.displayName, symbol: level.symbol, tint: level.color, selected: true)
            } else {
                Chip(title: "Add to a Circle", symbol: "circle.dashed", tint: .secondary)
            }
        }
        .accessibilityLabel("Circle: \(person.accessLevel?.displayName ?? "none")")
        .tourAnchor(.personCircle)
    }

    // MARK: Actions

    private var actionBar: some View {
        GlassGroup(spacing: 10) {
            let layout = typeSize.isAccessibilitySize
                ? AnyLayout(GridLayoutAdapter())
                : AnyLayout(HStackLayout(spacing: 10))
            layout {
                callButton
                messageButton
                emailButton
                ActionButton(title: "Introduce", symbol: "point.3.connected.trianglepath.dotted") {
                    router.sheet = .introduce(person.objectID)
                }
                ActionButton(title: "Organize", symbol: "square.stack.3d.up") {
                    router.sheet = .addToGroups([person.objectID])
                }
                ActionButton(title: "Log", symbol: "plus.bubble") {
                    router.sheet = .logInteraction(person.objectID, nil)
                }
            }
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private var callButton: some View {
        let phones = person.phoneList
        if phones.count > 1 {
            Menu {
                ForEach(phones, id: \.objectID) { ph in
                    Button("\((ph.label ?? "phone").capitalized): \(ph.value ?? "")") { attemptCall(ph.value ?? "") }
                }
                Divider()
                ForEach(phones, id: \.objectID) { ph in
                    Button { Communicator.facetime(ph.value ?? "") } label: { Label("FaceTime \(ph.value ?? "")", systemImage: "video") }
                }
            } label: { ActionLabel(title: "Call", symbol: "phone.fill") }
        } else {
            Menu {
                if let n = phones.first?.value {
                    Button { attemptCall(n) } label: { Label("Call \(n)", systemImage: "phone") }
                    Button { Communicator.facetime(n) } label: { Label("FaceTime", systemImage: "video") }
                }
            } label: { ActionLabel(title: "Call", symbol: "phone.fill", disabled: phones.isEmpty) }
            primaryAction: {
                if let n = phones.first?.value { attemptCall(n) }
            }
            .disabled(phones.isEmpty)
        }
    }

    private var messageButton: some View {
        let phones = person.phoneList
        return Menu {
            ForEach(phones, id: \.objectID) { ph in
                Button { message(ph.value ?? "") } label: { Label("Message \(ph.value ?? "")", systemImage: "message") }
            }
            if !phones.isEmpty { Divider() }
            ForEach(phones, id: \.objectID) { ph in
                Button {
                    _ = Communicator.whatsapp(ph.value ?? "")
                    DataStore.logInteraction(.message, with: person, summary: "WhatsApp")
                    ctx.saveIfNeeded()
                } label: { Label("WhatsApp \(ph.value ?? "")", systemImage: "bubble.left.and.text.bubble.right") }
            }
            if !phones.isEmpty {
                Divider()
                Button { showTemplates = true } label: { Label("Use a Template…", systemImage: "text.badge.star") }
            }
        } label: {
            ActionLabel(title: "Message", symbol: "message.fill", disabled: phones.isEmpty)
        } primaryAction: {
            if let n = phones.first?.value { message(n) }
        }
        .disabled(phones.isEmpty)
        .popoverTip(phones.isEmpty ? nil : TemplatesTip())
    }

    private var emailButton: some View {
        let emails = person.emailList
        return Menu {
            ForEach(emails, id: \.objectID) { e in
                Button(e.value ?? "") { email(e.value ?? "") }
            }
            if !emails.isEmpty {
                Divider()
                Button { showTemplates = true } label: { Label("Use a Template…", systemImage: "text.badge.star") }
            }
        } label: {
            ActionLabel(title: "Email", symbol: "envelope.fill", disabled: emails.isEmpty)
        } primaryAction: {
            if let e = emails.first?.value { email(e) }
        }
        .disabled(emails.isEmpty)
    }

    private var lateCallTitle: String {
        guard let tz = TimeZoneResolver.timeZone(for: person) else { return "" }
        return "It's \(TimeZoneResolver.localTimeString(for: tz)) for \(person.firstName)"
    }

    private func attemptCall(_ number: String) {
        if person.isOutsideWakingHours { lateCallNumber = number } else { placeCall(number) }
    }

    private func placeCall(_ number: String) {
        callTick += 1
        Communicator.call(number, person: person)
    }

    private func remindToCall() {
        guard let when = person.nextGoodTimeToCall else { return }
        let r = Reminder(context: ctx)
        r.title = "Call \(person.firstName)"
        r.dueDate = when
        r.person = person
        ctx.saveIfNeeded()
        Task { _ = await NotificationScheduler.shared.requestAuthorization(); NotificationScheduler.shared.reschedule(force: true) }
        router.show(toast: "I'll remind you at \(when.formatted(date: .omitted, time: .shortened)) — 9 AM for \(person.firstName)")
    }

    /// Suggested changes for this person (new job, number, city), waiting for a yes or no.
    private var updatesBanner: some View {
        let n = person.pendingUpdates.count
        return Button { router.push(.updates) } label: {
            HStack(spacing: 12) {
                Image(systemName: "sparkles").font(.title3).foregroundStyle(.mint)
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(n) suggested \(n == 1 ? "change" : "changes") for \(person.firstName)").font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text(person.pendingUpdates.prefix(2).map { u in
                        [u.updateField.title, u.suggestedValue ?? ""].filter { !$0.isEmpty }.joined(separator: ": ")
                    }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer()
                Text("Review").font(.subheadline.weight(.semibold)).foregroundStyle(.tint)
            }
            .card(padding: 12)
        }
        .buttonStyle(.plain)
    }

    private var archivedBanner: some View {
        HStack(spacing: 12) {
            Image(systemName: "archivebox.fill").foregroundStyle(.secondary)
            Text("Archived — hidden from your lists and suggestions.").font(.subheadline)
            Spacer()
            Button("Restore") {
                withAnimation { person.isArchived = false; ctx.saveIfNeeded() }
            }
            .glassButtonStyle().controlSize(.small)
        }
        .card(padding: 12)
    }

    private func message(_ number: String) {
        Communicator.openMessages(number)
        DataStore.logInteraction(.message, with: person, summary: "Messaged")
        ctx.saveIfNeeded()
    }

    private func email(_ address: String) {
        if Communicator.canSendMail {
            mail = MailDraft(to: address)
        } else {
            Communicator.openMail(address)
            DataStore.logInteraction(.email, with: person, summary: "Emailed")
            ctx.saveIfNeeded()
        }
    }

    // MARK: Banners

    private var reconnectBanner: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "arrow.triangle.2.circlepath")
                .font(.title3).foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 6) {
                Text(person.isFamilyMember ? "Time to \(person.reachOutPhrase.prefix(1).lowercased() + person.reachOutPhrase.dropFirst())" : "Time to reconnect").font(.headline)
                Text("\(ReconnectEngine.sinceLastContact(person)). You aim for every \(cadenceTitle(person.effectiveReconnectDays).lowercased()).")
                    .font(.subheadline).foregroundStyle(.secondary)
                HStack {
                    Button("Log catch-up") { router.sheet = .logInteraction(person.objectID, .meeting) }
                        .prominentButtonStyle().controlSize(.small)
                    Button("Snooze 2 weeks") { snooze() }
                        .glassButtonStyle().controlSize(.small)
                }
                .padding(.top, 2)
            }
        }
        .card()
    }

    private var completenessNudge: some View {
        let c = person.completeness
        return Button { router.sheet = .editPerson(person.objectID) } label: {
            HStack(spacing: 12) {
                CompletenessRing(score: c.score, size: 38)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Complete \(person.firstName)'s profile").font(.subheadline.weight(.semibold))
                    Text("Add: " + c.missing.prefix(4).joined(separator: ", "))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer()
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .card(padding: 12)
        }
        .buttonStyle(.plain)
    }

    // MARK: Sections

    @ViewBuilder
    private func sectionView(_ s: PersonSection) -> some View {
        switch s {
        case .phones: phonesSection
        case .emails: emailsSection
        case .work: workSection
        case .location: locationSection
        case .dates: datesSection
        case .socials: socialsSection
        case .howWeMet: howWeMetSection
        case .notes: NotesSection(person: person)
        case .reminders: RemindersSection(person: person)
        case .timeline: TimelineSection(person: person)
        case .card: cardSection
        case .groups: groupsSection
        case .photos: PhotosTogetherSection(person: person)
        }
    }

    @ViewBuilder
    private var phonesSection: some View {
        let phones = person.phoneList
        if !phones.isEmpty {
            DetailCard(section: .phones) {
                ForEach(phones, id: \.objectID) { ph in
                    let value = ph.value ?? ""
                    Button { attemptCall(value) } label: {
                        FieldRow(label: ph.label ?? "phone", value: value, valueFont: .title3.weight(.medium), trailingSymbol: "phone.fill")
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button { UIPasteboard.general.string = value } label: { Label("Copy", systemImage: "doc.on.doc") }
                        Button { message(value) } label: { Label("Message", systemImage: "message") }
                        Button { _ = Communicator.whatsapp(value) } label: { Label("WhatsApp", systemImage: "bubble.left.and.text.bubble.right") }
                        Button { Communicator.facetime(value) } label: { Label("FaceTime", systemImage: "video") }
                    }
                    if ph != phones.last { Divider() }
                }
            }
        }
    }

    @ViewBuilder
    private var emailsSection: some View {
        let emails = person.emailList
        if !emails.isEmpty {
            DetailCard(section: .emails) {
                ForEach(emails, id: \.objectID) { e in
                    let value = e.value ?? ""
                    Button { email(value) } label: {
                        FieldRow(label: e.label ?? "email", value: value, trailingSymbol: "envelope")
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button { UIPasteboard.general.string = value } label: { Label("Copy", systemImage: "doc.on.doc") }
                    }
                    if e != emails.last { Divider() }
                }
            }
        }
    }

    @ViewBuilder
    private var workSection: some View {
        let title = person.jobTitle ?? "", org = person.organization ?? "", dept = person.department ?? ""
        if !title.isEmpty || !org.isEmpty || !dept.isEmpty {
            DetailCard(section: .work) {
                if !org.isEmpty { FieldRow(label: "company", value: org) }
                if !title.isEmpty { if !org.isEmpty { Divider() }; FieldRow(label: "title", value: title) }
                if !dept.isEmpty { Divider(); FieldRow(label: "department", value: dept) }
            }
        }
    }

    @ViewBuilder
    private var locationSection: some View {
        let addresses = person.addressList
        let tz = TimeZoneResolver.timeZone(for: person)
        if !person.locationLine.isEmpty || !addresses.isEmpty || tz != nil {
            DetailCard(section: .location) {
                if !person.locationLine.isEmpty {
                    FieldRow(label: "based in", value: person.locationLine)
                }
                if let tz {
                    if !person.locationLine.isEmpty { Divider() }
                    TimelineView(.everyMinute) { _ in
                        FieldRow(label: "local time",
                                 value: "\(TimeZoneResolver.localTimeString(for: tz)) · \(TimeZoneResolver.offsetDescription(for: tz))",
                                 trailingSymbol: "clock")
                    }
                }
                ForEach(addresses, id: \.objectID) { a in
                    Divider()
                    Button { Communicator.openMaps(a.singleLine) } label: {
                        FieldRow(label: a.label ?? "address", value: a.singleLine, trailingSymbol: "map")
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    @ViewBuilder
    private var datesSection: some View {
        let upcoming = person.upcomingDates(within: 366)
        if !upcoming.isEmpty {
            DetailCard(section: .dates) {
                ForEach(Array(upcoming.enumerated()), id: \.offset) { idx, d in
                    HStack(spacing: 12) {
                        Image(systemName: d.symbol).foregroundStyle(d.label == "Birthday" ? .pink : .red)
                            .frame(width: 24)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(d.label).font(.caption).foregroundStyle(.secondary)
                            Text(d.date.formatted(.dateTime.month(.wide).day())).font(.body)
                        }
                        Spacer()
                        VStack(alignment: .trailing, spacing: 2) {
                            Text(d.daysAway == 0 ? "Today 🎉" : d.daysAway == 1 ? "Tomorrow" : "in \(d.daysAway) days")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(d.daysAway <= 7 ? Color.accentColor : .secondary)
                            if let t = d.turning { Text("turns \(t)").font(.caption).foregroundStyle(.secondary) }
                        }
                    }
                    .padding(.vertical, 4)
                    if idx < upcoming.count - 1 { Divider() }
                }
                Divider()
                AlwaysRemindToggle(person: person).padding(.vertical, 4)
            }
        }
    }

    @ViewBuilder
    private var socialsSection: some View {
        let socials = person.socialList
        if !socials.isEmpty {
            DetailCard(section: .socials) {
                ForEach(socials, id: \.objectID) { s in
                    Button { Communicator.open(social: s) } label: {
                        HStack(spacing: 12) {
                            Image(systemName: LabelOptions.socialSymbol(s.service ?? "")).frame(width: 24).foregroundStyle(.tint)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(LabelOptions.socialTitle(s.service ?? "")).font(.caption).foregroundStyle(.secondary)
                                Text((s.username?.isEmpty == false ? s.username : s.urlString) ?? "").lineLimit(1)
                            }
                            Spacer()
                            Image(systemName: "arrow.up.right").font(.caption).foregroundStyle(.tertiary)
                        }
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    if s != socials.last { Divider() }
                }
            }
        }
    }

    @ViewBuilder
    private var howWeMetSection: some View {
        let metAt = person.metAt ?? "", event = person.metEvent ?? "", place = person.createdPlace ?? ""
        if !metAt.isEmpty || !event.isEmpty || person.metDate != nil || person.createdLatitude != 0 {
            DetailCard(section: .howWeMet) {
                if !event.isEmpty { FieldRow(label: "event", value: event) }
                if !metAt.isEmpty { if !event.isEmpty { Divider() }; FieldRow(label: "where", value: metAt) }
                if let d = person.metDate {
                    Divider()
                    FieldRow(label: "when", value: d.formatted(date: .long, time: .omitted))
                }
                Divider()
                FieldRow(label: "added", value: person.addedDescription)
                if person.createdLatitude != 0 || person.createdLongitude != 0 {
                    let coord = CLLocationCoordinate2D(latitude: person.createdLatitude, longitude: person.createdLongitude)
                    Map(initialPosition: .region(MKCoordinateRegion(center: coord, latitudinalMeters: 800, longitudinalMeters: 800)), interactionModes: []) {
                        Marker(place.isEmpty ? "Met here" : place, systemImage: "sparkles", coordinate: coord)
                    }
                    .frame(height: 140)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .padding(.top, 6)
                    .accessibilityLabel("Map of where you met: \(place)")
                }
            }
        }
    }

    @ViewBuilder
    private var cardSection: some View {
        if person.cardFrontData != nil || person.cardBackData != nil {
            DetailCard(section: .card) {
                HStack(spacing: 12) {
                    ForEach([person.cardFrontData, person.cardBackData].compactMap { $0 }, id: \.self) { data in
                        if let ui = UIImage(data: data) {
                            Button { zoomImage = ZoomImage(data: data) } label: {
                                Image(uiImage: ui).resizable().scaledToFit()
                                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                    .shadow(color: .black.opacity(0.1), radius: 4, y: 2)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Business card photo")
                        }
                    }
                }
                .frame(maxHeight: 150)
            }
        }
    }

    private var groupsSection: some View {
        DetailCard(section: .groups) {
            let groups = person.customGroups
            if groups.isEmpty {
                Text("Not in any groups yet").foregroundStyle(.secondary).font(.subheadline)
            } else {
                ForEach(groups) { g in
                    Button { router.push(.group(g.objectID)) } label: {
                        HStack(spacing: 12) {
                            GroupIcon(group: g, size: 30)
                            Text(g.displayName)
                            Spacer()
                            Text("\(g.memberCount)").foregroundStyle(.secondary).font(.subheadline)
                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    if g != groups.last { Divider() }
                }
            }
            Button { router.sheet = .addToGroups([person.objectID]) } label: {
                Label("Add to Group", systemImage: "plus.circle.fill").font(.subheadline.weight(.medium))
            }
            .padding(.top, 4)
        }
    }

    private var footer: some View {
        VStack(spacing: 4) {
            Text(person.addedDescription + (person.isAddedDateKnown && person.createdPlace?.isEmpty == false ? " · \(person.createdPlace!)" : ""))
            if let m = person.modifiedAt, m.timeIntervalSince(person.createdAt ?? m) > 60 {
                Text("Updated \(m.formatted(.relative(presentation: .named)))")
            }
            if let exp = person.expiresAt {
                Text("Expires \(exp.formatted(date: .abbreviated, time: .omitted))").foregroundStyle(.orange)
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity)
        .padding(.top, 4)
    }

    // MARK: Toolbar

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Button("Edit") { router.sheet = .editPerson(person.objectID) }
        }
        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                Button { PeopleActions.toggleFavorite(person) } label: {
                    Label(person.isFavorite ? "Remove from Favorites" : "Add to Favorites", systemImage: person.isFavorite ? "star.slash" : "star")
                }
                Section("Share") {
                    if let url = ContactLinkCodec.url(for: person.snapshot(includeNotes: false)) {
                        ShareLink(item: url, subject: Text(person.displayName), message: Text("Here's \(person.firstName)'s contact")) {
                            Label("Share Contact Link", systemImage: "link")
                        }
                    }
                    ShareLink(item: VCardTransfer(person: person), preview: SharePreview(person.displayName)) {
                        Label("Share vCard", systemImage: "person.crop.square.filled.and.at.rectangle")
                    }
                    ShareToTeamButton(people: [person], title: person.displayName)
                    Button { router.sheet = .shareMe } label: { Label("Share My Card", systemImage: "qrcode") }
                    Button { router.sheet = .nearbySwap } label: { Label("Swap Cards Nearby", systemImage: "iphone.radiowaves.left.and.right") }
                }
                Section("Keep in touch") {
                    Button { snooze() } label: { Label("Snooze Reminders for 2 Weeks", systemImage: "moon.zzz") }
                    Menu {
                        Picker("Cadence", selection: Binding(
                            get: { Int(person.reconnectDays) },
                            set: { person.reconnectDays = Int16($0); ctx.saveIfNeeded() })) {
                            Text("Circle default").tag(0)
                            ForEach([7, 14, 30, 60, 90, 180, 365], id: \.self) { d in Text(cadenceTitle(d)).tag(d) }
                            Text("Never").tag(Int(FamilySignals.noCadence))
                        }
                    } label: { Label("Check-in Frequency", systemImage: "arrow.triangle.2.circlepath") }
                }
                Button {
                    router.requirePremium(.history) { router.push(.history(person.objectID)) }
                } label: { Label("Edit History", systemImage: "clock.arrow.circlepath") }
                Button { showLayoutEditor = true } label: { Label("Customise This Layout", systemImage: "rectangle.stack") }
                if !person.isMe {
                    Button { confirmThisIsMe = true } label: { Label("This Is Me", systemImage: "person.crop.circle.badge.checkmark") }
                }
                Divider()
                Button {
                    person.isArchived.toggle()
                    ctx.saveIfNeeded()
                    router.show(toast: person.isArchived ? "Archived \(person.firstName)" : "Restored")
                } label: {
                    Label(person.isArchived ? "Unarchive" : "Archive", systemImage: person.isArchived ? "tray.and.arrow.up" : "archivebox")
                }
                Button(role: .destructive) { confirmDelete = true } label: { Label("Delete", systemImage: "trash") }
            } label: {
                Image(systemName: "ellipsis")
            }
            .accessibilityLabel("More")
        }
    }

    /// Merges this person into your contact card and links their Apple card as yours.
    private func makeThisMe() {
        let p = person
        dismiss()
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(350))
            MeCardLinker.confirm(p, in: ctx)
            router.show(toast: "Linked your own contact card")
        }
    }

    private func snooze() {
        person.snoozedUntil = Calendar.current.date(byAdding: .day, value: 14, to: .now)
        ctx.saveIfNeeded()
        router.show(toast: "Snoozed for 2 weeks")
    }
}

func cadenceTitle(_ days: Int) -> String {
    switch days {
    case ..<0: "Never"
    case 0: "No reminders"
    case 7: "Week"
    case 14: "2 weeks"
    case 30: "Month"
    case 60: "2 months"
    case 90: "3 months"
    case 180: "6 months"
    case 365: "Year"
    default: "\(days) days"
    }
}

// MARK: - Building blocks

struct ActionLabel: View {
    let title: String
    let symbol: String
    var disabled = false

    var body: some View {
        VStack(spacing: 5) {
            Image(systemName: symbol)
                .font(.system(size: 18, weight: .semibold))
                .frame(width: 48, height: 48)
                .foregroundStyle(disabled ? Color.secondary : Color.accentColor)
                .glassCircle()
            Text(title).font(.caption2.weight(.medium)).foregroundStyle(disabled ? .secondary : .primary)
                .lineLimit(1).minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity)
        .opacity(disabled ? 0.55 : 1)
    }
}

struct ActionButton: View {
    let title: String
    let symbol: String
    let action: () -> Void
    @State private var tapped = 0
    var body: some View {
        Button { tapped += 1; action() } label: { ActionLabel(title: title, symbol: symbol) }
            .buttonStyle(.plain)
            .sensoryFeedback(.selection, trigger: tapped)
            .accessibilityLabel(title)
    }
}

struct DetailCard<Content: View>: View {
    let section: PersonSection
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(section.title, systemImage: section.symbol)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
            VStack(alignment: .leading, spacing: 8) { content }
        }
        .card()
    }
}

struct FieldRow: View {
    let label: String
    let value: String
    var valueFont: Font = .body
    var trailingSymbol: String? = nil

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(label.capitalized).font(.caption).foregroundStyle(.secondary)
                Text(value).font(valueFont).foregroundStyle(.primary).textSelection(.enabled)
            }
            Spacer()
            if let trailingSymbol {
                Image(systemName: trailingSymbol).font(.subheadline).foregroundStyle(.tint)
            }
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
    }
}

/// "3:42 PM · 9h ahead" shown next to the name.
struct LocalTimeChip: View {
    @ObservedObject var person: Person

    var body: some View {
        if let tz = TimeZoneResolver.timeZone(for: person), tz.secondsFromGMT() != TimeZone.current.secondsFromGMT() {
            TimelineView(.everyMinute) { _ in
                Chip(title: "\(TimeZoneResolver.localTimeString(for: tz)) · \(TimeZoneResolver.offsetDescription(for: tz))",
                     symbol: isNight(tz) ? "moon.fill" : "sun.max.fill", tint: isNight(tz) ? .indigo : .orange)
            }
            .accessibilityLabel("Their local time is \(TimeZoneResolver.localTimeString(for: tz))")
        }
    }

    private func isNight(_ tz: TimeZone) -> Bool {
        var cal = Calendar.current
        cal.timeZone = tz
        let h = cal.component(.hour, from: .now)
        return h < 7 || h >= 22
    }
}

struct ZoomedImageView: View {
    let data: Data
    @Environment(\.dismiss) private var dismiss
    @State private var scale: CGFloat = 1

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.ignoresSafeArea()
            if let ui = UIImage(data: data) {
                Image(uiImage: ui).resizable().scaledToFit()
                    .scaleEffect(scale)
                    .gesture(MagnifyGesture().onChanged { scale = max(1, $0.magnification) }.onEnded { _ in withAnimation { scale = 1 } })
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Button { dismiss() } label: {
                Image(systemName: "xmark").font(.headline).frame(width: 44, height: 44).glassCircle()
            }
            .padding()
            .accessibilityLabel("Close")
        }
    }
}

// MARK: - Notes

struct NotesSection: View {
    @ObservedObject var person: Person
    @Environment(\.managedObjectContext) private var ctx
    @State private var draft = ""
    @FocusState private var focused: Bool

    var body: some View {
        DetailCard(section: .notes) {
            HStack(alignment: .bottom, spacing: 8) {
                TextField("Add a note…", text: $draft, axis: .vertical)
                    .lineLimit(1...5)
                    .focused($focused)
                    .submitLabel(.done)
                if !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Button {
                        DataStore.addNote(draft, to: person)
                        ctx.saveIfNeeded()
                        draft = ""
                        focused = false
                    } label: {
                        Image(systemName: "arrow.up.circle.fill").font(.title2)
                    }
                    .accessibilityLabel("Save note")
                }
            }
            .padding(10)
            .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

            ForEach(person.noteList) { n in
                VStack(alignment: .leading, spacing: 3) {
                    Text((n.createdAt ?? .now).formatted(date: .abbreviated, time: .shortened))
                        .font(.caption).foregroundStyle(.secondary)
                    Text(n.body ?? "").textSelection(.enabled)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 4)
                .contextMenu {
                    Button { UIPasteboard.general.string = n.body } label: { Label("Copy", systemImage: "doc.on.doc") }
                    Button(role: .destructive) {
                        ctx.delete(n)
                        person.modifiedAt = .now
                        ctx.saveIfNeeded()
                    } label: { Label("Delete Note", systemImage: "trash") }
                }
            }
            if let imported = person.importedNote, !imported.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    Label("From Contacts", systemImage: "person.crop.circle").font(.caption).foregroundStyle(.secondary)
                    Text(imported).textSelection(.enabled)
                }
                .padding(.vertical, 4)
            }
        }
    }
}

// MARK: - Reminders

struct RemindersSection: View {
    @ObservedObject var person: Person
    @Environment(\.managedObjectContext) private var ctx
    @State private var adding = false
    @State private var title = ""
    @State private var due = Calendar.current.date(byAdding: .day, value: 7, to: .now) ?? .now

    var body: some View {
        DetailCard(section: .reminders) {
            let open = person.reminderList.filter { !$0.isDone }
            ForEach(open) { r in
                HStack(spacing: 10) {
                    Button {
                        r.isDone = true
                        ctx.saveIfNeeded()
                        NotificationScheduler.shared.reschedule(force: true)
                    } label: {
                        Image(systemName: "circle").font(.title3).foregroundStyle(.tint)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Mark done")
                    VStack(alignment: .leading, spacing: 2) {
                        Text(r.title ?? "Reminder")
                        if let d = r.dueDate {
                            Text(d.formatted(date: .abbreviated, time: .shortened))
                                .font(.caption).foregroundStyle(d < .now ? .red : .secondary)
                        }
                    }
                    Spacer()
                }
                .contextMenu {
                    Button(role: .destructive) {
                        ctx.delete(r); ctx.saveIfNeeded(); NotificationScheduler.shared.reschedule(force: true)
                    } label: { Label("Delete", systemImage: "trash") }
                }
            }
            if adding {
                VStack(alignment: .leading, spacing: 8) {
                    TextField("e.g. Send the deck", text: $title)
                        .textFieldStyle(.roundedBorder)
                    DatePicker("Remind me", selection: $due, in: Date.now..., displayedComponents: [.date, .hourAndMinute])
                        .font(.subheadline)
                    HStack {
                        Button("Cancel") { adding = false; title = "" }.glassButtonStyle().controlSize(.small)
                        Button("Add") { add() }.prominentButtonStyle().controlSize(.small)
                    }
                }
            } else {
                Button { adding = true } label: {
                    Label(open.isEmpty ? "Add a reminder" : "Add another", systemImage: "plus.circle.fill")
                        .font(.subheadline.weight(.medium))
                }
            }
        }
    }

    private func add() {
        let r = Reminder(context: ctx)
        r.title = title.isEmpty ? "Follow up with \(person.firstName)" : title
        r.dueDate = due
        r.person = person
        ctx.saveIfNeeded()
        Task { _ = await NotificationScheduler.shared.requestAuthorization(); NotificationScheduler.shared.reschedule(force: true) }
        title = ""
        adding = false
    }
}

// MARK: - Timeline

struct TimelineSection: View {
    @ObservedObject var person: Person
    @State private var showAll = false

    struct Entry: Identifiable {
        /// Stable across renders (a fresh `UUID()` per render rebuilt every row each time).
        let id: String
        let date: Date
        let symbol: String
        let title: String
        let detail: String
        let tint: Color
        var sourceSymbol: String? = nil
    }

    /// Collapsed, only the newest few interactions are formatted (the list is already newest first), not
    /// every touchpoint the person has ever had.
    private func entries(limit: Int?) -> [Entry] {
        let interactions = limit.map { Array(person.interactionList.prefix($0)) } ?? person.interactionList
        var out: [Entry] = interactions.map { i in
            Entry(id: i.objectID.uriRepresentation().absoluteString, date: i.date ?? .distantPast, symbol: i.interactionKind.symbol, title: i.interactionKind.title,
                  detail: TouchpointFormat.detail(for: i), tint: .accentColor,
                  sourceSymbol: ConnectorSource(rawValue: i.source ?? "")?.symbol)
        }
        out += person.revisionList.prefix(10).filter { $0.summary != "Created" }.map { r in
            Entry(id: r.objectID.uriRepresentation().absoluteString, date: r.date ?? .distantPast, symbol: r.source == "contacts" ? "person.crop.circle.badge.checkmark" : "pencil",
                  title: r.source == "contacts" ? "Updated from Contacts" : "Edited", detail: r.summary ?? "", tint: .secondary)
        }
        out += person.photoList.prefix(12).map { ph in
            Entry(id: ph.objectID.uriRepresentation().absoluteString, date: ph.takenAt ?? ph.createdAt ?? .distantPast, symbol: "photo", title: "Photo together",
                  detail: [ph.caption ?? "", ph.place ?? ""].filter { !$0.isEmpty }.joined(separator: " · "), tint: .pink)
        }
        if person.isAddedDateKnown, let c = person.createdAt {
            out.append(Entry(id: "added", date: c, symbol: "sparkles", title: person.addedSource == .detected ? "Added to Contacts" : "Added to Contax",
                             detail: [person.metEvent ?? "", person.createdPlace ?? ""].filter { !$0.isEmpty }.joined(separator: " · "), tint: .teal))
        }
        let sorted = out.sorted { $0.date > $1.date }
        return limit.map { Array(sorted.prefix($0)) } ?? sorted
    }

    private var entryCount: Int {
        person.interactionList.count
            + person.revisionList.prefix(10).filter { $0.summary != "Created" }.count
            + min(person.photoList.count, 12)
            + (person.isAddedDateKnown && person.createdAt != nil ? 1 : 0)
    }

    private var monthly: [(Date, Int)] {
        let cal = Calendar.current
        let start = cal.date(byAdding: .month, value: -11, to: cal.date(from: cal.dateComponents([.year, .month], from: .now))!)!
        var counts: [Date: Int] = [:]
        for i in 0..<12 { counts[cal.date(byAdding: .month, value: i, to: start)!] = 0 }
        for i in person.interactionList {
            guard let d = i.date, d >= start, let m = cal.date(from: cal.dateComponents([.year, .month], from: d)) else { continue }
            counts[m, default: 0] += 1
        }
        return counts.sorted { $0.key < $1.key }
    }

    var body: some View {
        DetailCard(section: .timeline) {
            if !person.interactionList.isEmpty {
                Chart(monthly, id: \.0) { item in
                    BarMark(x: .value("Month", item.0, unit: .month), y: .value("Touchpoints", item.1))
                        .foregroundStyle(Color.accentColor.gradient)
                        .cornerRadius(3)
                }
                .chartYAxis(.hidden)
                .chartXAxis {
                    AxisMarks(values: .stride(by: .month, count: 3)) { _ in
                        AxisValueLabel(format: .dateTime.month(.abbreviated))
                    }
                }
                .frame(height: 70)
                .accessibilityLabel("Points of contact over the last 12 months")
                TouchpointChannelsRow(person: person)
                Text(person.hasLoggedContact ? "Last contact \(person.lastTouch.formatted(.relative(presentation: .named)))" : "No conversations logged yet")
                    .font(.caption).foregroundStyle(.secondary)
            }
            let list = entries(limit: showAll ? nil : 5)
            let total = entryCount
            ForEach(list) { e in
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: e.symbol)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(e.tint)
                        .frame(width: 28, height: 28)
                        .background(e.tint.opacity(0.12), in: Circle())
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(e.title).font(.subheadline.weight(.medium))
                            Spacer()
                            if let s = e.sourceSymbol {
                                Image(systemName: s).font(.caption2).foregroundStyle(.secondary).accessibilityLabel("Logged automatically")
                            }
                            Text(e.date.formatted(date: .abbreviated, time: .omitted)).font(.caption).foregroundStyle(.secondary)
                        }
                        if !e.detail.isEmpty { Text(e.detail).font(.caption).foregroundStyle(.secondary) }
                    }
                }
            }
            if total > 5 {
                Button(showAll ? "Show less" : "Show all \(total)") { withAnimation { showAll.toggle() } }
                    .font(.subheadline.weight(.medium))
            }
            if !person.isAddedDateKnown {
                Label(person.addedDescription, systemImage: "clock.badge.questionmark")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

/// Three-column grid used for the action bar at accessibility text sizes.
struct GridLayoutAdapter: Layout {
    var columns = 3
    var spacing: CGFloat = 12
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 320
        let cell = (width - spacing * CGFloat(columns - 1)) / CGFloat(columns)
        let rows = (subviews.count + columns - 1) / columns
        let heights = subviews.map { $0.sizeThatFits(ProposedViewSize(width: cell, height: nil)).height }
        var total: CGFloat = 0
        for r in 0..<rows {
            total += heights[(r * columns)..<min(subviews.count, (r + 1) * columns)].max() ?? 0
        }
        return CGSize(width: width, height: total + spacing * CGFloat(max(0, rows - 1)))
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let cell = (bounds.width - spacing * CGFloat(columns - 1)) / CGFloat(columns)
        var y = bounds.minY
        var i = 0
        while i < subviews.count {
            let row = subviews[i..<min(subviews.count, i + columns)]
            let h = row.map { $0.sizeThatFits(ProposedViewSize(width: cell, height: nil)).height }.max() ?? 0
            for (j, sv) in row.enumerated() {
                sv.place(at: CGPoint(x: bounds.minX + CGFloat(j) * (cell + spacing), y: y), proposal: ProposedViewSize(width: cell, height: h))
            }
            y += h + spacing
            i += columns
        }
    }
}
