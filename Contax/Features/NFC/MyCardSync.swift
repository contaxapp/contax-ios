import Contacts
import CoreData
import Foundation
import SwiftUI
import UIKit

/// Keeps a copy of your Contax "Me" card (filtered by a Personal/Professional profile) in Apple
/// Contacts, so NameDrop, AirDrop and "Share My Contact" send what Contax knows about you.
/// The card is linked by its CNContact identifier (per device) and is never re-imported as a person.
///
/// Once your real Apple card is linked to your Contax card (MeCardLink), that card *is* what NameDrop
/// shares and AppleContactsSync keeps it two-way in sync: MyCardSync stops creating or writing its own
/// card, and leaves any card it created earlier untouched.
@MainActor
enum MyCardSync {
    static let enabledKey = "myCardSyncEnabled"
    static let profileKey = "myCardProfileID"
    static let cnKey = "myCardCNIdentifier"      // also read by AppleContactsSync to skip importing it
    static let hashKey = "myCardHash"
    static let guidedKey = "myCardGuideShown"

    /// Your real Apple card is linked to your Contax card: it's already your NameDrop card.
    static var usesLinkedAppleCard: Bool { MeCardStore.shared.isLinked }

    static var isEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: enabledKey) }
        set { UserDefaults.standard.set(newValue, forKey: enabledKey) }
    }

    static var cnIdentifier: String? {
        get { UserDefaults.standard.string(forKey: cnKey) }
        set { UserDefaults.standard.set(newValue, forKey: cnKey) }
    }

    static var profileID: UUID? {
        get { UserDefaults.standard.string(forKey: profileKey).flatMap(UUID.init(uuidString:)) }
        set { UserDefaults.standard.set(newValue?.uuidString, forKey: profileKey) }
    }

    enum SyncError: LocalizedError {
        case noAccess, noMeCard
        var errorDescription: String? {
            switch self {
            case .noAccess: "Contax needs access to Contacts to keep your card there."
            case .noMeCard: "Fill in your own card first."
            }
        }
    }

    /// Your card as it should appear in Apple Contacts.
    static func snapshot(me: Person, profile: MeProfile?) -> PersonSnapshot {
        let fields = profile?.fields ?? Set(ProfileField.allCases)
        return filtered(me.snapshot(includeNotes: false), fields: fields)
    }

    /// Same field filtering as Share My Card.
    static func filtered(_ s: PersonSnapshot, fields: Set<ProfileField>) -> PersonSnapshot {
        ShareMeSheet.filtered(s, fields: fields)
    }

    static func profile(in ctx: NSManagedObjectContext) -> MeProfile? {
        let profiles = (try? ctx.fetch(NSFetchRequest<MeProfile>(entityName: "MeProfile"))) ?? []
        if let id = profileID, let p = profiles.first(where: { $0.id == id }) { return p }
        return profiles.sorted { $0.sortOrder < $1.sortOrder }.first
    }

    /// Turns the feature on and writes the card now.
    static func enable(profile: MeProfile?, in ctx: NSManagedObjectContext) async throws {
        if !AppleContactsSync.hasAccess {
            guard await AppleContactsSync.shared.requestAccess() else { throw SyncError.noAccess }
        }
        guard DataStore.me(in: ctx) != nil else { throw SyncError.noMeCard }
        profileID = profile?.id
        isEnabled = true
        UserDefaults.standard.removeObject(forKey: hashKey)
        if usesLinkedAppleCard { return }
        try write(in: ctx)
    }

    /// Turns the feature off; optionally removes the card from Apple Contacts.
    static func disable(removeCard: Bool) {
        isEnabled = false
        // Never delete your real Apple card.
        if removeCard, !usesLinkedAppleCard, let id = cnIdentifier,
           let cn = try? CNContactStore().unifiedContact(withIdentifier: id, keysToFetch: [CNContactIdentifierKey as CNKeyDescriptor]) {
            let req = CNSaveRequest()
            req.delete(cn.mutableCopy() as! CNMutableContact)
            try? CNContactStore().execute(req)
            cnIdentifier = nil
        }
        UserDefaults.standard.removeObject(forKey: hashKey)
    }

    /// Called from the derived refresh: rewrites the card only when it changed.
    static func refreshIfEnabled(in ctx: NSManagedObjectContext) {
        guard isEnabled, AppleContactsSync.hasAccess, !ContaxSafety.blockExternalWrites else { return }
        try? write(in: ctx)
    }

    static func write(in ctx: NSManagedObjectContext) throws {
        // Your linked Apple card is kept in sync (both ways) by AppleContactsSync.
        guard !usesLinkedAppleCard else { return }
        guard let me = DataStore.me(in: ctx) else { throw SyncError.noMeCard }
        let snap = snapshot(me: me, profile: profile(in: ctx))
        let includePhoto = profile(in: ctx)?.fields.contains(.photo) ?? true
        let photo = includePhoto ? me.photoData : nil
        let hash = snap.syncHash(photo: photo, includeNotes: false)
        let store = CNContactStore()
        let keys = CNKeys.keys(includeNotes: false)
        var existing: CNContact?
        if let id = cnIdentifier { existing = try? store.unifiedContact(withIdentifier: id, keysToFetch: keys) }
        if existing != nil, UserDefaults.standard.string(forKey: hashKey) == hash { return }

        let m = (existing?.mutableCopy() as? CNMutableContact) ?? CNMutableContact()
        snap.write(to: m, includeNotes: false, noteText: nil)
        m.imageData = photo
        let req = CNSaveRequest()
        if existing != nil { req.update(m) } else { req.add(m, toContainerWithIdentifier: nil) }
        try store.execute(req)
        if !m.identifier.isEmpty { cnIdentifier = m.identifier }
        UserDefaults.standard.set(hash, forKey: hashKey)
    }
}

