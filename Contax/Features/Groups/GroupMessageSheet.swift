import CoreData
import MessageUI
import SwiftUI

/// Personalised bulk messaging: one template, each person gets their own message
/// (sent one at a time so it feels personal for the person receiving it).
struct GroupMessageSheet: View {
    @ObservedObject var group: ContactGroup

    @Environment(\.dismiss) private var dismiss
    @Environment(\.managedObjectContext) private var ctx

    enum Channel: String, CaseIterable, Identifiable {
        case messages, email
        var id: String { rawValue }
        var title: String { self == .messages ? "Messages" : "Email" }
        var symbol: String { self == .messages ? "message.fill" : "envelope.fill" }
    }

    enum Phase { case compose, sending, done }

    struct ComposerItem: Identifiable {
        let id = UUID()
        let person: Person
        let address: String
        let subject: String
        let body: String
    }

    @State private var channel: Channel = .messages
    @State private var template = "Hi {{first}}, "
    @State private var subject = ""
    /// Per-person AI personalisations ("Personalise for Priya").
    @State private var personalized: [NSManagedObjectID: String] = [:]
    @State private var phase: Phase = .compose
    @State private var queue: [Person] = []
    @State private var index = 0
    @State private var sentCount = 0
    @State private var skippedCount = 0
    @State private var composer: ComposerItem?

    private static let tokens: [(String, String)] = [
        ("First name", "{{first}}"), ("Full name", "{{name}}"), ("Company", "{{company}}"),
        ("Title", "{{title}}"), ("City", "{{city}}"),
    ]

    private var reachable: [Person] {
        group.memberList.filter { channel == .messages ? !$0.phoneList.isEmpty : !$0.emailList.isEmpty }
    }

