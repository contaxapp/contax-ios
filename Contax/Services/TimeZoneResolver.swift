import CoreLocation
import Foundation

/// Works out a person's time zone from (in order): explicit setting, country, phone dial code.
/// For multi-zone countries the city is geocoded on device via Apple Maps.
enum TimeZoneResolver {
    struct DialCode: Decodable { let name: String; let dial_code: String; let code: String }

    static let dialCodes: [DialCode] = {
        guard let url = Bundle.main.url(forResource: "PhoneCodes", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let codes = try? JSONDecoder().decode([DialCode].self, from: data) else { return [] }
        return codes.sorted { $0.dial_code.count > $1.dial_code.count }
    }()

    /// Representative zone per country (capital / most populous). Multi-zone countries are refined by geocoding.
    static let countryZones: [String: String] = [
        "US": "America/New_York", "CA": "America/Toronto", "MX": "America/Mexico_City", "BR": "America/Sao_Paulo",
        "AR": "America/Argentina/Buenos_Aires", "CL": "America/Santiago", "CO": "America/Bogota", "PE": "America/Lima",
        "GB": "Europe/London", "IE": "Europe/Dublin", "FR": "Europe/Paris", "DE": "Europe/Berlin", "ES": "Europe/Madrid",
        "PT": "Europe/Lisbon", "IT": "Europe/Rome", "NL": "Europe/Amsterdam", "BE": "Europe/Brussels", "CH": "Europe/Zurich",
        "AT": "Europe/Vienna", "SE": "Europe/Stockholm", "NO": "Europe/Oslo", "DK": "Europe/Copenhagen", "FI": "Europe/Helsinki",
        "PL": "Europe/Warsaw", "CZ": "Europe/Prague", "GR": "Europe/Athens", "TR": "Europe/Istanbul", "RU": "Europe/Moscow",
        "UA": "Europe/Kyiv", "RO": "Europe/Bucharest", "HU": "Europe/Budapest", "IL": "Asia/Jerusalem", "AE": "Asia/Dubai",
        "SA": "Asia/Riyadh", "QA": "Asia/Qatar", "EG": "Africa/Cairo", "NG": "Africa/Lagos", "KE": "Africa/Nairobi",
        "ZA": "Africa/Johannesburg", "MA": "Africa/Casablanca", "IN": "Asia/Kolkata", "PK": "Asia/Karachi", "BD": "Asia/Dhaka",
        "LK": "Asia/Colombo", "NP": "Asia/Kathmandu", "CN": "Asia/Shanghai", "HK": "Asia/Hong_Kong", "TW": "Asia/Taipei",
        "JP": "Asia/Tokyo", "KR": "Asia/Seoul", "SG": "Asia/Singapore", "MY": "Asia/Kuala_Lumpur", "TH": "Asia/Bangkok",
        "VN": "Asia/Ho_Chi_Minh", "PH": "Asia/Manila", "ID": "Asia/Jakarta", "AU": "Australia/Sydney", "NZ": "Pacific/Auckland",
    ]

    static func countryCode(forPhone raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        var digits = trimmed.filter { $0.isNumber || $0 == "+" }
        if digits.hasPrefix("00") { digits = "+" + digits.dropFirst(2) }
        guard digits.hasPrefix("+") else { return nil }
        // "+1" is shared by US/CA and Caribbean nations; prefer US.
        if digits.hasPrefix("+1") && !dialCodes.contains(where: { $0.dial_code.count > 2 && digits.hasPrefix($0.dial_code.replacingOccurrences(of: " ", with: "")) }) {
            return "US"
        }
        // Several countries share a prefix (+44: GB, GG, JE, IM). Take the longest prefix, then prefer a country we know a zone for.
        let matches = dialCodes.filter { digits.hasPrefix($0.dial_code.replacingOccurrences(of: " ", with: "")) }
        let longest = matches.map { $0.dial_code.replacingOccurrences(of: " ", with: "").count }.max() ?? 0
        let best = matches.filter { $0.dial_code.replacingOccurrences(of: " ", with: "").count == longest }
        return (best.first { countryZones[$0.code] != nil } ?? best.first)?.code
    }

    static func timeZoneID(for person: Person) -> String {
        if let tz = person.timeZoneID, !tz.isEmpty { return tz }
        if let cc = person.countryCode, let tz = countryZones[cc.uppercased()] { return tz }
        if let country = person.country, !country.isEmpty, let cc = countryCode(forName: country), let tz = countryZones[cc] { return tz }
        for phone in person.phoneList.compactMap(\.value) {
            if let cc = countryCode(forPhone: phone), let tz = countryZones[cc] { return tz }
        }
        return ""
    }

    static func countryCode(forName name: String) -> String? {
        let lower = name.lowercased()
        for code in Locale.Region.isoRegions.map(\.identifier) {
            if Locale.current.localizedString(forRegionCode: code)?.lowercased() == lower { return code }
        }
        return dialCodes.first { $0.name.lowercased() == lower }?.code
    }

    static func timeZone(for person: Person) -> TimeZone? {
        let id = timeZoneID(for: person)
        return id.isEmpty ? nil : TimeZone(identifier: id)
    }

    /// Uses Apple's geocoder to find the zone for a city (needed for US/CA/AU/BR/RU…).
    static func geocode(city: String, country: String) async -> (TimeZone?, String?) {
        let query = [city, country].filter { !$0.isEmpty }.joined(separator: ", ")
        guard !query.isEmpty else { return (nil, nil) }
        let placemarks = try? await CLGeocoder().geocodeAddressString(query)
        let pm = placemarks?.first
        return (pm?.timeZone, pm?.isoCountryCode)
    }

    static func localTimeString(for tz: TimeZone, at date: Date = .now) -> String {
        let f = DateFormatter()
        f.timeZone = tz
        f.dateFormat = "h:mm a"
        return f.string(from: date)
    }

    static func offsetDescription(for tz: TimeZone, at date: Date = .now) -> String {
        let diff = tz.secondsFromGMT(for: date) - TimeZone.current.secondsFromGMT(for: date)
        if diff == 0 { return "same time as you" }
        let hours = Double(diff) / 3600
        let formatted = hours.truncatingRemainder(dividingBy: 1) == 0 ? String(Int(abs(hours))) : String(format: "%.1f", abs(hours))
        return "\(formatted)h \(diff > 0 ? "ahead" : "behind")"
    }
}
