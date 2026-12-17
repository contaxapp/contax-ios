import CoreData
import Foundation

// MARK: - Relationship brief

/// "Who is this to me?" in 2–3 sentences — person screen card and the pre-meeting Live Activity.
///
/// Never shows invented facts. With thin context (fewer than ~3 real facts) the model isn't asked at all and the
/// deterministic template is used; when even that has nothing to say, the value is empty and the card offers
/// "Add a note" instead. Model output must pass `Grounding` (no greetings, no "I", no months, numbers or names
/// that aren't in the context) or the template is used.
@MainActor
enum RelationshipBrief {
    private static var cache: [UUID: (Date, Intelligent<String>)] = [:]

    /// Below this many real facts the model has nothing to work with and starts inventing.
    static let minimumFactsForModel = 3

    static let instructions = """
    You write a short private briefing about one person for the reader, who knows them. \
    Always speak to the reader as "you" ("Your wife", "You've been talking about…"); never say "the user". \
    Lead with what's going on in their life and what you two have been talking about lately, not with how often you talk. \
    Write 1–3 short, specific sentences. Never address the person. No greetings, no questions, no sign-off, never write "I" or "me". \
    Use only facts stated in the context. Never invent roles, jobs, companies, projects, places, dates or numbers. \
    If the context says little, write less: one sentence is fine.
    """

    /// One in-flight generation per person: re-appearing (or the Live Activity asking at the same time) joins
    /// it instead of starting another model call. It isn't cancelled when a view disappears, so its result
    /// still lands in the cache for the next appearance.
    private static var inflight: [UUID: (Date, Task<Intelligent<String>, Never>)] = [:]

    static func brief(for p: Person) async -> Intelligent<String> {
        let key = p.uuid
        if let c = cache[key], Calendar.current.isDateInToday(c.0), (p.modifiedAt ?? .distantPast) < c.0 { return c.1 }
        let modified = p.modifiedAt ?? .distantPast
        if let (started, task) = inflight[key], modified < started { return await task.value }
        let task = Task { await generate(for: p) }
        inflight[key] = (.now, task)
        let r = await task.value
        if inflight[key]?.1 == task { inflight[key] = nil }
        return r
    }

    private static func generate(for p: Person) async -> Intelligent<String> {
        let key = p.uuid
        let interval = Perf.begin("Brief.generate")
        defer { Perf.end(interval) }
        let fallback = template(for: p)
        let r: Intelligent<String>
        if !hasSubstance(for: p) || factCount(for: p) < minimumFactsForModel {
            r = Intelligent(value: fallback, source: .rules)
        } else {
            let names = nameWords(for: p)
            // Message text, "lately" and unaccepted message insights only ever reach the on-device model.
            // Raw message snippets are never summarised into the brief: a handful of out-of-context lines made the
            // small on-device model produce alarming, wrong summaries. The brief uses only vetted insights
            // (the Mac's "lately" line and facts); raw messages are for drafts and Ask Contax.
            let bc = briefContext(for: p, includeMessages: false)
            let onDeviceCtx = bc.onDevice, cloudCtx = bc.cloud
            r = await Intelligence.run(.relationshipBrief,
                                       onDevice: { try await OnDeviceLLM.text(instructions: instructions, prompt: onDeviceCtx) },
                                       cloud: { try await CloudLLM.text(system: instructions, prompt: cloudCtx) },
                                       accept: { accept($0, context: onDeviceCtx, names: names) },
                                       rules: { fallback })
        }
        cache[key] = (.now, r)
        return r
    }

    /// The model's answer is used only when it's grounded in the context.
    nonisolated static func accept(_ text: String, context: String, names: [String]) -> Bool {
        let lower = text.lowercased()
        // "The user messages her…" reads like a database dump; the brief always speaks to you.
        if lower.contains("the user") || lower.contains("user's") || lower.contains("the reader") { return false }
        return text.count > 20 && text.count < 600 && Grounding.isGrounded(text, context: context, names: names, options: .brief)
    }

    /// Context for the model: the shared person context, plus what they are to you.
    static func context(for p: Person) -> String {
        var c = ConversationStarters.context(for: p)
        if let t = p.relationToMeTitle { c += "\nThey are your: \(t.lowercased())" }
        if let level = p.accessLevel?.displayName { c += "\nIn your circle: \(level)" }
        return c
    }

