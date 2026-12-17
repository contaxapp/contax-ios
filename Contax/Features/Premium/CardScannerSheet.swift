import CoreData
import CoreLocation
import CoreTransferable
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers
import Vision
import VisionKit

/// One scanned business card awaiting review.
struct ScannedCard: Identifiable {
    let id = UUID()
    var front: UIImage
    var back: UIImage?
    var snapshot: PersonSnapshot
    var note: String = ""
    var usedModel = false
    var signature: CardSignature?
    var sharpness: Double = 0
    /// Existing person this card most likely belongs to.
    var matchID: NSManagedObjectID?
    var matchName: String?
    var mergeIntoMatch = false
}

/// Business-card scanning (premium). Three ways in, one review → Save all:
/// camera (single cards), photos (several cards per photo), and bulk video (live or a recorded file).
struct CardScannerSheet: View {
    var body: some View {
        if PremiumStore.shared.isPremium {
            CardScannerFlow()
        } else {
            PaywallView(feature: .cardScanning)
        }
    }
}

enum CardScanMode: String, CaseIterable, Identifiable {
    case camera, photos, video
    var id: String { rawValue }
    var title: String {
        switch self {
        case .camera: "Camera"
        case .photos: "Photos"
        case .video: "Video"
        }
    }
    var symbol: String {
        switch self {
        case .camera: "camera"
        case .photos: "photo.on.rectangle.angled"
        case .video: "video"
        }
    }
}

private struct ReviewTarget: Identifiable { let id: UUID }

private enum CaptureTarget: Equatable {
    case newCard
    case back(UUID)
}

/// A movie picked from Photos, copied to a temp file.
struct PickedVideo: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { SentTransferredFile($0.url) } importing: { received in
            let dest = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                .appendingPathExtension(received.file.pathExtension.isEmpty ? "mov" : received.file.pathExtension)
            try FileManager.default.copyItem(at: received.file, to: dest)
            return PickedVideo(url: dest)
        }
    }
}

