import AVFoundation
import CoreData
import SwiftUI

// MARK: - Zoom transition plumbing

/// Remembers the list's namespace + tapped row so PersonDetailView can zoom out of it.
@MainActor
enum PeopleZoom {
    static var namespace: Namespace.ID?
    static var sourceID: NSManagedObjectID?
}

struct PeopleZoomSource: ViewModifier {
    let id: NSManagedObjectID
    let namespace: Namespace.ID
    func body(content: Content) -> some View {
        content
            .matchedTransitionSource(id: id, in: namespace)
            // Register the namespace on appear. A tap gesture here would swallow the List row's own tap.
            .onAppear { PeopleZoom.namespace = namespace }
    }
}

struct PeopleZoomDestination: ViewModifier {
    let id: NSManagedObjectID
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func body(content: Content) -> some View {
        if !reduceMotion, let ns = PeopleZoom.namespace {
            content.navigationTransition(.zoom(sourceID: id, in: ns))
        } else {
            content
        }
    }
}

// MARK: - Hero mesh background

/// Soft mesh gradient tinted from the person's name (same seed as their avatar).
struct PersonHeroBackground: View {
    let seed: String
    @Environment(\.colorScheme) private var scheme

    private var baseHue: Double {
        let h = abs(seed.unicodeScalars.reduce(0) { ($0 &* 31) &+ Int($1.value) })
        return Double(h % 360) / 360
    }

    private func c(_ dh: Double, _ s: Double, _ b: Double) -> Color {
        let hue = (baseHue + dh).truncatingRemainder(dividingBy: 1)
        return Color(hue: hue < 0 ? hue + 1 : hue, saturation: s, brightness: scheme == .dark ? b * 0.55 : b)
    }

    var body: some View {
        MeshGradient(
            width: 3, height: 3,
            points: [[0, 0], [0.5, 0], [1, 0], [0, 0.55], [0.6, 0.45], [1, 0.6], [0, 1], [0.5, 1], [1, 1]],
            colors: [
                c(0, 0.55, 0.95), c(0.06, 0.45, 0.98), c(0.12, 0.5, 0.95),
                c(-0.05, 0.35, 0.97), c(0.03, 0.3, 1.0), c(0.1, 0.4, 0.96),
                Color(.systemGroupedBackground), Color(.systemGroupedBackground), Color(.systemGroupedBackground),
            ])
        .ignoresSafeArea(edges: .top)
        .accessibilityHidden(true)
    }
}

// MARK: - Pronunciation

@MainActor
@Observable
final class PronunciationRecorder: NSObject, AVAudioRecorderDelegate, AVAudioPlayerDelegate {
    var isRecording = false
    var isPlaying = false
    var denied = false
    private var recorder: AVAudioRecorder?
    private var player: AVAudioPlayer?
    private var onFinish: ((Data?) -> Void)?
    private let url = FileManager.default.temporaryDirectory.appendingPathComponent("pronunciation.m4a")

    func play(_ data: Data) {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
        try? AVAudioSession.sharedInstance().setActive(true)
        player = try? AVAudioPlayer(data: data)
        player?.delegate = self
        isPlaying = player?.play() ?? false
    }

    func record(onFinish: @escaping (Data?) -> Void) {
        Task {
            let granted = await AVAudioApplication.requestRecordPermission()
            guard granted else { denied = true; return }
            let session = AVAudioSession.sharedInstance()
            try? session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker])
            try? session.setActive(true)
            let settings: [String: Any] = [
                AVFormatIDKey: Int(kAudioFormatMPEG4AAC), AVSampleRateKey: 22_050,
                AVNumberOfChannelsKey: 1, AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue,
            ]
            recorder = try? AVAudioRecorder(url: url, settings: settings)
            recorder?.delegate = self
            self.onFinish = onFinish
            isRecording = recorder?.record(forDuration: 10) ?? false
        }
    }

    func stop() { recorder?.stop() }

    nonisolated func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        Task { @MainActor in
            self.isRecording = false
            let data = flag ? try? Data(contentsOf: self.url) : nil
            self.onFinish?(data)
            self.onFinish = nil
        }
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in self.isPlaying = false }
    }
}

struct PronunciationButton: View {
    @ObservedObject var person: Person
    @State private var audio = PronunciationRecorder()
    @Environment(\.managedObjectContext) private var ctx

