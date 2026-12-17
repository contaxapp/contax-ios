import Foundation
import Observation
import SwiftUI

enum AppearanceMode: String, CaseIterable, Identifiable {
    case system, light, dark
    var id: String { rawValue }
    var title: String { rawValue.capitalized }
    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}

/// Sections of the person screen. Users can reorder and hide them ("contact template").
enum PersonSection: String, CaseIterable, Identifiable, Codable {
    case phones, emails, work, location, dates, socials, howWeMet, notes, reminders, timeline, card, groups, photos
    var id: String { rawValue }
    var title: String {
        switch self {
        case .phones: "Phone numbers"
        case .emails: "Email"
        case .work: "Work"
        case .location: "Location & local time"
        case .dates: "Important dates"
        case .socials: "Social profiles"
        case .howWeMet: "How you met"
        case .notes: "Notes"
        case .reminders: "Reminders"
        case .timeline: "Timeline"
        case .card: "Business card"
        case .groups: "Groups"
        case .photos: "Photos together"
        }
    }
    var symbol: String {
        switch self {
        case .phones: "phone"
        case .emails: "envelope"
        case .work: "briefcase"
        case .location: "mappin.and.ellipse"
        case .dates: "calendar"
        case .socials: "at"
        case .howWeMet: "sparkles"
        case .notes: "note.text"
        case .reminders: "bell"
        case .timeline: "clock.arrow.circlepath"
        case .card: "person.text.rectangle"
        case .groups: "square.stack.3d.up"
        case .photos: "photo.on.rectangle.angled"
        }
    }
}

/// User preferences. Preferences that describe the user's data (template, circles, notifications)
/// sync through iCloud key-value storage; device-specific ones stay in UserDefaults.
@MainActor
@Observable
final class Preferences {
    static let shared = Preferences()

    private let defaults = UserDefaults.standard
    private let cloud = NSUbiquitousKeyValueStore.default
    private var observer: NSObjectProtocol?

    // Synced
    var userName: String { didSet { put(userName, "userName") } }
    var appearance: AppearanceMode { didSet { put(appearance.rawValue, "appearance") } }
    var showAccessLevels: Bool { didSet { put(showAccessLevels, "showAccessLevels") } }
    var reconnectSuggestions: Bool { didSet { put(reconnectSuggestions, "reconnectSuggestions") } }
    var dateReminders: Bool { didSet { put(dateReminders, "dateReminders"); NotificationScheduler.shared.reschedule(force: true) } }
    var reminderHour: Int { didSet { put(reminderHour, "reminderHour"); NotificationScheduler.shared.reschedule(force: true) } }
    var dateReminderLeadDays: Int { didSet { put(dateReminderLeadDays, "dateReminderLeadDays"); NotificationScheduler.shared.reschedule(force: true) } }
    var sectionOrder: [PersonSection] { didSet { put(sectionOrder.map(\.rawValue), "sectionOrder") } }
    var hiddenSections: Set<PersonSection> { didSet { put(hiddenSections.map(\.rawValue), "hiddenSections") } }
    var quickAddFields: [String] { didSet { put(quickAddFields, "quickAddFields") } }
    var postCallPrompt: Bool { didSet { put(postCallPrompt, "postCallPrompt") } }

    // Device-local
    var writeBackToContacts: Bool { didSet { defaults.set(writeBackToContacts, forKey: "writeBackToContacts") } }
    var syncNotesToContacts: Bool { didSet { defaults.set(syncNotesToContacts, forKey: "syncNotesToContacts") } }
    var propagateDeletes: Bool { didSet { defaults.set(propagateDeletes, forKey: "propagateDeletes") } }
    var recordMeetingLocation: Bool { didSet { defaults.set(recordMeetingLocation, forKey: "recordMeetingLocation") } }
    var hasOnboarded: Bool { didSet { defaults.set(hasOnboarded, forKey: "hasOnboarded") } }
    var appLock: Bool { didSet { defaults.set(appLock, forKey: "appLock") } }
    var appleUserID: String { didSet { defaults.set(appleUserID, forKey: "appleUserID") } }
    var calendarEnabled: Bool { didSet { defaults.set(calendarEnabled, forKey: "calendarEnabled") } }

