import CoreData
import SwiftUI

/// A detected hygiene problem with a one-tap fix.
struct CleanupIssue: Identifiable {
    enum Kind: String, CaseIterable {
        case countryCode, nameCase, duplicateValues, misplaced, numberOnly, empty, stale

        var title: String {
            switch self {
            case .countryCode: "Missing country codes"
            case .nameCase: "Names in odd capitalisation"
            case .duplicateValues: "Repeated numbers or emails"
            case .misplaced: "Details in the name field"
            case .numberOnly: "Number-only contacts"
            case .empty: "Empty contacts"
            case .stale: "Long-forgotten contacts"
            }
        }
        var symbol: String {
            switch self {
            case .countryCode: "globe"
            case .nameCase: "textformat"
            case .duplicateValues: "square.on.square"
            case .misplaced: "arrow.left.arrow.right"
            case .numberOnly: "number"
            case .empty: "person.crop.circle.badge.questionmark"
            case .stale: "archivebox"
            }
        }
        var fixTitle: String {
            switch self {
            case .countryCode: "Add code"
            case .nameCase: "Fix"
            case .duplicateValues: "Remove repeats"
            case .misplaced: "Move"
            case .numberOnly: "Mark"
            case .empty: "Delete"
            case .stale: "Archive"
            }
        }
        var explanation: String {
            switch self {
            case .countryCode: "Numbers without a country code break when you travel, and can't show local time."
            case .nameCase: "ALL CAPS or all-lowercase names, usually from old SIM imports."
            case .duplicateValues: "The same number or email saved twice on one person."
            case .misplaced: "An email or phone number typed into the name."
            case .numberOnly: "No name, only a number. Contax marks these as anonymous so they stay out of your way."
            case .empty: "No name and no way to reach them."
            case .stale: "No contact in over 3 years and very few details. Archived people can be restored."
            }
        }
    }

    let id = UUID()
    let kind: Kind
    let personID: NSManagedObjectID
    let name: String
    let detail: String
}

enum CleanupEngine {
    static var regionDialCode: String? {
        guard let region = Locale.current.region?.identifier else { return nil }
        return TimeZoneResolver.dialCodes.first { $0.code == region }?.dial_code.filter(\.isNumber)
    }

    static func scan(_ people: [Person]) -> [CleanupIssue] {
        var out: [CleanupIssue] = []
        for p in people {
            let name = p.displayName
            let given = p.givenName ?? "", family = p.familyName ?? ""
            let hasName = !given.isEmpty || !family.isEmpty || !(p.nickname ?? "").isEmpty || !(p.organization ?? "").isEmpty
            let phones = p.phoneList.compactMap(\.value)
            let emails = p.emailList.compactMap(\.value)

            if !hasName && phones.isEmpty && emails.isEmpty {
                out.append(.init(kind: .empty, personID: p.objectID, name: "Empty contact", detail: "Created \((p.createdAt ?? .now).formatted(date: .abbreviated, time: .omitted))"))
                continue
            }
            if given.contains("@") || family.contains("@") || isMostlyDigits(given) || isMostlyDigits(family) {
                out.append(.init(kind: .misplaced, personID: p.objectID, name: name, detail: "\(given) \(family)".trimmingCharacters(in: .whitespaces)))
            } else if needsCaseFix(given) || needsCaseFix(family) {
                out.append(.init(kind: .nameCase, personID: p.objectID, name: name, detail: "→ \(properCase(given)) \(properCase(family))".trimmingCharacters(in: .whitespaces)))
            }
            if !hasName && !phones.isEmpty && !p.isAnonymous {
                out.append(.init(kind: .numberOnly, personID: p.objectID, name: phones[0], detail: "No name"))
            }
            let missing = phones.filter(missingCountryCode)
            if !missing.isEmpty, regionDialCode != nil {
                out.append(.init(kind: .countryCode, personID: p.objectID, name: name, detail: missing.joined(separator: ", ")))
            }
            let normPhones = phones.map(PhoneNormalizer.normalize)
            let normEmails = emails.map { $0.lowercased() }
            if Set(normPhones).count < normPhones.count || Set(normEmails).count < normEmails.count {
                out.append(.init(kind: .duplicateValues, personID: p.objectID, name: name, detail: "\(normPhones.count + normEmails.count - Set(normPhones).count - Set(normEmails).count) repeated"))
            }
            if p.daysSinceTouch > 365 * 3, p.completeness.score < 0.35, !p.isFavorite, p.accessLevel == nil {
                out.append(.init(kind: .stale, personID: p.objectID, name: name, detail: p.hasLoggedContact ? "Last contact \(ReconnectEngine.humanDuration(days: p.daysSinceTouch).lowercased()) ago" : "No contact ever logged"))
            }
        }
        return out
    }

