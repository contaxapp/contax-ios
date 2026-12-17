import CoreData
import CoreNFC
import SwiftUI

// MARK: - Sessions

/// Reads NDEF business cards ("Hold your iPhone near the card").
final class NFCReader: NSObject, NFCNDEFReaderSessionDelegate {
    static var isAvailable: Bool { NFCNDEFReaderSession.readingAvailable }

    private var session: NFCNDEFReaderSession?
    private var completion: ((Result<[NFCNDEFMessage], Error>) -> Void)?

    func scan(completion: @escaping (Result<[NFCNDEFMessage], Error>) -> Void) {
        self.completion = completion
        session = NFCNDEFReaderSession(delegate: self, queue: nil, invalidateAfterFirstRead: true)
        session?.alertMessage = "Hold your iPhone near the card."
        session?.begin()
    }

    func readerSession(_ session: NFCNDEFReaderSession, didDetectNDEFs messages: [NFCNDEFMessage]) {
        session.alertMessage = "Got it!"
        let done = completion
        completion = nil
        DispatchQueue.main.async { done?(.success(messages)) }
    }

    func readerSession(_ session: NFCNDEFReaderSession, didInvalidateWithError error: Error) {
        let code = (error as? NFCReaderError)?.code
        // Successful single reads also end with this "error"; ignore it and user cancellations.
        guard code != .readerSessionInvalidationErrorFirstNDEFTagRead, let done = completion else { return }
        completion = nil
        DispatchQueue.main.async { done(.failure(error)) }
    }
}

/// Writes your card to an NFC tag/sticker/card.
final class NFCWriter: NSObject, NFCNDEFReaderSessionDelegate {
    enum WriteError: LocalizedError {
        case notWritable, tooSmall(Int), failed(String)
        var errorDescription: String? {
            switch self {
            case .notWritable: "This tag is locked or can't be written."
            case .tooSmall(let cap): "This tag only holds \(cap) bytes. Try a larger tag (NTAG215 or NTAG216)."
            case .failed(let m): m
            }
        }
    }

    private var session: NFCNDEFReaderSession?
    private var link: URL!
    private var vcard: Data?
    private var lock = false
    private var completion: ((Result<Bool, Error>) -> Void)?

    /// Result `true` means the vCard also fit on the tag.
    func write(link: URL, vcard: Data?, lock: Bool, completion: @escaping (Result<Bool, Error>) -> Void) {
        self.link = link
        self.vcard = vcard
        self.lock = lock
        self.completion = completion
        session = NFCNDEFReaderSession(delegate: self, queue: nil, invalidateAfterFirstRead: false)
        session?.alertMessage = "Hold your iPhone near the NFC tag to write your card."
        session?.begin()
    }

    func readerSession(_ session: NFCNDEFReaderSession, didDetectNDEFs messages: [NFCNDEFMessage]) {}

    func readerSession(_ session: NFCNDEFReaderSession, didDetect tags: [NFCNDEFTag]) {
        guard let tag = tags.first else { return }
        session.connect(to: tag) { [self] error in
            if let error { return finish(session, .failure(error)) }
            tag.queryNDEFStatus { [self] status, capacity, error in
                if let error { return finish(session, .failure(error)) }
                guard status == .readWrite else { return finish(session, .failure(WriteError.notWritable)) }
                guard let message = NFCPayloadRouter.message(link: link, vcard: vcard, capacity: capacity) else {
                    return finish(session, .failure(WriteError.tooSmall(capacity)))
                }
                let includedCard = message.records.count > 1
                tag.writeNDEF(message) { [self] error in
                    if let error { return finish(session, .failure(error)) }
                    guard lock else { return finish(session, .success(includedCard)) }
                    tag.writeLock { [self] error in
                        finish(session, error.map { .failure($0) } ?? .success(includedCard))
                    }
                }
            }
        }
    }

    func readerSession(_ session: NFCNDEFReaderSession, didInvalidateWithError error: Error) {
        guard let done = completion else { return }
        completion = nil
        DispatchQueue.main.async { done(.failure(error)) }
    }

    private func finish(_ session: NFCNDEFReaderSession, _ result: Result<Bool, Error>) {
        switch result {
        case .success: session.alertMessage = "Your card is on the tag."; session.invalidate()
        case .failure(let e): session.invalidate(errorMessage: e.localizedDescription)
        }
        let done = completion
        completion = nil
        DispatchQueue.main.async { done?(result) }
    }
}