    var body: some View {
        Menu {
            if let data = person.pronunciationAudio {
                Button { audio.play(data) } label: { Label("Play", systemImage: "play.fill") }
            }
            Button {
                audio.record { data in
                    guard let data else { return }
                    person.pronunciationAudio = data
                    ctx.saveIfNeeded()
                }
            } label: {
                Label(person.pronunciationAudio == nil ? "Record how to say it" : "Re-record", systemImage: "mic.fill")
            }
            if person.pronunciationAudio != nil {
                Button(role: .destructive) { person.pronunciationAudio = nil; ctx.saveIfNeeded() } label: {
                    Label("Remove recording", systemImage: "trash")
                }
            }
        } label: {
            Group {
                if audio.isRecording {
                    Image(systemName: "stop.circle.fill").foregroundStyle(.red)
                        .symbolEffect(.pulse, isActive: true)
                } else {
                    Image(systemName: person.pronunciationAudio == nil ? "mic.badge.plus" : "speaker.wave.2.fill")
                        .symbolEffect(.variableColor.iterative, isActive: audio.isPlaying)
                        .foregroundStyle(.tint)
                }
            }
            .font(.title3)
            .frame(width: 36, height: 36)
            .glassCircle()
        } primaryAction: {
            if audio.isRecording { audio.stop() }
            else if let data = person.pronunciationAudio { audio.play(data) }
            else {
                audio.record { data in
                    guard let data else { return }
                    person.pronunciationAudio = data
                    ctx.saveIfNeeded()
                }
            }
        }
        .accessibilityLabel(audio.isRecording ? "Stop recording" : person.pronunciationAudio == nil ? "Record name pronunciation" : "Play name pronunciation")
        .alert("Microphone access needed", isPresented: $audio.denied) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Allow microphone access in Settings to record how to say \(person.firstName)'s name.")
        }
    }
}

// MARK: - Things to remember

