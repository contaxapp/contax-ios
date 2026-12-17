import Contacts
import CryptoKit
import Foundation

enum CNKeys {
    static func keys(includeNotes: Bool) -> [CNKeyDescriptor] {
        var keys: [CNKeyDescriptor] = [
            CNContactIdentifierKey, CNContactGivenNameKey, CNContactMiddleNameKey, CNContactFamilyNameKey,
            CNContactNicknameKey, CNContactJobTitleKey, CNContactDepartmentNameKey, CNContactOrganizationNameKey,
            CNContactPostalAddressesKey, CNContactEmailAddressesKey, CNContactUrlAddressesKey,
            CNContactPhoneNumbersKey, CNContactSocialProfilesKey, CNContactBirthdayKey, CNContactDatesKey,
            CNContactPhoneticGivenNameKey, CNContactPhoneticFamilyNameKey, CNContactRelationsKey,
            CNContactImageDataAvailableKey, CNContactImageDataKey, CNContactThumbnailImageDataKey, CNContactTypeKey,
        ] as [CNKeyDescriptor]
        if includeNotes { keys.append(CNContactNoteKey as CNKeyDescriptor) }
        return keys
    }

    /// Keys for underlying (linked) cards: every synced field, no image or note data.
    static let cardKeys: [CNKeyDescriptor] = [
        CNContactIdentifierKey, CNContactGivenNameKey, CNContactMiddleNameKey, CNContactFamilyNameKey,
        CNContactNicknameKey, CNContactJobTitleKey, CNContactDepartmentNameKey, CNContactOrganizationNameKey,
        CNContactPostalAddressesKey, CNContactEmailAddressesKey, CNContactUrlAddressesKey,
        CNContactPhoneNumbersKey, CNContactSocialProfilesKey, CNContactBirthdayKey, CNContactDatesKey,
        CNContactPhoneticGivenNameKey, CNContactPhoneticFamilyNameKey, CNContactRelationsKey, CNContactTypeKey,
    ] as [CNKeyDescriptor]
}

/// Converts between Apple Contacts labels ("_$!<Mobile>!$_") and plain Contax labels ("mobile").
enum LabelMapper {
    static func plain(_ cnLabel: String?, fallback: String) -> String {
        guard let cnLabel, !cnLabel.isEmpty else { return fallback }
        return CNLabeledValue<NSString>.localizedString(forLabel: cnLabel).lowercased()
    }

    static func phoneLabel(_ plain: String) -> String {
        switch plain.lowercased() {
        case "mobile", "cell": CNLabelPhoneNumberMobile
        case "iphone": CNLabelPhoneNumberiPhone
        case "main": CNLabelPhoneNumberMain
        case "home": CNLabelHome
        case "work": CNLabelWork
        case "other": CNLabelOther
        case "home fax": CNLabelPhoneNumberHomeFax
        case "work fax": CNLabelPhoneNumberWorkFax
        case "pager": CNLabelPhoneNumberPager
        default: plain
        }
    }

    static func relationKind(_ cnLabel: String?) -> String {
        switch cnLabel {
        case CNLabelContactRelationSpouse, CNLabelContactRelationWife, CNLabelContactRelationHusband: "spouse"
        case CNLabelContactRelationPartner, CNLabelContactRelationGirlfriend, CNLabelContactRelationBoyfriend: "partner"
        case CNLabelContactRelationChild, CNLabelContactRelationSon, CNLabelContactRelationDaughter: "child"
        case CNLabelContactRelationParent, CNLabelContactRelationMother, CNLabelContactRelationFather: "parent"
        case CNLabelContactRelationSibling, CNLabelContactRelationBrother, CNLabelContactRelationSister: "sibling"
        case CNLabelContactRelationFriend: "friend"
        case CNLabelContactRelationManager: "manager"
        case CNLabelContactRelationAssistant: "assistant"
        case CNLabelContactRelationColleague: "colleague"
        default: plain(cnLabel, fallback: "other")
        }
    }

    static func cnRelationLabel(_ kind: String) -> String {
        switch kind {
        case "spouse": CNLabelContactRelationSpouse
        case "partner": CNLabelContactRelationPartner
        case "child": CNLabelContactRelationChild
        case "parent": CNLabelContactRelationParent
        case "sibling": CNLabelContactRelationSibling
        case "friend": CNLabelContactRelationFriend
        case "manager": CNLabelContactRelationManager
        case "assistant": CNLabelContactRelationAssistant
        case "colleague": CNLabelContactRelationColleague
        default: kind
        }
    }

    static func genericLabel(_ plain: String) -> String {
        switch plain.lowercased() {
        case "home": CNLabelHome
        case "work": CNLabelWork
        case "other": CNLabelOther
        case "school": CNLabelSchool
        case "icloud": CNLabelEmailiCloud
        case "anniversary": CNLabelDateAnniversary
        default: plain
        }
    }
}

