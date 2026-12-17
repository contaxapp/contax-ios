import CoreData
import MessageUI
import SwiftUI

struct GroupDetailView: View {
    @ObservedObject var group: ContactGroup

    @Environment(\.managedObjectContext) private var ctx
    @Environment(\.dismiss) private var dismiss
    @Environment(AppRouter.self) private var router
    @Environment(ConferenceMode.self) private var conference

    @FetchRequest private var members: FetchedResults<Person>

    @State private var showPicker = false
    @State private var showDeleteConfirm = false
    @State private var showMail = false
    @State private var exportFile: ExportedGroupFile?
    @State private var incompleteOnly = false
    @State private var feedback = 0
    @Namespace private var zoom
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(group: ContactGroup) {
        self.group = group
        _members = FetchRequest(
            sortDescriptors: [NSSortDescriptor(key: "givenName", ascending: true, selector: #selector(NSString.localizedCaseInsensitiveCompare(_:)))],
            predicate: NSPredicate(format: "ANY groups == %@ AND isMe == NO AND isArchived == NO", group),
            animation: .default)
    }

    private var memberArray: [Person] { Array(members) }
    private var incomplete: [Person] { memberArray.filter(\.isIncomplete) }
    private var shown: [Person] { incompleteOnly ? incomplete : memberArray }
    private var emails: [String] { memberArray.compactMap { $0.emailList.first?.value }.filter { !$0.isEmpty } }
    private var dueCount: Int { memberArray.filter(\.isDueForReconnect).count }
    private var isCircle: Bool { group.kind == .accessLevel }
    private var isSmart: Bool { group.kind == .smart }

    var body: some View {
        List {
            Section {
                header
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 8, leading: 0, bottom: 8, trailing: 0))
                actionBar
                    .padding(.vertical, 6) // room for the tiles' shadow, which the row would otherwise clip
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 8, trailing: 0))
            }

            if isCircle { circleSection }
            if isSmart { smartSection }
            if group.kind == .event { eventSection }

            if !incomplete.isEmpty && group.kind != .event {
                Section {
                    incompletePrompt
                }
            }

            Section {
                if shown.isEmpty {
                    emptyMembers
                } else {
                    ForEach(shown) { p in
                        ZoomLink(id: p.objectID, namespace: zoom) {
                            PersonDetailView(person: p)
                        } label: {
                            if isCircle || group.kind == .event {
                                WarmPersonRow(person: p, detail: rowDetail(for: p))
                            } else {
                                PersonRow(person: p, detail: rowDetail(for: p), showAccessLevel: true)
                            }
                        }
                        .swipeActions(edge: .trailing) {
                            if !isSmart {
                                Button("Remove", systemImage: "minus.circle", role: .destructive) { remove(p) }
                            }
                        }
                        .accessibilityActions {
                            if !isSmart {
                                Button("Remove from \(group.displayName)") { remove(p) }
                            }
                            if !p.phoneList.isEmpty, let n = p.phoneList.first?.value {
                                Button("Call \(p.firstName)") { Communicator.call(n, person: p) }
                            }
                        }
                    }
                }
            } header: {
                HStack {
                    Text(incompleteOnly ? "Missing details" : (memberArray.count == 1 ? "1 person" : "\(memberArray.count) people"))
                    Spacer()
                    if !incomplete.isEmpty {
                        Button(incompleteOnly ? "Show all" : "Incomplete (\(incomplete.count))") {
                            withAnimation { incompleteOnly.toggle() }
                        }
                        .font(.caption.weight(.semibold))
                        .textCase(nil)
                    }
                }
            }

            if memberArray.count > 0 {
                Section {
                    ShareToTeamButton(people: memberArray, title: group.displayName)
                } footer: {
                    Text("Share these people with family or colleagues through iCloud.")
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(alignment: .top) {
            ZStack(alignment: .top) {
                Color(.systemGroupedBackground)
                TintedMeshBackground(color: group.color)
                    .frame(height: 380)
                    .mask(LinearGradient(colors: [.black, .black, .clear], startPoint: .top, endPoint: .bottom))
            }
            .ignoresSafeArea()
        }
        .sensoryFeedback(.impact(weight: .light), trigger: feedback)
        .navigationTitle(group.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .primaryAction) { moreMenu } }
        .sheet(isPresented: $showPicker) {
            GroupMemberPicker(title: "Add to \(group.displayName)", selection: Set(memberArray.map(\.objectID))) { ids in
                applyMembers(ids)
            }
        }
        .sheet(isPresented: $showMail) {
            BCCMailComposer(bcc: emails, subject: "", body: "") { result in
                if result == .sent { logEmailToAll() }
            }
            .ignoresSafeArea()
        }
        .sheet(item: $exportFile) { file in
            ActivitySheet(items: [file.url]).presentationDetents([.medium, .large])
        }
        .confirmationDialog("Delete \(group.displayName)?", isPresented: $showDeleteConfirm, titleVisibility: .visible) {
            Button("Delete Group", role: .destructive) {
                if conference.activeGroup == group { conference.stop() }
                ctx.delete(group)
                ctx.saveIfNeeded()
                dismiss()
            }
        } message: {
            Text("The \(memberArray.count) people in it won't be deleted.")
        }
    }

