import Contacts
import ContactsUI
import StoreKit
import SwiftUI

@main
struct ContaxClipApp: App {
    @State private var model = ClipModel()

    var body: some Scene {
        WindowGroup {
            ClipRootView(model: model)
                .onContinueUserActivity(NSUserActivityTypeBrowsingWeb) { activity in
                    if let url = activity.webpageURL { model.open(url) }
                }
                .onOpenURL { model.open($0) }
        }
    }
}

@Observable
final class ClipModel {
    var snapshot: PersonSnapshot?
    var updateRequest: UpdateLinkCodec.Request?
    var invalidLink = false

    func open(_ url: URL) {
        if case .request(let r)? = UpdateLinkCodec.decode(url) {
            updateRequest = r
            snapshot = nil
            invalidLink = false
        } else if UpdateLinkCodec.isUpdateLink(url) {
            // A reply link is meant for the full app.
            invalidLink = true
        } else if let s = ContactLinkCodec.snapshot(from: url) {
            updateRequest = nil
            snapshot = s
            invalidLink = false
        } else {
            invalidLink = true
        }
    }

    func open(text: String) {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)) else { invalidLink = true; return }
        open(url)
    }
}

struct ClipRootView: View {
    @Bindable var model: ClipModel
    @State private var showOverlay = false

    var body: some View {
        if let request = model.updateRequest {
            NavigationStack {
                UpdateResponseForm(request: request)
                    .navigationTitle("Update your details")
                    .navigationBarTitleDisplayMode(.inline)
            }
            .tint(Color("AccentColor"))
        } else {
            cardBody
        }
    }

    private var cardBody: some View {
        NavigationStack {
            ScrollView {
                if let s = model.snapshot {
                    ClipCardView(snapshot: s)
                        .padding()
                } else {
                    ClipEmptyView(model: model)
                        .padding()
                }
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle(model.snapshot == nil ? "Contax" : "")
            .navigationBarTitleDisplayMode(.inline)
        }
        .tint(Color("AccentColor"))
        .appStoreOverlay(isPresented: $showOverlay) {
            SKOverlay.AppClipConfiguration(position: .bottom)
        }
        .task {
            try? await Task.sleep(for: .seconds(1.5))
            showOverlay = true
        }
    }
}

// MARK: - Card

struct ClipCardView: View {
    let snapshot: PersonSnapshot
    @State private var showSave = false
    @State private var saved = false

