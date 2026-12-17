import AppIntents
import AuthenticationServices
import CoreData
import SwiftUI

// The second level of Settings. Top level stays at six rows; each opens one of these.

/// You: your card, sharing, Sign in with Apple, NameDrop card, appearance.
struct YouSettingsPage: View {
    @Environment(AppRouter.self) private var router
    @Environment(Preferences.self) private var prefs
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        @Bindable var prefs = prefs
        Form {
            MeCardSuggestionSection()
            Section {
                Button { router.sheet = .shareMe } label: {
                    SettingsRow(symbol: "qrcode", tint: .blue, title: "Share my card")
                }
                .buttonStyle(.plain)
                Button { router.sheet = .nearbySwap } label: {
                    SettingsRow(symbol: "iphone.radiowaves.left.and.right", tint: .teal, title: "Swap cards nearby")
                }
                .buttonStyle(.plain)
                Button { router.sheet = .nfcWrite } label: {
                    SettingsRow(symbol: "wave.3.right.circle.fill", tint: .teal, title: "Write my card to an NFC tag")
                }
                .buttonStyle(.plain)
            } header: {
                Text("Share my card")
            } footer: {
                Text("A QR code, link or vCard with the details you choose, swap cards with someone next to you, or put your card on an NFC sticker people tap with their phone.")
            }

            MyCardNameDropSection()

            Section {
                Button { router.push(.yearInPeople) } label: {
                    SettingsRow(symbol: "sparkles", tint: .purple, title: "Your year in people")
                }
                .buttonStyle(.plain)
            } footer: {
                Text("Who you met, who you kept close, and the moments in between.")
            }

            Section("Account") {
                if prefs.appleUserID.isEmpty {
                    SignInWithAppleButton(.signIn) { req in
                        req.requestedScopes = [.fullName, .email]
                    } onCompletion: { result in
                        switch AppleSignIn.handle(result) {
                        case .cancelled: break
                        case .failed(let message): router.show(toast: message)
                        case .signedIn(let profile):
                            prefs.appleUserID = profile.userID
                            if prefs.userName.isEmpty, !profile.fullName.isEmpty { prefs.userName = profile.fullName }
                            router.show(toast: "Signed in with Apple")
                        }
                    }
                    .signInWithAppleButtonStyle(scheme == .dark ? .white : .black)
                    .frame(height: 44)
                } else {
                    HStack {
                        Label("Signed in with Apple", systemImage: "apple.logo")
                        Spacer()
                        Button("Sign out") { prefs.appleUserID = "" }.font(.subheadline)
                    }
                }
            }

            Section("Appearance") {
                Picker("Appearance", selection: $prefs.appearance) {
                    ForEach(AppearanceMode.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .listRowBackground(Color.clear)
            }
        }
        .navigationTitle("You")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// "Is this you?" at the top of Settings › You, only while there's a suggestion.
private struct MeCardSuggestionSection: View {
    @AppStorage(MeCardStore.suggestionKey) private var suggestion = ""

    var body: some View {
        if !suggestion.isEmpty {
            Section {
                MeCardSuggestionCard()
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
            }
        }
        Section {
            ChooseMyCardButton()
        } footer: {
            Text(MeCardStore.shared.isLinked
                 ? "Your contact card is linked to your card in Apple Contacts. Changes sync both ways."
                 : "Pick your own card from Contacts so it becomes your contact card here, photo included.")
        }
    }
}

/// Circles & reminders: how close people are, how often to check in, and when to be nudged.
struct CirclesRemindersPage: View {
    @Environment(Preferences.self) private var prefs

    var body: some View {
        @Bindable var prefs = prefs
        Form {
            Section {
                NavigationLink { CirclesSettingsView() } label: {
                    SettingsRow(symbol: "circle.hexagongrid.fill", tint: .pink, title: "Circles & check-in rhythm")
                }
                Toggle(isOn: $prefs.reconnectSuggestions) {
                    SettingsRow(symbol: "arrow.triangle.2.circlepath", tint: .teal, title: "Suggest who to catch up with")
                }
            }
            Section {
                NavigationLink { NotificationSettingsView() } label: {
                    SettingsRow(symbol: "bell.badge.fill", tint: .red, title: "Birthdays & reminders",
                                detail: prefs.dateReminders ? "On" : "Off")
                }
                NavigationLink { UpdatesSettingsPage() } label: {
                    SettingsRow(symbol: "sparkles", tint: .mint, title: "Keeping people current")
                }
            }
        }
        .navigationTitle("Circles & reminders")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Premium: status, upgrade, restore.
struct PremiumSettingsPage: View {
    @Environment(AppRouter.self) private var router
    @Environment(PremiumStore.self) private var premium
    @State private var restoring = false

    var body: some View {
        Form {
            Section {
                if premium.isPremium {
                    SettingsRow(symbol: "crown.fill", tint: .orange, title: "Contax Premium", detail: "Active")
                    Link(destination: URL(string: "https://apps.apple.com/account/subscriptions")!) {
                        Label("Manage subscription", systemImage: "creditcard")
                    }
                } else {
                    Button { router.sheet = .paywall(nil) } label: {
                        HStack(spacing: Spacing.m) {
                            Image(systemName: "crown.fill").font(.title2).foregroundStyle(.orange)
                                .frame(width: 44, height: 44)
                                .background(.orange.opacity(0.15), in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Upgrade to Premium").font(.headline).foregroundStyle(.primary)
                                Text("Card scanning, duplicates, team sharing, web updates and more").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            if !premium.isPremium {
                Section {
                    Button {
                        restoring = true
                        Task { await premium.restore(); restoring = false }
                    } label: {
                        HStack { Text("Restore purchases"); if restoring { Spacer(); ProgressView() } }
                    }
                }
            }
        }
        .navigationTitle("Premium")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Privacy & data: lock, location, export/import, cleanup, backups.
struct PrivacyDataPage: View {
    @Environment(AppRouter.self) private var router
    @State private var openSetup: IntegrationKind?

    var body: some View {
        Form {
            Section {
                NavigationLink { PrivacySettingsView() } label: {
                    SettingsRow(symbol: "faceid", tint: .blue, title: "Face ID & location")
                }
            } footer: {
                Text("Your people live in your iCloud. Contax has no servers of its own.")
            }
            Section {
                NavigationLink { DataSettingsPage() } label: {
                    SettingsRow(symbol: "externaldrive.fill", tint: .green, title: "Export, import & clean up")
                }
                NavigationLink { ImportHistoryView() } label: {
                    SettingsRow(symbol: "clock.arrow.circlepath", tint: .teal, title: "Import past history")
                }
                Button { openSetup = .backup } label: {
                    SettingsRow(symbol: "icloud.and.arrow.up.fill", tint: .cyan, title: "Weekly iCloud Drive backup")
                }
                .buttonStyle(.plain)
            }
        }
        .navigationTitle("Privacy & data")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $openSetup) { SetupSheet(kind: $0) }
    }
}

/// Advanced: everything power users might want, nothing anyone needs to get started.
struct AdvancedSettingsPage: View {
    @Environment(AppRouter.self) private var router
    @Environment(PremiumStore.self) private var premium
    @Environment(SyncCoordinator.self) private var sync
    @Environment(\.managedObjectContext) private var ctx
    @State private var setup = SetupCenter.shared

    var body: some View {
        Form {
            Section("Sync") {
                NavigationLink { SyncSettingsView() } label: {
                    SettingsRow(symbol: "arrow.triangle.2.circlepath.icloud.fill", tint: .blue, title: "iCloud & Contacts sync", detail: sync.statusLine)
                }
                NavigationLink { Form { IntegrationsSettingsSection() }.navigationTitle("Integration details").navigationBarTitleDisplayMode(.inline) } label: {
                    SettingsRow(symbol: "gearshape.2.fill", tint: .gray, title: "Integration details")
                }
            }
            Section("Customise") {
                NavigationLink { ContactTemplateSettingsView() } label: {
                    SettingsRow(symbol: "rectangle.stack.fill", tint: .indigo, title: "Contact layout")
                }
                NavigationLink { TemplatesSettingsPage() } label: {
                    SettingsRow(symbol: "text.badge.star", tint: .teal, title: "Templates")
                }
                NavigationLink { MeProfilesView() } label: {
                    SettingsRow(symbol: "person.crop.rectangle.stack.fill", tint: .orange, title: "My card profiles")
                }
            }
            Section("Help & community") {
                Button { setup.checklistDismissed = false; router.tab = .forYou } label: {
                    SettingsRow(symbol: "checklist", tint: .accentColor, title: "Show setup checklist")
                }
                .buttonStyle(.plain)
                ShortcutsLink()
                    .shortcutsLinkStyle(.automaticOutline)
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.clear)
                ShareLink(item: URL(string: "https://apps.apple.com/app/contax")!,
                          message: Text("I use Contax to stay close to the people who matter. Try it!")) {
                    SettingsRow(symbol: "heart.fill", tint: .pink, title: "Spread the love")
                }
                Link(destination: URL(string: "https://contax.app/community")!) {
                    SettingsRow(symbol: "person.3.fill", tint: .purple, title: "Join the community")
                }
            }
            #if DEBUG
            Section("Debug") {
                Toggle("Unlock Premium", isOn: Binding(get: { premium.debugUnlock }, set: { premium.debugUnlock = $0 }))
                Button { SampleData.populate(ctx); router.show(toast: "Demo data loaded") } label: {
                    SettingsRow(symbol: "wand.and.rays", tint: .gray, title: "Load demo data")
                }
                .buttonStyle(.plain)
                FreshStartRow()
            }
            #endif
        }
        .navigationTitle("Advanced")
        .navigationBarTitleDisplayMode(.inline)
    }
}
