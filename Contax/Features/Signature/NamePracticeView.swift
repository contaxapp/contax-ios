import AVFoundation
import CoreData
import SwiftUI

/// Simple Leitner-box spaced repetition stored per person.
enum NameMemory {
    private static let key = "namePractice.boxes"

    static func box(for id: UUID) -> Int {
        (UserDefaults.standard.dictionary(forKey: key) as? [String: Int])?[id.uuidString] ?? 0
    }

    static func set(_ box: Int, for id: UUID) {
        var all = (UserDefaults.standard.dictionary(forKey: key) as? [String: Int]) ?? [:]
        all[id.uuidString] = min(max(box, 0), 5)
        UserDefaults.standard.set(all, forKey: key)
    }
}

/// Who a name-practice deck is drawn from.
enum NamePracticeSource: Hashable {
    /// Met in the last 30 days.
    case recent
    /// The members of an event or group.
    case group(NSManagedObjectID)
    /// One person, from their page (when you've saved how to say their name).
    case person(NSManagedObjectID)
}

/// "Remember names": flashcards for people you've just met.
struct NamePracticeView: View {
    @Environment(\.managedObjectContext) private var ctx
    @Environment(AppRouter.self) private var router

    @FetchRequest(sortDescriptors: [NSSortDescriptor(key: "createdAt", ascending: false)], predicate: DataStore.activePeoplePredicate)
    private var people: FetchedResults<Person>

    @State private var source: NamePracticeSource
    @State private var deck: [NSManagedObjectID] = []
    @State private var total = 0
    @State private var known = 0
    @State private var flipped = false
    @State private var finished = false
    @State private var feedback = 0

    private let initial: NamePracticeSource

    init(source: NamePracticeSource = .recent) {
        initial = source
        _source = State(initialValue: source)
    }

    /// The person this deck was opened for, if any (kept in the picker so it can be chosen again).
    private var person: Person? {
        if case .person(let id) = initial { return try? ctx.existingObject(with: id) as? Person }
        return nil
    }

    private var eventGroups: [ContactGroup] {
        DataStore.groups(in: ctx).filter { ($0.kind == .event || $0.kind == .custom) && $0.memberCount > 0 }
    }

    var body: some View {
        VStack(spacing: 20) {
            Picker("Practice", selection: $source) {
                Text("Met in the last 30 days").tag(NamePracticeSource.recent)
                if let person { Text(person.displayName).tag(NamePracticeSource.person(person.objectID)) }
                ForEach(eventGroups) { g in Text(g.displayName).tag(NamePracticeSource.group(g.objectID)) }
            }
            .pickerStyle(.menu)
            .frame(maxWidth: .infinity, alignment: .leading)

            if finished {
                summary
            } else if let id = deck.first, let person = try? ctx.existingObject(with: id) as? Person {
                progress
                FlashCard(person: person, flipped: $flipped)
                    .id(id)
                    .transition(.asymmetric(insertion: .move(edge: .trailing).combined(with: .opacity), removal: .move(edge: .leading).combined(with: .opacity)))
                controls(for: person)
            } else {
                ContentUnavailableView {
                    Label("No one to practise yet", systemImage: "rectangle.on.rectangle.angled")
                } description: {
                    Text("People you add with a real date, or the members of an event, show up here so their names stick.")
                } actions: {
                    Button("Add someone") { router.sheet = .quickAdd(prefill: nil) }.prominentButtonStyle()
                }
                .frame(maxHeight: .infinity)
            }
        }
        .padding()
        .background(Color(.systemGroupedBackground))
        .navigationTitle("Remember Names")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear(perform: build)
        .onChange(of: source) { _, _ in build() }
        .animation(.spring(duration: 0.45), value: deck)
        .animation(.spring(duration: 0.45), value: finished)
        .sensoryFeedback(.success, trigger: feedback)
    }

