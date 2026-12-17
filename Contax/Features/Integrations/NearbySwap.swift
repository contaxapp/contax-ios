import CoreData
import MultipeerConnectivity
import SwiftUI

/// Swap contact cards with another Contax user standing next to you — choose your Personal or
/// Professional card, tap their bubble, done. Works offline over peer-to-peer Wi-Fi/Bluetooth.
struct NearbySwapSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.managedObjectContext) private var ctx
    @FetchRequest(sortDescriptors: [NSSortDescriptor(key: "sortOrder", ascending: true)])
    private var profiles: FetchedResults<MeProfile>

    @StateObject private var model = NearbySwapModel()
    @State private var profileID: NSManagedObjectID?
    @State private var savedCount = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var me: Person? { DataStore.me(in: ctx) }
    private var profile: MeProfile? {
        profileID.flatMap { try? ctx.existingObject(with: $0) as? MeProfile } ?? profiles.first
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 22) {
                    radar
                    if me == nil {
                        ContentUnavailableView("Add your own card first", systemImage: "person.crop.circle.badge.plus",
                                               description: Text("Create your Me card in Settings so you have something to swap."))
                    } else {
                        Picker("Card", selection: Binding(get: { profileID ?? profiles.first?.objectID }, set: { profileID = $0 })) {
                            ForEach(profiles) { p in Label(p.name ?? "Card", systemImage: p.symbolName ?? "person").tag(Optional(p.objectID)) }
                        }
                        .pickerStyle(.segmented)
                        .padding(.horizontal)
                    }
                    peers
                    incoming
                }
                .padding(.vertical)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Swap Cards")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .onAppear { model.start(displayName: me?.firstName ?? UIDevice.current.name) }
            .onDisappear { model.stop() }
            .sensoryFeedback(.success, trigger: savedCount)
            .sensoryFeedback(.impact(weight: .light), trigger: model.peers.count)
            .sensoryFeedback(.selection, trigger: model.received.count)
        }
    }

    private var radar: some View {
        ZStack {
            ForEach(0..<3) { i in
                Circle()
                    .stroke(Color.accentColor.opacity(0.25 - Double(i) * 0.07), lineWidth: 1.5)
                    .frame(width: 90 + CGFloat(i) * 60, height: 90 + CGFloat(i) * 60)
                    .scaleEffect(model.isSearching && !reduceMotion ? 1.08 : 0.94)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 1.6).repeatForever().delay(Double(i) * 0.3), value: model.isSearching)
            }
            if let me {
                AvatarView(person: me, size: 72)
                    .shadow(color: .black.opacity(0.12), radius: 10, y: 4)
            }
        }
        .frame(height: 230)
        .accessibilityLabel(model.peers.isEmpty ? "Looking for people nearby" : "\(model.peers.count) people nearby")
    }

    private var peers: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionTitle(title: model.peers.isEmpty ? "Looking for Contax nearby…" : "Nearby", symbol: "wave.3.right")
            if model.peers.isEmpty {
                Text("Ask them to open Contax › Swap Cards. Keep your phones close — this works without the internet.")
                    .font(.subheadline).foregroundStyle(.secondary)
            } else {
                FlowLayout(spacing: 10) {
                    ForEach(model.peers, id: \.self) { peer in
                        Button {
                            send(to: peer)
                        } label: {
                            HStack(spacing: 8) {
                                AvatarView(initials: String(peer.displayName.prefix(2)).uppercased(), seed: peer.displayName, size: 30)
                                Text(peer.displayName).font(.subheadline.weight(.semibold))
                                Image(systemName: model.sent.contains(peer) ? "checkmark.circle.fill" : "arrow.up.circle.fill")
                                    .foregroundStyle(model.sent.contains(peer) ? .green : .accentColor)
                                    .contentTransition(.symbolEffect(.replace))
                            }
                            .padding(.leading, 6).padding(.trailing, 12).padding(.vertical, 6)
                            .glassCapsule()
                        }
                        .buttonStyle(.plain)
                        .disabled(me == nil || !model.connected.contains(peer))
                        .opacity(model.connected.contains(peer) ? 1 : 0.5)
                        .accessibilityLabel("Send your card to \(peer.displayName)")
                    }
                }
            }
        }
        .padding(.horizontal)
    }

    @ViewBuilder
    private var incoming: some View {
        if !model.received.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                SectionTitle(title: "Cards you received", symbol: "tray.and.arrow.down.fill")
                ForEach(model.received) { card in
                    HStack(spacing: 12) {
                        AvatarView(snapshot: card.snapshot, imageData: card.photo, size: 46)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(card.snapshot.displayName).font(.headline)
                            Text(card.snapshot.subtitle.isEmpty ? "From \(card.from)" : card.snapshot.subtitle)
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if card.saved {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).font(.title3)
                        } else {
                            Button("Save") { save(card) }.prominentButtonStyle().controlSize(.small)
                        }
                    }
                    .card(padding: 12)
                }
            }
            .padding(.horizontal)
        }
    }

    private func send(to peer: MCPeerID) {
        guard let me else { return }
        let snap = SharingService.meCardSnapshot(of: me, fields: profile?.fields)
        let photo = (profile?.fields.contains(.photo) ?? true) ? me.thumbnailData : nil
        model.send(NearbyCard(snapshot: snap, photo: photo), to: peer)
    }

    private func save(_ card: NearbySwapModel.Received) {
        let matcher = ContactMatcher(people: DataStore.allPeople(in: ctx))
        let person: Person
        if let existing = matcher.bestMatch(for: card.snapshot) {
            let before = existing.snapshot()
            var merged = before
            AppleContactsSync.fillGaps(&merged, from: card.snapshot)
            existing.apply(merged)
            DataStore.recordRevision(for: existing, previous: before, summary: "Updated from a nearby card swap")
            person = existing
        } else {
            var s = card.snapshot
            s.id = UUID()
            person = DataStore.createPerson(from: s, in: ctx)
            if let photo = card.photo { person.photoData = photo; person.thumbnailData = photo }
            person.metDate = .now
            ConferenceMode.shared.tag(person)
        }
        DataStore.logInteraction(.meeting, with: person, summary: "Swapped cards in person")
        ctx.saveIfNeeded()
        model.markSaved(card.id)
        savedCount += 1
        let p = person
        Task {
            if let (loc, place) = await LocationService.shared.currentPlace() {
                if (p.metAt ?? "").isEmpty { p.metAt = place }
                p.createdLatitude = loc.coordinate.latitude
                p.createdLongitude = loc.coordinate.longitude
                p.createdPlace = place
                ctx.saveIfNeeded()
            }
        }
    }
}