// MARK: - Scan sheet

/// "Tap an NFC card": reads the card and turns it into a person (with duplicate checks).
struct NFCScanSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.managedObjectContext) private var ctx
    @Environment(AppRouter.self) private var router

    enum Phase: Equatable { case ready, scanning, loading(String), review, failed(String) }

    @State private var phase: Phase = .ready
    @State private var reader = NFCReader()
    @State private var candidates: [PersonSnapshot] = []
    @State private var sourceURL: URL?

    var body: some View {
        NavigationStack {
            Group {
                switch phase {
                case .ready, .scanning, .failed: intro
                case .loading(let message): VStack(spacing: 14) { ProgressView(); Text(message).foregroundStyle(.secondary) }
                case .review: review
                }
            }
            .navigationTitle("NFC card")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
        .onAppear { if NFCReader.isAvailable, phase == .ready { scan() } }
    }

    private var intro: some View {
        VStack(spacing: 18) {
            Image(systemName: "wave.3.right.circle.fill")
                .font(.system(size: 64)).foregroundStyle(.tint)
                .symbolEffect(.variableColor.iterative, isActive: phase == .scanning)
            Text("Tap an NFC business card").font(.title3.weight(.semibold))
            Text(NFCReader.isAvailable
                 ? "Hold the top of your iPhone near the card. Works with vCard tags and digital cards like Popl, Linq and Blinq."
                 : "This device can't read NFC tags. You can still scan a paper card with the camera.")
                .multilineTextAlignment(.center).foregroundStyle(.secondary)
            if case .failed(let m) = phase { Text(m).font(.footnote).foregroundStyle(.red).multilineTextAlignment(.center) }
            if NFCReader.isAvailable {
                Button { scan() } label: { Text(phase == .scanning ? "Scanning…" : "Scan").frame(maxWidth: .infinity) }
                    .prominentButtonStyle().controlSize(.large).disabled(phase == .scanning)
            } else {
                Button {
                    dismiss()
                    router.requirePremium(.cardScanning) { router.sheet = .scanCards }
                } label: { Text("Scan a paper card").frame(maxWidth: .infinity) }
                .glassButtonStyle().controlSize(.large)
            }
        }
        .padding(24)
    }

    private var review: some View {
        List {
            if let sourceURL {
                Section { Link(destination: sourceURL) { Label(sourceURL.host ?? sourceURL.absoluteString, systemImage: "link") } }
            }
            ForEach($candidates, id: \.id) { $snap in
                NFCCandidateSection(snapshot: $snap, sourceURL: sourceURL) { added in
                    candidates.removeAll { $0.id == snap.id }
                    router.show(toast: added)
                    if candidates.isEmpty { dismiss() }
                }
            }
        }
    }

    private func scan() {
        phase = .scanning
        reader.scan { result in
            switch result {
            case .failure(let error):
                let code = (error as? NFCReaderError)?.code
                phase = code == .readerSessionInvalidationErrorUserCanceled ? .ready : .failed(error.localizedDescription)
            case .success(let messages):
                Task { await handle(NFCPayloadRouter.items(from: messages)) }
            }
        }
    }

    @MainActor
    private func handle(_ items: [NFCItem]) async {
        guard let first = items.first else { phase = .failed("That tag doesn't have a contact on it."); return }
        switch first {
        case .vcard(let data):
            show(NFCPayloadRouter.snapshots(fromVCard: data))
        case .text(let text):
            let parsed = await ContactParser.parse(text)
            var s = parsed.snapshot
            if !parsed.note.isEmpty { s.notes = [parsed.note] }
            show([s])
        case .url(let url):
            sourceURL = url
            switch NFCPayloadRouter.classify(url) {
            case .contaxLink:
                dismiss()
                router.handle(url: url)
            case .vcardFile:
                phase = .loading("Downloading card…")
                if let data = try? await download(url) { show(NFCPayloadRouter.snapshots(fromVCard: data)) } else { phase = .failed("Couldn't download that card.") }
            case .profilePage:
                phase = .loading("Reading \(url.host ?? "profile")…")
                show(await readProfile(url))
            }
        }
    }

    private func show(_ snaps: [PersonSnapshot]) {
        let usable = snaps.filter { !$0.displayName.isEmpty && $0.displayName != "No Name" || !$0.phones.isEmpty || !$0.emails.isEmpty }
        guard !usable.isEmpty else { phase = .failed("Couldn't find contact details on that card."); return }
        candidates = usable.map { var s = $0; if s.notes.isEmpty { s.notes = ["Scanned from an NFC card"] }; return s }
        phase = .review
    }

    private func download(_ url: URL) async throws -> Data {
        var req = URLRequest(url: url)
        req.timeoutInterval = 10
        let (data, response) = try await URLSession.shared.data(for: req)
        guard (response as? HTTPURLResponse)?.statusCode ?? 200 < 400, data.count <= 200_000 else { throw URLError(.badServerResponse) }
        return data
    }

    @MainActor
    private func readProfile(_ url: URL) async -> [PersonSnapshot] {
        guard let data = try? await download(url), let html = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            var s = PersonSnapshot(); s.socials = [.init(service: "website", username: "", url: url.absoluteString)]
            return [s]
        }
        let extracted = ProfilePageExtractor.extract(html: html, url: url)
        if let vcf = extracted.vcardURL, let vdata = try? await download(vcf) {
            var snaps = NFCPayloadRouter.snapshots(fromVCard: vdata)
            if !snaps.isEmpty {
                for i in snaps.indices where !snaps[i].socials.contains(where: { $0.url == url.absoluteString }) {
                    snaps[i].socials.insert(.init(service: "website", username: "", url: url.absoluteString), at: 0)
                }
                return snaps
            }
        }
        var s = extracted.snapshot
        if s.jobTitle.isEmpty || s.organization.isEmpty || s.givenName.isEmpty, !extracted.headline.isEmpty {
            let parsed = await ContactParser.parse("\(s.displayName) \(extracted.headline)")
            if s.givenName.isEmpty { s.givenName = parsed.snapshot.givenName; s.familyName = parsed.snapshot.familyName }
            if s.jobTitle.isEmpty { s.jobTitle = parsed.snapshot.jobTitle }
            if s.organization.isEmpty { s.organization = parsed.snapshot.organization }
            if s.city.isEmpty { s.city = parsed.snapshot.city }
        }
        return [s]
    }
}

