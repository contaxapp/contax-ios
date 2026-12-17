import LocalAuthentication
import SwiftUI

struct RootView: View {
    @Environment(Preferences.self) private var prefs
    @Environment(AppRouter.self) private var router
    @State private var lock = AppLock.shared

    var body: some View {
        ZStack(alignment: .top) {
            if prefs.hasOnboarded {
                MainTabView()
                    .transition(.opacity)
            } else {
                OnboardingFlow()
                    .transition(.opacity)
            }

            if let toast = router.toast {
                ToastView(message: toast)
                    .padding(.top, 8)
                    // Toasts sit over the navigation bar for a few seconds; they must not eat taps on
                    // the toolbar buttons underneath.
                    .allowsHitTesting(false)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .zIndex(2)
            }

            if prefs.hasOnboarded {
                TourOverlay().zIndex(2.5)
            }

            if lock.isLocked {
                LockScreen(lock: lock)
                    .transition(.opacity)
                    .zIndex(3)
            }
        }
        .onAppear { Perf.endLaunch() }
        .animation(.smooth, value: prefs.hasOnboarded)
        .animation(.spring(duration: 0.35), value: router.toast)
        .animation(.smooth, value: lock.isLocked)
    }
}

/// Optional Face ID lock (privacy-conscious users).
@MainActor
@Observable
final class AppLock {
    static let shared = AppLock()
    var isLocked = Preferences.shared.appLock
    private var backgroundedAt: Date?

    func appEnteredBackground() {
        backgroundedAt = .now
        if Preferences.shared.appLock { isLocked = true }
    }

    func appBecameActive() {
        guard Preferences.shared.appLock, isLocked else { return }
        if let t = backgroundedAt, Date.now.timeIntervalSince(t) < 30 { isLocked = false; return }
        unlock()
    }

    func unlock() {
        let ctx = LAContext()
        var error: NSError?
        guard ctx.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else { isLocked = false; return }
        ctx.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "Unlock your contacts") { ok, _ in
            Task { @MainActor in if ok { self.isLocked = false } }
        }
    }
}

struct LockScreen: View {
    let lock: AppLock
    var body: some View {
        ZStack {
            Rectangle().fill(.ultraThickMaterial).ignoresSafeArea()
            VStack(spacing: 18) {
                Image(systemName: "lock.fill").font(.system(size: 44)).foregroundStyle(.tint)
                Text("Contax is locked").font(.title2.weight(.semibold))
                Button("Unlock") { lock.unlock() }
                    .prominentButtonStyle()
                    .controlSize(.large)
            }
        }
    }
}