    // MARK: Header

    private var header: some View {
        VStack(spacing: 10) {
            GroupIcon(group: group, size: 88)
                .shadow(color: group.color.opacity(0.35), radius: 16, y: 6)
            Text(group.displayName)
                .font(.title2.weight(.bold))
                .multilineTextAlignment(.center)
            HStack(spacing: 8) {
                Chip(title: group.kind.title, symbol: kindSymbol, tint: group.color)
                Text(memberArray.count == 1 ? "1 person" : "\(memberArray.count) people")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            if let d = group.details, !d.isEmpty {
                Text(d)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var kindSymbol: String {
        switch group.kind {
        case .custom: "square.stack.3d.up.fill"
        case .accessLevel: "circle.hexagongrid.fill"
        case .smart: "wand.and.stars"
        case .event: "ticket.fill"
        }
    }

    private var actionBar: some View {
        GlassGroup(spacing: 10) {
            HStack(spacing: 10) {
                actionButton("Message", "message.fill", disabled: memberArray.isEmpty) {
                    router.sheet = .groupMessage(group.objectID)
                }
                actionButton("Email", "envelope.fill", disabled: emails.isEmpty) { emailAll() }
                if isSmart {
                    actionButton("Rules", "slider.horizontal.3") { router.sheet = .editGroup(group.objectID) }
                } else {
                    actionButton("Add", "person.badge.plus") { showPicker = true }
                }
                actionButton("Edit", "pencil") { router.sheet = .editGroup(group.objectID) }
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func actionButton(_ title: String, _ symbol: String, disabled: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: symbol).font(.title3)
                Text(title).font(.caption.weight(.medium))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .glassSurface(in: RoundedRectangle(cornerRadius: 18, style: .continuous), interactive: true)
        }
        .buttonStyle(.plain)
        .foregroundStyle(disabled ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.tint))
        .disabled(disabled)
        .accessibilityLabel(title)
    }

    // MARK: Kind-specific sections

    private var circleSection: some View {
        Section {
            CircleCadencePicker(group: group)
            if dueCount > 0 {
                Button {
                    router.push(.reconnect)
                } label: {
                    Label("\(dueCount) \(dueCount == 1 ? "person is" : "people are") due for a check-in", systemImage: "bell.badge.fill")
                        .foregroundStyle(group.color)
                }
            }
        } footer: {
            Text("Circles can be renamed but not deleted. A person belongs to one circle at a time.")
        }
    }

    private var smartSection: some View {
        let rules = SmartRuleSet.decode(group.smartRules)
        return Section {
            if rules.rules.isEmpty {
                Text("No rules yet").foregroundStyle(.secondary)
            } else {
                ForEach(rules.rules) { r in
                    Label(ruleSummary(r), systemImage: "line.3.horizontal.decrease.circle")
                        .font(.subheadline)
                }
            }
            Button("Edit Rules", systemImage: "slider.horizontal.3") { router.sheet = .editGroup(group.objectID) }
        } header: {
            Text(rules.matchAll ? "Matches all of" : "Matches any of")
        } footer: {
            Text("Members update automatically as your contacts change.")
        }
    }

    private var eventSection: some View {
        Section {
            if let d = group.eventDate {
                LabeledContent("Date", value: d.formatted(date: .long, time: .omitted))
            }
            if conference.activeGroup == group {
                Label("Conference Mode is on — everyone you add is tagged here", systemImage: "dot.radiowaves.left.and.right")
                    .foregroundStyle(.purple)
                    .font(.subheadline)
                Button("End Conference Mode", role: .destructive) { conference.stop() }
            } else {
                Button("Resume Conference Mode", systemImage: "ticket") {
                    router.requirePremium(.conferenceMode) {
                        conference.resume(group)
                        router.show(toast: "Conference Mode on for \(group.displayName)")
                    }
                }
            }
            if memberArray.count > 1 {
                Button("Practice names from \(group.displayName)", systemImage: "brain.head.profile") {
                    router.push(.namePracticeFrom(.group(group.objectID)))
                }
            }
            if !incomplete.isEmpty { incompletePrompt }
        } header: {
            Text("Event")
        }
    }

    private var incompletePrompt: some View {
        Button {
            withAnimation { incompleteOnly = true }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "exclamationmark.bubble.fill")
                    .font(.title3)
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text(group.kind == .event
                         ? "\(incomplete.count) \(incomplete.count == 1 ? "person" : "people") from this event \(incomplete.count == 1 ? "is" : "are") missing details"
                         : "\(incomplete.count) \(incomplete.count == 1 ? "person needs" : "people need") more details")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                    Text("Add them while you still remember.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var emptyMembers: some View {
        VStack(spacing: 10) {
            Image(systemName: isSmart ? "wand.and.stars" : "person.2.badge.plus")
                .font(.largeTitle).foregroundStyle(.tint)
                .symbolEffect(.bounce, value: shown.count)
            Text(incompleteOnly ? "Everyone's all filled in 🎉" : (isSmart ? "No one matches these rules — yet" : "It's a little quiet in here"))
                .font(.headline)
            if !isSmart && !incompleteOnly {
                Button("Add People") { showPicker = true }.prominentButtonStyle()
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 18)
    }

    private var moreMenu: some View {
        Menu {
            Button("Edit", systemImage: "pencil") { router.sheet = .editGroup(group.objectID) }
            if !isCircle {
                Button(group.isPinned ? "Unpin" : "Pin", systemImage: group.isPinned ? "pin.slash" : "pin") {
                    group.isPinned.toggle()
                    ctx.saveIfNeeded()
                }
            }
            if !memberArray.isEmpty {
                ShareToTeamButton(people: memberArray, title: group.displayName)
                Menu("Export", systemImage: "square.and.arrow.up") {
                    Button("vCard (.vcf)", systemImage: "person.crop.rectangle.stack") {
                        if let url = ExportService.vCardFile(for: memberArray, name: group.displayName) { exportFile = ExportedGroupFile(url: url) }
                    }
                    Button("Spreadsheet (.csv)", systemImage: "tablecells") {
                        if let url = ExportService.csvFile(for: memberArray, name: group.displayName) { exportFile = ExportedGroupFile(url: url) }
                    }
                }
            }
            if !isCircle {
                Divider()
                Button("Delete Group", systemImage: "trash", role: .destructive) { showDeleteConfirm = true }
            }
        } label: {
            Image(systemName: "ellipsis")
        }
        .accessibilityLabel("More")
    }

    // MARK: Helpers

    private func rowDetail(for p: Person) -> String? {
        if incompleteOnly {
            return "Missing " + ListFormatter.localizedString(byJoining: Array(p.completeness.missing.prefix(3))).lowercased()
        }
        if isCircle, p.isDueForReconnect {
            return ReconnectEngine.sinceLastContact(p, suffix: "since you connected")
        }
        return nil
    }

    private func ruleSummary(_ r: SmartRule) -> String {
        if r.field.isBoolean { return "\(r.field.title): \(r.value == "false" ? "No" : "Yes")" }
        if r.field.isNumeric { return "Added in the last \(r.value) days" }
        return "\(r.field.title) \(r.op.title) “\(r.value)”"
    }

    private func remove(_ p: Person) {
        feedback += 1
        withAnimation(reduceMotion ? nil : .spring(duration: 0.3)) { group.removeFromMembers(p) }
        p.modifiedAt = .now
        ctx.saveIfNeeded()
    }

    private func applyMembers(_ ids: Set<NSManagedObjectID>) {
        let current = Set(memberArray.map(\.objectID))
        for p in memberArray where !ids.contains(p.objectID) {
            if isCircle { DataStore.setAccessLevel(nil, for: p) } else { group.removeFromMembers(p) }
        }
        for id in ids where !current.contains(id) {
            guard let p = try? ctx.existingObject(with: id) as? Person else { continue }
            if isCircle { DataStore.setAccessLevel(group, for: p) } else { group.addToMembers(p) }
        }
        feedback += 1
        ctx.saveIfNeeded()
    }

    private func emailAll() {
        guard !emails.isEmpty else { return }
        if Communicator.canSendMail {
            showMail = true
        } else {
            var comps = URLComponents()
            comps.scheme = "mailto"
            comps.queryItems = [URLQueryItem(name: "bcc", value: emails.joined(separator: ","))]
            if let url = comps.url { UIApplication.shared.open(url) }
            logEmailToAll()
        }
    }

    private func logEmailToAll() {
        for p in memberArray where !p.emailList.isEmpty {
            DataStore.logInteraction(.email, with: p, summary: "Group email · \(group.displayName)")
        }
        ctx.saveIfNeeded()
    }
}

// MARK: - Supporting views

struct ExportedGroupFile: Identifiable {
    let id = UUID()
    let url: URL
}

private struct ActivitySheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

/// Mail composer that keeps recipients private (BCC) for group emails.
private struct BCCMailComposer: UIViewControllerRepresentable {
    var bcc: [String]
    var subject: String
    var body: String
    var onFinish: (MFMailComposeResult) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onFinish: onFinish) }

    func makeUIViewController(context: Context) -> MFMailComposeViewController {
        let vc = MFMailComposeViewController()
        vc.mailComposeDelegate = context.coordinator
        vc.setBccRecipients(bcc)
        vc.setSubject(subject)
        vc.setMessageBody(body, isHTML: false)
        return vc
    }

    func updateUIViewController(_ uiViewController: MFMailComposeViewController, context: Context) {}

    final class Coordinator: NSObject, MFMailComposeViewControllerDelegate {
        let onFinish: (MFMailComposeResult) -> Void
        init(onFinish: @escaping (MFMailComposeResult) -> Void) { self.onFinish = onFinish }
        func mailComposeController(_ controller: MFMailComposeViewController, didFinishWith result: MFMailComposeResult, error: Error?) {
            controller.dismiss(animated: true)
            onFinish(result)
        }
    }
}