/// One scanned contact: editable basics, then "Update <existing>" or "Add new".
private struct NFCCandidateSection: View {
    @Binding var snapshot: PersonSnapshot
    let sourceURL: URL?
    var onSaved: (String) -> Void
    @Environment(\.managedObjectContext) private var ctx

    private var match: Person? {
        ContactMatcher(people: DataStore.allPeople(in: ctx)).bestMatch(for: snapshot)
    }

    var body: some View {
        Section {
            HStack(spacing: 12) {
                AvatarView(snapshot: snapshot, size: 44)
                VStack(alignment: .leading) {
                    Text(snapshot.displayName).font(.headline)
                    if !snapshot.subtitle.isEmpty { Text(snapshot.subtitle).font(.subheadline).foregroundStyle(.secondary) }
                }
            }
            TextField("First name", text: $snapshot.givenName)
            TextField("Last name", text: $snapshot.familyName)
            TextField("Job title", text: $snapshot.jobTitle)
            TextField("Company", text: $snapshot.organization)
            ForEach(snapshot.phones, id: \.value) { Label($0.value, systemImage: "phone") }
            ForEach(snapshot.emails, id: \.value) { Label($0.value, systemImage: "envelope") }
            ForEach(snapshot.socials, id: \.url) { Label($0.url, systemImage: "link").lineLimit(1) }
            if let existing = match {
                Button { update(existing) } label: { Label("Update \(existing.displayName)", systemImage: "arrow.triangle.2.circlepath") }
                Button { add() } label: { Label("Add as a new person", systemImage: "person.badge.plus") }
            } else {
                Button { add() } label: { Label("Add to Contax", systemImage: "person.badge.plus").font(.headline) }
            }
        } footer: {
            if match != nil { Text("This looks like someone already in your contacts.") }
        }
    }

