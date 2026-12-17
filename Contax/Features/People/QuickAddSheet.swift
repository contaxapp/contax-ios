import SwiftUI

/// "I just met someone" — type rough thoughts, Contax builds the contact.
struct QuickAddSheet: View {
    let prefill: String?

    @Environment(\.managedObjectContext) private var ctx
    @Environment(\.dismiss) private var dismiss
    @Environment(AppRouter.self) private var router
    @Environment(ConferenceMode.self) private var conference

    @State private var text = ""
    @State private var result: ContactParser.Result?
    @State private var parsing = false
    @State private var saved = 0
    @FocusState private var focused: Bool

    init(prefill: String?) {
        self.prefill = prefill
        _text = State(initialValue: prefill ?? "")
    }

    private var snapshot: PersonSnapshot? {
        guard var s = result?.snapshot else { return nil }
        if let note = result?.note, !note.isEmpty { s.notes = [note] }
        s.groups = result?.groupNames ?? []
        return s
    }

    private var canSave: Bool {
        guard let s = result?.snapshot else { return false }
        return !s.givenName.isEmpty || !s.phones.isEmpty || !s.emails.isEmpty
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let g = conference.activeGroup {
                        Label("Adding to \(g.displayName)", systemImage: "ticket.fill")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.purple)
                    }
                    editor
                    preview
                    hints
                    alternatives
                }
                .padding()
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Quick Add")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }.fontWeight(.semibold).disabled(!canSave)
                }
            }
            .task(id: text) {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { result = nil; return }
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled else { return }
                // Instant result from the rule-based parser, then upgrade if on-device/cloud AI adds more.
                result = ContactParser.parseWithRules(trimmed)
                parsing = true
                let r = await ContactParser.parse(trimmed)
                guard !Task.isCancelled else { return }
                result = r
                parsing = false
            }
            .onAppear { focused = true }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .sensoryFeedback(.success, trigger: saved)
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 6) {
            TextField("Type anything — “Sam Lee 415 555 0101 cmpy Stripe met at YC dinner #founders”", text: $text, axis: .vertical)
                .autocorrectionDisabled() // autocorrect turns shortcuts like "cmpy" into words
                .lineLimit(3...8)
                .focused($focused)
                .font(.body)
                .padding(14)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            HStack(spacing: 6) {
                if parsing { ProgressView().controlSize(.mini) }
                if ContactParser.isModelAvailable {
                    Label("On-device intelligence", systemImage: "sparkles").font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("Parsed privately on your device").font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(.leading, 4)
        }
    }

    @ViewBuilder
    private var preview: some View {
        if let r = result {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    AvatarView(snapshot: r.snapshot, size: 48)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(r.snapshot.givenName.isEmpty && r.snapshot.familyName.isEmpty ? "No name yet" : r.snapshot.displayName)
                            .font(.headline)
                        if !r.snapshot.subtitle.isEmpty { Text(r.snapshot.subtitle).font(.subheadline).foregroundStyle(.secondary) }
                    }
                    Spacer()
                    if r.usedModel {
                        Image(systemName: "sparkles").foregroundStyle(.purple).accessibilityLabel("Understood with on-device intelligence")
                    }
                }
                FlowLayout(spacing: 6) {
                    ForEach(r.snapshot.phones, id: \.self) { Chip(title: $0.value, symbol: "phone.fill", tint: .green) }
                    ForEach(r.snapshot.emails, id: \.self) { Chip(title: $0.value, symbol: "envelope.fill", tint: .blue) }
                    if !r.snapshot.city.isEmpty { Chip(title: r.snapshot.city, symbol: "mappin", tint: .red) }
                    if !r.snapshot.metEvent.isEmpty { Chip(title: r.snapshot.metEvent, symbol: "sparkles", tint: .purple) }
                    if let b = r.snapshot.birthday {
                        Chip(title: "\(Calendar.current.shortMonthSymbols[b.month - 1]) \(b.day)", symbol: "gift.fill", tint: .pink)
                    }
                    ForEach(r.snapshot.socials, id: \.self) { Chip(title: LabelOptions.socialTitle($0.service), symbol: LabelOptions.socialSymbol($0.service), tint: .indigo) }
                    ForEach(r.groupNames, id: \.self) { Chip(title: $0, symbol: "number", tint: .teal) }
                }
                if !r.note.isEmpty {
                    Label(r.note, systemImage: "note.text").font(.subheadline).foregroundStyle(.secondary)
                }
            }
            .card()
            .transition(.opacity.combined(with: .move(edge: .top)))
        }
    }

    private var hints: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Shortcuts").font(.caption.weight(.semibold)).foregroundStyle(.secondary).textCase(.uppercase)
            FlowLayout(spacing: 6) {
                ForEach(["bday 31.10", "cmpy Acme", "title Designer", "in Boston", "met at", "#group", "note"], id: \.self) { h in
                    Button {
                        text += (text.isEmpty || text.hasSuffix(" ") ? "" : " ") + h.components(separatedBy: " ").first! + " "
                        focused = true
                    } label: {
                        Text(h).font(.caption.monospaced()).padding(.horizontal, 8).padding(.vertical, 5)
                            .background(Color(.tertiarySystemFill), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var alternatives: some View {
        VStack(spacing: 10) {
            Button {
                router.sheet = .newPerson(prefill: snapshot)
            } label: {
                Label("Add more details", systemImage: "square.and.pencil").frame(maxWidth: .infinity)
            }
            .glassButtonStyle()
            .controlSize(.large)
            HStack(spacing: 10) {
                Button {
                    router.requirePremium(.cardScanning) { router.sheet = .scanCards }
                } label: { Label("Scan card", systemImage: "camera.viewfinder").frame(maxWidth: .infinity) }
                Button { router.sheet = .calendarImport } label: {
                    Label("Calendar event", systemImage: "calendar.badge.plus").frame(maxWidth: .infinity)
                }
            }
            .glassButtonStyle()
            HStack(spacing: 10) {
                Button { router.sheet = .speakToAdd } label: { Label("Speak", systemImage: "waveform").frame(maxWidth: .infinity) }
                Button { router.sheet = .nearbySwap } label: { Label("Swap nearby", systemImage: "iphone.radiowaves.left.and.right").frame(maxWidth: .infinity) }
                Button { router.sheet = .nfcScan } label: { Label("NFC card", systemImage: "wave.3.right").frame(maxWidth: .infinity) }
            }
            .glassButtonStyle()
        }
        .padding(.top, 4)
    }

    private func save() {
        guard let snap = snapshot else { return }
        var s = snap
        s.groups = []
        let p = DataStore.createPerson(from: s, in: ctx)
        for name in snap.groups where !name.isEmpty {
            p.addToGroups(PeopleActions.group(named: name, in: ctx))
        }
        ConferenceMode.shared.tag(p)
        PeopleActions.resolveTimeZone(for: p, geocode: !s.city.isEmpty)
        ctx.saveIfNeeded()
        PeopleActions.captureCreationPlace(for: p)
        saved += 1
        router.show(toast: "Added \(p.displayName) 🎉")
        dismiss()
    }
}