    var body: some View {
        VStack(spacing: 18) {
            VStack(spacing: 10) {
                ClipAvatar(snapshot: snapshot, size: 96)
                Text(snapshot.displayName).font(.title.weight(.bold)).multilineTextAlignment(.center)
                if !snapshot.subtitle.isEmpty {
                    Text(snapshot.subtitle).font(.headline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                if !snapshot.nickname.isEmpty, snapshot.nickname != snapshot.displayName {
                    Text("“\(snapshot.nickname)”").font(.subheadline).foregroundStyle(.secondary)
                }
            }
            .padding(.top, 12)

            actionRow

            VStack(spacing: 0) {
                ForEach(Array(snapshot.phones.enumerated()), id: \.offset) { _, p in
                    ClipFieldRow(label: p.label, value: p.value, symbol: "phone.fill", url: URL(string: "tel://\(p.value.filter { $0.isNumber || $0 == "+" })"))
                }
                ForEach(Array(snapshot.emails.enumerated()), id: \.offset) { _, e in
                    ClipFieldRow(label: e.label, value: e.value, symbol: "envelope.fill", url: URL(string: "mailto:\(e.value)"))
                }
                ForEach(Array(snapshot.addresses.enumerated()), id: \.offset) { _, a in
                    ClipFieldRow(label: a.label, value: a.singleLine, symbol: "mappin.circle.fill", url: nil)
                }
                ForEach(Array(snapshot.socials.enumerated()), id: \.offset) { _, s in
                    ClipFieldRow(label: s.service, value: s.username.isEmpty ? s.url : "@\(s.username)", symbol: s.service == "website" ? "safari.fill" : "at",
                                 url: URL(string: s.url.hasPrefix("http") ? s.url : "https://\(s.url)"))
                }
                if let b = snapshot.birthday {
                    ClipFieldRow(label: "birthday", value: birthdayText(b), symbol: "gift.fill", url: nil)
                }
                if !snapshot.city.isEmpty || !snapshot.country.isEmpty {
                    ClipFieldRow(label: "location", value: [snapshot.city, snapshot.country].filter { !$0.isEmpty }.joined(separator: ", "), symbol: "location.fill", url: nil)
                }
            }
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22, style: .continuous))

            Button {
                showSave = true
            } label: {
                Label(saved ? "Saved to Contacts" : "Save to Contacts", systemImage: saved ? "checkmark.circle.fill" : "person.crop.circle.badge.plus")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
            }
            .modifier(ClipProminentButton())
            .controlSize(.large)
            .disabled(saved)

            Text("Shared with Contax — the relationship manager that keeps your people in your iCloud, not on a server.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal)
        }
        .sheet(isPresented: $showSave) {
            UnknownContactView(snapshot: snapshot) { didSave in
                showSave = false
                if didSave { saved = true }
            }
            .ignoresSafeArea()
        }
    }

    @ViewBuilder
    private var actionRow: some View {
        HStack(spacing: 12) {
            if let phone = snapshot.phones.first?.value {
                ClipActionButton(title: "Call", symbol: "phone.fill", url: URL(string: "tel://\(phone.filter { $0.isNumber || $0 == "+" })"))
                ClipActionButton(title: "Message", symbol: "message.fill", url: URL(string: "sms:\(phone.filter { $0.isNumber || $0 == "+" })"))
            }
            if let email = snapshot.emails.first?.value {
                ClipActionButton(title: "Email", symbol: "envelope.fill", url: URL(string: "mailto:\(email)"))
            }
        }
    }

    private func birthdayText(_ b: PersonSnapshot.DayMonth) -> String {
        var comps = DateComponents(month: b.month, day: b.day)
        comps.year = b.year > 0 ? b.year : 2000
        guard let d = Calendar.current.date(from: comps) else { return "\(b.day)/\(b.month)" }
        return b.year > 0 ? d.formatted(date: .long, time: .omitted) : d.formatted(.dateTime.month(.wide).day())
    }
}

struct ClipAvatar: View {
    let snapshot: PersonSnapshot
    var size: CGFloat

    var body: some View {
        ZStack {
            Circle().fill(gradient)
            Text(snapshot.initials.prefix(2))
                .font(.system(size: size * 0.38, weight: .semibold, design: .rounded))
                .foregroundStyle(.white)
        }
        .frame(width: size, height: size)
        .shadow(color: .black.opacity(0.12), radius: 12, y: 6)
    }

    private var gradient: LinearGradient {
        let pairs: [(Color, Color)] = [(.teal, .blue), (.pink, .orange), (.indigo, .purple), (.green, .mint), (.orange, .yellow), (.blue, .indigo), (.purple, .pink), (.mint, .teal)]
        let idx = abs(snapshot.displayName.unicodeScalars.reduce(0) { ($0 &* 31) &+ Int($1.value) }) % pairs.count
        return LinearGradient(colors: [pairs[idx].0, pairs[idx].1], startPoint: .topLeading, endPoint: .bottomTrailing)
    }
}

struct ClipActionButton: View {
    let title: String
    let symbol: String
    let url: URL?
    @Environment(\.openURL) private var openURL

    var body: some View {
        Button {
            if let url { openURL(url) }
        } label: {
            VStack(spacing: 4) {
                Image(systemName: symbol).font(.title3)
                Text(title).font(.caption.weight(.medium))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
        }
        .modifier(ClipGlassButton())
    }
}

struct ClipFieldRow: View {
    let label: String
    let value: String
    let symbol: String
    let url: URL?
    @Environment(\.openURL) private var openURL

    var body: some View {
        Button {
            if let url { openURL(url) }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: symbol).foregroundStyle(.tint).frame(width: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text(label.capitalized).font(.caption).foregroundStyle(.secondary)
                    Text(value).font(.body).foregroundStyle(.primary).multilineTextAlignment(.leading)
                }
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(url == nil)
        .contextMenu {
            Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.string = value }
        }
    }
}

struct ClipProminentButton: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.buttonStyle(.glassProminent)
        } else {
            content.buttonStyle(.borderedProminent)
        }
    }
}

