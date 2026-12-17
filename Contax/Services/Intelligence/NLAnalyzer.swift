import Foundation
import NaturalLanguage

/// Apple NaturalLanguage helpers — available on every supported OS, fully on-device.
enum NLAnalyzer {
    struct Entities: Equatable {
        var people: [String] = []
        var organizations: [String] = []
        var places: [String] = []
    }

    /// Named-entity recognition (people, organisations, places).
    static func entities(in text: String) -> Entities {
        var out = Entities()
        let tagger = NLTagger(tagSchemes: [.nameType])
        tagger.string = text
        let options: NLTagger.Options = [.omitPunctuation, .omitWhitespace, .joinNames]
        tagger.enumerateTags(in: text.startIndex..<text.endIndex, unit: .word, scheme: .nameType, options: options) { tag, range in
            let token = String(text[range]).trimmingCharacters(in: .whitespaces)
            guard !token.isEmpty else { return true }
            switch tag {
            case .personalName?: if !out.people.contains(token) { out.people.append(token) }
            case .organizationName?: if !out.organizations.contains(token) { out.organizations.append(token) }
            case .placeName?: if !out.places.contains(token) { out.places.append(token) }
            default: break
            }
            return true
        }
        return out
    }

    /// Dominant language of a text (for embeddings).
    static func language(of text: String) -> NLLanguage {
        NLLanguageRecognizer.dominantLanguage(for: text) ?? .english
    }

    /// Lemmatised, lowercased content words — used as a cheap semantic fallback when embeddings aren't available.
    static func keywords(in text: String) -> [String] {
        let tagger = NLTagger(tagSchemes: [.lexicalClass, .lemma])
        tagger.string = text
        var words: [String] = []
        tagger.enumerateTags(in: text.startIndex..<text.endIndex, unit: .word, scheme: .lexicalClass, options: [.omitPunctuation, .omitWhitespace]) { tag, range in
            guard let tag, [.noun, .verb, .adjective, .otherWord].contains(tag) else { return true }
            let lemma = tagger.tag(at: range.lowerBound, unit: .word, scheme: .lemma).0?.rawValue ?? String(text[range])
            let w = lemma.lowercased()
            if w.count > 2 { words.append(w) }
            return true
        }
        return words
    }
}
