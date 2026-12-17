import MessageUI
import SwiftUI
import UIKit

/// Call / message / email / WhatsApp helpers. Composer sheets are used when available so
/// the user stays in Contax; URL schemes are the fallback.
@MainActor
enum Communicator {
    static var canSendMail: Bool { MFMailComposeViewController.canSendMail() }
    static var canSendText: Bool { MFMessageComposeViewController.canSendText() }

    static func call(_ number: String, person: Person? = nil) {
        let digits = number.filter { $0.isNumber || $0 == "+" }
        guard let url = URL(string: "tel://\(digits)") else { return }
        UIApplication.shared.open(url)
        if let person {
            CallTracker.shared.expectCall(to: person)
            DataStore.logInteraction(.call, with: person, summary: "Called \(number)")
            InteractionDonor.donate(.call, person: person, handle: number)
            person.managedObjectContext?.saveIfNeeded()
            if Preferences.shared.postCallPrompt { NotificationScheduler.shared.schedulePostCallNudge(for: person) }
        }
    }

    static func facetime(_ handle: String) {
        if let url = URL(string: "facetime://\(handle.filter { !$0.isWhitespace })") { UIApplication.shared.open(url) }
    }

    static func openMessages(_ number: String, body: String? = nil) {
        var comps = URLComponents()
        comps.scheme = "sms"
        comps.path = number.filter { $0.isNumber || $0 == "+" }
        if let body { comps.queryItems = [URLQueryItem(name: "body", value: body)] }
        if let url = comps.url { UIApplication.shared.open(url) }
    }

    static func openMail(_ address: String, subject: String = "", body: String = "") {
        var comps = URLComponents()
        comps.scheme = "mailto"
        comps.path = address
        comps.queryItems = [URLQueryItem(name: "subject", value: subject), URLQueryItem(name: "body", value: body)]
        if let url = comps.url { UIApplication.shared.open(url) }
    }

    static func whatsapp(_ number: String, text: String = "") -> Bool {
        let digits = number.filter(\.isNumber)
        let encoded = text.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        guard let url = URL(string: "https://wa.me/\(digits)?text=\(encoded)") else { return false }
        UIApplication.shared.open(url)
        return true
    }

    /// Opens the WhatsApp chat (`whatsapp://send?phone=`), optionally prefilled; falls back to wa.me. Never sends.
    static func openWhatsAppChat(_ number: String, text: String? = nil) {
        let digits = ExtensionBridge.e164Digits(number).map(String.init) ?? number.filter(\.isNumber)
        var comps = URLComponents()
        comps.scheme = "whatsapp"
        comps.host = "send"
        comps.queryItems = [URLQueryItem(name: "phone", value: digits)] + (text.map { [URLQueryItem(name: "text", value: $0)] } ?? [])
        guard let url = comps.url else { return }
        UIApplication.shared.open(url) { opened in
            if !opened { _ = whatsapp(digits, text: text ?? "") }
        }
    }

    /// The person's chat in WhatsApp or Messages, optionally with text prefilled. Never sends.
    static func openChat(_ channel: ReplyChannel, phone: String, text: String? = nil) {
        switch channel {
        case .whatsapp: openWhatsAppChat(phone, text: text)
        case .messages: openMessages(phone, body: text)
        }
    }

    static func open(social: SocialProfile) {
        guard let s = social.urlString, let url = URL(string: s.hasPrefix("http") ? s : "https://\(s)") else { return }
        UIApplication.shared.open(url)
    }

    static func openMaps(_ address: String) {
        let q = address.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        if let url = URL(string: "maps://?q=\(q)") { UIApplication.shared.open(url) }
    }
}

// MARK: - Composer sheets

struct MailComposer: UIViewControllerRepresentable {
    var to: [String]
    var cc: [String] = []
    var subject: String
    var body: String
    var onFinish: (MFMailComposeResult) -> Void = { _ in }

    func makeCoordinator() -> Coordinator { Coordinator(onFinish: onFinish) }

    func makeUIViewController(context: Context) -> MFMailComposeViewController {
        let vc = MFMailComposeViewController()
        vc.mailComposeDelegate = context.coordinator
        vc.setToRecipients(to)
        vc.setCcRecipients(cc)
        vc.setSubject(subject)
        vc.setMessageBody(body, isHTML: false)
        return vc
    }

    func updateUIViewController(_ uiViewController: MFMailComposeViewController, context: Context) {}

    final class Coordinator: NSObject, MFMailComposeViewControllerDelegate {
        let onFinish: (MFMailComposeResult) -> Void
        init(onFinish: @escaping (MFMailComposeResult) -> Void) { self.onFinish = onFinish }
        func mailComposeController(_ controller: MFMailComposeViewController, didFinishWith result: MFMailComposeResult, error: Error?) {
            controller.dismiss(animated: true)
            onFinish(result)
        }
    }
}

struct MessageComposer: UIViewControllerRepresentable {
    var recipients: [String]
    var body: String
    var onFinish: (MessageComposeResult) -> Void = { _ in }

    func makeCoordinator() -> Coordinator { Coordinator(onFinish: onFinish) }

    func makeUIViewController(context: Context) -> MFMessageComposeViewController {
        let vc = MFMessageComposeViewController()
        vc.messageComposeDelegate = context.coordinator
        vc.recipients = recipients
        vc.body = body
        return vc
    }

    func updateUIViewController(_ uiViewController: MFMessageComposeViewController, context: Context) {}

    final class Coordinator: NSObject, MFMessageComposeViewControllerDelegate {
        let onFinish: (MessageComposeResult) -> Void
        init(onFinish: @escaping (MessageComposeResult) -> Void) { self.onFinish = onFinish }
        func messageComposeViewController(_ controller: MFMessageComposeViewController, didFinishWith result: MessageComposeResult) {
            controller.dismiss(animated: true)
            onFinish(result)
        }
    }
}
