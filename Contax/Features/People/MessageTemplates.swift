import CoreData
import Observation
import SwiftUI
import TipKit

/// A reusable message ("Hi {{first}}, coffee soon?"). Filled per person with `TemplateFiller`.
struct MessageTemplate: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var body: String
}

/// Your message templates, synced through iCloud key-value storage (a small list).
@MainActor
@Observable
final class MessageTemplateStore {
    static let shared = MessageTemplateStore()
    private static let key = "messageTemplates.v1"

    private(set) var templates: [MessageTemplate] = []
    @ObservationIgnored private let kvs = NSUbiquitousKeyValueStore.default
    @ObservationIgnored private var observer: NSObjectProtocol?

    static let defaults: [MessageTemplate] = [
        .init(name: "Catch up", body: "Hi {{first}}, it's been too long! Free for a coffee or a call soon?"),
        .init(name: "Nice to meet you", body: "Great to meet you, {{first}}! Let's stay in touch."),
        .init(name: "Birthday", body: "Happy birthday {{first}}! Hope it's a brilliant one."),
        .init(name: "Congrats", body: "Congrats on the news, {{first}}! So happy for you."),
        .init(name: "Thank you", body: "Thanks again, {{first}}. Really appreciate it."),
    ]

    private init() {
        load()
        observer = NotificationCenter.default.addObserver(forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification, object: kvs, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.load() }
        }
    }

    func add() -> MessageTemplate {
        let t = MessageTemplate(name: "New template", body: "Hi {{first}}, ")
        templates.append(t)
        save()
        return t
    }

    func update(_ t: MessageTemplate) {
        guard let i = templates.firstIndex(where: { $0.id == t.id }) else { return }
        templates[i] = t
        save()
    }

    func delete(at offsets: IndexSet) {
        templates.remove(atOffsets: offsets)
        save()
    }

    func move(from: IndexSet, to: Int) {
        templates.move(fromOffsets: from, toOffset: to)
        save()
    }

    private func load() {
        let data = kvs.data(forKey: Self.key) ?? UserDefaults.standard.data(forKey: Self.key)
        if let data, let list = try? JSONDecoder().decode([MessageTemplate].self, from: data) {
            templates = list
        } else {
            templates = Self.defaults
        }
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(templates) else { return }
        kvs.set(data, forKey: Self.key)
        UserDefaults.standard.set(data, forKey: Self.key)
    }
}

// MARK: - Use a template (person screen)

/// Pick a template, see it filled in for this person, tweak it, then send by Messages, WhatsApp or email.
struct MessageTemplateSheet: View {
    @ObservedObject var person: Person
    @Environment(\.dismiss) private var dismiss
    @Environment(\.managedObjectContext) private var ctx
    @Environment(AppRouter.self) private var router
    @State private var store = MessageTemplateStore.shared
    @State private var text = ""
    @State private var picked: UUID?
    @State private var composer = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Templates") {
                    ForEach(store.templates) { t in
                        Button {
                            picked = t.id
                            text = TemplateFiller.fill(t.body, person: person)
                        } label: {
                            HStack(alignment: .top) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(t.name).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                                    Text(TemplateFiller.fill(t.body, person: person)).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                }
                                Spacer()
                                if picked == t.id { Image(systemName: "checkmark").foregroundStyle(.tint) }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    NavigationLink { MessageTemplatesView() } label: {
                        Label("Edit templates", systemImage: "square.and.pencil")
                    }
                }
                if picked != nil {
                    Section("Message") {
                        TextField("Message", text: $text, axis: .vertical).lineLimit(3...10)
                    }
                    Section("Send via") {
                        if let phone = person.phoneList.first?.value {
                            Button {
                                if Communicator.canSendText { composer = true } else { Communicator.openMessages(phone, body: text); sent("Messaged") }
                            } label: { Label("Messages", systemImage: "message.fill") }
                            Button {
                                _ = Communicator.whatsapp(phone, text: text)
                                sent("WhatsApp")
                            } label: { Label("WhatsApp", systemImage: "bubble.left.and.text.bubble.right.fill") }
                        }
                        if let email = person.emailList.first?.value {
                            Button {
                                Communicator.openMail(email, body: text)
                                sent("Emailed")
                            } label: { Label("Email", systemImage: "envelope.fill") }
                        }
                        Button {
                            UIPasteboard.general.string = text
                            router.show(toast: "Copied")
                            dismiss()
                        } label: { Label("Copy", systemImage: "doc.on.doc") }
                    }
                }
            }
            .navigationTitle("Message \(person.firstName)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
            .onAppear { TemplatesTip().invalidate(reason: .actionPerformed) }
        }
        .sheet(isPresented: $composer) {
            MessageComposer(recipients: [person.phoneList.first?.value ?? ""], body: text) { result in
                if result == .sent { sent("Messaged") }
            }
            .ignoresSafeArea()
        }
    }

    private func sent(_ summary: String) {
        DataStore.logInteraction(.message, with: person, summary: summary)
        ctx.saveIfNeeded()
        dismiss()
    }
}