    private var progress: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle().stroke(Color(.tertiarySystemFill), lineWidth: 5)
                Circle().trim(from: 0, to: total == 0 ? 0 : CGFloat(known) / CGFloat(total))
                    .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
            .frame(width: 34, height: 34)
            VStack(alignment: .leading) {
                Text("\(known) of \(total) remembered").font(.subheadline.weight(.semibold)).contentTransition(.numericText())
                Text("Tap the card to reveal the name").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
        }
    }

    private func controls(for person: Person) -> some View {
        HStack(spacing: 12) {
            Button {
                answer(person, gotIt: false)
            } label: {
                Label("Again", systemImage: "arrow.counterclockwise").frame(maxWidth: .infinity)
            }
            .glassButtonStyle()
            Button {
                answer(person, gotIt: true)
            } label: {
                Label("Got it", systemImage: "checkmark").frame(maxWidth: .infinity)
            }
            .prominentButtonStyle()
        }
        .controlSize(.large)
        .font(.headline)
    }

    private var summary: some View {
        VStack(spacing: 14) {
            Image(systemName: "brain.head.profile.fill").font(.system(size: 54)).foregroundStyle(.tint)
                .symbolEffect(.bounce, value: finished)
            Text("Nice work").font(.largeTitle.weight(.bold))
            Text("You remembered \(known) of \(total) names. Come back tomorrow, since spaced practice is what makes them stick.")
                .multilineTextAlignment(.center).foregroundStyle(.secondary)
            Button("Practise again") { build() }.prominentButtonStyle().controlSize(.large)
        }
        .frame(maxHeight: .infinity)
    }

    private func build() {
        let cutoff = Calendar.current.date(byAdding: .day, value: -30, to: .now)!
        var list: [Person]
        switch source {
        case .recent:
            list = people.filter { $0.isAddedDateKnown && ($0.createdAt ?? .distantPast) > cutoff }
        case .group(let id):
            list = (try? ctx.existingObject(with: id) as? ContactGroup)?.memberList ?? []
        case .person(let id):
            list = [(try? ctx.existingObject(with: id) as? Person)].compactMap { $0 }
        }
        list.sort { NameMemory.box(for: $0.uuid) < NameMemory.box(for: $1.uuid) }
        deck = list.prefix(25).map(\.objectID)
        total = deck.count
        known = 0
        flipped = false
        finished = false
    }

    private func answer(_ person: Person, gotIt: Bool) {
        let box = NameMemory.box(for: person.uuid)
        NameMemory.set(gotIt ? box + 1 : 0, for: person.uuid)
        flipped = false
        var rest = Array(deck.dropFirst())
        if gotIt {
            known += 1
            feedback += 1
        } else {
            rest.insert(person.objectID, at: min(3, rest.count))
        }
        deck = rest
        if deck.isEmpty { finished = true }
    }
}

private struct FlashCard: View {
    @ObservedObject var person: Person
    @Binding var flipped: Bool
    @State private var player: AVAudioPlayer?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            front.opacity(flipped ? 0 : 1)
            back.opacity(flipped ? 1 : 0)
                .rotation3DEffect(.degrees(reduceMotion ? 0 : 180), axis: (x: 0, y: 1, z: 0))
        }
        .rotation3DEffect(.degrees(flipped && !reduceMotion ? 180 : 0), axis: (x: 0, y: 1, z: 0), perspective: 0.6)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onTapGesture { withAnimation(.spring(duration: 0.55)) { flipped.toggle() } }
        .accessibilityElement(children: .combine)
        .accessibilityHint(flipped ? "" : "Double-tap to reveal the name")
        .accessibilityAddTraits(.isButton)
    }

    private var face: some View {
        Group {
            if let data = person.photoData ?? person.thumbnailData, let ui = UIImage(data: data) {
                Image(uiImage: ui).resizable().scaledToFill().frame(width: 150, height: 150).clipShape(Circle())
            } else if let data = person.cardFrontData, let ui = UIImage(data: data) {
                Image(uiImage: ui).resizable().scaledToFit().frame(maxHeight: 160).clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            } else {
                AvatarView(initials: "?", seed: person.displayName, size: 150)
            }
        }
    }

    private var contextLines: [(String, String)] {
        var out: [(String, String)] = []
        if let e = person.metEvent, !e.isEmpty { out.append(("sparkles", "Met at \(e)")) }
        else if let a = person.metAt, !a.isEmpty { out.append(("mappin", "Met at \(a)")) }
        if !person.subtitle.isEmpty { out.append(("briefcase.fill", person.subtitle)) }
        if let f = person.factList.first, let v = f.value { out.append((f.factCategory.symbol, "\(f.label ?? ""): \(v)")) }
        if let c = person.createdAt, person.isAddedDateKnown { out.append(("calendar", "Added \(c.formatted(.relative(presentation: .named)))")) }
        return out
    }

    private var front: some View {
        VStack(spacing: 18) {
            face
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(contextLines.enumerated()), id: \.offset) { _, line in
                    Label(line.1, systemImage: line.0).font(.subheadline)
                }
            }
            Text("Who is this?").font(.title2.weight(.bold)).padding(.top, 6)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 30, style: .continuous))
    }

    private var back: some View {
        VStack(spacing: 14) {
            Text(person.displayName).font(.largeTitle.weight(.bold)).multilineTextAlignment(.center)
            let phonetic = [person.phoneticGivenName ?? "", person.phoneticFamilyName ?? ""].filter { !$0.isEmpty }.joined(separator: " ")
            if !phonetic.isEmpty {
                Text("Say it: \(phonetic)").font(.title3).foregroundStyle(.secondary)
            }
            if let nick = person.nickname, !nick.isEmpty {
                Text("Goes by \(nick)").font(.headline).foregroundStyle(.secondary)
            }
            if let audio = person.pronunciationAudio {
                Button {
                    play(audio)
                } label: {
                    Label("Hear it", systemImage: "speaker.wave.2.fill").font(.headline)
                }
                .glassButtonStyle()
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            RoundedRectangle(cornerRadius: 30, style: .continuous)
                .fill(LinearGradient(colors: [Color.accentColor.opacity(0.22), Color(.secondarySystemGroupedBackground)], startPoint: .top, endPoint: .bottom))
        }
    }

    private func play(_ data: Data) {
        try? AVAudioSession.sharedInstance().setCategory(.playback)
        player = try? AVAudioPlayer(data: data)
        player?.play()
    }
}