    static func isMostlyDigits(_ s: String) -> Bool {
        let digits = s.filter(\.isNumber).count
        return digits >= 6 && Double(digits) / Double(max(s.count, 1)) > 0.6
    }

    static func needsCaseFix(_ s: String) -> Bool {
        guard s.count > 1, s.rangeOfCharacter(from: .letters) != nil else { return false }
        return s == s.uppercased() || s == s.lowercased()
    }

    static func properCase(_ s: String) -> String {
        guard needsCaseFix(s) else { return s }
        return s.lowercased().split(separator: " ").map { word in
            word.split(separator: "-").map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: "-")
        }.joined(separator: " ")
    }

    static func missingCountryCode(_ raw: String) -> Bool {
        let t = raw.trimmingCharacters(in: .whitespaces)
        return !t.hasPrefix("+") && !t.hasPrefix("00") && t.filter(\.isNumber).count >= 7
    }

    /// Applies the fix. Returns true if the person was deleted.
    @MainActor
    @discardableResult
    static func fix(_ issue: CleanupIssue, in ctx: NSManagedObjectContext) -> Bool {
        guard let p = try? ctx.existingObject(with: issue.personID) as? Person, !p.isDeleted else { return false }
        if issue.kind == .empty {
            ctx.delete(p)
            return true
        }
        let before = p.snapshot()
        switch issue.kind {
        case .countryCode:
            guard let dial = regionDialCode else { break }
            for phone in p.phoneList where missingCountryCode(phone.value ?? "") {
                var digits = (phone.value ?? "").filter(\.isNumber)
                if digits.hasPrefix("0") { digits.removeFirst() }
                phone.value = "+\(dial) \(digits)"
            }
        case .nameCase:
            p.givenName = properCase(p.givenName ?? "")
            p.familyName = properCase(p.familyName ?? "")
        case .duplicateValues:
            var seenP = Set<String>()
            for phone in p.phoneList where !seenP.insert(PhoneNormalizer.normalize(phone.value ?? "")).inserted { ctx.delete(phone) }
            var seenE = Set<String>()
            for email in p.emailList where !seenE.insert((email.value ?? "").lowercased()).inserted { ctx.delete(email) }
        case .misplaced:
            for kp in [\Person.givenName, \Person.familyName] {
                let v = p[keyPath: kp] ?? ""
                if v.contains("@") {
                    let e = EmailAddress(context: ctx); e.label = "home"; e.value = v.trimmingCharacters(in: .whitespaces)
                    e.sortIndex = Int16(p.emailList.count); e.person = p
                    p[keyPath: kp] = ""
                } else if isMostlyDigits(v) {
                    let ph = PhoneNumber(context: ctx); ph.label = "mobile"; ph.value = v.trimmingCharacters(in: .whitespaces)
                    ph.sortIndex = Int16(p.phoneList.count); ph.person = p
                    p[keyPath: kp] = ""
                }
            }
        case .numberOnly:
            p.isAnonymous = true
        case .stale:
            p.isArchived = true
        case .empty:
            break
        }
        p.modifiedAt = .now
        DataStore.recordRevision(for: p, previous: before, summary: "Cleanup: \(issue.kind.title.lowercased())")
        return false
    }
}