struct NearbyCard: Codable {
    var snapshot: PersonSnapshot
    var photo: Data?
}

@MainActor
final class NearbySwapModel: NSObject, ObservableObject {
    static let serviceType = "contax-card"

    struct Received: Identifiable {
        let id = UUID()
        let from: String
        let snapshot: PersonSnapshot
        let photo: Data?
        var saved = false
    }

    @Published var peers: [MCPeerID] = []
    @Published var connected: Set<MCPeerID> = []
    @Published var sent: Set<MCPeerID> = []
    @Published var received: [Received] = []
    @Published var isSearching = false

    private var peerID: MCPeerID?
    private var session: MCSession?
    private var advertiser: MCNearbyServiceAdvertiser?
    private var browser: MCNearbyServiceBrowser?

    func start(displayName: String) {
        guard session == nil else { return }
        let id = MCPeerID(displayName: String(displayName.prefix(40)))
        let s = MCSession(peer: id, securityIdentity: nil, encryptionPreference: .required)
        s.delegate = self
        let adv = MCNearbyServiceAdvertiser(peer: id, discoveryInfo: nil, serviceType: Self.serviceType)
        adv.delegate = self
        let br = MCNearbyServiceBrowser(peer: id, serviceType: Self.serviceType)
        br.delegate = self
        peerID = id; session = s; advertiser = adv; browser = br
        adv.startAdvertisingPeer()
        br.startBrowsingForPeers()
        isSearching = true
    }

    func stop() {
        advertiser?.stopAdvertisingPeer()
        browser?.stopBrowsingForPeers()
        session?.disconnect()
        session = nil; advertiser = nil; browser = nil
        isSearching = false
    }

    func send(_ card: NearbyCard, to peer: MCPeerID) {
        guard let session, let data = try? JSONEncoder().encode(card) else { return }
        do {
            try session.send(data, toPeers: [peer], with: .reliable)
            sent.insert(peer)
        } catch {
            log.debug("Nearby send failed: \(error.localizedDescription)")
        }
    }

    func markSaved(_ id: UUID) {
        if let i = received.firstIndex(where: { $0.id == id }) { received[i].saved = true }
    }
}

extension NearbySwapModel: MCSessionDelegate, MCNearbyServiceAdvertiserDelegate, MCNearbyServiceBrowserDelegate {
    nonisolated func session(_ session: MCSession, peer peerID: MCPeerID, didChange state: MCSessionState) {
        Task { @MainActor in
            switch state {
            case .connected: self.connected.insert(peerID)
            case .notConnected: self.connected.remove(peerID)
            default: break
            }
        }
    }

    nonisolated func session(_ session: MCSession, didReceive data: Data, fromPeer peerID: MCPeerID) {
        guard let card = try? JSONDecoder().decode(NearbyCard.self, from: data) else { return }
        Task { @MainActor in
            self.received.insert(Received(from: peerID.displayName, snapshot: card.snapshot, photo: card.photo), at: 0)
        }
    }

    nonisolated func session(_ session: MCSession, didReceive stream: InputStream, withName streamName: String, fromPeer peerID: MCPeerID) {}
    nonisolated func session(_ session: MCSession, didStartReceivingResourceWithName resourceName: String, fromPeer peerID: MCPeerID, with progress: Progress) {}
    nonisolated func session(_ session: MCSession, didFinishReceivingResourceWithName resourceName: String, fromPeer peerID: MCPeerID, at localURL: URL?, withError error: Error?) {}

    nonisolated func advertiser(_ advertiser: MCNearbyServiceAdvertiser, didReceiveInvitationFromPeer peerID: MCPeerID, withContext context: Data?, invitationHandler: @escaping (Bool, MCSession?) -> Void) {
        // The sheet is open, so the user is intentionally swapping; accept.
        Task { @MainActor in invitationHandler(true, self.session) }
    }

    nonisolated func browser(_ browser: MCNearbyServiceBrowser, foundPeer peerID: MCPeerID, withDiscoveryInfo info: [String: String]?) {
        Task { @MainActor in
            guard let session = self.session, !self.peers.contains(peerID) else { return }
            self.peers.append(peerID)
            // Only one side invites, to avoid duplicate sessions.
            if let mine = self.peerID, mine.displayName < peerID.displayName || mine.hash < peerID.hash {
                browser.invitePeer(peerID, to: session, withContext: nil, timeout: 20)
            }
        }
    }

    nonisolated func browser(_ browser: MCNearbyServiceBrowser, lostPeer peerID: MCPeerID) {
        Task { @MainActor in
            self.peers.removeAll { $0 == peerID }
            self.connected.remove(peerID)
        }
    }
}