    /// Base context plus touchpoint stats and message insights; retrieved messages when Full content synced.
    static func briefContext(for p: Person, includeMessages: Bool) -> BriefContext {
        let stats = p.touchpointStats
        var bc = BriefContext(base: context(for: p), stats: stats.isEmpty ? nil : stats.contextLine)
        // Unconfirmed message insights and "Lately" stay out of the brief until you accept them.
        bc.suggestedFacts = []
        bc.lately = nil
        if includeMessages, MessageContext.isAvailable {
            bc.messages = MessageContext.promptLines(MessageContext.recent(personID: p.uuid, days: 30, limit: 14), maxChars: 1200)
        }
        return bc
    }

    static func nameWords(for p: Person) -> [String] {
        [p.givenName, p.familyName, p.nickname, p.firstName, p.middleName].compactMap { $0 }.filter { !$0.isEmpty }
    }

    /// Something worth summarising beyond "what they are to you" and how often you talk: what's happening in
    /// their life or what you've discussed. Without it the template says the same thing better and never drifts.
    static func hasSubstance(for p: Person) -> Bool {
        if p.factList.contains(where: { !($0.value ?? "").isEmpty }) { return true }
        if p.noteList.contains(where: { !($0.body ?? "").isEmpty }) { return true }
        if !(p.jobTitle ?? "").isEmpty || !(p.organization ?? "").isEmpty || !(p.metEvent ?? "").isEmpty { return true }
        if p.interactionList.contains(where: { ($0.source ?? "").isEmpty && !($0.summary ?? "").isEmpty && $0.interactionKind != .note }) { return true }
        return false
    }

    /// Real, user-meaningful facts Contax knows about them.
    static func factCount(for p: Person) -> Int {
        var n = 0
        if !(p.jobTitle ?? "").isEmpty || !(p.organization ?? "").isEmpty { n += 1 }
        if !p.locationLine.isEmpty { n += 1 }
        if !(p.metEvent ?? "").isEmpty || !(p.metAt ?? "").isEmpty { n += 1 }
        n += min(2, p.noteList.filter { !($0.body ?? "").isEmpty }.count)
        n += min(3, p.briefFacts.filter { !($0.value ?? "").isEmpty }.count)
        // Insights from your messages and real touchpoint stats are enough for a model brief.
        if !(p.latelySummary ?? "").isEmpty { n += 1 }
        if !p.touchpointStats.isEmpty, p.hasMessageInsights || p.relationToMeRecord != nil { n += 1 }
        // Only what you logged yourself, with a summary; imported titles never reach the model.
        if p.interactionList.contains(where: { ($0.source ?? "").isEmpty && !($0.summary ?? "").isEmpty && $0.interactionKind != .note }) { n += 1 }
        if p.reminderList.contains(where: { !$0.isDone }) { n += 1 }
        if p.relationToMeRecord != nil { n += 1 }
        return n
    }

