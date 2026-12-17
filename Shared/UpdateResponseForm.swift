import SwiftUI

/// The "Are these still your details?" form someone sees when a friend asks for an update.
/// Used by the App Clip (no install needed) and by the full app. Produces a reply link to send back.
public struct UpdateResponseForm: View {
    let request: UpdateLinkCodec.Request
    @State private var draft: PersonSnapshot
    @State private var note = ""
    @State private var replyURL: URL?

    public init(request: UpdateLinkCodec.Request) {
        self.request = request
        _draft = State(initialValue: request.snapshot)
    }

    public var body: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Text("\(request.requesterName) wants to keep your details up to date")
                        .font(.title3.weight(.semibold))
                    Text("Check what they have, fix anything that's changed, then send it back. Nothing is stored anywhere else.")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            }

            Section("Name") {
                TextField("First name", text: $draft.givenName)
                TextField("Last name", text: $draft.familyName)
            }
            Section("Work") {
                TextField("Job title", text: $draft.jobTitle)
                TextField("Company", text: $draft.organization)
            }
            Section("Where you're based") {
                TextField("City", text: $draft.city)
                TextField("Country", text: $draft.country)
            }
            Section("Phone") {
                ForEach(draft.phones.indices, id: \.self) { i in
                    TextField("Phone", text: $draft.phones[i].value)
                        .phoneKeyboard()
                }
                .onDelete { draft.phones.remove(atOffsets: $0) }
                Button("Add phone") { draft.phones.append(.init(label: "mobile", value: "")) }
            }
            Section("Email") {
                ForEach(draft.emails.indices, id: \.self) { i in
                    TextField("Email", text: $draft.emails[i].value)
                        .emailKeyboard()
                }
                .onDelete { draft.emails.remove(atOffsets: $0) }
                Button("Add email") { draft.emails.append(.init(label: "home", value: "")) }
            }
            Section {
                TextField("Anything new? (optional)", text: $note, axis: .vertical)
                    .lineLimit(2...4)
            } header: {
                Text("News")
            } footer: {
                Text("e.g. “Just moved to Lisbon” or “New job at Figma!”")
            }

            Section {
                if let replyURL {
                    ShareLink(item: replyURL, message: Text("Here are my latest details 🙂")) {
                        Label("Send to \(request.requesterName)", systemImage: "paperplane.fill")
                            .frame(maxWidth: .infinity)
                            .font(.headline)
                    }
                } else {
                    Button {
                        buildReply()
                    } label: {
                        Label("Looks good, send back", systemImage: "checkmark.circle.fill")
                            .frame(maxWidth: .infinity)
                            .font(.headline)
                    }
                }
            } footer: {
                Text("This sends a private link back to \(request.requesterName). Their Contax shows them what changed.")
            }
        }
        .onChange(of: draft) { _, _ in replyURL = nil }
        .onChange(of: note) { _, _ in replyURL = nil }
    }

    private func buildReply() {
        var cleaned = draft
        cleaned.phones = cleaned.phones.filter { !$0.value.trimmingCharacters(in: .whitespaces).isEmpty }
        cleaned.emails = cleaned.emails.filter { !$0.value.trimmingCharacters(in: .whitespaces).isEmpty }
        replyURL = UpdateLinkCodec.replyURL(.init(requestID: request.requestID, snapshot: cleaned, message: note))
    }
}

private extension View {
    @ViewBuilder func phoneKeyboard() -> some View {
        #if os(iOS)
        self.keyboardType(.phonePad)
        #else
        self
        #endif
    }

    @ViewBuilder func emailKeyboard() -> some View {
        #if os(iOS)
        self.keyboardType(.emailAddress).textInputAutocapitalization(.never)
        #else
        self
        #endif
    }
}