/// Contact hygiene: find and fix messy data in a couple of taps.
struct CleanupView: View {
    @Environment(\.managedObjectContext) private var ctx
    @Environment(AppRouter.self) private var router
    @Environment(PremiumStore.self) private var premium

    @FetchRequest(sortDescriptors: [], predicate: DataStore.activePeoplePredicate)
    private var people: FetchedResults<Person>

    @State private var issues: [CleanupIssue] = []
    @State private var scanned = false
    @State private var fixedCount = 0

    private var grouped: [(CleanupIssue.Kind, [CleanupIssue])] {
        CleanupIssue.Kind.allCases.compactMap { k in
            let list = issues.filter { $0.kind == k }
            return list.isEmpty ? nil : (k, list)
        }
    }

    var body: some View {
        List {
            Section {
                HStack(spacing: 14) {
                    ZStack {
                        Circle().fill(issues.isEmpty ? Color.green.opacity(0.15) : Color.orange.opacity(0.15))
                        Image(systemName: issues.isEmpty ? "checkmark.seal.fill" : "wand.and.stars")
                            .font(.title2)
                            .foregroundStyle(issues.isEmpty ? .green : .orange)
                            .symbolEffect(.bounce, value: fixedCount)
                    }
                    .frame(width: 52, height: 52)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(issues.isEmpty ? (scanned ? "Spotless" : "Checking…") : "\(issues.count) things to tidy")
                            .font(.headline).contentTransition(.numericText())
                        Text(issues.isEmpty ? "Your contacts are in great shape." : "Every fix is saved in each person's history.")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)
                if !issues.isEmpty {
                    Button {
                        fixAll()
                    } label: {
                        Label("Fix all", systemImage: "sparkles").frame(maxWidth: .infinity)
                    }
                    .prominentButtonStyle()
                    .controlSize(.large)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
                }
            }

            ForEach(grouped, id: \.0) { kind, list in
                Section {
                    ForEach(list) { issue in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(issue.name).font(.body.weight(.medium)).lineLimit(1)
                                Text(issue.detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            }
                            Spacer()
                            Button(kind.fixTitle) { fix(issue) }
                                .glassButtonStyle()
                                .controlSize(.small)
                        }
                        .contentShape(Rectangle())
                        .onTapGesture { router.push(.person(issue.personID)) }
                        .swipeActions { Button(kind.fixTitle) { fix(issue) }.tint(kind == .empty ? .red : .accentColor) }
                    }
                    if list.count > 1 {
                        Button("\(kind.fixTitle) all \(list.count)") { list.forEach(fix) }
                            .font(.subheadline.weight(.medium))
                    }
                } header: {
                    Label(kind.title, systemImage: kind.symbol)
                } footer: {
                    Text(kind.explanation)
                }
            }

            Section {
                Button {
                    router.requirePremium(.duplicates) { router.push(.duplicates) }
                } label: {
                    HStack {
                        Label("Find duplicate people", systemImage: "person.2.badge.gearshape.fill")
                        Spacer()
                        if !premium.isPremium { PremiumBadge() }
                    }
                }
                Button { router.push(.archived) } label: {
                    Label("Archived & expiring", systemImage: "archivebox")
                }
            }
        }
        .navigationTitle("Clean Up")
        .animation(.default, value: issues.map(\.id))
        .sensoryFeedback(.success, trigger: fixedCount)
        .task { rescan() }
        .refreshable { rescan() }
    }

    private func rescan() {
        issues = CleanupEngine.scan(Array(people))
        scanned = true
    }

    private func fix(_ issue: CleanupIssue) {
        CleanupEngine.fix(issue, in: ctx)
        ctx.saveIfNeeded()
        fixedCount += 1
        withAnimation { issues.removeAll { $0.id == issue.id } }
    }

    private func fixAll() {
        let all = issues
        for issue in all { CleanupEngine.fix(issue, in: ctx) }
        ctx.saveIfNeeded()
        fixedCount += 1
        router.show(toast: "Tidied \(all.count) things")
        rescan()
    }
}