    /// Deterministic brief from stored facts only. Empty when there's nothing worth saying.
    static func template(for p: Person) -> String {
        var s: [String] = []
        var who = p.firstName
        let title = p.jobTitle ?? "", org = p.organization ?? ""
        if let rel = p.relationToMeTitle, rel != "Family" { who += " is your \(rel.lowercased())" }
        else if p.isConfirmedFamily { who += " is family" }
        if !title.isEmpty && !org.isEmpty { who += (who == p.firstName ? " is" : ",") + " \(title) at \(org)" }
        else if !title.isEmpty { who += (who == p.firstName ? " is" : ",") + " \(title)" }
        else if !org.isEmpty { who += (who == p.firstName ? "" : ",") + " works at \(org)" }
        if !p.locationLine.isEmpty { who += (who == p.firstName ? " lives" : ",") + " in \(p.locationLine)" }
        if who != p.firstName, p.relationToMeTitle == nil, !p.isConfirmedFamily, let level = p.accessLevel { who += " — in your \(level.displayName) circle" }
        if who != p.firstName { s.append(who + ".") }
        let met = [p.metEvent ?? "", p.metAt ?? ""].filter { !$0.isEmpty }
        if !met.isEmpty { s.append("You met at \(met.joined(separator: ", ")).") }
        var history: String?
        let stats = p.touchpointStats
        if let line = stats.sentence, stats.messageFrequency != nil || stats.callFrequency != nil {
            history = line
        } else if p.hasLoggedContact, !p.lastTouchIsWeak, let last = p.interactionList.first(where: { $0.interactionKind != .note && $0.interactionKind != .lifeEvent }) {
            // Imported touchpoints contribute only their kind, never titles.
            let what = (last.summary ?? "").isEmpty || !(last.source ?? "").isEmpty ? last.interactionKind.title.lowercased() : last.summary!
            history = "Last time (\(ReconnectEngine.humanDuration(days: p.daysSinceTouch).lowercased()) ago): \(what)."
        }
        var extras: [String] = []
        // Only what you've confirmed from your messages goes in the brief. Unconfirmed suggestions and the
        // "Lately" line live in "From your messages" below, where you can accept or dismiss them.
        if let loop = p.openLoopFacts.first(where: { $0.factStatus == .accepted }), let v = loop.value, !v.isEmpty {
            let line = PromisePhrasing.title(value: v, kind: loop.kind == .promiseMade ? .youPromised : .theyAsked,
                                             firstName: p.firstName, nameWords: nameWords(for: p))
            extras.append(line + ".")
        }
        for f in p.factList where f.isFromMessages && !(f.kind?.isOpenLoop ?? false) {
            guard let v = f.value, !v.isEmpty, extras.count < 3 else { continue }
            extras.append(Self.sentence(for: f, firstName: p.firstName, value: v))
        }
        if let note = p.noteList.first?.body, !note.isEmpty { extras.append("Latest note: “\(note.prefix(90))\(note.count > 90 ? "…" : "")”") }
        if let r = p.reminderList.first(where: { !$0.isDone }), let t = r.title { extras.append("Open: \(t).") }
        // Nothing real to say: no brief at all, rather than filler.
        guard !s.isEmpty || history != nil || !extras.isEmpty else { return "" }
        if let history { s.append(history) } else if p.relationToMeRecord == nil { s.append("No conversations logged yet.") }
        return (s + extras).joined(separator: " ")
    }

    /// A confirmed fact as a natural sentence ("Rahul works at Google." rather than "Job: Works at Google.").
    static func sentence(for f: Fact, firstName: String, value v: String) -> String {
        let t = v.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        let lower = t.lowercased()
        let starts = lower.hasPrefix(firstName.lowercased()) || lower.hasPrefix("he ") || lower.hasPrefix("she ") || lower.hasPrefix("they ")
        if starts { return t.prefix(1).uppercased() + t.dropFirst() + "." }
        switch f.kind {
        case .job?: return "\(firstName): \(t)."
        case .location?: return "\(firstName) lives in \(t)."
        case .interests?: return "\(firstName) is into \(lowerFirst(t))."
        default: return t.prefix(1).uppercased() + t.dropFirst() + "."
        }
    }

    nonisolated static func lowerFirst(_ s: String) -> String {
        let t = s.trimmingCharacters(in: CharacterSet(charactersIn: " ."))
        guard let f = t.first else { return t }
        // Keep names ("Ankit") capitalised; lower common verbs ("Send the deck").
        let word = t.split(separator: " ").first.map(String.init) ?? ""
        return Grounding.commonWords.contains(word.lowercased()) || ["send", "call", "share", "check", "book", "pay", "return", "bring", "introduce", "help", "visit", "review", "get"].contains(word.lowercased())
            ? f.lowercased() + t.dropFirst() : t
    }
}

// MARK: - Drafting

enum DraftKind: Equatable {
    case birthday, anniversary, followUp, reconnect
    case introduction(other: NSManagedObjectIDKeyless)
    case introRequest(targetName: String)
    case groupMessage(template: String)

    var title: String {
        switch self {
        case .birthday: "Birthday wish"
        case .anniversary: "Anniversary note"
        case .followUp: "Follow-up"
        case .reconnect: "Catch-up message"
        case .introduction: "Introduction"
        case .introRequest: "Intro request"
        case .groupMessage: "Personal message"
        }
    }
}

