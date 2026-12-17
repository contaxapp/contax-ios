import CoreData
import SwiftUI
import TipKit

/// Contax's signature search: fuzzy free text across every field, refined with query tokens
/// (`#Boston`, `$Acme`, `!Family`, `@climbing`, `met:"Code Conf"`) that can be typed or tapped.
struct SearchView: View {
    @Environment(AppRouter.self) private var router
    @Environment(\.managedObjectContext) private var ctx

    @FetchRequest(sortDescriptors: [NSSortDescriptor(key: "givenName", ascending: true)], predicate: DataStore.activePeoplePredicate)
    private var people: FetchedResults<Person>

    @FetchRequest(fetchRequest: SearchView.recentlyViewedRequest) private var recentlyViewed: FetchedResults<Person>
    @FetchRequest(fetchRequest: SearchView.recentlyAddedRequest) private var recentlyAdded: FetchedResults<Person>

    @AppStorage("recentSearchQueries") private var recentData = Data()

    @State private var tokens: [SearchToken] = []
    @State private var suggestedTokens: [SearchToken] = []
    @State private var docs: [SearchDocument] = []
    @State private var docsVersion = 0
    @State private var results: [SearchResult] = []
    @State private var activeField: SearchField?
    @State private var fieldSuggestions: [String] = []
    @State private var addedFilter: AddedFilter?
    @State private var interpreting = false
    @State private var interpretation: MemoryInterpretation?
    @State private var staleDays: Int?
    @State private var askQuestion = ""
    @State private var askAnswer: Intelligent<AskContax.Answer>?
    /// The user asked to look beyond their contacts for the current query.
    @State private var webRequested = false
    /// Filters understood from a question ("who do I know at Stripe?"). Used for results without
    /// rewriting what the user typed.
    @State private var questionQuery: SearchQuery?
    @State private var questionAdded: AddedFilter?
    @State private var dismissedAnswerFor: String?
    @Namespace private var zoom
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("searchResultSort") private var sortRaw = ResultSort.relevance.rawValue

    static let chipFields: [SearchField] = [.location, .company, .group, .notes, .met, .title]

    static var recentlyViewedRequest: NSFetchRequest<Person> {
        let r = Person.fetchRequest()
        r.predicate = NSPredicate(format: "isMe == NO AND isArchived == NO AND lastViewedAt != nil")
        r.sortDescriptors = [NSSortDescriptor(key: "lastViewedAt", ascending: false)]
        r.fetchLimit = 10
        return r
    }

    static var recentlyAddedRequest: NSFetchRequest<Person> {
        let r = Person.fetchRequest()
        // Only people whose "date added" is real (not synthetic for pre-Contax contacts).
        r.predicate = NSPredicate(format: "isMe == NO AND isArchived == NO AND addedDateSource != %d", AddedDateSource.estimated.rawValue)
        r.sortDescriptors = [NSSortDescriptor(key: "createdAt", ascending: false)]
        r.fetchLimit = 6
        return r
    }

