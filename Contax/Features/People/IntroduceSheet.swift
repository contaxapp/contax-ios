import CoreData
import SwiftUI

/// Superconnector feature: introduce this person to someone else over email, Messages or WhatsApp.
struct IntroduceSheet: View {
    @ObservedObject var person: Person

    @Environment(\.managedObjectContext) private var ctx
    @Environment(\.dismiss) private var dismiss
    @Environment(AppRouter.self) private var router

    @FetchRequest(sortDescriptors: [NSSortDescriptor(key: "isDefault", ascending: false), NSSortDescriptor(key: "createdAt", ascending: true)])
    private var templates: FetchedResults<IntroTemplate>

    @State private var other: Person?
    @State private var templateID: NSManagedObjectID?
    @State private var subject = ""
    @State private var message = ""
    @State private var composer: Composer?
    @State private var savingTemplate = false
    @State private var templateName = ""

    enum Composer: Identifiable {
        case mail([String]), messages([String])
        var id: String { switch self { case .mail: "mail"; case .messages: "messages" } }
    }

    var body: some View {
        NavigationStack {
            Group {
                if let other {
                    compose(with: other)
                } else {
                    PersonPickerList(excluding: [person.objectID]) { picked in
                        withAnimation { other = picked }
                        fill()
                    }
                    .navigationTitle("Introduce \(person.firstName) to…")
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
        .sheet(item: $composer) { c in
            switch c {
            case .mail(let to):
                MailComposer(to: to, subject: subject, body: message) { result in
                    if result == .sent { finish() }
                }
                .ignoresSafeArea()
            case .messages(let to):
                MessageComposer(recipients: to, body: message) { result in
                    if result == .sent { finish() }
                }
                .ignoresSafeArea()
            }
        }
        .alert("Save as template", isPresented: $savingTemplate) {
            TextField("Template name", text: $templateName)
            Button("Save") { saveTemplate() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Names are turned back into placeholders so the template works for anyone.")
        }
    }

    private func compose(with other: Person) -> some View {
        Form {
            Section {
                HStack(spacing: 0) {
                    pill(person)
                    Image(systemName: "arrow.left.arrow.right").font(.headline).foregroundStyle(.tint).padding(.horizontal, 8)
                    pill(other)
                }
                .frame(maxWidth: .infinity)
                Button("Change person") { withAnimation { self.other = nil } }.font(.subheadline)
            }
            .listRowBackground(Color.clear)

            Section("Template") {
                Picker("Template", selection: $templateID) {
                    Text("Custom").tag(NSManagedObjectID?.none)
                    ForEach(templates) { t in Text(t.name ?? "Template").tag(Optional(t.objectID)) }
                }
                .onChange(of: templateID) { _, _ in fill() }
                NavigationLink { IntroTemplatesView() } label: {
                    Label("Edit templates", systemImage: "square.and.pencil")
                }
            }

            Section {
                TextField("Subject", text: $subject)
                TextField("Message", text: $message, axis: .vertical).lineLimit(6...16)
                WriteItForMeButton(kind: .introduction(other: NSManagedObjectIDKeyless(firstName: other.firstName, role: other.subtitle,
                                                                                      context: AskContax.summary(of: other))),
                                   person: person) { message = $0 }
            } header: {
                Text("Message")
            } footer: {
                Text("Make it personal — add a shared joke or why they should meet.")
            }

            Section("Send via") {
                let emails = [person.emailList.first?.value, other.emailList.first?.value].compactMap { $0 }
                let phones = [person.phoneList.first?.value, other.phoneList.first?.value].compactMap { $0 }
                Button {
                    if Communicator.canSendMail { composer = .mail(emails) } else { Communicator.openMail(emails.joined(separator: ","), subject: subject, body: message); finish() }
                } label: { Label("Email both", systemImage: "envelope.fill") }
                .disabled(emails.isEmpty)
                Button {
                    if Communicator.canSendText { composer = .messages(phones) } else if let first = phones.first { Communicator.openMessages(first, body: message); finish() }
                } label: { Label("Group message", systemImage: "message.fill") }
                .disabled(phones.isEmpty)
                Button {
                    UIPasteboard.general.string = message
                    if let n = person.phoneList.first?.value { _ = Communicator.whatsapp(n, text: message) }
                    router.show(toast: "Message copied — paste it in a WhatsApp group")
                    finish()
                } label: { Label("WhatsApp (copies message)", systemImage: "bubble.left.and.text.bubble.right.fill") }
                .disabled(person.phoneList.isEmpty)
                ShareLink(item: message, subject: Text(subject)) { Label("Share…", systemImage: "square.and.arrow.up") }
            }

            Section {
                Button("Mark as introduced") { finish() }
                Button("Save as template") { templateName = ""; savingTemplate = true }
            }
        }
        .navigationTitle("Introduction")
    }

    private func pill(_ p: Person) -> some View {
        VStack(spacing: 6) {
            AvatarView(person: p, size: 54)
            Text(p.firstName).font(.subheadline.weight(.medium)).lineLimit(1)
        }
        .frame(maxWidth: .infinity)
    }

    private func fill() {
        guard let other else { return }
        let me = DataStore.me(in: ctx)
        let t = templateID.flatMap { id in templates.first { $0.objectID == id } } ?? (templateID == nil && subject.isEmpty ? templates.first : nil)
        if let t {
            if templateID == nil { templateID = t.objectID }
            subject = TemplateFiller.fill(t.subject ?? "", a: person, b: other, me: me)
            message = TemplateFiller.fill(t.body ?? "", a: person, b: other, me: me)
        }
    }

    private func finish() {
        guard let other else { return }
        DataStore.logInteraction(.introduction, with: person, summary: "Introduced to \(other.displayName)", related: other)
        DataStore.logInteraction(.introduction, with: other, summary: "Introduced to \(person.displayName)", related: person)
        ctx.saveIfNeeded()
        router.show(toast: "Introduced \(person.firstName) & \(other.firstName)")
        dismiss()
    }

    private func saveTemplate() {
        guard let other else { return }
        func tokenize(_ s: String) -> String {
            var out = s
            let pairs: [(String, String)] = [
                (person.displayName, "{{a.name}}"), (other.displayName, "{{b.name}}"),
                (person.firstName, "{{a.first}}"), (other.firstName, "{{b.first}}"),
            ]
            for (v, token) in pairs where !v.isEmpty { out = out.replacingOccurrences(of: v, with: token) }
            return out
        }
        let t = IntroTemplate(context: ctx)
        t.name = templateName.isEmpty ? "My intro" : templateName
        t.subject = tokenize(subject)
        t.body = tokenize(message)
        ctx.saveIfNeeded()
        templateID = t.objectID
        router.show(toast: "Template saved")
    }
}
