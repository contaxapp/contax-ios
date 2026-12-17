import SwiftUI

/// Form sections for editing a smart group's rules, with a live preview of who matches.
struct SmartRulesEditor: View {
    @Binding var ruleSet: SmartRuleSet
    let people: [Person]

    private var matches: [Person] { SmartGroupEngine.members(for: ruleSet, in: people) }

    var body: some View {
        DescribeSmartGroupSection(ruleSet: $ruleSet, people: people)
        Section {
            Picker("Match", selection: $ruleSet.matchAll) {
                Text("All rules").tag(true)
                Text("Any rule").tag(false)
            }
            .pickerStyle(.segmented)

            ForEach($ruleSet.rules) { $rule in
                SmartRuleRow(rule: $rule, options: options(for: rule.field))
            }
            .onDelete { ruleSet.rules.remove(atOffsets: $0) }

            Button("Add Rule", systemImage: "plus.circle.fill") {
                withAnimation { ruleSet.rules.append(SmartRule()) }
            }
        } header: {
            Text("Rules")
        } footer: {
            Text("Smart groups update automatically as you add and edit people.")
        }

        Section {
            let m = matches
            HStack(spacing: 10) {
                if !m.isEmpty { AvatarStack(people: m, size: 28, max: 5) }
                Text(m.isEmpty ? "No one matches yet" : "\(m.count) \(m.count == 1 ? "person matches" : "people match")")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(m.isEmpty ? .secondary : .primary)
                    .contentTransition(.numericText())
            }
            ForEach(m.prefix(5)) { p in
                PersonRow(person: p, showAccessLevel: false)
            }
            if m.count > 5 {
                Text("and \(m.count - 5) more").font(.footnote).foregroundStyle(.secondary)
            }
        } header: {
            Text("Preview")
        }
    }

    /// Existing values for a field, for quick picking.
    private func options(for field: SmartRule.Field) -> [String] {
        var counts: [String: Int] = [:]
        for p in people {
            let values: [String]
            switch field {
            case .company: values = [p.organization ?? ""]
            case .jobTitle: values = [p.jobTitle ?? ""]
            case .city: values = [p.city ?? ""] + p.addressList.compactMap(\.city)
            case .country: values = [p.country ?? ""] + p.addressList.compactMap(\.country)
            case .metEvent: values = [p.metEvent ?? ""]
            case .metAt: values = [p.metAt ?? ""]
            case .group: values = p.groupList.filter { $0.kind != .smart && $0.kind != .accessLevel }.map(\.displayName)
            case .circle: values = [p.accessLevel?.displayName ?? ""]
            case .emailDomain: values = p.emailList.compactMap { $0.value?.split(separator: "@").last.map(String.init) }
            default: values = []
            }
            for v in Set(values) where !v.isEmpty { counts[v, default: 0] += 1 }
        }
        return counts.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }.prefix(15).map(\.key)
    }
}

private struct SmartRuleRow: View {
    @Binding var rule: SmartRule
    let options: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Picker("Field", selection: $rule.field) {
                    ForEach(SmartRule.Field.allCases) { Text($0.title).tag($0) }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .fixedSize()

                if !rule.field.isBoolean && !rule.field.isNumeric {
                    Picker("Condition", selection: $rule.op) {
                        ForEach(SmartRule.Op.allCases) { Text($0.title).tag($0) }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .fixedSize()
                }
                Spacer(minLength: 0)
            }

            if rule.field.isBoolean {
                Toggle(rule.field.title, isOn: Binding(
                    get: { rule.value != "false" },
                    set: { rule.value = $0 ? "true" : "false" }))
            } else if rule.field.isNumeric {
                HStack {
                    TextField("30", text: $rule.value)
                        .keyboardType(.numberPad)
                        .frame(maxWidth: 80)
                    Text("days").foregroundStyle(.secondary)
                    Spacer()
                    ForEach([7, 30, 90], id: \.self) { d in
                        Button("\(d)d") { rule.value = String(d) }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                    }
                }
            } else {
                HStack {
                    TextField("Value", text: $rule.value)
                        .textInputAutocapitalization(rule.field == .emailDomain ? .never : .words)
                        .autocorrectionDisabled()
                    if !options.isEmpty {
                        Menu {
                            ForEach(options, id: \.self) { v in
                                Button(v) { rule.value = v }
                            }
                        } label: {
                            Image(systemName: "chevron.down.circle.fill").foregroundStyle(.secondary)
                        }
                        .accessibilityLabel("Choose an existing value")
                    }
                }
            }
        }
        .padding(.vertical, 2)
        .onChange(of: rule.field) { _, f in
            if f.isBoolean { rule.value = "true" }
            else if f.isNumeric { rule.value = "30" }
            else if rule.value == "true" || rule.value == "false" || Int(rule.value) != nil { rule.value = "" }
        }
    }
}
