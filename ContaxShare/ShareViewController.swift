import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// "Share to Contax": save a business-card photo, a profile link, a vCard or a note about someone
/// from any app. Items go into the App Group inbox; Contax reviews them the next time it opens.
final class ShareViewController: UIViewController {
    private let model = ShareModel()

    override func viewDidLoad() {
        super.viewDidLoad()
        let root = ShareView(model: model,
                             onCancel: { [weak self] in self?.extensionContext?.cancelRequest(withError: NSError(domain: "Contax", code: 0)) },
                             onSave: { [weak self] in self?.save() })
        let host = UIHostingController(rootView: root)
        addChild(host)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        host.didMove(toParent: self)
        let providers = (extensionContext?.inputItems as? [NSExtensionItem] ?? []).flatMap { $0.attachments ?? [] }
        Task { await model.load(providers) }
    }

    private func save() {
        for item in model.items {
            ShareInbox.add(InboxItem(kind: item.kind, payload: item.payload, note: model.note, fileName: item.fileName))
        }
        extensionContext?.completeRequest(returningItems: nil)
    }
}

@MainActor
final class ShareModel: ObservableObject {
    struct Item: Identifiable {
        let id = UUID()
        let kind: InboxItem.Kind
        let payload: String
        let title: String
        let preview: UIImage?
        var fileName: String? = nil
    }

    @Published var items: [Item] = []
    @Published var loading = true
    @Published var note = ""

    func load(_ providers: [NSItemProvider]) async {
        defer { loading = false }
        for p in providers {
            if let chat = await loadWhatsAppExport(p) {
                items.append(chat)
                continue
            }
            if p.hasItemConformingToTypeIdentifier(UTType.vCard.identifier),
               let data = try? await loadData(p, UTType.vCard) {
                let name = ShareInbox.store(data, ext: "vcf")
                let count = max(1, (String(data: data, encoding: .utf8) ?? "").components(separatedBy: "BEGIN:VCARD").count - 1)
                items.append(Item(kind: .vcard, payload: name, title: count == 1 ? "1 contact card" : "\(count) contact cards", preview: nil))
            } else if p.hasItemConformingToTypeIdentifier(UTType.image.identifier),
                      let data = try? await loadData(p, UTType.image), let image = UIImage(data: data) {
                let jpeg = Self.downscaled(image).jpegData(compressionQuality: 0.85) ?? data
                let name = ShareInbox.store(jpeg, ext: "jpg")
                items.append(Item(kind: .image, payload: name, title: "Business card photo", preview: image))
            } else if p.hasItemConformingToTypeIdentifier(UTType.url.identifier),
                      let url = try? await p.loadItem(forTypeIdentifier: UTType.url.identifier) as? URL, !url.isFileURL {
                items.append(Item(kind: .url, payload: url.absoluteString, title: url.host ?? url.absoluteString, preview: nil))
            } else if p.hasItemConformingToTypeIdentifier(UTType.plainText.identifier),
                      let text = try? await p.loadItem(forTypeIdentifier: UTType.plainText.identifier) as? String,
                      !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                if let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)), url.scheme?.hasPrefix("http") == true {
                    items.append(Item(kind: .url, payload: url.absoluteString, title: url.host ?? text, preview: nil))
                } else {
                    items.append(Item(kind: .text, payload: text, title: String(text.prefix(140)), preview: nil))
                }
            }
        }
    }

    /// WhatsApp → Export Chat shares "WhatsApp Chat - Name.zip" (iOS) or "WhatsApp Chat with Name.txt" (Android).
    /// The file is copied as-is; Contax reads only dates, counts and senders from it.
    private func loadWhatsAppExport(_ p: NSItemProvider) async -> Item? {
        let name = p.suggestedName ?? ""
        let isZip = p.hasItemConformingToTypeIdentifier(UTType.zip.identifier)
        let isText = p.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) && p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
            || p.hasItemConformingToTypeIdentifier(UTType.utf8PlainText.identifier) && !name.isEmpty
        let looksLikeChat = name.lowercased().contains("whatsapp") || name.lowercased().hasPrefix("_chat")
        guard isZip || isText || looksLikeChat else { return nil }
        let type: UTType = isZip ? .zip : (p.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) ? .plainText : .data)
        guard let data = try? await loadFile(p, type) else { return nil }
        let isZipData = data.count >= 4 && data.prefix(4).elementsEqual([0x50, 0x4B, 0x03, 0x04])
        // A plain-text file only counts when it looks like a WhatsApp export.
        if !isZipData {
            guard looksLikeChat || Self.looksLikeWhatsAppText(data) else { return nil }
        } else if !looksLikeChat && !isZip {
            return nil
        }
        let stored = ShareInbox.store(data, ext: isZipData ? "zip" : "txt")
        let display = name.isEmpty ? "WhatsApp chat" : (name as NSString).deletingPathExtension
        return Item(kind: .whatsapp, payload: stored, title: "\(display): only dates and message counts are read", preview: nil,
                    fileName: name.isEmpty ? nil : name)
    }

    static func looksLikeWhatsAppText(_ data: Data) -> Bool {
        let head = String(decoding: data.prefix(2000), as: UTF8.self).filter { $0 != "\u{200E}" }
        let pattern = #"(^|\n)\[?\d{1,4}[./\-]\d{1,2}[./\-]\d{2,4},? \d{1,2}[.:]\d{2}"#
        return head.range(of: pattern, options: .regularExpression) != nil
    }

    private func loadFile(_ p: NSItemProvider, _ type: UTType) async throws -> Data {
        try await withCheckedThrowingContinuation { cont in
            p.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, error in
                if let url, let data = try? Data(contentsOf: url) { cont.resume(returning: data) }
                else { cont.resume(throwing: error ?? CocoaError(.fileReadUnknown)) }
            }
        }
    }

    private func loadData(_ p: NSItemProvider, _ type: UTType) async throws -> Data {
        try await withCheckedThrowingContinuation { cont in
            p.loadDataRepresentation(forTypeIdentifier: type.identifier) { data, error in
                if let data { cont.resume(returning: data) } else { cont.resume(throwing: error ?? CocoaError(.fileReadUnknown)) }
            }
        }
    }

    static func downscaled(_ image: UIImage, maxSide: CGFloat = 2400) -> UIImage {
        let s = image.size
        let scale = min(1, maxSide / max(s.width, s.height))
        guard scale < 1 else { return image }
        let target = CGSize(width: s.width * scale, height: s.height * scale)
        return UIGraphicsImageRenderer(size: target).image { _ in image.draw(in: CGRect(origin: .zero, size: target)) }
    }
}