/// Wraps a second person for intro drafts without making `DraftKind` depend on Core Data identity.
struct NSManagedObjectIDKeyless: Equatable {
    let firstName: String
    let role: String
    let context: String
}

/// "Write it for me": on-device model → Gemini → warm templates.
@MainActor
enum Drafter {
    static func draft(_ kind: DraftKind, for p: Person, me: Person? = nil) async -> Intelligent<String> {
        let myName = (me?.firstName ?? Preferences.shared.userName.components(separatedBy: " ").first ?? "").trimmingCharacters(in: .whitespaces)
        let ctx = ConversationStarters.context(for: p) + (myName.isEmpty ? "" : "\nSender: \(myName)")
        let instructions = instructions(for: kind)
        let prompt: String = {
            switch kind {
            case .introduction(let other): return ctx + "\nOther person: \(other.firstName)\(other.role.isEmpty ? "" : ", \(other.role)")\n\(other.context)"
            case .introRequest(let target): return ctx + "\nWants to meet: \(target)"
            case .groupMessage(let template): return ctx + "\nBase message: \(template)"
            default: return ctx
            }
        }()
        return await Intelligence.run(.drafting,
                                      onDevice: { try await OnDeviceLLM.text(instructions: instructions, prompt: prompt) },
                                      cloud: { try await CloudLLM.text(system: instructions, prompt: prompt) },
                                      accept: { $0.count > 10 && $0.count < 1200 },
                                      rules: { template(kind, for: p, myName: myName) })
    }

    static func instructions(for kind: DraftKind) -> String {
        let base = "Write a short, warm, natural message the user can send. Plain text, no subject line, no placeholders, no hashtags. Use only facts in the context."
        switch kind {
        case .birthday: return base + " It's their birthday; make it personal and brief (1–2 sentences)."
        case .anniversary: return base + " Mark their anniversary or special date (1–2 sentences)."
        case .followUp: return base + " Follow up on your last conversation; reference it specifically (2–3 sentences)."
        case .reconnect: return base + " Reconnect after some time apart without guilt-tripping; suggest a casual catch-up (2–3 sentences)."
        case .introduction: return base + " Introduce the person to the other person by email: who each is, why they should talk. 4–6 sentences, end with 'I'll let you take it from here.'"
        case .introRequest: return base + " Ask the person whether they'd be open to introducing the sender to someone they know. Polite, specific, 2–3 sentences."
        case .groupMessage: return base + " Personalise the base message for this one person while keeping its intent (1–3 sentences)."
        }
    }

    static func template(_ kind: DraftKind, for p: Person, myName: String) -> String {
        let n = p.firstName
        let sign = myName.isEmpty ? "" : "\n\n– \(myName)"
        switch kind {
        case .birthday:
            return "Happy birthday, \(n)! 🎉 Hope the year ahead is a great one." + (p.factList.first(where: { $0.factCategory == .likes }).flatMap { $0.value }.map { " More \($0.lowercased()) for you!" } ?? "")
        case .anniversary:
            return "Thinking of you today, \(n) — happy anniversary! 🥂"
        case .followUp:
            let last = p.interactionList.first(where: { !($0.summary ?? "").isEmpty })?.summary
            return "Great catching up, \(n)!" + (last.map { " Following up on \($0.lowercased().prefix(80))." } ?? "") + " Let me know if there's anything I can help with."
        case .reconnect:
            let hook = p.organization.map { " How are things at \($0)?" } ?? " How have you been?"
            return "Hey \(n), it's been a while!" + hook + " Would love to catch up soon — coffee or a call?"
        case .introduction(let other):
            return """
            Hi \(n) and \(other.firstName),

            I've been meaning to connect you two. \(n)\(p.subtitle.isEmpty ? "" : " (\(p.subtitle))"), meet \(other.firstName)\(other.role.isEmpty ? "" : " (\(other.role))").

            I think you'd really enjoy talking. I'll let you take it from here!\(sign)
            """
        case .introRequest(let target):
            return "Hi \(n)! I noticed you know \(target) — would you be open to introducing us? Happy to send a short blurb you can forward. No worries if not!"
        case .groupMessage(let template):
            return TemplateFiller.fill(template, person: p)
        }
    }
}
