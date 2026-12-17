import Foundation

/// Process-wide kill switch for anything that writes outside Contax's own data
/// (Apple Contacts, the iPhone "My Card", email/calendar connectors). Set during a
/// DEBUG "Start fresh" so erasing Contax can never touch the user's real contacts.
enum ContaxSafety {
    nonisolated(unsafe) static var blockExternalWrites = false
}