    private func add() {
        let p = DataStore.createPerson(from: snapshot, in: ctx)
        p.metDate = .now
        ConferenceMode.shared.tag(p)
        ctx.saveIfNeeded()
        JustMet.record(newlyDetected: [p.uuid], notify: false)
        Task {
            if let (loc, name) = await LocationService.shared.currentPlace() {
                p.createdLatitude = loc.coordinate.latitude
                p.createdLongitude = loc.coordinate.longitude
                p.createdPlace = name
                if (p.metAt ?? "").isEmpty { p.metAt = name }
                ctx.saveIfNeeded()
            }
        }
        onSaved("Added \(p.firstName)")
    }

    private func update(_ p: Person) {
        let before = p.snapshot()
        var merged = before
        AppleContactsSync.fillGaps(&merged, from: snapshot)
        if snapshot.jobTitle != before.jobTitle, !snapshot.jobTitle.isEmpty { merged.jobTitle = snapshot.jobTitle }
        if snapshot.organization != before.organization, !snapshot.organization.isEmpty { merged.organization = snapshot.organization }
        p.apply(merged)
        DataStore.recordRevision(for: p, previous: before, summary: "Updated from an NFC card")
        p.lastVerifiedAt = .now
        ctx.saveIfNeeded()
        onSaved("Updated \(p.firstName)")
    }
}

// MARK: - Write sheet

/// "Make an NFC card": writes your card (App Clip link + vCard when it fits) to a tag.
struct NFCWriteSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.managedObjectContext) private var ctx
    @FetchRequest(sortDescriptors: [NSSortDescriptor(key: "sortOrder", ascending: true)]) private var profiles: FetchedResults<MeProfile>
    @State private var selected: UUID?
    @State private var lock = false
    @State private var confirmLock = false
    @State private var writer = NFCWriter()
    @State private var status: String?
    @State private var writing = false

    private var profile: MeProfile? { profiles.first { $0.id == (selected ?? profiles.first?.id) } }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(spacing: 12) {
                        Image(systemName: "wave.3.right.circle.fill").font(.system(size: 52)).foregroundStyle(.tint)
                        Text("Put your card on an NFC tag").font(.headline)
                        Text("Anyone who taps it with an iPhone gets your card instantly, with no app needed (it opens the Contax App Clip).")
                            .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity).padding(.vertical, 8)
                }
                if !profiles.isEmpty {
                    Section("Which card") {
                        Picker("Card", selection: Binding(get: { selected ?? profiles.first?.id }, set: { selected = $0 })) {
                            ForEach(profiles) { p in Text(p.name ?? "Profile").tag(p.id as UUID?) }
                        }
                        .pickerStyle(.segmented)
                    }
                }
                Section {
                    Toggle("Lock the tag after writing", isOn: Binding(get: { lock }, set: { if $0 { confirmLock = true } else { lock = false } }))
                } footer: {
                    Text("Locking is permanent. The tag can never be changed again.")
                }
                Section {
                    Button { write() } label: {
                        Text(writing ? "Hold near the tag…" : "Write to NFC tag").frame(maxWidth: .infinity).font(.headline)
                    }
                    .disabled(writing || !NFCReader.isAvailable)
                } footer: {
                    if !NFCReader.isAvailable { Text("This device can't write NFC tags.") }
                    else if let status { Text(status) }
                }
            }
            .navigationTitle("Make an NFC card")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
            .confirmationDialog("Lock this tag forever?", isPresented: $confirmLock, titleVisibility: .visible) {
                Button("Lock after writing", role: .destructive) { lock = true }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("You won't be able to update or erase it. Only do this for cards you hand out.")
            }
        }
    }

    private func write() {
        guard let me = DataStore.me(in: ctx) else { status = "Fill in your own card first."; return }
        let snap = MyCardSync.snapshot(me: me, profile: profile)
        guard let link = ContactLinkCodec.url(for: snap) else { status = "Couldn't create your card link."; return }
        let vcard = VCardCodec.encode(snap).data(using: .utf8)
        writing = true
        status = nil
        writer.write(link: link, vcard: vcard, lock: lock) { result in
            writing = false
            switch result {
            case .success(let withCard): status = withCard ? "Done: link and full card written." : "Done: link written (the full card didn't fit, but the link has everything)."
            case .failure(let e):
                if (e as? NFCReaderError)?.code == .readerSessionInvalidationErrorUserCanceled { return }
                status = e.localizedDescription
            }
        }
    }
}