// MARK: - UI

/// "Use Contax as my iPhone card" — toggle + profile picker + one-time guide. Embeds in Settings and Share My Card.
struct MyCardNameDropSection: View {
    @Environment(\.managedObjectContext) private var ctx
    @FetchRequest(sortDescriptors: [NSSortDescriptor(key: "sortOrder", ascending: true)]) private var profiles: FetchedResults<MeProfile>
    @State private var enabled = MyCardSync.isEnabled
    @State private var askHowWeMet = JustMet.isEnabled
    @State private var selected: UUID? = MyCardSync.profileID
    @State private var error: String?
    @State private var showGuide = false
    @State private var working = false

    @AppStorage(MeCardStore.linkedKey) private var linkedToAppleCard = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if linkedToAppleCard {
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Linked to your iPhone card")
                        Text("Your card in Contacts is your Contax card. Edits in either place sync, and NameDrop and AirDrop share it.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                } icon: {
                    Image(systemName: "iphone.radiowaves.left.and.right").foregroundStyle(.tint)
                }
            } else {
                nameDropToggle
            }
            Toggle(isOn: Binding(get: { askHowWeMet }, set: { askHowWeMet = $0; JustMet.isEnabled = $0 })) {
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Ask how we met")
                        Text("A nudge when someone new lands in your contacts").font(.caption).foregroundStyle(.secondary)
                    }
                } icon: {
                    Image(systemName: "sparkles").foregroundStyle(.tint)
                }
            }
            if let error { Text(error).font(.footnote).foregroundStyle(.red) }
        }
        .sheet(isPresented: $showGuide) { MyCardGuideSheet() }
    }

    @ViewBuilder
    private var nameDropToggle: some View {
            Toggle(isOn: Binding(get: { enabled }, set: setEnabled)) {
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Use as my iPhone card")
                        Text("NameDrop and AirDrop share your Contax card").font(.caption).foregroundStyle(.secondary)
                    }
                } icon: {
                    Image(systemName: "iphone.radiowaves.left.and.right").foregroundStyle(.tint)
                }
            }
            .disabled(working)
            if enabled, !profiles.isEmpty {
                Picker("Share", selection: Binding(get: { selected ?? profiles.first?.id }, set: { new in
                    selected = new
                    MyCardSync.profileID = new
                    UserDefaults.standard.removeObject(forKey: MyCardSync.hashKey)
                    try? MyCardSync.write(in: ctx)
                })) {
                    ForEach(profiles) { p in Text(p.name ?? "Profile").tag(p.id as UUID?) }
                }
                .pickerStyle(.segmented)
                Button("How to set it as My Card") { showGuide = true }.font(.subheadline)
            }
    }

    private func setEnabled(_ on: Bool) {
        error = nil
        if on {
            working = true
            Task {
                do {
                    let profile = profiles.first { $0.id == (selected ?? profiles.first?.id) }
                    try await MyCardSync.enable(profile: profile, in: ctx)
                    enabled = true
                    if !UserDefaults.standard.bool(forKey: MyCardSync.guidedKey) {
                        UserDefaults.standard.set(true, forKey: MyCardSync.guidedKey)
                        showGuide = true
                    }
                } catch {
                    self.error = error.localizedDescription
                    enabled = false
                }
                working = false
            }
        } else {
            MyCardSync.disable(removeCard: false)
            enabled = false
        }
    }
}

/// One-time explanation of the last step iOS doesn't let apps do themselves.
struct MyCardGuideSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Image(systemName: "iphone.radiowaves.left.and.right")
                        .font(.system(size: 44, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 88, height: 88)
                        .background(Color.accentColor.gradient, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                        .frame(maxWidth: .infinity)
                    Text("Your card is in Contacts").font(.title2.weight(.bold)).frame(maxWidth: .infinity)
                    Text("Contax keeps your card up to date in the Contacts app. One last step only you can do: tell iOS it's you.")
                        .foregroundStyle(.secondary)
                    step(1, "Open the Settings app")
                    step(2, "Go to Apps › Contacts › My Info")
                    step(3, "Choose your card (it has your Contax details)")
                    Text("Now when you hold your iPhone near someone's, NameDrop shares this card. You can still choose which phone numbers and emails to send each time.")
                        .font(.subheadline).foregroundStyle(.secondary)
                    Text("When someone NameDrops their card to you, Contax notices and asks how you met.")
                        .font(.subheadline).foregroundStyle(.secondary)
                    Button {
                        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                    } label: {
                        Text("Open Settings").font(.headline).frame(maxWidth: .infinity).padding(.vertical, 4)
                    }
                    .prominentButtonStyle()
                    .controlSize(.large)
                }
                .padding(24)
            }
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .presentationDetents([.large])
    }

    private func step(_ n: Int, _ text: String) -> some View {
        HStack(spacing: 12) {
            Text("\(n)").font(.headline).foregroundStyle(.white)
                .frame(width: 30, height: 30).background(Color.accentColor, in: Circle())
            Text(text).font(.body)
        }
    }
}
