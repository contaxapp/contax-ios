import Foundation

/// Finds likely duplicate people. Pairs are linked when they share a phone number or email
/// or have the same full name; linked pairs are clustered with union-find.
enum DuplicateDetector {
    struct Group: Identifiable {
        let id = UUID()
        let people: [Person]
        let confidence: Double
        let reasons: [String]
    }

    static func findDuplicates(in people: [Person]) -> [Group] {
        let n = people.count
        guard n > 1 else { return [] }
        var parent = Array(0..<n)
        func find(_ x: Int) -> Int { var x = x; while parent[x] != x { parent[x] = parent[parent[x]]; x = parent[x] }; return x }
        func union(_ a: Int, _ b: Int) { let ra = find(a), rb = find(b); if ra != rb { parent[rb] = ra } }

        var phoneIdx: [String: [Int]] = [:]
        var emailIdx: [String: [Int]] = [:]
        var nameIdx: [String: [Int]] = [:]
        for (i, p) in people.enumerated() {
            for ph in Set(p.phoneList.compactMap(\.value).map(PhoneNormalizer.normalize)) where ph.count >= 7 { phoneIdx[ph, default: []].append(i) }
            for em in Set(p.emailList.compactMap { $0.value?.lowercased() }) where em.contains("@") { emailIdx[em, default: []].append(i) }
            let key = ContactMatcher.nameKey(p.givenName ?? "", p.familyName ?? "")
            if key.contains(" ") { nameIdx[key, default: []].append(i) }
        }
        var pairReasons: [Set<Int>: Set<String>] = [:]
        for (_, idx) in phoneIdx where idx.count > 1 { for i in idx.dropFirst() { union(idx[0], i); pairReasons[[idx[0], i], default: []].insert("Same phone") } }
        for (_, idx) in emailIdx where idx.count > 1 { for i in idx.dropFirst() { union(idx[0], i); pairReasons[[idx[0], i], default: []].insert("Same email") } }
        for (_, idx) in nameIdx where idx.count > 1 { for i in idx.dropFirst() { union(idx[0], i); pairReasons[[idx[0], i], default: []].insert("Same name") } }

        var clusters: [Int: [Int]] = [:]
        for i in 0..<n { clusters[find(i), default: []].append(i) }
        return clusters.values.filter { $0.count > 1 }.map { idx in
            let members = idx.map { people[$0] }
            let reasons = pairReasons.filter { $0.key.isSubset(of: Set(idx)) }.values.reduce(into: Set<String>()) { $0.formUnion($1) }
            let names = Set(members.map { ContactMatcher.nameKey($0.givenName ?? "", $0.familyName ?? "") })
            let sharedPoint = reasons.contains("Same phone") || reasons.contains("Same email")
            let confidence: Double
            if sharedPoint && names.count == 1 { confidence = 0.98 }
            else if sharedPoint { confidence = 0.7 }
            else if members.contains(where: { $0.phoneList.isEmpty && $0.emailList.isEmpty }) { confidence = 0.75 }
            else { confidence = 0.55 }
            return Group(people: members.sorted { $0.completeness.score > $1.completeness.score }, confidence: confidence, reasons: reasons.sorted())
        }
        .sorted { $0.confidence > $1.confidence }
    }
}
