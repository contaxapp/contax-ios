import AppKit
import Foundation

/// Detects Full Disk Access by trying to open files macOS protects with it. There's no API to ask directly.
enum FullDiskAccess {
    static let settingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!

    /// Files that exist on nearly every Mac and can only be opened with Full Disk Access.
    static var probePaths: [String] {
        let home = NSHomeDirectory()
        return [
            MessagesReader.defaultPath,
            CallHistoryReader.defaultPath,
            home + "/Library/Application Support/com.apple.TCC/TCC.db",
            home + "/Library/Safari/Bookmarks.plist",
        ]
    }

    static var isGranted: Bool {
        let fm = FileManager.default
        for path in probePaths where fm.fileExists(atPath: path) {
            // Opening is what TCC checks; `fileExists` alone succeeds without access.
            if let h = FileHandle(forReadingAtPath: path) {
                try? h.close()
                return true
            }
        }
        return false
    }

    @MainActor
    static func openSettings() {
        NSWorkspace.shared.open(settingsURL)
    }
}