private struct CardScannerFlow: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.managedObjectContext) private var ctx

    @State private var mode: CardScanMode = .camera
    @State private var cards: [ScannedCard] = []
    @State private var review: ReviewTarget?
    @State private var showBatch = false
    @State private var target: CaptureTarget = .newCard
    @StateObject private var camera = CardCamera()
    @State private var capturing = false
    @State private var shutterTaps = 0
    @State private var flash = false
    @State private var showDocumentCamera = false
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var videoItem: PhotosPickerItem?
    @State private var showFileImporter = false
    @State private var confirmDiscard = false
    @State private var place: (CLLocation, String)?

    // Progress for photo/video processing.
    @State private var progressText: String?
    @State private var progressValue: Double?
    @State private var work: Task<Void, Never>?

    // Live video.
    @State private var liveActive = false
    @State private var livePaused = false
    @State private var torchOn = false
    @State private var liveStatus: LiveScanStatus = .starting
    @State private var matcher: ContactMatcher?
    @State private var lastAddedID: UUID?

    private var cameraAvailable: Bool { CardCamera.isAvailable }

    var body: some View {
        NavigationStack {
            ZStack(alignment: .bottom) {
                content.ignoresSafeArea(edges: .bottom)

                VStack(spacing: 12) {
                    if let progressText { progressBanner(progressText) }
                    if !cards.isEmpty { tray }
                    controls
                }
                .padding(.bottom, 20)
            }
            .safeAreaInset(edge: .top) {
                if !liveActive && target == .newCard {
                    Picker("Mode", selection: $mode) {
                        ForEach(CardScanMode.allCases) { m in Label(m.title, systemImage: m.symbol).tag(m) }
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal)
                    .padding(.vertical, 8)
                    .disabled(progressText != nil || capturing)
                }
            }
            .navigationTitle(target == .newCard ? "Scan Cards" : "Scan Back Side")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { if cards.isEmpty { dismiss() } else { confirmDiscard = true } }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(cards.count > 1 ? "Review \(cards.count)" : "Review") { liveActive = false; showBatch = true }
                        .disabled(cards.isEmpty || progressText != nil)
                }
            }
            .confirmationDialog("Discard \(cards.count) scanned \(cards.count == 1 ? "card" : "cards")?", isPresented: $confirmDiscard, titleVisibility: .visible) {
                Button("Discard", role: .destructive) { work?.cancel(); dismiss() }
            }
            .sheet(item: $review) { t in
                if let idx = cards.firstIndex(where: { $0.id == t.id }) {
                    CardReviewView(card: $cards[idx]) {
                        review = nil
                        mode = .camera
                        target = .back(t.id)
                    } onDelete: {
                        review = nil
                        cards.removeAll { $0.id == t.id }
                    }
                }
            }
            .sheet(isPresented: $showBatch) {
                CardBatchReviewView(cards: $cards, onSave: saveAll)
            }
            .fullScreenCover(isPresented: $showDocumentCamera) {
                DocumentCameraView { images in
                    showDocumentCamera = false
                    processImages(images, openReview: images.count == 1)
                } onCancel: {
                    showDocumentCamera = false
                }
                .ignoresSafeArea()
            }
            .fileImporter(isPresented: $showFileImporter, allowedContentTypes: [.movie, .video, .mpeg4Movie, .quickTimeMovie]) { result in
                guard case .success(let url) = result else { return }
                let access = url.startAccessingSecurityScopedResource()
                let dest = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension(url.pathExtension)
                try? FileManager.default.copyItem(at: url, to: dest)
                if access { url.stopAccessingSecurityScopedResource() }
                processVideo(dest)
            }
            .onChange(of: photoItems) { _, items in
                guard !items.isEmpty else { return }
                processPhotoItems(items)
            }
            .onChange(of: videoItem) { _, item in
                guard let item else { return }
                progressText = "Loading video…"
                Task {
                    let picked = try? await item.loadTransferable(type: PickedVideo.self)
                    videoItem = nil
                    if let picked { processVideo(picked.url) } else { progressText = nil; AppRouter.shared.show(toast: "Couldn't load that video") }
                }
            }
            .onChange(of: mode) { _, _ in liveActive = false; torchOn = false }
            .onChange(of: torchOn) { _, on in if mode == .camera { camera.setTorch(on) } }
            .onChange(of: camera.state) { _, state in if state == .running && torchOn { camera.setTorch(true) } }
            .task {
                matcher = ContactMatcher(people: DataStore.allPeople(in: ctx))
                place = await LocationService.shared.currentPlace()
            }
            .onDisappear { work?.cancel(); camera.stop() }
        }
        .interactiveDismissDisabled(!cards.isEmpty || progressText != nil)
        .sensoryFeedback(.success, trigger: lastAddedID)
        .sensoryFeedback(.impact(weight: .medium), trigger: shutterTaps)
    }

    // MARK: Content per mode

    @ViewBuilder
    private var content: some View {
        switch mode {
        case .camera:
            if cameraAvailable {
                cameraView
            } else {
                placeholder(symbol: "person.text.rectangle", title: "Scan business cards",
                            text: cameraAvailable ? "Use the document scanner to capture cards with automatic edge detection." : "Camera scanning needs an iPhone. You can still scan from photos or a video.")
            }
        case .photos:
            placeholder(symbol: "photo.stack", title: "Scan from photos",
                        text: "Choose any number of photos. Each one can contain several cards, like cards laid out on a table. Every card is found, straightened and read on your iPhone.")
        case .video:
            if liveActive {
                LiveVideoCardScanner(isPaused: livePaused, torchOn: torchOn) { found in
                    add(found, openReview: false)
                } onStatus: { liveStatus = $0 }
                .overlay(alignment: .top) { hint(liveStatus.message) }
                .overlay(alignment: .top) {
                    if case .holdSteady(let p) = liveStatus {
                        ProgressView(value: p).progressViewStyle(.linear).frame(width: 120).padding(.top, 52)
                    }
                }
            } else {
                placeholder(symbol: "rectangle.stack.badge.play", title: "Bulk scan a stack of cards",
                            text: cameraAvailable ? "Scan live: hold each card in view for a moment and Contax captures it automatically. Or pick a video you recorded flipping through cards." : "Pick a video you recorded flipping through cards. Contax finds each card, keeps the sharpest frame and skips repeats.")
            }
        }
    }

    private var cameraView: some View {
        CardCameraPreview(camera: camera)
            .overlay { Color.white.opacity(flash ? 0.55 : 0).allowsHitTesting(false) }
            .overlay {
                switch camera.state {
                case .denied:
                    cameraMessage(symbol: "camera.fill", title: "Camera access is off",
                                  text: "Allow camera access in Settings to scan cards. You can still choose photos.", openSettings: true)
                case .unavailable(let message):
                    cameraMessage(symbol: "exclamationmark.triangle", title: "Camera unavailable", text: message, openSettings: false)
                default:
                    EmptyView()
                }
            }
            .overlay(alignment: .top) {
                if camera.state == .running || camera.state == .starting {
                    hint(camera.state == .starting ? "Starting camera…"
                         : target == .newCard ? "Fill the frame with the card, then tap the shutter" : "Now the back of the card")
                }
            }
            .overlay(alignment: .topTrailing) {
                if camera.state == .running && camera.hasTorch {
                    Button { torchOn.toggle() } label: {
                        Image(systemName: torchOn ? "flashlight.on.fill" : "flashlight.off.fill")
                            .font(.body)
                            .frame(width: 44, height: 44)
                            .glassCircle()
                    }
                    .padding(.top, 60)
                    .padding(.trailing, 16)
                    .accessibilityLabel(torchOn ? "Turn torch off" : "Turn torch on")
                }
            }
            .onAppear { camera.start() }
            .onDisappear { camera.stop() }
    }

    private func cameraMessage(symbol: String, title: String, text: String, openSettings: Bool) -> some View {
        ZStack {
            Color(.systemGroupedBackground)
            VStack(spacing: 14) {
                Image(systemName: symbol)
                    .font(.system(size: 48, weight: .light))
                    .foregroundStyle(.tint)
                Text(title).font(.title2.weight(.semibold))
                Text(text)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
                if openSettings {
                    Button("Open Settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                    }
                    .prominentButtonStyle()
                } else {
                    Button("Try Again") { camera.start() }.glassButtonStyle()
                }
            }
            .padding(.bottom, 160)
        }
    }

    private func placeholder(symbol: String, title: String, text: String) -> some View {
        ZStack {
            Color(.systemGroupedBackground)
            VStack(spacing: 14) {
                Image(systemName: symbol)
                    .font(.system(size: 54, weight: .light))
                    .foregroundStyle(.tint)
                Text(title).font(.title2.weight(.semibold))
                Text(text)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
                Label("Read on your iPhone. Nothing is uploaded.", systemImage: "lock.shield")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .padding(.bottom, 160)
        }
    }

    private func hint(_ text: String) -> some View {
        Text(text)
            .font(.footnote.weight(.medium))
            .padding(.horizontal, 14).padding(.vertical, 8)
            .glassCapsule(interactive: false)
            .padding(.top, 12)
            .animation(.smooth, value: text)
    }

    private func progressBanner(_ text: String) -> some View {
        VStack(spacing: 8) {
            HStack {
                ProgressView()
                Text(text).font(.subheadline.weight(.medium))
                Spacer()
                Button("Stop") { work?.cancel() }.font(.subheadline)
            }
            if let progressValue { ProgressView(value: progressValue) }
        }
        .padding(14)
        .glassSurface(in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .padding(.horizontal)
    }

    // MARK: Controls

    @ViewBuilder
    private var controls: some View {
        GlassGroup(spacing: 20) {
            switch mode {
            case .camera: cameraControls
            case .photos:
                PhotosPicker(selection: $photoItems, maxSelectionCount: nil, matching: .images) {
                    Label("Choose Photos", systemImage: "photo.on.rectangle.angled")
                        .font(.headline).padding(.horizontal, 22).padding(.vertical, 14)
                }
                .prominentButtonStyle()
                .disabled(progressText != nil)
            case .video: videoControls
            }
        }
    }

    private var cameraControls: some View {
        HStack(spacing: 28) {
            PhotosPicker(selection: $photoItems, maxSelectionCount: target == .newCard ? nil : 1, matching: .images) {
                circleIcon("photo.on.rectangle")
            }
            .accessibilityLabel("Choose card photos")

            if cameraAvailable && camera.state != .denied {
                Button(action: shoot) {
                    ZStack {
                        Circle().fill(.white).frame(width: 64, height: 64)
                            .scaleEffect(capturing ? 0.85 : 1)
                            .opacity(shutterEnabled ? 1 : 0.5)
                        Circle().stroke(.white, lineWidth: 4).frame(width: 76, height: 76)
                        if capturing { ProgressView().tint(.black) }
                    }
                    .animation(.spring(duration: 0.25), value: capturing)
                }
                .buttonStyle(.plain)
                .disabled(!shutterEnabled)
                .accessibilityLabel(capturing ? "Capturing card" : "Capture card")
            } else if VNDocumentCameraViewController.isSupported {
                Button { showDocumentCamera = true } label: {
                    Label("Scan", systemImage: "doc.viewfinder").font(.headline).padding(.horizontal, 22).padding(.vertical, 14)
                }
                .prominentButtonStyle()
            }

            if case .back = target {
                Button { target = .newCard } label: { circleIcon("xmark") }
                    .accessibilityLabel("Skip back side")
            } else if VNDocumentCameraViewController.isSupported && cameraAvailable {
                Button { showDocumentCamera = true } label: { circleIcon("doc.viewfinder") }
                    .accessibilityLabel("Use document scanner")
            } else {
                Color.clear.frame(width: 52, height: 52)
            }
        }
    }

    @ViewBuilder
    private var videoControls: some View {
        if liveActive {
            HStack(spacing: 22) {
                Button { torchOn.toggle() } label: { circleIcon(torchOn ? "flashlight.on.fill" : "flashlight.off.fill") }
                    .accessibilityLabel(torchOn ? "Turn torch off" : "Turn torch on")
                Button { livePaused.toggle() } label: {
                    Label(livePaused ? "Resume" : "Pause", systemImage: livePaused ? "play.fill" : "pause.fill")
                        .font(.headline).padding(.horizontal, 20).padding(.vertical, 14)
                }
                .glassButtonStyle()
                Button {
                    liveActive = false
                    torchOn = false
                    if !cards.isEmpty { showBatch = true }
                } label: {
                    Text("Done").font(.headline).padding(.horizontal, 20).padding(.vertical, 14)
                }
                .prominentButtonStyle()
            }
        } else {
            HStack(spacing: 14) {
                if cameraAvailable {
                    Button { livePaused = false; liveStatus = .starting; liveActive = true } label: {
                        Label("Scan Live", systemImage: "video.fill").font(.headline).padding(.horizontal, 18).padding(.vertical, 14)
                    }
                    .prominentButtonStyle()
                }
                Menu {
                    PhotosPicker(selection: $videoItem, matching: .videos) { Label("From Photos", systemImage: "photo.on.rectangle") }
                    Button { showFileImporter = true } label: { Label("From Files", systemImage: "folder") }
                } label: {
                    Label("Choose Video", systemImage: "film").font(.headline).padding(.horizontal, 18).padding(.vertical, 14)
                }
                .modifier(VideoButtonStyle(prominent: !cameraAvailable))
                .disabled(progressText != nil)
            }
        }
    }

    private func circleIcon(_ name: String) -> some View {
        Image(systemName: name)
            .font(.title3)
            .frame(width: 52, height: 52)
            .glassCircle()
    }

    private var tray: some View {
        Button { liveActive = false; showBatch = true } label: {
            HStack(spacing: 10) {
                HStack(spacing: -18) {
                    ForEach(cards.suffix(4)) { card in
                        Image(uiImage: card.front).resizable().scaledToFill()
                            .frame(width: 48, height: 30)
                            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).stroke(.white.opacity(0.8), lineWidth: 1))
                            .shadow(radius: 2)
                            .transition(.asymmetric(insertion: .move(edge: .top).combined(with: .scale(scale: 2.2)).combined(with: .opacity), removal: .opacity))
                    }
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text("\(cards.count) \(cards.count == 1 ? "card" : "cards")").font(.subheadline.weight(.semibold)).contentTransition(.numericText())
                    Text(cards.last.map { $0.snapshot.displayName == "No Name" ? "Unnamed" : $0.snapshot.displayName } ?? "")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.up").font(.caption.weight(.bold)).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
            .glassCapsule()
            .padding(.horizontal)
        }
        .buttonStyle(.plain)
        .animation(.spring(duration: 0.45, bounce: 0.3), value: cards.count)
        .accessibilityLabel("\(cards.count) scanned cards. Review.")
    }

    // MARK: Processing

    private var shutterEnabled: Bool { camera.state == .running && !capturing && progressText == nil }

    /// Shutter: always gives feedback, never fails silently, always clears its progress state.
    private func shoot() {
        guard shutterEnabled else { return }
        capturing = true
        shutterTaps += 1
        withAnimation(.linear(duration: 0.05)) { flash = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { withAnimation(.easeOut(duration: 0.3)) { flash = false } }
        work = Task {
            defer {
                capturing = false
                progressText = nil
                progressValue = nil
            }
            do {
                let image = try await camera.capture()
                try Task.checkCancellation()
                capturing = false
                progressText = "Reading card…"
                progressValue = nil
                await handle(image, openReview: true)
            } catch is CancellationError {
            } catch {
                AppRouter.shared.show(toast: "Couldn't take the photo. \(error.localizedDescription).")
            }
        }
    }

    private func processImages(_ images: [UIImage], openReview: Bool) {
        work = Task {
            defer {
                progressText = nil
                progressValue = nil
            }
            for (i, image) in images.enumerated() {
                if Task.isCancelled { break }
                if images.count > 1 { progressText = "Reading \(i + 1) of \(images.count)…"; progressValue = Double(i) / Double(images.count) }
                else { progressText = "Reading card…"; progressValue = nil }
                await handle(image, openReview: openReview && images.count == 1)
            }
        }
    }

    private func processPhotoItems(_ items: [PhotosPickerItem]) {
        photoItems = []
        work = Task {
            var found = 0
            for (i, item) in items.enumerated() {
                if Task.isCancelled { break }
                progressText = "Reading \(i + 1) of \(items.count) \(items.count == 1 ? "photo" : "photos")…"
                progressValue = Double(i) / Double(items.count)
                guard let data = try? await item.loadTransferable(type: Data.self), let image = UIImage(data: data) else { continue }
                if case .back = target {
                    await handle(image, openReview: true)
                    found += 1
                    continue
                }
                for card in await OrientedCardReader.extract(from: image) where !Task.isCancelled {
                    if add(card, openReview: false) { found += 1 }
                }
            }
            progressText = nil
            progressValue = nil
            if found == 0 { AppRouter.shared.show(toast: "No cards found in those photos") }
            else if items.count == 1 && found == 1, let last = cards.last { review = ReviewTarget(id: last.id) }
            else { showBatch = true }
        }
    }

    private func processVideo(_ url: URL) {
        progressText = "Finding cards in video…"
        progressValue = 0
        work = Task {
            defer { try? FileManager.default.removeItem(at: url) }
            do {
                let found = try await VideoCardExtractor.extract(from: url) { p in
                    Task { @MainActor in progressValue = p }
                }
                var added = 0
                for f in found where add(f, openReview: false) { added += 1 }
                progressText = nil
                progressValue = nil
                if added == 0 { AppRouter.shared.show(toast: found.isEmpty ? "No cards found in that video" : "Those cards are already in the list") }
                else { showBatch = true }
            } catch {
                progressText = nil
                progressValue = nil
            }
        }
    }

    /// Single-image path used by the camera: detect & straighten the card if possible.
    private func handle(_ image: UIImage, openReview: Bool) async {
        if case .back(let id) = target {
            defer { target = .newCard }
            // Straightened and rotated upright when a card is found; otherwise the photo as taken.
            let back = await OrientedCardReader.extract(from: image).first
            let snap: PersonSnapshot
            if let back { snap = await CardOCR.parse(back.lines).0 } else { snap = await CardOCR.read(image).0 }
            if Task.isCancelled { return }
            if let idx = cards.firstIndex(where: { $0.id == id }) {
                cards[idx].back = back?.image ?? image
                AppleContactsSync.fillGaps(&cards[idx].snapshot, from: snap)
                review = ReviewTarget(id: id)
            }
            return
        }
        // Orientation-aware: cards held sideways or upside down are rotated upright before reading.
        let found = await OrientedCardReader.extract(from: image)
        if Task.isCancelled { return }
        var addedAny = false
        for f in found where add(f, openReview: openReview && found.count == 1) { addedAny = true }
        if !addedAny && found.isEmpty { AppRouter.shared.show(toast: "Couldn't read that card. Try more light.") }
    }

    /// Adds a found card unless it's already in this session (keeping the sharper image).
    @discardableResult
    private func add(_ found: FoundCard, openReview: Bool) -> Bool {
        if let idx = cards.firstIndex(where: { $0.signature?.matches(found.signature) == true }) {
            if found.sharpness > cards[idx].sharpness {
                cards[idx].front = found.image
                cards[idx].sharpness = found.sharpness
            }
            return false
        }
        var card = ScannedCard(front: found.image, snapshot: CardTextParser.parse(lines: found.lines),
                               signature: found.signature, sharpness: found.sharpness)
        attachMatch(&card)
        let id = card.id
        withAnimation(.spring(duration: 0.45, bounce: 0.3)) { cards.append(card) }
        lastAddedID = id
        if openReview { review = ReviewTarget(id: id) }
        // Refine with the on-device model in the background (iOS 26).
        if ContactParser.isModelAvailable {
            let lines = found.lines
            Task {
                let (snap, used) = await CardOCR.parse(lines)
                guard used, let idx = cards.firstIndex(where: { $0.id == id }) else { return }
                cards[idx].snapshot.givenName = snap.givenName
                cards[idx].snapshot.familyName = snap.familyName
                cards[idx].snapshot.organization = snap.organization
                cards[idx].snapshot.jobTitle = snap.jobTitle
                if cards[idx].snapshot.city.isEmpty { cards[idx].snapshot.city = snap.city }
                cards[idx].usedModel = true
                attachMatch(&cards[idx])
            }
        }
        return true
    }

    private func attachMatch(_ card: inout ScannedCard) {
        guard let match = matcher?.bestMatch(for: card.snapshot) else { return }
        if card.matchID != match.objectID { card.mergeIntoMatch = true }
        card.matchID = match.objectID
        card.matchName = match.displayName
    }

    // MARK: Saving

    private func saveAll() {
        var created = 0, merged = 0
        for card in cards {
            var snap = card.snapshot
            snap.phones.removeAll { $0.value.trimmingCharacters(in: .whitespaces).isEmpty }
            snap.emails.removeAll { $0.value.trimmingCharacters(in: .whitespaces).isEmpty }
            let person: Person
            if card.mergeIntoMatch, let id = card.matchID, let existing = try? ctx.existingObject(with: id) as? Person, !existing.isDeleted {
                let before = existing.snapshot()
                var combined = before
                AppleContactsSync.fillGaps(&combined, from: snap)
                existing.apply(combined)
                DataStore.recordRevision(for: existing, previous: before, summary: "Added details from a scanned card", source: "scan")
                // A different company/title/city on the card is a suggestion, not an overwrite.
                UpdateEngine.propose(UpdateEngine.diff(existing, snap).filter { !$0.field.isAdditive }, for: existing, source: .card, detail: "Scanned card")
                person = existing
                merged += 1
            } else {
                person = DataStore.createPerson(from: snap, in: ctx, source: "scan")
                if let (loc, name) = place {
                    person.createdLatitude = loc.coordinate.latitude
                    person.createdLongitude = loc.coordinate.longitude
                    person.createdPlace = name
                }
                created += 1
            }
            person.cardFrontData = ImageTools.normalized(card.front)
            if let back = card.back { person.cardBackData = ImageTools.normalized(back) }
            if !card.note.isEmpty { DataStore.addNote(card.note, to: person) }
            ConferenceMode.shared.tag(person)
            if (person.timeZoneID ?? "").isEmpty { person.timeZoneID = TimeZoneResolver.timeZoneID(for: person) }
        }
        ctx.saveIfNeeded()
        var parts: [String] = []
        if created > 0 { parts.append("Added \(created)") }
        if merged > 0 { parts.append("updated \(merged)") }
        AppRouter.shared.show(toast: parts.joined(separator: ", ").capitalizedFirst)
        dismiss()
    }
}

private struct VideoButtonStyle: ViewModifier {
    let prominent: Bool
    func body(content: Content) -> some View {
        if prominent { content.prominentButtonStyle() } else { content.glassButtonStyle() }
    }
}

// MARK: - Batch review

private struct CardBatchReviewView: View {
    @Binding var cards: [ScannedCard]
    var onSave: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var editing: ReviewTarget?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(cards) { card in
                        Button { editing = ReviewTarget(id: card.id) } label: { BatchRow(card: card) }
                            .buttonStyle(.plain)
                    }
                    .onDelete { cards.remove(atOffsets: $0) }
                } footer: {
                    Text("Tap a card to check or fix its details. Swipe to remove.")
                }
            }
            .navigationTitle("\(cards.count) \(cards.count == 1 ? "Card" : "Cards")")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Keep Scanning") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(cards.count > 1 ? "Save All" : "Save") {
                        dismiss()
                        onSave()
                    }
                    .fontWeight(.semibold)
                    .disabled(cards.isEmpty)
                }
            }
            .sheet(item: $editing) { t in
                if let idx = cards.firstIndex(where: { $0.id == t.id }) {
                    CardReviewView(card: $cards[idx], onAddBack: nil) {
                        editing = nil
                        cards.removeAll { $0.id == t.id }
                    }
                }
            }
        }
    }
}

