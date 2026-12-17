import CallKit
import Foundation

/// Caller ID for people Contax knows but Apple Contacts doesn't (number-only contacts, teammates'
/// shared contacts, or everyone when write-back is off) — "show details about a contact during an
/// incoming call". The app writes the labels to the App Group (CallDirectoryData) and asks iOS to reload.
final class CallDirectoryHandler: CXCallDirectoryProvider, CXCallDirectoryExtensionContextDelegate {

    override func beginRequest(with context: CXCallDirectoryExtensionContext) {
        context.delegate = self
        // We always provide the complete list, so an incremental request starts from scratch.
        if context.isIncremental {
            context.removeAllIdentificationEntries()
        }
        for entry in CallDirectoryData.load() where entry.number > 0 {
            context.addIdentificationEntry(withNextSequentialPhoneNumber: entry.number, label: entry.label)
        }
        context.completeRequest()
    }

    func requestFailed(for extensionContext: CXCallDirectoryExtensionContext, withError error: Error) {
        NSLog("Contax caller ID request failed: \(error.localizedDescription)")
    }
}
