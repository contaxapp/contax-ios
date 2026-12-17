# Contax

A relationship-first contact manager for iPhone. Contax keeps your people, groups, notes and history in **your own iCloud** (CloudKit). There is no Contax server, and it stays in two-way sync with Apple Contacts.

- **Minimum:** iOS 18. On iOS 26 the app uses Liquid Glass and Apple's on-device model for natural-language quick add.
- **Runs on:** iPhone, plus Apple Silicon Macs as "Designed for iPhone".
- **Targets:** the `Contax` app, the `ContaxWidgets` widget extension, the `ContaxClip` App Clip and `ContaxTests`.

## Project setup

The Xcode project is generated from `project.yml` with [XcodeGen](https://github.com/yonaskolb/XcodeGen):

```bash
xcodegen generate
open Contax.xcodeproj
```

Run `xcodegen generate` again whenever you add or remove files.

## Apple Developer portal checklist (team `53V77FW565`)

| Capability | Identifier | Used by |
|---|---|---|
| iCloud → CloudKit | `iCloud.app.contax` | App: private and shared databases |
| Push Notifications | (development/production) | CloudKit silent pushes for sync |
| App Groups | `group.app.contax` | App and widgets (widget snapshot) |
| iCloud key-value storage | default | Synced preferences |
| Sign in with Apple | default | Optional Me-profile sign-in |
| Associated Domains | `appclips:contax.app` | App Clip invocation (replace with your domain) |
| In-App Purchase | `app.contax.premium.monthly` / `.yearly` (group "Contax Premium") | Premium |
| Contacts notes entitlement (request from Apple) | `com.apple.developer.contacts.notes` | Only if you turn on "Sync notes to Apple Contacts" |

After the first run on a signed device, deploy the CloudKit schema to production from the CloudKit Console. In Debug you can launch with `CONTAX_INIT_SCHEMA=1` to push the full schema to the development environment.

**NFC and NameDrop:**
- **NameDrop.** Apple doesn't give apps an API to receive NameDrop exchanges. A contact you receive goes straight into Apple Contacts. Contax's two-way sync imports it as a new person with an exact "added" time and marks it **Just met**: an "Add how we met" notification about 45 seconds later, plus a For You card. To send *your* Contax card through NameDrop, turn on Settings → You → **Use as my iPhone card**. Contax then writes your chosen profile (Personal or Professional) to Apple Contacts, and you set that card as **My Card** (Contacts → My Card). NameDrop always sends the system My Card.
- **NFC tags and digital business cards** (Popl, Linq, Blinq, any NDEF tag): "Scan an NFC card" in the + menu reads vCard, URL and text records. Contax card links open in the app. `.vcf` links are downloaded. Card web pages are read on-device (Open Graph, JSON-LD, links), and you choose Update existing or Add new. "Write my card to a tag" writes your App Clip link, plus your vCard if it fits, with optional locking.
- **Background tag reading.** iPhones read NDEF tags without any app open. Tapping a tag whose URI record is a Contax link (`https://contax.app/c#…`) shows the system banner, which opens the Contax app if it's installed and the App Clip otherwise. This needs the Associated Domains entry above, and an `applinks:` entry for the same domain if you want links to open the full app. Tags carrying only a vCard or a third-party URL open in Contacts or Safari instead, because iOS doesn't route arbitrary background tags to apps; use "Scan an NFC card" for those. Background reading doesn't run while the camera, Wallet/Apple Pay or a foreground NFC session is active.
- **Entitlements:** **Near Field Communication Tag Reading** (NDEF, TAG) on the App ID, and `NFCReaderUsageDescription` in Info.plist (already in `project.yml`). Real hardware is required. The simulator has no NFC.

**App Clip domain:** host an AASA file on your domain that lists `app.contax.ios.Clip`, and register the App Clip experience URL prefix `https://<domain>/c` in App Store Connect. Share links put the contact data in the URL fragment, so the server never sees it.

**StoreKit:** the Run scheme uses `Contax/Resources/Contax.storekit` for local testing. Debug builds also have an "Unlock Premium" toggle in Settings.

## Automatic interaction logging (connectors)

Contax logs **who and when** from these sources, never message bodies or subjects. Each source is opt-in, has its own "last synced", and can be disconnected, which deletes everything it imported. Code is in `Contax/Services/Connectors/`, and the UI is the "Log interactions automatically" section of the Integrations hub.

| Source | How | What you need to configure |
|---|---|---|
| Calendar | EventKit. Logs attended meetings (you organised or accepted, past end time) and marks Zoom/Meet/Teams/FaceTime links as video calls. Updates in near real time. | Nothing |
| Messages & Mail | Shortcuts personal automations call `Log Interaction from Sender` / `Log Email in Contax` (apps can't read Messages or Mail) | Nothing; there's an in-app guide |
| Calls | Calls started from Contax get their duration via `CXCallObserver` | Nothing |
| Outlook / Microsoft 365 | Microsoft Graph `Mail.ReadBasic`, OAuth PKCE on device | Azure app registration (public client). Add the iOS redirect URI `msauth.app.contax.ios://auth` and put the client ID in Info.plist `MSGraphClientID` (in `project.yml`) |
| Gmail | Gmail API `gmail.metadata`, OAuth PKCE on device | Google Cloud iOS OAuth client. Put the client ID in Info.plist `GoogleOAuthClientID`; the redirect is the reversed client ID (`com.googleusercontent.apps.…:/oauth2redirect`). **This is a restricted scope, so a public launch needs Google's verification.** |
| iCloud Mail, Fastmail, Yahoo, other IMAP | Small built-in IMAP client (TLS 993, ENVELOPE only), app-specific password in the Keychain | Nothing |
| Journaling Suggestions | `JournalingSuggestionsPicker` (iOS 17.2+, device only) | Request the `com.apple.developer.journal.allow` entitlement from Apple, then add it to the app's entitlements in `project.yml`. It's left out for now because unsigned and simulator builds can't carry it. |

Touchpoints from emails and messages are collapsed into one per person, channel and day, keyed deterministically so two devices converge after iCloud sync. Each device keeps its own record of message IDs it has already counted.

## Architecture

- **Persistence (`Contax/Persistence`):** Core Data with `NSPersistentCloudKitContainer`.
  - The private store holds your data. The shared store holds collections other people shared with you.
  - Sharing is copy-based: a `SharedCollection` holds `SharedCard` snapshots. This keeps the private many-to-many person/group graph from being pulled into CloudKit share zones.
- **Apple Contacts sync (`Contax/Sync`):**
  - Each device keeps its own link table from Contax UUID to `CNContact` identifier, because contact IDs differ between devices.
  - It detects changes on each side by hash, matches by phone, email or name before creating anything, and propagates deletes.
  - On a new device it waits for the first CloudKit import before running.
- **Services (`Contax/Services`):** search (field tokens such as `#city`, `$company`, `!group`, `@notes` and `key:value`, plus fuzzy matching), the contact parser (Foundation Models on iOS 26, rules elsewhere), smart groups, reconnect suggestions, duplicate detection, notifications, Spotlight indexing, StoreKit and time zones.
- **Features (`Contax/Features`):** People, Groups, Search, For You and Insights, Onboarding, Settings, Premium (paywall, card scanning, duplicates, Conference Mode, history), Sharing and App Intents.
- **Shared (`Shared/`):** code compiled into the app, the widget and the App Clip: `PersonSnapshot`, the vCard codec, the share-link codec and the widget snapshot.

## Original roadmap → implementation

| Notion item | Where |
|---|---|
| Sort by date added (not exposed by iOS) | `AddedDateSource`: exact (created in Contax), detected (new in Apple Contacts; found by sync and background refresh), estimated (existed before Contax: order taken from the Contacts database's insertion order, labelled "Before Contax"), manual |
| Contact import and sync with source | `Sync/AppleContactsSync.swift` |
| Cross-device sync | CloudKit (`PersistenceController`) |
| Default access-level groups | Circles: Core, Circle, Network, Orbit (`DataStore.accessLevels`) |
| Complex query search (DQL) | `Services/SearchEngine.swift`, `Features/Search` |
| Quick, in-the-moment creation | `Features/People/QuickAddSheet` and `Services/ContactParser.swift` |
| Zapier / third-party workflows | App Intents and Shortcuts (`Features/Intents`) |
| Realtime contact update requests | Live Me card shared through iCloud (`Features/Sharing`) |
| Unsplash group photos | Photos picker, plus Image Playground on iOS 18.1+ |
| Social and LinkedIn sync, web enrichment | Stored social handles that open the matching app (no server) |
