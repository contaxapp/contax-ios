import CoreData
import SwiftUI

/// "Just met someone? Say it." Hold to talk; Contax builds the contact as you speak.
struct SpeakToAddSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.managedObjectContext) private var ctx
    @Environment(AppRouter.self) private var router
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @StateObject private var speech = SpeechCapture()
    @State private var parsed = ContactParser.Result()
    @State private var parseTask: Task<Void, Never>?
    @State private var pressing = false
    @State private var pressStart = Date()
    @State private var wasListeningAtPress = false
    @State private var saved = 0

    private var hasName: Bool { !parsed.snapshot.givenName.isEmpty || !parsed.snapshot.familyName.isEmpty }

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                // Width is pinned to the sheet: nothing inside may push the layout past the screen.
                ScrollView(.vertical) {
                    VStack(spacing: 20) {
                        transcriptCard
                        if !speech.transcript.isEmpty { previewChips }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollBounceBehavior(.basedOnSize)
                .scrollIndicators(.hidden)
                .frame(maxWidth: .infinity)
                if case .denied(let message) = speech.state {
                    permissionNotice(message)
                } else if speech.state == .unavailable {
                    permissionNotice("Speech recognition isn't available right now. Try again in a moment, or type instead.")
                }
                micButton
                Text(hint)
                    .font(.footnote).foregroundStyle(.secondary)
                    .contentTransition(.opacity)
            }
            .padding()
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Speak to add")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { speech.cancel(); dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save).disabled(!hasName || speech.isBusy).fontWeight(.semibold)
                }
            }
            .onChange(of: speech.transcript) { _, text in scheduleParse(text) }
            .task { speech.loadVocabulary(from: ctx.persistentStoreCoordinator) }
            .sensoryFeedback(.start, trigger: pressing) { _, new in new }
            .sensoryFeedback(.success, trigger: saved)
        }
        .presentationDetents([.large])
        .onDisappear { speech.cancel() }
    }

    private var hint: String {
        switch speech.state {
        case .listening: "Release when you're done"
        case .preparing: "Getting ready…"
        case .finishing: "Finishing up…"
        default: "Hold to talk, or tap to start and stop"
        }
    }

    private var transcriptCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Label(speech.isOnDevice ? "On-device" : "Speech", systemImage: speech.isOnDevice ? "lock.shield.fill" : "waveform")
                    .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    .lineLimit(1)
                if case .preparing(let message) = speech.state {
                    ProgressView().controlSize(.mini)
                    Text(message).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
                if parsed.usedModel {
                    Label("Apple Intelligence", systemImage: "sparkles").font(.caption.weight(.semibold)).foregroundStyle(.purple)
                        .lineLimit(1)
                }
            }
            if speech.transcript.isEmpty {
                Text("“Just met Sam Lee from Stripe at the YC dinner. Her number is 415 555 0101, birthday March 3rd.”")
                    .font(.title3)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                // Long dictation scrolls inside the card (pinned to the newest words) instead of growing.
                ScrollViewReader { proxy in
                    ScrollView(.vertical) {
                        Text(speech.transcript)
                            .font(.title3.weight(.medium))
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                        Color.clear.frame(height: 1).id("end")
                    }
                    .scrollIndicators(.automatic)
                    .scrollBounceBehavior(.basedOnSize)
                    .frame(maxHeight: 220)
                    .fixedSize(horizontal: false, vertical: true)
                    .onChange(of: speech.transcript) { _, _ in
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { proxy.scrollTo("end", anchor: .bottom) }
                    }
                    .onAppear { proxy.scrollTo("end", anchor: .bottom) }
                }
            }
        }
        .frame(maxWidth: .infinity, minHeight: 150, alignment: .topLeading)
        .card(padding: 18, radius: 24)
    }

    private var previewChips: some View {
        let s = parsed.snapshot
        var items: [(String, String)] = []
        let name = [s.givenName, s.familyName].filter { !$0.isEmpty }.joined(separator: " ")
        if !name.isEmpty { items.append(("person.fill", name)) }
        if !s.organization.isEmpty { items.append(("building.2.fill", s.organization)) }
        if !s.jobTitle.isEmpty { items.append(("briefcase.fill", s.jobTitle)) }
        for p in s.phones { items.append(("phone.fill", p.value)) }
        for e in s.emails { items.append(("envelope.fill", e.value)) }
        if !s.city.isEmpty { items.append(("mappin", s.city)) }
        if !s.metEvent.isEmpty { items.append(("sparkles", "Met at \(s.metEvent)")) }
        if let b = s.birthday { items.append(("gift.fill", "\(b.day)/\(b.month)")) }
        for g in parsed.groupNames { items.append(("number", g)) }
        return VStack(alignment: .leading, spacing: 8) {
            Text("Contax heard").font(.caption.weight(.semibold)).foregroundStyle(.secondary).textCase(.uppercase)
            FlowLayout(spacing: 8) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    Chip(title: item.1, symbol: item.0)
                        .truncationMode(.tail)
                        .transition(.scale.combined(with: .opacity))
                }
            }
            if !hasName {
                Text("Say their name to save.").font(.footnote).foregroundStyle(.orange)
            }
            HStack {
                Spacer()
                Button("Edit details") {
                    speech.cancel()
                    var snap = parsed.snapshot
                    snap.notes = [speech.transcript]
                    router.sheet = .newPerson(prefill: snap)
                }
                .font(.subheadline.weight(.medium))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(.spring(duration: 0.35), value: items.map(\.1))
    }

    private var micButton: some View {
        let listening = speech.isListening
        return ZStack {
            HStack(spacing: 3) {
                ForEach(Array(speech.levels.enumerated()), id: \.offset) { _, level in
                    Capsule()
                        .fill(listening ? Color.accentColor : Color.secondary.opacity(0.3))
                        .frame(width: 3, height: 8 + level * 60)
                }
            }
            .frame(width: 220, height: 80)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.08), value: speech.levels)
            .opacity(listening ? 1 : 0.4)

            Image(systemName: listening ? "waveform" : "mic.fill")
                .font(.system(size: 34, weight: .semibold))
                .foregroundStyle(listening ? Color.white : Color.accentColor)
                .symbolEffect(.variableColor.iterative, isActive: listening && !reduceMotion)
                .frame(width: 96, height: 96)
                .background(Circle().fill(listening ? Color.accentColor : Color.clear))
                .glassCircle(tint: listening ? .accentColor : nil)
                .scaleEffect(pressing ? 1.08 : 1)
                .animation(.spring(duration: 0.25), value: pressing)
        }
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    guard !pressing else { return }
                    pressing = true
                    pressStart = Date()
                    wasListeningAtPress = speech.isBusy
                    if !wasListeningAtPress { Task { await speech.start() } }
                }
                .onEnded { _ in
                    pressing = false
                    // Hold = push-to-talk (stop on release). Quick tap = toggle.
                    let held = Date().timeIntervalSince(pressStart) > 0.35
                    if held || wasListeningAtPress { speech.stop() }
                }
        )
        .accessibilityElement()
        .accessibilityLabel(listening ? "Stop listening" : "Start listening")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction {
            if listening { speech.stop() } else { Task { await speech.start() } }
        }
    }

    private func permissionNotice(_ message: String) -> some View {
        VStack(spacing: 8) {
            Text(message).font(.subheadline).multilineTextAlignment(.center)
            Button("Open Settings") {
                if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
            }
            .glassButtonStyle()
        }
        .card(radius: 20)
    }

    private func scheduleParse(_ text: String) {
        parseTask?.cancel()
        parseTask = Task {
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled, !text.isEmpty else { return }
            let result = await ContactParser.parse(text)
            guard !Task.isCancelled else { return }
            withAnimation(.spring(duration: 0.35)) { parsed = result }
        }
    }

    private func save() {
        speech.cancel()
        var snap = parsed.snapshot
        snap.notes = []
        let person = DataStore.createPerson(from: snap, in: ctx)
        let noteText = [parsed.note, "🎙 “\(speech.transcript)”"].filter { !$0.isEmpty }.joined(separator: "\n\n")
        DataStore.addNote(noteText, to: person)
        for name in parsed.groupNames {
            let existing = DataStore.groups(in: ctx).first { $0.displayName.folded == name.folded && $0.kind != .accessLevel }
            let group = existing ?? {
                let g = ContactGroup(context: ctx)
                g.name = name
                return g
            }()
            person.addToGroups(group)
        }
        ConferenceMode.shared.tag(person)
        person.timeZoneID = TimeZoneResolver.timeZoneID(for: person)
        ctx.saveIfNeeded()
        saved += 1
        let objectID = person.objectID
        Task {
            if let (loc, place) = await LocationService.shared.currentPlace(),
               let p = try? ctx.existingObject(with: objectID) as? Person {
                p.createdLatitude = loc.coordinate.latitude
                p.createdLongitude = loc.coordinate.longitude
                p.createdPlace = place
                if (p.metAt ?? "").isEmpty { p.metAt = place }
                ctx.saveIfNeeded()
            }
        }
        router.show(toast: "Added \(person.displayName)")
        dismiss()
    }
}
