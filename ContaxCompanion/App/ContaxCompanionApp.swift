import SwiftUI

@main
struct ContaxCompanionApp: App {
    @NSApplicationDelegateAdaptor(CompanionAppDelegate.self) private var delegate
    @ObservedObject private var model = CompanionModel.shared

    var body: some Scene {
        MenuBarExtra {
            MenuBarView(model: model)
        } label: {
            Image(systemName: model.isPaused ? "pause.circle" : "point.3.connected.trianglepath.dotted")
                .accessibilityLabel("Contax")
        }
        .menuBarExtraStyle(.window)

        Window("Welcome to Contax", id: "onboarding") {
            OnboardingView(model: model)
        }
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(model.onboardingComplete && model.hasFullDiskAccess ? .suppressed : .presented)

        Window("What Contax can see", id: "privacy") {
            WhatContaxCanSeeView()
        }
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(.suppressed)

        Settings {
            CompanionSettingsView(model: model)
        }
    }
}

final class CompanionAppDelegate: NSObject, NSApplicationDelegate {
    private var scheduler: ScanScheduler?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Unit tests use this app as their host: don't scan the real Messages database.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil { return }
        MainActor.assumeIsolated {
            let s = ScanScheduler(model: .shared)
            s.start()
            scheduler = s
            if !CompanionModel.shared.onboardingComplete || !CompanionModel.shared.hasFullDiskAccess { NSApp.activate() }
        }
    }
}