private struct BatchRow: View {
    let card: ScannedCard
    var body: some View {
        HStack(spacing: 12) {
            Image(uiImage: card.front).resizable().scaledToFill()
                .frame(width: 72, height: 46)
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(card.snapshot.displayName == "No Name" ? "Unnamed card" : card.snapshot.displayName)
                    .font(.body.weight(.medium)).lineLimit(1)
                let sub = card.snapshot.subtitle.isEmpty ? (card.snapshot.phones.first?.value ?? card.snapshot.emails.first?.value ?? "") : card.snapshot.subtitle
                if !sub.isEmpty { Text(sub).font(.subheadline).foregroundStyle(.secondary).lineLimit(1) }
                if let name = card.matchName {
                    Label(card.mergeIntoMatch ? "Will update \(name)" : "Saved as new (matches \(name))",
                          systemImage: card.mergeIntoMatch ? "arrow.triangle.merge" : "person.badge.plus")
                        .font(.caption).foregroundStyle(card.mergeIntoMatch ? Color.orange : Color.secondary)
                }
            }
            Spacer(minLength: 0)
            if card.usedModel { Image(systemName: "sparkles").foregroundStyle(.secondary).accessibilityLabel("Refined on device") }
        }
        .contentShape(Rectangle())
    }
}

// MARK: - Single card review