struct FactsSection: View {
    @ObservedObject var person: Person
    @Environment(\.managedObjectContext) private var ctx
    @State private var adding = false
    @State private var category: FactCategory = .likes
    @State private var label = ""
    @State private var value = ""
    @State private var editing: Fact?
    @State private var editValue = ""
    @State private var addedTick = 0
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Things to remember", systemImage: "brain.head.profile")
                    .font(.footnote.weight(.semibold)).foregroundStyle(.secondary).textCase(.uppercase)
                Spacer()
                Button { withAnimation(.spring(duration: 0.35)) { adding.toggle(); focused = adding } } label: {
                    Image(systemName: adding ? "xmark.circle.fill" : "plus.circle.fill").font(.title3)
                        .contentTransition(.symbolEffect(.replace))
                }
                .accessibilityLabel(adding ? "Cancel" : "Add something to remember")
            }

            let facts = person.factList
            if facts.isEmpty && !adding {
                Button { withAnimation(.spring(duration: 0.35)) { adding = true; focused = true } } label: {
                    Text("Remember the little things — their coffee order, kids' names, what they're training for. Tap to add one.")
                        .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.leading)
                }
                .buttonStyle(.plain)
            }

            ForEach(FactCategory.allCases) { cat in
                let items = facts.filter { $0.factCategory == cat }
                if !items.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Label(cat.title, systemImage: cat.symbol).font(.caption.weight(.semibold)).foregroundStyle(.tint)
                        ForEach(items) { f in
                            Button { editing = f; editValue = f.value ?? "" } label: {
                                HStack(alignment: .firstTextBaseline) {
                                    if let l = f.label, !l.isEmpty {
                                        Text(l).font(.subheadline).foregroundStyle(.secondary)
                                    }
                                    Text(f.value ?? "").font(.body).foregroundStyle(.primary).multilineTextAlignment(.leading)
                                    Spacer(minLength: 0)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button { editing = f; editValue = f.value ?? "" } label: { Label("Edit", systemImage: "pencil") }
                                Button(role: .destructive) { delete(f) } label: { Label("Delete", systemImage: "trash") }
                            }
                            .accessibilityAction(named: "Delete") { delete(f) }
                        }
                    }
                }
            }

            if adding { addForm.transition(.opacity.combined(with: .move(edge: .top))) }
        }
        .card()
        .sensoryFeedback(.success, trigger: addedTick)
        .alert("Edit", isPresented: Binding(get: { editing != nil }, set: { if !$0 { editing = nil } })) {
            TextField("Value", text: $editValue)
            Button("Save") {
                editing?.value = editValue
                person.modifiedAt = .now
                ctx.saveIfNeeded()
                editing = nil
            }
            Button("Delete", role: .destructive) { if let f = editing { delete(f) }; editing = nil }
            Button("Cancel", role: .cancel) { editing = nil }
        } message: {
            Text(editing?.label ?? "")
        }
    }

    private var addForm: some View {
        VStack(alignment: .leading, spacing: 10) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(FactCategory.allCases) { c in
                        Button { withAnimation(.snappy) { category = c; label = "" } } label: {
                            Chip(title: c.title, symbol: c.symbol, selected: category == c)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(category.suggestions, id: \.self) { s in
                        Button { label = s; focused = true } label: {
                            Text(s).font(.caption.weight(.medium))
                                .padding(.horizontal, 10).padding(.vertical, 5)
                                .background(label == s ? Color.accentColor.opacity(0.2) : Color(.tertiarySystemFill), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            HStack(alignment: .bottom, spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    if !label.isEmpty { Text(label).font(.caption).foregroundStyle(.secondary) }
                    TextField(placeholder, text: $value, axis: .vertical)
                        .lineLimit(1...4)
                        .focused($focused)
                        .onSubmit(add)
                }
                Button(action: add) { Image(systemName: "arrow.up.circle.fill").font(.title2) }
                    .disabled(value.trimmingCharacters(in: .whitespaces).isEmpty)
                    .accessibilityLabel("Save")
            }
            .padding(10)
            .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }

    private var placeholder: String {
        switch category {
        case .food: "Oat flat white, no sugar"
        case .family: "Two kids — Maya (6) and Leo (3)"
        case .likes: "Training for the Berlin marathon"
        case .gifts: "Loves Japanese stationery"
        case .work: "Raising a seed round"
        case .health: "Allergic to peanuts"
        case .other: "Speaks Portuguese"
        }
    }

    private func add() {
        let v = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !v.isEmpty else { return }
        DataStore.addFact(category: category, label: label, value: v, to: person)
        ctx.saveIfNeeded()
        value = ""
        label = ""
        addedTick += 1
    }

    private func delete(_ f: Fact) {
        withAnimation { ctx.delete(f); person.modifiedAt = .now; ctx.saveIfNeeded() }
    }
}

// MARK: - Connections

struct ConnectionsSection: View {
    @ObservedObject var person: Person
    @Environment(\.managedObjectContext) private var ctx
    @Environment(AppRouter.self) private var router
    @State private var adding = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Connections", systemImage: "point.3.filled.connected.trianglepath.dotted")
                    .font(.footnote.weight(.semibold)).foregroundStyle(.secondary).textCase(.uppercase)
                Spacer()
                Button { adding = true } label: { Image(systemName: "plus.circle.fill").font(.title3) }
                    .accessibilityLabel("Add a connection")
            }
            if let line = Self.howYouKnow(person) {
                Label(line, systemImage: "sparkles").font(.subheadline.weight(.medium)).foregroundStyle(.tint)
            }
            // "Who they are to you" lives on the Relationship chip at the top.
            let rels = person.relationshipList.filter { !$0.isToMe }
            if rels.isEmpty {
                Button { adding = true } label: {
                    Text("Link partners, family, colleagues — and who introduced you. Contax keeps both sides in sync.")
                        .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.leading)
                }
                .buttonStyle(.plain)
            }
            ForEach(rels) { r in
                Button {
                    if let other = r.otherPerson { router.push(.person(other.objectID)) }
                } label: {
                    HStack(spacing: 12) {
                        if let other = r.otherPerson {
                            AvatarView(person: other, size: 34)
                        } else {
                            AvatarView(initials: String(r.displayOtherName.prefix(1)), seed: r.displayOtherName, size: 34)
                        }
                        VStack(alignment: .leading, spacing: 1) {
                            Text(r.displayOtherName).foregroundStyle(.primary)
                            Text(r.relationshipKind.title).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: r.relationshipKind.symbol).foregroundStyle(.tint).font(.caption)
                        if r.otherPerson != nil { Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary) }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .contextMenu {
                    Button(role: .destructive) { Self.unlink(r, in: ctx) } label: { Label("Remove Connection", systemImage: "link.badge.minus") }
                }
                .accessibilityAction(named: "Remove connection") { Self.unlink(r, in: ctx) }
            }
        }
        .card()
        .sheet(isPresented: $adding) { AddConnectionSheet(person: person) }
    }

    /// "Introduced by Gabe, via Priya" — follows the introducedBy chain up to three hops.
    static func howYouKnow(_ p: Person) -> String? {
        var chain: [String] = []
        var current: Person? = p
        var seen = Set<UUID>()
        while let c = current, chain.count < 3,
              let rel = c.relationshipList.first(where: { $0.relationshipKind == .introducedBy }) {
            chain.append(rel.displayOtherName)
            seen.insert(c.uuid)
            current = rel.otherPerson
            if let next = current, seen.contains(next.uuid) { break }
        }
        guard let first = chain.first else { return nil }
        return chain.count == 1 ? "Introduced by \(first)" : "Introduced by \(first), via \(chain.dropFirst().joined(separator: " → "))"
    }

    static func unlink(_ r: Relationship, in ctx: NSManagedObjectContext) {
        unlinkWithoutSave(r, in: ctx)
        ctx.saveIfNeeded()
    }

    static func unlinkWithoutSave(_ r: Relationship, in ctx: NSManagedObjectContext) {
        if let other = r.otherPerson, let me = r.person {
            for inv in other.relationshipList where inv.otherPersonID == me.id && inv.kind == r.relationshipKind.inverse.rawValue {
                ctx.delete(inv)
            }
        }
        r.person?.modifiedAt = .now
        ctx.delete(r)
    }
}