struct ShareView: View {
    @ObservedObject var model: ShareModel
    var onCancel: () -> Void
    var onSave: () -> Void

    private let accent = Color(red: 0.051, green: 0.584, blue: 0.494)

    var body: some View {
        NavigationStack {
            List {
                if model.loading {
                    HStack { Spacer(); ProgressView(); Spacer() }
                } else if model.items.isEmpty {
                    ContentUnavailableView("Nothing Contax can use", systemImage: "person.crop.circle.badge.questionmark",
                                           description: Text("Share a business-card photo, a profile link, a contact card or some text about a person."))
                } else {
                    Section {
                        ForEach(model.items) { item in
                            HStack(spacing: 12) {
                                if let img = item.preview {
                                    Image(uiImage: img).resizable().scaledToFill()
                                        .frame(width: 64, height: 40)
                                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                                } else {
                                    Image(systemName: symbol(for: item.kind))
                                        .font(.title3).foregroundStyle(accent)
                                        .frame(width: 40, height: 40)
                                        .background(accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                }
                                Text(item.title).lineLimit(3).font(.subheadline)
                            }
                        }
                    } footer: {
                        if model.items.contains(where: { $0.kind == .whatsapp }) {
                            VStack(alignment: .leading, spacing: 4) {
                                Label("Your history stays private", systemImage: "lock.fill").font(.footnote.weight(.semibold)).foregroundStyle(accent)
                                Text("Stays on your iPhone and your private iCloud, encrypted by Apple in transit and at rest (end-to-end with Advanced Data Protection).")
                                Text("Only who, when and how often — never message text.")
                                Text("No Contax servers, nobody else can see it.")
                                Text("Delete imported history anytime in Contax → Settings → Connected apps → Import past history.")
                            }
                        } else {
                            Text("Open Contax to review and save. Cards are read on your iPhone — nothing is uploaded.")
                        }
                    }
                    Section("Add a note (optional)") {
                        TextField("Where did you meet?", text: $model.note, axis: .vertical)
                            .lineLimit(2...4)
                    }
                }
            }
            .navigationTitle("Add to Contax")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: onCancel) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: onSave)
                        .fontWeight(.semibold)
                        .disabled(model.loading || model.items.isEmpty)
                }
            }
        }
        .tint(accent)
    }

    private func symbol(for kind: InboxItem.Kind) -> String {
        switch kind {
        case .text: "text.quote"
        case .vcard: "person.crop.rectangle.stack"
        case .image: "person.text.rectangle"
        case .url: "link"
        case .whatsapp: "bubble.left.and.text.bubble.right.fill"
        }
    }
}