struct ClipGlassButton: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.buttonStyle(.glass)
        } else {
            content.buttonStyle(.bordered)
        }
    }
}

// MARK: - Empty / invalid

struct ClipEmptyView: View {
    @Bindable var model: ClipModel
    @State private var text = ""

    var body: some View {
        VStack(spacing: 20) {
            Image(systemName: model.invalidLink ? "link.badge.plus" : "person.crop.rectangle.stack")
                .font(.system(size: 52))
                .foregroundStyle(.tint)
                .padding(.top, 40)
            Text(model.invalidLink ? "This link doesn't contain a contact" : "Open a shared contact")
                .font(.title2.weight(.semibold))
                .multilineTextAlignment(.center)
            Text(model.invalidLink
                 ? "It may have been cut off when it was shared. Ask the sender to share it again."
                 : "When someone shares their Contax card with you, it opens here — no app install needed.")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            VStack(spacing: 10) {
                TextField("Paste a contax.app link", text: $text)
                    .textFieldStyle(.roundedBorder)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Open link") { model.open(text: text) }
                    .modifier(ClipProminentButton())
                    .disabled(text.isEmpty)
            }
            .padding(.top, 8)
        }
    }
}

// MARK: - Save to Contacts

struct UnknownContactView: UIViewControllerRepresentable {
    let snapshot: PersonSnapshot
    let onDone: (Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onDone: onDone) }

    func makeUIViewController(context: Context) -> UINavigationController {
        let contact = CNMutableContact()
        contact.givenName = snapshot.givenName
        contact.middleName = snapshot.middleName
        contact.familyName = snapshot.familyName
        contact.nickname = snapshot.nickname
        contact.jobTitle = snapshot.jobTitle
        contact.departmentName = snapshot.department
        contact.organizationName = snapshot.organization
        contact.phoneNumbers = snapshot.phones.map { CNLabeledValue(label: Self.label($0.label), value: CNPhoneNumber(stringValue: $0.value)) }
        contact.emailAddresses = snapshot.emails.map { CNLabeledValue(label: Self.label($0.label), value: $0.value as NSString) }
        contact.postalAddresses = snapshot.addresses.map { a in
            let pa = CNMutablePostalAddress()
            pa.street = a.street; pa.city = a.city; pa.state = a.state; pa.postalCode = a.postalCode; pa.country = a.country
            return CNLabeledValue(label: Self.label(a.label), value: pa as CNPostalAddress)
        }
        contact.urlAddresses = snapshot.socials.filter { $0.service == "website" }.map { CNLabeledValue(label: CNLabelURLAddressHomePage, value: $0.url as NSString) }
        contact.socialProfiles = snapshot.socials.filter { $0.service != "website" }.map {
            CNLabeledValue(label: nil, value: CNSocialProfile(urlString: $0.url, username: $0.username, userIdentifier: nil, service: $0.service.capitalized))
        }
        if let b = snapshot.birthday {
            var dc = DateComponents(month: b.month, day: b.day)
            if b.year > 0 { dc.year = b.year }
            contact.birthday = dc
        }
        let vc = CNContactViewController(forUnknownContact: contact)
        vc.contactStore = CNContactStore()
        vc.allowsActions = false
        vc.delegate = context.coordinator
        vc.navigationItem.leftBarButtonItem = UIBarButtonItem(systemItem: .cancel, primaryAction: UIAction { _ in context.coordinator.onDone(false) })
        return UINavigationController(rootViewController: vc)
    }

    func updateUIViewController(_ uiViewController: UINavigationController, context: Context) {}

    static func label(_ plain: String) -> String {
        switch plain.lowercased() {
        case "mobile", "cell": CNLabelPhoneNumberMobile
        case "iphone": CNLabelPhoneNumberiPhone
        case "main": CNLabelPhoneNumberMain
        case "home": CNLabelHome
        case "work": CNLabelWork
        default: plain.isEmpty ? CNLabelOther : plain
        }
    }

    final class Coordinator: NSObject, CNContactViewControllerDelegate {
        let onDone: (Bool) -> Void
        init(onDone: @escaping (Bool) -> Void) { self.onDone = onDone }
        func contactViewController(_ viewController: CNContactViewController, didCompleteWith contact: CNContact?) {
            onDone(contact != nil)
        }
    }
}