private struct CardReviewView: View {
    @Binding var card: ScannedCard
    var onAddBack: (() -> Void)?
    var onDelete: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var zoomed: ZoomImage?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 12) {
                            cardImage(card.front, label: "Front")
                            if let back = card.back {
                                cardImage(back, label: "Back")
                            } else if let onAddBack {
                                Button(action: onAddBack) {
                                    VStack(spacing: 6) {
                                        Image(systemName: "plus.rectangle.on.rectangle")
                                        Text("Add back side").font(.caption)
                                    }
                                    .frame(width: 150, height: 92)
                                    .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .listRowInsets(EdgeInsets(top: 12, leading: 16, bottom: 12, trailing: 16))
                } footer: {
                    if card.usedModel {
                        Label("Refined with Apple Intelligence on your device", systemImage: "sparkles")
                    } else {
                        Text("Check the details. Text recognition isn't perfect.")
                    }
                }

                if let name = card.matchName {
                    Section {
                        Toggle(isOn: $card.mergeIntoMatch) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Merge with \(name)")
                                Text("Missing details are added to the existing contact and the card is attached.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    } header: {
                        Text("Already in Contax")
                    }
                }

                Section("Name") {
                    TextField("First name", text: $card.snapshot.givenName).textContentType(.givenName)
                    TextField("Last name", text: $card.snapshot.familyName).textContentType(.familyName)
                }
                Section("Work") {
                    TextField("Job title", text: $card.snapshot.jobTitle)
                    TextField("Company", text: $card.snapshot.organization)
                }
                Section("Phone") {
                    ForEach(card.snapshot.phones.indices, id: \.self) { i in
                        LabeledField(label: card.snapshot.phones[i].label) {
                            TextField("Phone", text: $card.snapshot.phones[i].value).keyboardType(.phonePad)
                        }
                    }
                    .onDelete { card.snapshot.phones.remove(atOffsets: $0) }
                    Button { card.snapshot.phones.append(.init(label: "mobile", value: "")) } label: { Label("Add phone", systemImage: "plus") }
                }
                Section("Email") {
                    ForEach(card.snapshot.emails.indices, id: \.self) { i in
                        TextField("Email", text: $card.snapshot.emails[i].value).keyboardType(.emailAddress).textInputAutocapitalization(.never)
                    }
                    .onDelete { card.snapshot.emails.remove(atOffsets: $0) }
                    Button { card.snapshot.emails.append(.init(label: "work", value: "")) } label: { Label("Add email", systemImage: "plus") }
                }
                if !card.snapshot.socials.isEmpty {
                    Section("Web") {
                        ForEach(card.snapshot.socials.indices, id: \.self) { i in
                            TextField("URL", text: $card.snapshot.socials[i].url).keyboardType(.URL).textInputAutocapitalization(.never)
                        }
                        .onDelete { card.snapshot.socials.remove(atOffsets: $0) }
                    }
                }
                if !card.snapshot.addresses.isEmpty {
                    Section("Address") {
                        TextField("Street", text: $card.snapshot.addresses[0].street)
                        TextField("City", text: $card.snapshot.addresses[0].city)
                        TextField("Country", text: $card.snapshot.addresses[0].country)
                    }
                }
                Section("Context") {
                    TextField("Where you met", text: $card.snapshot.metEvent)
                    TextField("Note", text: $card.note, axis: .vertical).lineLimit(2...5)
                }
                Section {
                    Button("Remove this card", role: .destructive, action: onDelete)
                }
            }
            .navigationTitle("Review Card")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .sheet(item: $zoomed) { z in
                Image(uiImage: z.image).resizable().scaledToFit().padding().presentationDetents([.medium, .large])
            }
        }
    }

    private func cardImage(_ img: UIImage, label: String) -> some View {
        Button { zoomed = ZoomImage(image: img) } label: {
            Image(uiImage: img).resizable().scaledToFill()
                .frame(width: 150, height: 92)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(alignment: .bottomLeading) {
                    Text(label).font(.caption2.weight(.semibold)).padding(4)
                        .background(.ultraThinMaterial, in: Capsule()).padding(5)
                }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(label) of card")
    }
}