    private init() {
        let cloud = NSUbiquitousKeyValueStore.default
        let defaults = UserDefaults.standard
        cloud.synchronize()
        func str(_ k: String, _ d: String) -> String { cloud.string(forKey: k) ?? defaults.string(forKey: k) ?? d }
        func bool(_ k: String, _ d: Bool) -> Bool {
            if cloud.object(forKey: k) != nil { return cloud.bool(forKey: k) }
            if defaults.object(forKey: k) != nil { return defaults.bool(forKey: k) }
            return d
        }
        func int(_ k: String, _ d: Int) -> Int {
            if let v = cloud.object(forKey: k) as? Int { return v }
            if defaults.object(forKey: k) != nil { return defaults.integer(forKey: k) }
            return d
        }
        func arr(_ k: String) -> [String]? { (cloud.array(forKey: k) as? [String]) ?? defaults.stringArray(forKey: k) }

        userName = str("userName", "")
        appearance = AppearanceMode(rawValue: str("appearance", "system")) ?? .system
        showAccessLevels = bool("showAccessLevels", true)
        reconnectSuggestions = bool("reconnectSuggestions", true)
        dateReminders = bool("dateReminders", true)
        reminderHour = int("reminderHour", 9)
        dateReminderLeadDays = int("dateReminderLeadDays", 1)
        let order = arr("sectionOrder")?.compactMap(PersonSection.init(rawValue:)) ?? []
        sectionOrder = order.isEmpty ? PersonSection.allCases : order + PersonSection.allCases.filter { !order.contains($0) }
        hiddenSections = Set(arr("hiddenSections")?.compactMap(PersonSection.init(rawValue:)) ?? [])
        quickAddFields = arr("quickAddFields") ?? ["phone", "email", "company", "metAt"]
        postCallPrompt = bool("postCallPrompt", true)

        writeBackToContacts = defaults.object(forKey: "writeBackToContacts") as? Bool ?? true
        syncNotesToContacts = defaults.bool(forKey: "syncNotesToContacts")
        propagateDeletes = defaults.object(forKey: "propagateDeletes") as? Bool ?? true
        recordMeetingLocation = defaults.object(forKey: "recordMeetingLocation") as? Bool ?? true
        hasOnboarded = defaults.bool(forKey: "hasOnboarded")
        appLock = defaults.bool(forKey: "appLock")
        appleUserID = defaults.string(forKey: "appleUserID") ?? ""
        calendarEnabled = defaults.bool(forKey: "calendarEnabled")

        observer = NotificationCenter.default.addObserver(forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification, object: cloud, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.reloadFromCloud() }
        }
    }

    private func put(_ value: Any, _ key: String) {
        defaults.set(value, forKey: key)
        cloud.set(value, forKey: key)
    }

    private func reloadFromCloud() {
        if let v = cloud.string(forKey: "userName"), v != userName { userName = v }
        if let v = cloud.string(forKey: "appearance").flatMap(AppearanceMode.init(rawValue:)), v != appearance { appearance = v }
        if cloud.object(forKey: "showAccessLevels") != nil { let v = cloud.bool(forKey: "showAccessLevels"); if v != showAccessLevels { showAccessLevels = v } }
        if let v = (cloud.array(forKey: "sectionOrder") as? [String])?.compactMap(PersonSection.init(rawValue:)), !v.isEmpty, v != sectionOrder { sectionOrder = v }
        if let v = (cloud.array(forKey: "hiddenSections") as? [String]) { let s = Set(v.compactMap(PersonSection.init(rawValue:))); if s != hiddenSections { hiddenSections = s } }
    }

    var visibleSections: [PersonSection] { sectionOrder.filter { !hiddenSections.contains($0) } }

    var syncOptions: AppleContactsSync.Options {
        .init(writeBack: writeBackToContacts, includeNotes: syncNotesToContacts, propagateDeletes: propagateDeletes)
    }
}
