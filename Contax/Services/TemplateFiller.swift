import Foundation

/// Fills `{{first}}`, `{{name}}`, `{{company}}`, `{{a.first}}`, `{{b.role}}`, `{{me.first}}` placeholders.
@MainActor
enum TemplateFiller {
    static func fill(_ template: String, person: Person? = nil, a: Person? = nil, b: Person? = nil, me: Person? = nil) -> String {
        var out = template
        func values(_ p: Person?, prefix: String) {
            guard let p else { return }
            let role = [p.jobTitle ?? "", p.organization ?? ""].filter { !$0.isEmpty }.joined(separator: " at ")
            let pairs: [String: String] = [
                "first": p.firstName,
                "last": p.familyName ?? "",
                "name": p.displayName,
                "company": p.organization ?? "",
                "title": p.jobTitle ?? "",
                "city": p.city ?? "",
                "role": role.isEmpty ? "" : " (\(role))",
            ]
            for (k, v) in pairs {
                out = out.replacingOccurrences(of: "{{\(prefix)\(k)}}", with: v)
            }
        }
        values(person, prefix: "")
        values(a, prefix: "a.")
        values(b, prefix: "b.")
        values(me, prefix: "me.")
        if me == nil {
            out = out.replacingOccurrences(of: "{{me.first}}", with: Preferences.shared.userName.components(separatedBy: " ").first ?? "")
        }
        return out
    }
}
