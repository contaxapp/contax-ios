import AppIntents
import SwiftUI
import WidgetKit

// Control Center, Lock Screen and Action button controls (iOS 18).

struct QuickAddControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "contax.control.quickadd") {
            ControlWidgetButton(action: OpenContaxLinkIntent(DeepLink.quickAdd)) {
                Label("Add Person", systemImage: "person.badge.plus")
            }
        }
        .displayName("Add Person")
        .description("Add someone to Contax the moment you meet them.")
    }
}

struct ScanCardControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "contax.control.scan") {
            ControlWidgetButton(action: OpenContaxLinkIntent(DeepLink.scan)) {
                Label("Scan Card", systemImage: "camera.viewfinder")
            }
        }
        .displayName("Scan Business Card")
        .description("Scan a business card into Contax.")
    }
}

struct SpeakToAddControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "contax.control.speak") {
            ControlWidgetButton(action: OpenContaxLinkIntent(DeepLink.speak)) {
                Label("Speak to Add", systemImage: "waveform")
            }
        }
        .displayName("Speak to Add")
        .description("Say who you just met and Contax fills in the details.")
    }
}

struct SearchControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "contax.control.search") {
            ControlWidgetButton(action: OpenContaxLinkIntent(DeepLink.search)) {
                Label("Search People", systemImage: "magnifyingglass")
            }
        }
        .displayName("Search Contax")
        .description("Jump straight to search.")
    }
}

struct ConferenceModeControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "contax.control.conference") {
            ControlWidgetButton(action: ToggleConferenceModeIntent()) {
                Label("Conference Mode", systemImage: "ticket.fill")
            }
        }
        .displayName("Conference Mode")
        .description("Start or stop tagging everyone you add with an event.")
    }
}