// MARK: - Manage (Settings › Templates)

struct MessageTemplatesView: View {
    @State private var store = MessageTemplateStore.shared

    var body: some View {
        List {
            Section {
                ForEach(store.templates) { t in
                    NavigationLink { MessageTemplateEditor(template: t) } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(t.name.isEmpty ? "Untitled" : t.name)
                            Text(t.body).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                    }
                }
                .onDelete { store.delete(at: $0) }
                .onMove { store.move(from: $0, to: $1) }
            } footer: {
                Text("Use {{first}}, {{name}}, {{company}}, {{title}}, {{city}} and {{me.first}}. On a person, hold Message or Email and choose “Use a template”.")
            }
        }
        .navigationTitle("Message templates")
        .toolbar {
            Button { _ = store.add() } label: { Image(systemName: "plus") }
                .accessibilityLabel("New template")
        }
    }
}

private struct MessageTemplateEditor: View {
    @State var template: MessageTemplate
    private let tokens = ["{{first}}", "{{name}}", "{{company}}", "{{title}}", "{{city}}", "{{me.first}}"]

    var body: some View {
        Form {
            Section("Name") {
                TextField("Name", text: $template.name)
            }
            Section {
                TextEditor(text: $template.body).frame(minHeight: 160)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack {
                        ForEach(tokens, id: \.self) { t in
                            Button { template.body += t } label: { Chip(title: t) }.buttonStyle(.plain)
                        }
                    }
                }
            } header: {
                Text("Message")
            } footer: {
                Text("Tap a token to insert it.")
            }
        }
        .navigationTitle(template.name.isEmpty ? "Template" : template.name)
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: template) { _, t in MessageTemplateStore.shared.update(t) }
    }
}

// MARK: - Settings › Templates

/// Every kind of template in one place: messages, introductions, and the contact layout.
struct TemplatesSettingsPage: View {
    @State private var store = MessageTemplateStore.shared
    @FetchRequest(sortDescriptors: []) private var intros: FetchedResults<IntroTemplate>

    var body: some View {
        Form {
            Section {
                NavigationLink { MessageTemplatesView() } label: {
                    SettingsRow(symbol: "text.bubble.fill", tint: .blue, title: "Message templates", detail: "\(store.templates.count)")
                }
                NavigationLink { IntroTemplatesView() } label: {
                    SettingsRow(symbol: "point.3.connected.trianglepath.dotted", tint: .teal, title: "Introduction templates", detail: "\(intros.count)")
                }
            } footer: {
                Text("Use them from a person: hold Message or Email for “Use a template”, or tap Introduce.")
            }
            Section {
                NavigationLink { ContactTemplateSettingsView() } label: {
                    SettingsRow(symbol: "rectangle.stack.fill", tint: .indigo, title: "Contact layout")
                }
            } footer: {
                Text("Which sections every person shows, and in what order.")
            }
        }
        .navigationTitle("Templates")
        .navigationBarTitleDisplayMode(.inline)
    }
}