    /// Search text with any `added:` part removed (handled locally, not by SearchEngine).
    private var text: String { AddedFilter.extract(from: router.searchText).text }
    /// `added:` filter from a chip, or still being typed in the field.
    private var effectiveAddedFilter: AddedFilter? { addedFilter ?? AddedFilter.extract(from: router.searchText).filter }
    private var trimmedText: String { text.trimmingCharacters(in: .whitespaces) }
    /// What we send to web search: typed text plus token values in natural phrasing ("at Stripe", "in London").
    private var webQueryText: String {
        // For questions, search the web for what we understood ("people at Stripe"), not the sentence.
        if isQuestion, let qq = questionQuery {
            let understood = qq.tokens.map { t -> String in
                switch t.field {
                case .company: "at \(t.value)"
                case .location: "in \(t.value)"
                case .met: "met at \(t.value)"
                default: t.value
                }
            }
            let joined = (qq.freeText + understood).joined(separator: " ")
            if !joined.isEmpty { return qq.freeText.isEmpty ? "people " + joined : joined }
        }
        let parts = query.tokens.map { t -> String in
            switch t.field {
            case .company: "at \(t.value)"
            case .location: "in \(t.value)"
            case .title: t.value
            case .met: "met at \(t.value)"
            default: t.value
            }
        }
        let typed = trimmedText.replacingOccurrences(of: #"[#$!@]\S+"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        let joined = ([typed] + parts).filter { !$0.isEmpty }.joined(separator: " ")
        // Token-only queries read better as "people at Stripe" than "at Stripe".
        return typed.isEmpty && (joined.hasPrefix("at ") || joined.hasPrefix("in ")) ? "people " + joined : joined
    }
    private var query: SearchQuery { SearchQuery.parse(text, extraTokens: tokens) }
    /// The query that actually drives results: the understood question if there is one.
    private var effectiveQuery: SearchQuery { questionQuery ?? query }
    private var isQuestion: Bool { Self.looksLikeQuestion(router.searchText) }
    private var showsAnswer: Bool { isQuestion && !askQuestion.isEmpty && dismissedAnswerFor != askQuestion }
    private var sort: ResultSort { ResultSort(rawValue: sortRaw) ?? .relevance }
    private var hasQuery: Bool { !query.isEmpty || effectiveAddedFilter != nil || staleDays != nil }
    private var canSearchWeb: Bool { webQueryText.count >= 3 }
    /// Offer the web up top only when contacts can't answer: no matches, or a couple with no name hit.
    private var promoteWeb: Bool {
        results.isEmpty || (results.count <= 2 && !results.contains { $0.matchedFields.contains(.name) })
    }
    private var queryKey: String {
        router.searchText + "|" + tokens.map { "\($0.field.rawValue)=\($0.value)" }.joined(separator: ",")
            + "|\(effectiveAddedFilter?.label ?? "")|\(staleDays ?? -1)|\(sortRaw)|\(docs.count)-\(docsVersion)"
            + "|\(questionQuery.map { $0.freeText.joined() + $0.tokens.map(\.value).joined() } ?? "")"
    }

    private var recentSearches: [String] {
        (try? JSONDecoder().decode([String].self, from: recentData)) ?? []
    }

    var body: some View {
        @Bindable var router = router
        List {
            // Optional refinements: compact token chips under the field.
            Section {
                fieldChips
                    .tourAnchor(.searchTab)
                    .listRowInsets(EdgeInsets(top: 2, leading: 0, bottom: 2, trailing: 0))
                    .listRowBackground(Color.clear)
                    .popoverTip(SearchTokensTip())
                ContactAccessBanner()
            }

            if let field = activeField {
                autocompleteSection(for: field)
            }

            if !hasQuery {
                if activeField == nil { emptyState }
            } else {
                // Questions get an answer above the results — no mode to switch.
                if showsAnswer {
                    AskContaxCard(question: askQuestion, answer: askAnswer) { dismissedAnswerFor = askQuestion }
                }
                if isQuestion, let interpretation, !interpretation.isEmpty {
                    interpretationBanner(interpretation)
                }
                // Few matches: offer the web prominently, right away.
                if promoteWeb, canSearchWeb, !webRequested, !interpreting {
                    webRow(prominent: true)
                }

                if interpreting && results.isEmpty {
                    Section { HStack { ProgressView(); Text("Thinking about who you mean…").foregroundStyle(.secondary) } }
                } else if results.isEmpty {
                    Section {
                        ContentUnavailableView {
                            Label("No one in your contacts", systemImage: "person.crop.circle.badge.questionmark")
                        } description: {
                            Text("Try fewer words or remove a filter. Search is forgiving of typos.")
                        }
                    }
                } else {
                    Section {
                        ForEach(results) { r in
                            ZoomLink(id: r.person.objectID, namespace: zoom) {
                                PersonDetailView(person: r.person)
                                    .onAppear { rememberCurrentSearch() }
                            } label: {
                                ResultRow(result: r)
                            }
                        }
                    } header: {
                        HStack {
                            Text(results.count == 1 ? "1 person" : "\(results.count) people")
                            Spacer()
                            sortMenu
                        }
                    }
                }

                RelatedPeopleSection(query: interpretation?.question ?? trimmedText, excluding: Set(results.map(\.person.objectID)))

                if webRequested {
                    WebPeopleSection(query: webQueryText)
                } else if !promoteWeb, canSearchWeb {
                    webRow(prominent: false)
                }
            }
        }
        .listStyle(.insetGrouped)
        .listSectionSpacing(.compact)
        .animation(reduceMotion ? nil : .spring(duration: 0.35), value: showsAnswer)
        .animation(reduceMotion ? nil : .spring(duration: 0.35), value: results.count)
        .sensoryFeedback(.selection, trigger: tokens.count)
        .sensoryFeedback(.success, trigger: interpretation)
        .navigationTitle("Search")
        .searchable(text: $router.searchText, tokens: $tokens, suggestedTokens: $suggestedTokens,
                    prompt: Text("Search people, or ask a question")) { token in
            Label(token.value, systemImage: token.field.symbol)
        }
        .autocorrectionDisabled()
        .textInputAutocapitalization(.never)
        .onSubmit(of: .search) {
            if isQuestion {
                answer(router.searchText)          // Return answers right away (no debounce)
            } else {
                convertTypedTokens(force: true)
            }
            rememberCurrentSearch()
        }
        .onChange(of: router.searchText) { _, newValue in
            if !Self.looksLikeQuestion(newValue) {
                convertTypedTokens(force: false)
                clearQuestion()
            }
        }
        .onChange(of: webQueryText) { _, _ in webRequested = false }
        .onChange(of: tokens.isEmpty && router.searchText.isEmpty && addedFilter == nil && staleDays == nil) { _, cleared in
            if cleared { clearQuestion(); webRequested = false }
        }
        .task(id: router.searchText) {
            // Questions are answered as you type, after a short pause.
            guard Self.looksLikeQuestion(router.searchText) else { return }
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled else { return }
            answer(router.searchText)
        }
        // Rebuild the search documents only when data actually changed (a saved edit, an import, a CloudKit
        // merge). Listening to every objects-did-change rebuilt all 2,000+ documents (and the semantic index)
        // on the main thread after unrelated changes: opening a person, view-only refreshes, even while
        // this tab wasn't on screen.
        .onReceive(NotificationCenter.default.publisher(for: DataGeneration.didChange)) { _ in
            docsVersion &+= 1
        }
        .task(id: docsVersion) {
            if !docs.isEmpty { try? await Task.sleep(for: .milliseconds(400)) }
            guard !Task.isCancelled else { return }
            let interval = Perf.begin("Search.rebuildDocs")
            docs = people.map(SearchDocument.init)
            SemanticIndex.shared.refresh(people: Array(people))
            Perf.end(interval, "\(docs.count) docs")
        }
        .task(id: queryKey) {
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            recompute()
        }
    }

    // MARK: Chips & autocomplete

    private var fieldChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                addedChip
                ForEach(Self.chipFields) { f in
                    Button {
                        tapChip(f)
                    } label: {
                        Chip(title: f.title, symbol: f.symbol, selected: activeField == f)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(trimmedText.isEmpty ? "Filter by \(f.title)" : "Search \(f.title) for \(trimmedText)")
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 2)
        }
    }