extension PersonSnapshot {
    /// Builds a snapshot from an Apple Contacts record.
    init(cn c: CNContact, id: UUID = UUID(), includeNotes: Bool) {
        self.init(id: id)
        givenName = c.givenName
        middleName = c.middleName
        familyName = c.familyName
        nickname = c.nickname
        jobTitle = c.jobTitle
        department = c.departmentName
        organization = c.organizationName
        phoneticGivenName = c.phoneticGivenName
        phoneticFamilyName = c.phoneticFamilyName
        relations = c.contactRelations.map { .init(label: LabelMapper.relationKind($0.label), value: $0.value.name) }
        phones = c.phoneNumbers.map { .init(label: LabelMapper.plain($0.label, fallback: "mobile"), value: $0.value.stringValue) }
        emails = c.emailAddresses.map { .init(label: LabelMapper.plain($0.label, fallback: "home"), value: $0.value as String) }
        addresses = c.postalAddresses.map {
            let a = $0.value
            return .init(label: LabelMapper.plain($0.label, fallback: "home"), street: a.street, city: a.city, state: a.state,
                         postalCode: a.postalCode, country: a.country, isoCountryCode: a.isoCountryCode)
        }
        socials = c.socialProfiles.map {
            let s = $0.value
            return .init(service: s.service.lowercased(), username: s.username, url: s.urlString)
        } + c.urlAddresses.map { .init(service: "website", username: "", url: $0.value as String) }
        if let b = c.birthday, let m = b.month, let d = b.day {
            birthday = .init(label: "birthday", day: d, month: m, year: b.year ?? 0)
        }
        dates = c.dates.compactMap {
            let comps = $0.value as DateComponents
            guard let m = comps.month, let d = comps.day else { return nil }
            return .init(label: LabelMapper.plain($0.label, fallback: "anniversary"), day: d, month: m, year: comps.year ?? 0)
        }
        if let first = addresses.first {
            city = first.city
            region = first.state
            country = first.country
        }
        if includeNotes, c.isKeyAvailable(CNContactNoteKey), !c.note.isEmpty {
            notes = [c.note]
        }
    }

    /// Writes this snapshot's fields onto a mutable Apple Contacts record.
    func write(to m: CNMutableContact, includeNotes: Bool, noteText: String?) {
        m.givenName = givenName
        m.middleName = middleName
        m.familyName = familyName
        m.nickname = nickname
        m.jobTitle = jobTitle
        m.departmentName = department
        m.organizationName = organization
        m.phoneticGivenName = phoneticGivenName
        m.phoneticFamilyName = phoneticFamilyName
        m.contactRelations = relations.map { CNLabeledValue(label: LabelMapper.cnRelationLabel($0.label), value: CNContactRelation(name: $0.value)) }
        m.phoneNumbers = phones.map { CNLabeledValue(label: LabelMapper.phoneLabel($0.label), value: CNPhoneNumber(stringValue: $0.value)) }
        m.emailAddresses = emails.map { CNLabeledValue(label: LabelMapper.genericLabel($0.label), value: $0.value as NSString) }
        m.postalAddresses = addresses.map { a in
            let pa = CNMutablePostalAddress()
            pa.street = a.street; pa.city = a.city; pa.state = a.state
            pa.postalCode = a.postalCode; pa.country = a.country; pa.isoCountryCode = a.isoCountryCode
            return CNLabeledValue(label: LabelMapper.genericLabel(a.label), value: pa as CNPostalAddress)
        }
        m.urlAddresses = socials.filter { $0.service == "website" }.map { CNLabeledValue(label: CNLabelURLAddressHomePage, value: $0.url as NSString) }
        m.socialProfiles = socials.filter { $0.service != "website" }.map {
            CNLabeledValue(label: nil, value: CNSocialProfile(urlString: $0.url, username: $0.username, userIdentifier: nil, service: $0.service.capitalized))
        }
        if let b = birthday {
            var dc = DateComponents(month: b.month, day: b.day)
            if b.year > 0 { dc.year = b.year }
            m.birthday = dc
        } else {
            m.birthday = nil
        }
        m.dates = dates.map {
            var dc = DateComponents(month: $0.month, day: $0.day)
            if $0.year > 0 { dc.year = $0.year }
            return CNLabeledValue(label: LabelMapper.genericLabel($0.label), value: dc as NSDateComponents)
        }
        if includeNotes, let noteText { m.note = noteText }
    }

    /// Stable fingerprint of the fields both systems share.
    func syncHash(photo: Data?, includeNotes: Bool) -> String {
        var copy = self
        copy.id = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!
        copy.groups = []
        copy.metAt = ""
        copy.metEvent = ""
        copy.city = ""
        copy.region = ""
        copy.country = ""
        if !includeNotes { copy.notes = [] }
        // Order-insensitive phone/email comparisons avoid churn from reordering.
        copy.phones = copy.phones.map { .init(label: $0.label, value: PhoneNormalizer.normalize($0.value)) }.sorted { $0.value < $1.value }
        copy.emails = copy.emails.map { .init(label: $0.label, value: $0.value.lowercased()) }.sorted { $0.value < $1.value }
        copy.socials = copy.socials.sorted { $0.url < $1.url }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var hasher = SHA256()
        hasher.update(data: (try? encoder.encode(copy)) ?? Data())
        if let photo { hasher.update(data: Data(SHA256.hash(data: photo))) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