struct AddConnectionSheet: View {
    let person: Person?
    var onPick: ((Person?, String, RelationshipKind) -> Void)? = nil
    @Environment(\.managedObjectContext) private var ctx
    @Environment(\.dismiss) private var dismiss
    @State private var kind: RelationshipKind = .friend
    @State private var freeName = ""

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(RelationshipKind.allCases) { k in
                            Button { kind = k } label: { Chip(title: k.title, symbol: k.symbol, selected: kind == k) }
                                .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal)
                    .padding(.vertical, 10)
                }
                HStack {
                    TextField("Or type a name not in Contax", text: $freeName)
                        .textFieldStyle(.roundedBorder)
                    Button("Add") { finish(nil, freeName) }.disabled(freeName.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                .padding(.horizontal)
                PersonPickerList(excluding: Set([person?.objectID].compactMap { $0 })) { other in finish(other, other.displayName) }
            }
            .navigationTitle("\(person.map { "\($0.firstName)'s" } ?? "Their") \(kind.title.lowercased())")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
    }

    private func finish(_ other: Person?, _ name: String) {
        if let onPick {
            onPick(other, name, kind)
        } else if let person, let other {
            DataStore.link(person, to: other, kind: kind)
            ctx.saveIfNeeded()
        } else if let person {
            let r = Relationship(context: ctx)
            r.kind = kind.rawValue
            r.otherName = name.trimmingCharacters(in: .whitespaces)
            r.person = person
            person.modifiedAt = .now
            ctx.saveIfNeeded()
        }
        dismiss()
    }
}

// MARK: - Conversation starters

struct ConversationStartersCard: View {
    @ObservedObject var person: Person
    @Environment(\.managedObjectContext) private var ctx
    @Environment(AppRouter.self) private var router
    @State private var starters: [String] = []

    var body: some View {
        Group {
            if !starters.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Label("Conversation starters", systemImage: "text.bubble.fill")
                        .font(.footnote.weight(.semibold)).foregroundStyle(.secondary).textCase(.uppercase)
                    ForEach(starters, id: \.self) { s in
                        Button { use(s) } label: {
                            HStack(alignment: .top, spacing: 10) {
                                Text(s).font(.subheadline).foregroundStyle(.primary).multilineTextAlignment(.leading)
                                Spacer(minLength: 0)
                                Image(systemName: person.phoneList.isEmpty ? "doc.on.doc" : "paperplane.fill")
                                    .font(.caption).foregroundStyle(.tint)
                            }
                            .padding(12)
                            .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint(person.phoneList.isEmpty ? "Copies the message" : "Opens Messages with this text")
                    }
                }
                .card()
                .transition(.opacity)
            }
        }
        .task(id: person.objectID) {
            let s = await ConversationStarters.starters(for: person)
            withAnimation(.smooth) { starters = s }
        }
    }

    private func use(_ text: String) {
        if let n = person.phoneList.first?.value {
            Communicator.openMessages(n, body: text)
            DataStore.logInteraction(.message, with: person, summary: text)
            ctx.saveIfNeeded()
        } else {
            UIPasteboard.general.string = text
            router.show(toast: "Copied")
        }
    }
}
