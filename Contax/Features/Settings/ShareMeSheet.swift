import CoreData
import CoreImage.CIFilterBuiltins
import SwiftUI

/// Share your own card — a QR code / link that opens in the Contax App Clip (no install needed),
/// a vCard, or a live card via iCloud that keeps recipients up to date.
struct ShareMeSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.managedObjectContext) private var ctx
    @Environment(AppRouter.self) private var router

    @FetchRequest(sortDescriptors: [NSSortDescriptor(key: "createdAt", ascending: true)], predicate: NSPredicate(format: "isMe == YES"))
    private var mes: FetchedResults<Person>
    @FetchRequest(sortDescriptors: [NSSortDescriptor(key: "sortOrder", ascending: true)])
    private var profiles: FetchedResults<MeProfile>

    @State private var selectedID: NSManagedObjectID?

    private var profile: MeProfile? {
        profiles.first { $0.objectID == selectedID } ?? profiles.first
    }

    var body: some View {
        NavigationStack {
            Group {
                if let me = mes.first {
                    content(me)
                } else {
                    ContentUnavailableView {
                        Label("Set up your card", systemImage: "person.crop.rectangle")
                    } description: {
                        Text("Add your own details once, then share them in a tap.")
                    } actions: {
                        Button("Create my card") {
                            let p = Person(context: ctx)
                            p.isMe = true
                            let parts = Preferences.shared.userName.split(separator: " ").map(String.init)
                            p.givenName = parts.first ?? ""
                            p.familyName = parts.dropFirst().joined(separator: " ")
                            ctx.saveIfNeeded()
                            router.sheet = .editPerson(p.objectID)
                        }
                        .prominentButtonStyle()
                    }
                }
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("My card")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                if let me = mes.first {
                    ToolbarItem(placement: .primaryAction) {
                        Button("Edit") { router.sheet = .editPerson(me.objectID) }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func content(_ me: Person) -> some View {
        let fields = profile?.fields ?? Set(ProfileField.allCases)
        let snapshot = Self.filtered(me.snapshot(includeNotes: false), fields: fields)
        let link = ContactLinkCodec.url(for: snapshot)
        ScrollView {
            VStack(spacing: 20) {
                if profiles.count > 1 {
                    Picker("Profile", selection: Binding(get: { profile?.objectID }, set: { selectedID = $0 })) {
                        ForEach(profiles) { p in
                            Label(p.name ?? "Profile", systemImage: p.symbolName ?? "person").tag(Optional(p.objectID))
                        }
                    }
                    .pickerStyle(.segmented)
                }

                VStack(spacing: 14) {
                    AvatarView(snapshot: snapshot, imageData: fields.contains(.photo) ? (me.thumbnailData ?? me.photoData) : nil, size: 72)
                    VStack(spacing: 4) {
                        Text(snapshot.displayName).font(.title2.weight(.semibold))
                        if !snapshot.subtitle.isEmpty { Text(snapshot.subtitle).font(.subheadline).foregroundStyle(.secondary) }
                    }
                    if let link, let qr = Self.qrImage(for: link.absoluteString) {
                        Image(uiImage: qr)
                            .interpolation(.none)
                            .resizable()
                            .scaledToFit()
                            .frame(maxWidth: 230)
                            .padding(14)
                            .background(.white, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                            .accessibilityLabel("QR code for your contact card")
                    }
                    Text("Point a camera at the code — it opens your card instantly, no app needed.")
                        .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    FlowLayout(spacing: 6) {
                        ForEach(Self.summary(snapshot), id: \.self) { Chip(title: $0, tint: .secondary) }
                    }
                }
                .card(padding: 20)

                GlassGroup(spacing: 10) {
                    VStack(spacing: 10) {
                        if let link {
                            ShareLink(item: link, subject: Text(snapshot.displayName), message: Text("Here's my contact card")) {
                                Label("Share link", systemImage: "link").frame(maxWidth: .infinity)
                            }
                            .prominentButtonStyle()
                            .controlSize(.large)
                        }
                        if let file = Self.vCardFile(snapshot, photo: fields.contains(.photo) ? me.photoData : nil) {
                            ShareLink(item: file) {
                                Label("Share vCard", systemImage: "person.crop.square.filled.and.at.rectangle").frame(maxWidth: .infinity)
                            }
                            .glassButtonStyle()
                            .controlSize(.large)
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 12) {
                    Label("NameDrop & NFC", systemImage: "iphone.radiowaves.left.and.right").font(.headline)
                    MyCardNameDropSection()
                    Button { dismiss(); router.sheet = .nfcWrite } label: {
                        Label("Make an NFC card", systemImage: "wave.3.right").frame(maxWidth: .infinity)
                    }
                    .glassButtonStyle()
                }
                .card()

                VStack(alignment: .leading, spacing: 8) {
                    Label("Live card", systemImage: "antenna.radiowaves.left.and.right").font(.headline)
                    Text("Share a live card through iCloud. People who save it get your updates automatically — no more stale contacts.")
                        .font(.subheadline).foregroundStyle(.secondary)
                    LiveCardShareButton(profile: profile)
                }
                .card()
            }
            .padding(16)
        }
    }

    // MARK: Helpers

    static func filtered(_ s: PersonSnapshot, fields: Set<ProfileField>) -> PersonSnapshot {
        var out = PersonSnapshot(id: s.id)
        if fields.contains(.name) { out.givenName = s.givenName; out.middleName = s.middleName; out.familyName = s.familyName }
        if fields.contains(.nickname) { out.nickname = s.nickname }
        if fields.contains(.work) { out.jobTitle = s.jobTitle; out.organization = s.organization; out.department = s.department }
        out.phones = s.phones.filter { p in
            let work = p.label.lowercased().contains("work")
            return work ? fields.contains(.workPhone) : fields.contains(.personalPhone)
        }
        out.emails = s.emails.filter { e in
            let work = e.label.lowercased().contains("work")
            return work ? fields.contains(.workEmail) : fields.contains(.personalEmail)
        }
        if fields.contains(.address) { out.addresses = s.addresses; out.city = s.city; out.country = s.country }
        if fields.contains(.birthday) { out.birthday = s.birthday }
        out.socials = s.socials.filter { $0.service == "website" ? fields.contains(.website) : fields.contains(.socials) }
        return out
    }

    static func summary(_ s: PersonSnapshot) -> [String] {
        var items: [String] = []
        if !s.phones.isEmpty { items.append("\(s.phones.count) phone\(s.phones.count == 1 ? "" : "s")") }
        if !s.emails.isEmpty { items.append("\(s.emails.count) email\(s.emails.count == 1 ? "" : "s")") }
        if !s.organization.isEmpty { items.append(s.organization) }
        if !s.addresses.isEmpty { items.append("Address") }
        if s.birthday != nil { items.append("Birthday") }
        if !s.socials.isEmpty { items.append("\(s.socials.count) link\(s.socials.count == 1 ? "" : "s")") }
        return items
    }

    static func qrImage(for string: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 10, y: 10)),
              let cg = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return UIImage(cgImage: cg)
    }

    static func vCardFile(_ s: PersonSnapshot, photo: Data?) -> URL? {
        let jpeg = photo.flatMap { UIImage(data: $0) }.flatMap { ImageTools.normalized($0, maxSide: 400, quality: 0.7) }
        let text = VCardCodec.encode(s, photoJPEG: jpeg)
        let safe = s.displayName.replacingOccurrences(of: "/", with: "-")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(safe).vcf")
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            return url
        } catch {
            return nil
        }
    }
}