    @ViewBuilder
    private func autocompleteSection(for field: SearchField) -> some View {
        Section {
            if fieldSuggestions.isEmpty {
                if trimmedText.isEmpty {
                    Text("Type a \(field.title.lowercased()) and tap \(field.title) again").foregroundStyle(.secondary)
                } else {
                    Button {
                        addToken(field, trimmedText)
                    } label: {
                        Label("\(field.title): “\(trimmedText)”", systemImage: field.symbol)
                    }
                }
            } else {
                ForEach(fieldSuggestions, id: \.self) { value in
                    Button {
                        addToken(field, value)
                    } label: {
                        Label(value, systemImage: field.symbol).foregroundStyle(.primary)
                    }
                }
            }
        } header: {
            HStack {
                Text(field.title)
                Spacer()
                Button("Close") { activeField = nil }.font(.caption.weight(.semibold)).textCase(nil)
            }
        }
    }

    // MARK: Questions

    /// Heuristic intent detection: questions get an Ask Contax answer above the results.
    static func looksLikeQuestion(_ raw: String) -> Bool {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard t.count >= 4 else { return false }
        if t.contains("?") { return true }
        let starters = ["who ", "who's", "what ", "which ", "where ", "when ", "how ", "should ", "find me", "anyone ", "show me", "people who", "people i "]
        if starters.contains(where: { t.hasPrefix($0) }) { return true }
        let words = t.split(separator: " ")
        let verbs: Set<Substring> = ["know", "knows", "met", "meet", "work", "works", "worked", "talked", "haven't", "live", "lives", "loves", "introduced"]
        return words.count >= 5 && words.contains(where: { verbs.contains($0) })
    }