private struct ZoomImage: Identifiable {
    let id = UUID()
    let image: UIImage
}

private struct LabeledField<Content: View>: View {
    let label: String
    @ViewBuilder var content: Content
    var body: some View {
        HStack {
            Text(label.capitalized).font(.subheadline).foregroundStyle(.secondary).frame(width: 70, alignment: .leading)
            content
        }
    }
}

// MARK: - UIKit wrappers

/// System document camera (edge detection, perspective correction). Each page becomes a card.
struct DocumentCameraView: UIViewControllerRepresentable {
    var onFinish: ([UIImage]) -> Void
    var onCancel: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onFinish: onFinish, onCancel: onCancel) }

    func makeUIViewController(context: Context) -> VNDocumentCameraViewController {
        let vc = VNDocumentCameraViewController()
        vc.delegate = context.coordinator
        return vc
    }

    func updateUIViewController(_ uiViewController: VNDocumentCameraViewController, context: Context) {}

    final class Coordinator: NSObject, VNDocumentCameraViewControllerDelegate {
        let onFinish: ([UIImage]) -> Void
        let onCancel: () -> Void
        init(onFinish: @escaping ([UIImage]) -> Void, onCancel: @escaping () -> Void) { self.onFinish = onFinish; self.onCancel = onCancel }

        func documentCameraViewController(_ controller: VNDocumentCameraViewController, didFinishWith scan: VNDocumentCameraScan) {
            onFinish((0..<scan.pageCount).map { scan.imageOfPage(at: $0) })
        }
        func documentCameraViewControllerDidCancel(_ controller: VNDocumentCameraViewController) { onCancel() }
        func documentCameraViewController(_ controller: VNDocumentCameraViewController, didFailWithError error: Error) { onCancel() }
    }
}