    private var canStart: Bool {
        !reachable.isEmpty && !template.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            Group {
                switch phase {
                case .compose: composeView
                case .sending: sendingView
                case .done: doneView
                }
            }
            .navigationTitle(phase == .compose ? "Message \(group.displayName)" : group.displayName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if phase != .done { Button(phase == .sending ? "Stop" : "Cancel") { dismiss() } }
                }
                ToolbarItem(placement: .confirmationAction) {
                    switch phase {
                    case .compose:
                        Button("Start") { start() }.fontWeight(.semibold).disabled(!canStart)
                    case .done:
                        Button("Done") { dismiss() }.fontWeight(.semibold)
                    case .sending:
                        EmptyView()
                    }
                }
            }
        }
        .sensoryFeedback(.success, trigger: sentCount)
        .sensoryFeedback(.selection, trigger: skippedCount)
        .sheet(item: $composer) { item in
            Group {
                if channel == .messages {
                    MessageComposer(recipients: [item.address], body: item.body) { result in
                        composer = nil
                        if result == .sent { markSent(item.person) }
                    }
                } else {
                    MailComposer(to: [item.address], subject: item.subject, body: item.body) { result in
                        composer = nil
                        if result == .sent { markSent(item.person) }
                    }
                }
            }
            .ignoresSafeArea()
        }
    }

    // MARK: Compose

    private var composeView: some View {
        Form {
            Section {
                Picker("Send with", selection: $channel) {
                    ForEach(Channel.allCases) { Label($0.title, systemImage: $0.symbol).tag($0) }
                }
                .pickerStyle(.segmented)
            } footer: {
                let total = group.memberCount
                Text("\(reachable.count) of \(total) \(total == 1 ? "person has" : "people have") \(channel == .messages ? "a phone number" : "an email address").")
            }

            if channel == .email {
                Section("Subject") {
                    TextField("Subject", text: $subject)
                }
            }

            Section {
                TextEditor(text: $template)
                    .frame(minHeight: 140)
                    .accessibilityLabel("Message template")
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(Self.tokens, id: \.1) { title, token in
                            Button {
                                insert(token)
                            } label: {
                                Chip(title: title, symbol: "plus")
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Insert \(title)")
                        }
                    }
                    .padding(.vertical, 4)
                }
            } header: {
                Text("Message")
            } footer: {
                Text("Tags like {{first}} are replaced with each person's details, so every message is personal.")
            }

            if !reachable.isEmpty {
                Section("Preview") {
                    ForEach(reachable.prefix(3)) { p in
                        HStack(alignment: .top, spacing: 10) {
                            AvatarView(person: p, size: 30)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(p.displayName).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                Text(TemplateFiller.fill(template, person: p))
                                    .font(.subheadline)
                                    .padding(10)
                                    .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
        }
    }

    // MARK: Sending

    private var sendingView: some View {
        let person = queue.indices.contains(index) ? queue[index] : nil
        return VStack(spacing: 20) {
            ProgressView(value: Double(index), total: Double(max(queue.count, 1)))
                .tint(.accentColor)
                .padding(.horizontal)
            if let person {
                Text("Send to \(person.firstName) · \(index + 1) of \(queue.count)")
                    .font(.headline)
                    .contentTransition(.numericText())
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 12) {
                        AvatarView(person: person, size: 48)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(person.displayName).font(.headline)
                            Text(address(for: person) ?? "").font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    if channel == .email, !subject.isEmpty {
                        Text(TemplateFiller.fill(subject, person: person)).font(.subheadline.weight(.semibold))
                    }
                    Text(personalized[person.objectID] ?? TemplateFiller.fill(template, person: person))
                        .font(.body)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
                .card()
                .padding(.horizontal)
                .id(person.objectID)
                .transition(.asymmetric(insertion: .move(edge: .trailing).combined(with: .opacity), removal: .move(edge: .leading).combined(with: .opacity)))
                WriteItForMeButton(kind: .groupMessage(template: template), person: person, title: "Personalise for \(person.firstName)") {
                    personalized[person.objectID] = $0
                }

                Spacer()

                GlassGroup(spacing: 12) {
                    HStack(spacing: 12) {
                        Button {
                            skippedCount += 1
                            advance()
                        } label: {
                            Text("Skip").frame(maxWidth: .infinity)
                        }
                        .glassButtonStyle()
                        Button {
                            send(to: person)
                        } label: {
                            Label("Send", systemImage: channel.symbol).frame(maxWidth: .infinity)
                        }
                        .prominentButtonStyle()
                    }
                    .controlSize(.large)
                }
                .padding(.horizontal)
                .padding(.bottom)
            }
        }
        .padding(.top)
        .background(Color(.systemGroupedBackground))
    }

    private var doneView: some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 64))
                .foregroundStyle(.green)
                .symbolEffect(.bounce, value: phase == .done)
            Text(sentCount == 0 ? "Nothing sent this time" : "\(sentCount) \(sentCount == 1 ? "person" : "people") will hear from you")
                .font(.title2.weight(.bold))
            if skippedCount > 0 {
                Text("\(skippedCount) skipped").foregroundStyle(.secondary)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity)
        .background(Color(.systemGroupedBackground))
    }

    // MARK: Actions

    private func insert(_ token: String) {
        if !template.isEmpty, !template.hasSuffix(" "), !template.hasSuffix("\n") { template += " " }
        template += token
    }

    private func address(for p: Person) -> String? {
        channel == .messages ? p.phoneList.first?.value : p.emailList.first?.value
    }

    private func start() {
        queue = reachable
        index = 0
        sentCount = 0
        skippedCount = 0
        withAnimation { phase = .sending }
    }

    private func send(to person: Person) {
        guard let address = address(for: person) else { advance(); return }
        let body = personalized[person.objectID] ?? TemplateFiller.fill(template, person: person)
        let subj = TemplateFiller.fill(subject, person: person)
        switch channel {
        case .messages:
            if Communicator.canSendText {
                composer = ComposerItem(person: person, address: address, subject: "", body: body)
            } else {
                Communicator.openMessages(address, body: body)
                markSent(person)
            }
        case .email:
            if Communicator.canSendMail {
                composer = ComposerItem(person: person, address: address, subject: subj, body: body)
            } else {
                Communicator.openMail(address, subject: subj, body: body)
                markSent(person)
            }
        }
    }

    private func markSent(_ person: Person) {
        DataStore.logInteraction(channel == .messages ? .message : .email, with: person, summary: "Group message · \(group.displayName)")
        ctx.saveIfNeeded()
        sentCount += 1
        advance()
    }

    private func advance() {
        withAnimation(.snappy) {
            index += 1
            if index >= queue.count { phase = .done }
        }
    }
}
