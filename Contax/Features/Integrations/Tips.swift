import SwiftUI
import TipKit

/// TipKit configuration and the tips that teach Contax's less obvious superpowers.
enum TipsSetup {
    static func configure() {
        #if DEBUG
        if ProcessInfo.processInfo.environment["CONTAX_RESET_TIPS"] == "1" { try? Tips.resetDatastore() }
        #endif
        // Set by DEBUG "Start fresh": the TipKit datastore can only be reset before configure().
        let marker = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("reset-tips")
        if FileManager.default.fileExists(atPath: marker.path) {
            try? Tips.resetDatastore()
            try? FileManager.default.removeItem(at: marker)
        }
        try? Tips.configure([.displayFrequency(.daily), .datastoreLocation(.applicationDefault)])
    }
}

struct SearchTokensTip: Tip {
    var title: Text { Text("Search like you remember") }
    var message: Text? { Text("Type #London for a city, $Acme for a company, !Family for a group, or @dinner to search your notes.") }
    var image: Image? { Image(systemName: "number") }
}

struct QuickAddTip: Tip {
    var title: Text { Text("Just met someone?") }
    var message: Text? { Text("Type it the way you'd say it — “Sam Lee 415 555 0101 cmpy Stripe met at YC dinner” — and Contax fills in the rest.") }
    var image: Image? { Image(systemName: "bolt.fill") }
}

struct CirclesTip: Tip {
    var title: Text { Text("Put people in circles") }
    var message: Text? { Text("Core, Circle, Network, Orbit. Each circle has its own rhythm, so Contax knows when to nudge you.") }
    var image: Image? { Image(systemName: "circle.circle") }
}

struct OrbitTip: Tip {
    var title: Text { Text("See your whole network") }
    var message: Text? { Text("Orbit shows everyone around you. People drift outward the longer it's been — tap one to bring them back.") }
    var image: Image? { Image(systemName: "circle.dotted.circle") }
}

struct ScanTip: Tip {
    var title: Text { Text("Got a stack of cards?") }
    var message: Text? { Text("Scan many at once from a photo, or flip through them on video. Contax reads each one on your iPhone.") }
    var image: Image? { Image(systemName: "camera.viewfinder") }
}

struct SpeakToAddTip: Tip {
    var title: Text { Text("Hold to talk") }
    var message: Text? { Text("Say “Met Priya from Stripe at the design meetup” and Contax builds the contact as you speak.") }
    var image: Image? { Image(systemName: "waveform") }
}

struct PeopleMapTip: Tip {
    var title: Text { Text("See everyone on a map") }
    var message: Text? { Text("Switch to the map to see which cities your people live in. Handy before a trip.") }
    var image: Image? { Image(systemName: "map") }
    var options: [any TipOption] { [Tips.MaxDisplayCount(1)] }
}

struct TemplatesTip: Tip {
    var title: Text { Text("Start from a template") }
    var message: Text? { Text("Hold Message or Email for “Use a template”. Names fill themselves in, and you can edit them in Settings › Templates.") }
    var image: Image? { Image(systemName: "text.badge.star") }
    var options: [any TipOption] { [Tips.MaxDisplayCount(1)] }
}
