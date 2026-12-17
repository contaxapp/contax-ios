import CoreData
import EventKit
import SwiftUI

/// Bring in everyone from a meeting or event as contacts, tagged with where you met.
struct CalendarImportSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var status = CalendarService.shared.status
    @State private var events: [EKEvent] = []

    var body: some View {
        NavigationStack {
            Group {
                if status == .fullAccess {
                    if events.isEmpty {
                        ContentUnavailableView("No events with guests", systemImage: "calendar",
                                               description: Text("Events from the last two weeks and the next week that have other attendees appear here."))
                    } else {
                        List(events, id: \.self) { e in
                            NavigationLink {
                                AttendeeImportView(event: e, onDone: { dismiss() })
                            } label: {
                                EventRow(event: e)
                            }
                        }
                    }
                } else {
                    accessPrompt
                }
            }
            .navigationTitle("Import from Calendar")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
            .task { reload() }
        }
    }

    private func reload() {
        status = CalendarService.shared.status
        if status == .fullAccess { events = CalendarService.shared.importableEvents() }
    }

    private var accessPrompt: some View {
        VStack(spacing: 16) {
            Image(systemName: "calendar.badge.plus").font(.system(size: 44)).foregroundStyle(.tint)
            Text("Add people from your events").font(.title3.weight(.semibold))
            Text("Contax reads event attendees on your device to add them as contacts, tagged with where you met.")
                .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
            if status == .denied || status == .restricted {
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                }
                .glassButtonStyle()
            } else {
                Button("Allow Calendar Access") {
                    Task { _ = await CalendarService.shared.requestAccess(); reload() }
                }
                .prominentButtonStyle()
                .controlSize(.large)
            }
        }
        .padding(32)
    }
}

private struct EventRow: View {
    let event: EKEvent
    var body: some View {
        let count = CalendarService.shared.attendees(of: event).count
        HStack(spacing: 12) {
            VStack(spacing: 0) {
                Text(event.startDate.formatted(.dateTime.month(.abbreviated))).font(.caption2.weight(.semibold)).foregroundStyle(.red)
                Text(event.startDate.formatted(.dateTime.day())).font(.title3.weight(.semibold))
            }
            .frame(width: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text(event.title ?? "Event").font(.body.weight(.medium)).lineLimit(1)
                Text("\(count) guest\(count == 1 ? "" : "s") · \(event.startDate.formatted(date: .omitted, time: .shortened))")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

private struct AttendeeImportView: View {
    let event: EKEvent
    let onDone: () -> Void

    @Environment(\.managedObjectContext) private var ctx
    @Environment(AppRouter.self) private var router
    @FetchRequest(sortDescriptors: [], predicate: DataStore.activePeoplePredicate)
    private var people: FetchedResults<Person>

    @State private var selected: Set<String> = []
    @State private var groupThem = true
    @State private var attendees: [CalendarService.Attendee] = []

    var body: some View {
        let known = Array(people)
        List {
            Section {
                Toggle(isOn: $groupThem) {
                    Label("Group them as “\(event.title ?? "Event")”", systemImage: "ticket")
                }
            } footer: {
                Text("Everyone gets “\(event.title ?? "this event")” as where you met, so you can search for it later.")
            }
            Section("Guests") {
                ForEach(attendees) { a in
                    let match = CalendarService.shared.match(a, in: known)
                    Button {
                        if selected.contains(a.id) { selected.remove(a.id) } else { selected.insert(a.id) }
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: selected.contains(a.id) ? "checkmark.circle.fill" : "circle")
                                .font(.title3).foregroundStyle(selected.contains(a.id) ? Color.accentColor : .secondary)
                            AvatarView(initials: String(a.givenName.prefix(1)) + String(a.familyName.prefix(1)), seed: a.name, size: 36)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(a.name).foregroundStyle(.primary)
                                if let e = a.email { Text(e).font(.caption).foregroundStyle(.secondary) }
                            }
                            Spacer()
                            if match != nil { Chip(title: "In Contax", symbol: "checkmark", tint: .green) }
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .navigationTitle(event.title ?? "Event")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Add \(selected.count)") { importSelected(known) }
                    .disabled(selected.isEmpty)
            }
        }
        .onAppear {
            attendees = CalendarService.shared.attendees(of: event)
            selected = Set(attendees.filter { CalendarService.shared.match($0, in: known) == nil }.map(\.id))
        }
    }

    private func importSelected(_ known: [Person]) {
        let title = event.title ?? "Event"
        var group: ContactGroup?
        if groupThem {
            group = DataStore.groups(in: ctx, kind: .event).first { $0.displayName == title }
            if group == nil {
                let g = ContactGroup(context: ctx)
                g.name = title
                g.kind = .event
                g.symbolName = "ticket.fill"
                g.colorName = "purple"
                g.eventDate = event.startDate
                g.details = "People from \(title)"
                group = g
            }
        }
        var added = 0
        for a in attendees where selected.contains(a.id) {
            if let existing = CalendarService.shared.match(a, in: known) {
                if let group { existing.addToGroups(group) }
                continue
            }
            var s = PersonSnapshot()
            s.givenName = a.givenName
            s.familyName = a.familyName
            if let e = a.email { s.emails = [.init(label: "work", value: e)] }
            s.metEvent = title
            let p = DataStore.createPerson(from: s, in: ctx, source: "calendar")
            p.metDate = event.startDate
            if let group { p.addToGroups(group) }
            DataStore.logInteraction(.meeting, with: p, summary: title, date: event.startDate)
            ConferenceMode.shared.tag(p)
            added += 1
        }
        ctx.saveIfNeeded()
        router.show(toast: added == 0 ? "Updated \(title)" : "Added \(added) from \(title)")
        onDone()
    }
}