    @ViewBuilder
    private func webRow(prominent: Bool) -> some View {
        Section {
            Button {
                withAnimation(reduceMotion ? nil : .spring(duration: 0.35)) { webRequested = true }
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "globe").font(prominent ? .title3 : .body).foregroundStyle(.tint)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Search the web for “\(webQueryText)”").foregroundStyle(.tint).lineLimit(2)
                        if prominent {
                            Text("Find people who aren't in your contacts yet.").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 0)
                    if !PremiumStore.shared.isPremium { PremiumBadge() }
                }
                .padding(.vertical, prominent ? 6 : 0)
            }
            .accessibilityHint("Searches public profiles beyond your contacts")
        }
    }

    private func interpretationBanner(_ i: MemoryInterpretation) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                Label("Understood as", systemImage: i.usedModel ? "apple.intelligence" : "sparkles")
                    .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                FlowLayout(spacing: 6) {
                    ForEach(i.tokens) { t in
                        Chip(title: t.value, symbol: t.field.symbol)
                    }
                    ForEach(i.keywords, id: \.self) { k in
                        Chip(title: k, symbol: "text.magnifyingglass")
                    }
                    if let f = i.added {
                        Chip(title: f.label, symbol: "calendar.badge.clock")
                    }
                    if let d = staleDays {
                        Button {
                            withAnimation { staleDays = nil }
                        } label: {
                            Chip(title: "Not in touch \(ReconnectEngine.humanDuration(days: d).lowercased())+", symbol: "hourglass", selected: true)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Remove not-in-touch filter")
                    }
                }
            }
            .padding(.vertical, 2)
        }
    }

    /// Answers a question: Ask Contax writes the answer; the interpreter turns it into filters for the results.
    private func answer(_ question: String) {
        let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, q != askQuestion || askAnswer == nil, !interpreting else { return }
        interpreting = true
        askQuestion = q
        askAnswer = nil
        dismissedAnswerFor = nil
        let everyone = Array(people)
        let vocab = MemoryVocabulary(people: everyone)
        Task {
            let a = await AskContax.answer(q, people: everyone)
            guard askQuestion == q else { return }
            askAnswer = a
            // VoiceOver: read the answer when it arrives.
            AccessibilityNotification.Announcement(a.value.text).post()
        }
        Task {
            let result = await MemoryInterpreter.interpret(q, vocabulary: vocab)
            guard askQuestion == q else { interpreting = false; return }
            withAnimation(reduceMotion ? nil : .spring(duration: 0.4)) {
                var qq = SearchQuery(tokens: result.tokens)
                qq.freeText = result.keywords.map(\.folded).filter { !$0.isEmpty }
                questionQuery = qq.isEmpty ? nil : qq
                questionAdded = result.added
                staleDays = result.notContactedForDays
                interpretation = result
                interpreting = false
            }
        }
    }

    private func clearQuestion() {
        guard questionQuery != nil || !askQuestion.isEmpty || interpretation != nil else { return }
        questionQuery = nil
        questionAdded = nil
        staleDays = nil
        interpretation = nil
        askQuestion = ""
        askAnswer = nil
        interpreting = false
    }

    // MARK: Date added & sorting

    @ViewBuilder
    private var addedChip: some View {
        if let f = addedFilter {
            Button {
                withAnimation { addedFilter = nil }
            } label: {
                HStack(spacing: 4) {
                    Chip(title: f.label, symbol: "calendar.badge.clock", selected: true)
                }
                .overlay(alignment: .topTrailing) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.white, .secondary)
                        .offset(x: 4, y: -4)
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Remove filter \(f.label)")
        } else {
            Menu {
                ForEach(AddedFilter.presets, id: \.label) { preset in
                    Button(preset.label) { withAnimation { addedFilter = preset } }
                }
            } label: {
                Chip(title: "Date added", symbol: "calendar.badge.clock")
            }
            .accessibilityLabel("Filter by date added")
        }
    }

    private var sortMenu: some View {
        Menu {
            Picker("Sort by", selection: $sortRaw) {
                ForEach(ResultSort.allCases) { Label($0.title, systemImage: $0.symbol).tag($0.rawValue) }
            }
        } label: {
            Label(sort.title, systemImage: "arrow.up.arrow.down")
                .font(.caption.weight(.semibold))
        }
        .textCase(nil)
        .accessibilityLabel("Sort results, currently \(sort.title)")
    }

    // MARK: Empty state

    @ViewBuilder
    private var emptyState: some View {
        if !recentSearches.isEmpty {
            Section {
                ForEach(recentSearches, id: \.self) { s in
                    Button {
                        apply(recent: s)
                    } label: {
                        Label(s, systemImage: "clock.arrow.circlepath").foregroundStyle(.primary)
                    }
                }
            } header: {
                HStack {
                    Text("Recent searches")
                    Spacer()
                    Button("Clear") { recentData = Data() }.font(.caption.weight(.semibold)).textCase(nil)
                }
            }
        }

        if !recentlyViewed.isEmpty {
            Section("Recently viewed") {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 16) {
                        ForEach(recentlyViewed) { p in
                            NavigationLink(value: Route.person(p.objectID)) {
                                VStack(spacing: 6) {
                                    AvatarView(person: p, size: 56)
                                    Text(p.firstName).font(.caption).foregroundStyle(.primary).lineLimit(1)
                                }
                                .frame(width: 64)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }

        if !recentlyAdded.isEmpty {
            Section("Recently added") {
                ForEach(recentlyAdded.filter(\.isAddedDateKnown)) { p in
                    NavigationLink(value: Route.person(p.objectID)) {
                        PersonRow(person: p, detail: addedDetail(p))
                    }
                }
            }
        }

        Section {
            Button { router.searchText = recentlyViewed.first?.firstName ?? "Priya" } label: {
                Label("Search a name: “\(recentlyViewed.first?.firstName ?? "Priya")”", systemImage: "magnifyingglass").foregroundStyle(.primary)
            }
            ForEach(MemoryInterpreter.examples.prefix(3), id: \.self) { example in
                Button { router.searchText = example; answer(example) } label: {
                    Label(example, systemImage: "sparkles").foregroundStyle(.primary)
                }
            }
        } header: {
            Text("Try")
        } footer: {
            Text("Type a name to find someone, or ask a question in your own words — Contax answers it.")
        }

        Section {
            SearchTipsCard { example in apply(recent: example) }
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
        }
    }

    private func addedDetail(_ p: Person) -> String {
        let added = p.isAddedDateKnown ? (p.createdAt.map { "Added " + $0.formatted(.relative(presentation: .named)) } ?? "") : ""
        return [p.subtitle, added].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    // MARK: Logic

    private func recompute() {
        let q = effectiveQuery
        let added = effectiveAddedFilter ?? questionAdded
        var found: [SearchResult]
        if q.isEmpty {
            found = added == nil ? [] : docs.map { SearchResult(person: $0.person, score: 0, matchedFields: []) }
        } else {
            found = SearchEngine.search(q, in: docs)
        }
        if q.isEmpty && added == nil && staleDays != nil {
            found = docs.map { SearchResult(person: $0.person, score: 0, matchedFields: []) }
        }
        if let added { found = found.filter { added.matches($0.person) } }
        if let staleDays { found = found.filter { $0.person.daysSinceTouch >= staleDays } }
        switch q.isEmpty && sort == .relevance ? .dateAdded : sort {
        case .relevance: break
        case .name: found.sort { $0.person.sortKey < $1.person.sortKey }
        case .dateAdded: found.sort(by: ResultSort.addedOrder)
        }
        results = found

        if let field = activeField {
            fieldSuggestions = SearchEngine.suggestions(for: field, prefix: trimmedText, in: docs, limit: 8)
                .filter { v in !tokens.contains { $0.field == field && $0.value.folded == v.folded } }
            suggestedTokens = []
        } else if !trimmedText.isEmpty, !trimmedText.contains(":"), trimmedText.first.map({ "#$!@".contains($0) }) != true {
            fieldSuggestions = []
            var s: [SearchToken] = []
            for f in [SearchField.company, .location, .group, .met] {
                for v in SearchEngine.suggestions(for: f, prefix: trimmedText, in: docs, limit: 2)
                    where v.folded.hasPrefix(trimmedText.folded) && !tokens.contains(where: { $0.field == f && $0.value == v }) {
                    s.append(SearchToken(field: f, value: v))
                }
            }
            suggestedTokens = Array(s.prefix(6))
        } else {
            fieldSuggestions = []
            suggestedTokens = []
        }
    }

    private func tapChip(_ field: SearchField) {
        if !trimmedText.isEmpty, !trimmedText.contains(":"), trimmedText.first.map({ "#$!@".contains($0) }) != true, activeField != field {
            addToken(field, trimmedText)
        } else {
            withAnimation { activeField = activeField == field ? nil : field }
            recompute()
        }
    }

    private func addToken(_ field: SearchField, _ value: String) {
        let v = value.trimmingCharacters(in: .whitespaces)
        guard !v.isEmpty else { return }
        if !tokens.contains(where: { $0.field == field && $0.value.folded == v.folded }) {
            tokens.append(SearchToken(field: field, value: v))
        }
        router.searchText = ""
        withAnimation { activeField = nil }
    }

    /// Typed shortcuts become tokens once completed with a space (or on submit).
    private func convertTypedTokens(force: Bool) {
        let t = router.searchText
        guard force || t.hasSuffix(" ") else { return }
        guard t.filter({ $0 == "\"" }).count % 2 == 0 else { return }
        let parts = SearchQuery.tokenize(t)
        var remaining: [String] = []
        var added = false
        for part in parts {
            if part.lowercased().hasPrefix("added:") {
                if let f = AddedFilter.parse(String(part.dropFirst(6))) {
                    addedFilter = f
                    added = true
                } else {
                    remaining.append(part)
                }
                continue
            }
            let q = SearchQuery.parse(part)
            if let token = q.tokens.first, q.freeText.isEmpty {
                if !tokens.contains(where: { $0.field == token.field && $0.value.folded == token.value.folded }) {
                    tokens.append(token)
                }
                added = true
            } else {
                remaining.append(part)
            }
        }
        guard added else { return }
        let next = remaining.joined(separator: " ")
        router.searchText = next.isEmpty || force ? next : next + " "
    }

    private func rememberCurrentSearch() {
        let s = Self.encode(text: text, tokens: tokens, added: effectiveAddedFilter)
        guard !s.isEmpty else { return }
        var list = recentSearches.filter { $0 != s }
        list.insert(s, at: 0)
        recentData = (try? JSONEncoder().encode(Array(list.prefix(8)))) ?? Data()
    }

    private func apply(recent s: String) {
        let extracted = AddedFilter.extract(from: s)
        let q = SearchQuery.parse(extracted.text)
        addedFilter = extracted.filter
        tokens = q.tokens
        activeField = nil
        router.searchText = q.freeText.joined(separator: " ")
    }

    static func encode(text: String, tokens: [SearchToken], added: AddedFilter? = nil) -> String {
        let parts = tokens.map { t -> String in
            let v = t.value.contains(" ") ? "\"\(t.value)\"" : t.value
            if let s = t.field.shortcut { return "\(s)\(v)" }
            switch t.field {
            case .any: return v
            case .name: return "name:\(v)"
            case .title: return "title:\(v)"
            case .met: return "met:\(v)"
            case .email: return "email:\(v)"
            case .phone: return "phone:\(v)"
            default: return "\(t.field.rawValue):\(v)"
            }
        }
        return (parts + [added?.token ?? "", text.trimmingCharacters(in: .whitespaces)]).filter { !$0.isEmpty }.joined(separator: " ")
    }
}

// MARK: - Date added filter & sort

/// `added:` search filter. Values: `30d`, `2w`, `3m`, `1y`, `2026-10`, `2026`, `today`, `week`, `month`,
/// `before` (people who existed before Contax — their added date is unknown).
enum AddedFilter: Equatable {
    case lastDays(Int)
    case month(year: Int, month: Int)
    case year(Int)
    case beforeContax

    static let presets: [AddedFilter] = [.lastDays(7), .lastDays(30), .lastDays(90), .year(Calendar.current.component(.year, from: .now)), .beforeContax]

    static func parse(_ raw: String) -> AddedFilter? {
        let v = raw.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
        guard !v.isEmpty else { return nil }
        switch v {
        case "before", "beforecontax", "before-contax", "old", "unknown": return .beforeContax
        case "today": return .lastDays(1)
        case "week": return .lastDays(7)
        case "month": return .lastDays(30)
        case "year": return .lastDays(365)
        default: break
        }
        if let unit = v.last, "dwmy".contains(unit), let n = Int(v.dropLast()), n > 0 {
            switch unit {
            case "d": return .lastDays(n)
            case "w": return .lastDays(n * 7)
            case "m": return .lastDays(n * 30)
            default: return .lastDays(n * 365)
            }
        }
        if let n = Int(v) {
            if (1900...2200).contains(n) { return .year(n) }
            if n > 0 { return .lastDays(n) }
        }
        let parts = v.split(whereSeparator: { "-/.".contains($0) }).compactMap { Int($0) }
        if parts.count == 2 {
            if (1900...2200).contains(parts[0]), (1...12).contains(parts[1]) { return .month(year: parts[0], month: parts[1]) }
            if (1...12).contains(parts[0]), (1900...2200).contains(parts[1]) { return .month(year: parts[1], month: parts[0]) }
        }
        return nil
    }

    /// Pulls the first `added:` part out of typed text.
    static func extract(from text: String) -> (text: String, filter: AddedFilter?) {
        guard text.lowercased().contains("added:") else { return (text, nil) }
        var filter: AddedFilter?
        var kept: [String] = []
        for part in SearchQuery.tokenize(text) {
            if part.lowercased().hasPrefix("added:") {
                if filter == nil { filter = parse(String(part.dropFirst(6))) }
            } else {
                kept.append(part)
            }
        }
        let trailing = text.hasSuffix(" ") && !kept.isEmpty ? " " : ""
        return (kept.joined(separator: " ") + trailing, filter)
    }

    func matches(_ p: Person) -> Bool {
        if case .beforeContax = self { return !p.isAddedDateKnown }
        guard p.isAddedDateKnown, let d = p.createdAt else { return false }
        let cal = Calendar.current
        switch self {
        case .lastDays(let n):
            return d >= cal.date(byAdding: .day, value: -n, to: cal.startOfDay(for: .now).addingTimeInterval(86_400))!
        case .month(let y, let m):
            return cal.component(.year, from: d) == y && cal.component(.month, from: d) == m
        case .year(let y):
            return cal.component(.year, from: d) == y
        case .beforeContax:
            return false
        }
    }

    var label: String {
        switch self {
        case .lastDays(1): return "Added today"
        case .lastDays(let n) where n % 365 == 0: return n == 365 ? "Last year" : "Last \(n / 365) years"
        case .lastDays(let n) where n % 30 == 0 && n >= 60: return "Last \(n / 30) months"
        case .lastDays(let n) where n % 7 == 0 && n < 30: return n == 7 ? "Last week" : "Last \(n / 7) weeks"
        case .lastDays(let n): return "Last \(n) days"
        case .month(let y, let m):
            let d = Calendar.current.date(from: DateComponents(year: y, month: m, day: 1)) ?? .now
            return d.formatted(.dateTime.month(.wide).year())
        case .year(let y): return "Added in \(y)"
        case .beforeContax: return "Before Contax"
        }
    }

    /// Round-trippable token text (for recent searches).
    var token: String {
        switch self {
        case .lastDays(let n): return "added:\(n)d"
        case .month(let y, let m): return String(format: "added:%04d-%02d", y, m)
        case .year(let y): return "added:\(y)"
        case .beforeContax: return "added:before"
        }
    }
}

enum ResultSort: String, CaseIterable, Identifiable {
    case relevance, dateAdded, name
    var id: String { rawValue }
    var title: String {
        switch self {
        case .relevance: "Relevance"
        case .dateAdded: "Date added"
        case .name: "Name"
        }
    }
    var symbol: String {
        switch self {
        case .relevance: "sparkle.magnifyingglass"
        case .dateAdded: "calendar"
        case .name: "textformat"
        }
    }

    /// Newest known dates first; people from before Contax follow, in Contacts order (synthetic dates preserve it).
    static func addedOrder(_ a: SearchResult, _ b: SearchResult) -> Bool {
        let ak = a.person.isAddedDateKnown, bk = b.person.isAddedDateKnown
        if ak != bk { return ak }
        return (a.person.createdAt ?? .distantPast) > (b.person.createdAt ?? .distantPast)
    }
}

// MARK: - Result row

private struct ResultRow: View {
    let result: SearchResult

    private var badges: [SearchField] { result.matchedFields.filter { $0 != .name } }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            WarmPersonRow(person: result.person, detail: detail)
            if !badges.isEmpty {
                HStack(spacing: 6) {
                    ForEach(badges.prefix(3)) { f in
                        Label(f.title, systemImage: f.symbol)
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .foregroundStyle(.secondary)
                            .background(Color(.tertiarySystemFill), in: Capsule())
                    }
                }
                .padding(.leading, 58)
            }
        }
        .accessibilityElement(children: .combine)
    }

    /// Show the field that matched when it isn't already in the subtitle.
    private var detail: String? {
        let p = result.person
        guard let first = badges.first else { return nil }
        switch first {
        case .location: return [p.city ?? "", p.country ?? ""].filter { !$0.isEmpty }.joined(separator: ", ").nilIfEmpty ?? p.addressList.first?.singleLine
        case .met: return [p.metEvent ?? "", p.metAt ?? ""].filter { !$0.isEmpty }.joined(separator: " · ").nilIfEmpty
        case .group: return p.groupList.map(\.displayName).joined(separator: ", ").nilIfEmpty
        case .email: return p.emailList.first?.value
        case .phone: return p.phoneList.first?.value
        case .notes: return p.noteList.first?.body.map { String($0.prefix(80)) }
        default: return nil
        }
    }
}

// MARK: - Tips

/// Teaches the token syntax visually; tapping an example runs it.
private struct SearchTipsCard: View {
    let onTry: (String) -> Void

    private let tips: [(String, String, String)] = [
        ("#Boston", "People in a city", "mappin"),
        ("$Stripe", "People at a company", "building.2"),
        ("!Family", "People in a group or circle", "square.stack.3d.up"),
        ("@climbing", "Something in your notes", "note.text"),
        ("met:\"Code Conference\"", "Where you met", "sparkles"),
        ("$Stripe #SF", "Combine filters to narrow down", "line.3.horizontal.decrease.circle"),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("How to search", systemImage: "lightbulb.fill")
                .font(.headline)
                .foregroundStyle(.orange)
            Text("Type anything you remember — a name, a company, a city, even a misspelling. Add filters with a symbol, or tap a chip above.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            ForEach(tips, id: \.0) { example, meaning, symbol in
                Button {
                    onTry(example)
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: symbol).frame(width: 22).foregroundStyle(.tint)
                        Text(example)
                            .font(.subheadline.monospaced().weight(.semibold))
                            .foregroundStyle(.primary)
                        Spacer(minLength: 8)
                        Text(meaning)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.trailing)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(meaning). Example: \(example)")
            }
        }
        .card()
    }
}
