import SwiftUI

/// The "Skills" section of the General page: every saved skill with its steps in plain words, and a way to rename it,
/// delete it, or let it start by itself. Skills are made by voice, never here.
struct SkillsSettingsView: View {
    @Binding private var isOn: Bool
    private let store: SkillStore
    @State private var skills: [BensonSkill]
    @State private var open: Set<UUID>

    init(isOn: Binding<Bool> = .constant(true), store: SkillStore = .shared, open: Set<UUID> = []) {
        _isOn = isOn
        self.store = store
        _skills = State(initialValue: store.allSkills())
        _open = State(initialValue: open)
    }

    var body: some View {
        Section {
            SettingsToggle(title: "Use skills", detail: detail, isOn: $isOn, entry: SettingsIndex.skills)
            if isOn {
                ForEach(skills) { skill in
                    SkillSettingsRow(skill: skill, store: store, isOpen: binding(for: skill.id), onChange: reload)
                }
            }
        } header: {
            Text("Skills")
        } footer: {
            if isOn, !skills.isEmpty {
                Text("Say a skill\u{2019}s name to run it. Skills stay on your Mac, and risky steps still ask you first.")
                    .foregroundStyle(.secondary)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: SkillStore.didChange)) { _ in reload() }
    }

    private var detail: String {
        guard isOn else {
            return skills.isEmpty ? "Off. No task is kept or saved." : "Off. Your saved skills are kept, but none of them runs."
        }
        return "Do a task once, then say \u{201C}save that as a skill called morning setup\u{201D}. After that, just say \u{201C}morning setup\u{201D}."
    }

    private func reload() { skills = store.allSkills() }

    private func binding(for id: UUID) -> Binding<Bool> {
        Binding(get: { open.contains(id) }, set: { if $0 { open.insert(id) } else { open.remove(id) } })
    }
}

private struct SkillSettingsRow: View {
    let skill: BensonSkill
    let store: SkillStore
    @Binding var isOpen: Bool
    let onChange: () -> Void

    @State private var newName: String?
    @State private var problem: String?
    @State private var asksToDelete = false
    @FocusState private var nameFocused: Bool
    /// Lines the controls up with the name beside the disclosure arrow.
    private static let indent: CGFloat = 11.5

    var body: some View {
        DisclosureGroup(isExpanded: $isOpen) {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(skill.steps.enumerated()), id: \.offset) { index, step in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("\(index + 1)")
                            .monospacedDigit()
                            .foregroundStyle(.tertiary)
                            .frame(minWidth: 18, alignment: .trailing)
                        Text(SkillText.describe(step))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            .font(.subheadline)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 2)

            SettingsToggle(
                title: "Start by itself",
                detail: "Also runs when what you say is close to its name. Off means only when you ask for it by name.",
                isOn: Binding(get: { skill.useAutomatically }, set: { store.setUseAutomatically(name: skill.name, enabled: $0); onChange() })
            )
            .padding(.leading, Self.indent)

            if let name = newName {
                HStack(spacing: 8) {
                    TextField("Name", text: Binding(get: { name }, set: { newName = $0; problem = nil }))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .focused($nameFocused)
                        .onSubmit(rename)
                        .accessibilityLabel("New name for \(skill.name)")
                    Button("Cancel", role: .cancel) { newName = nil; problem = nil }
                    Button("Save", action: rename)
                        .buttonStyle(.borderedProminent)
                }
                .padding(.leading, Self.indent)
                if let problem { SettingsNote(text: problem, systemImage: "exclamationmark.triangle", tint: .orange) }
            } else {
                HStack(spacing: 8) {
                    Spacer()
                    Button("Rename\u{2026}") {
                        newName = skill.name
                        nameFocused = true
                    }
                    Button("Delete\u{2026}", role: .destructive) { asksToDelete = true }
                }
            }
        } label: {
            SettingLabel(title: skill.name, detail: detail, detailTint: skill.flaggedNeedsReview ? .orange : nil)
                .accessibilityElement(children: .combine)
        }
        .confirmationDialog("Delete \u{201C}\(skill.name)\u{201D}?", isPresented: $asksToDelete) {
            Button("Delete", role: .destructive) {
                store.deleteSkill(name: skill.name)
                onChange()
            }
        } message: {
            Text("This can\u{2019}t be undone.")
        }
    }

    private var detail: String {
        var parts = [skill.steps.count == 1 ? "1 step" : "\(skill.steps.count) steps"]
        if skill.lookSteps > 0 { parts.append("looks at the screen for \(skill.lookSteps == 1 ? "one" : "\(skill.lookSteps)") of them") }
        if skill.useAutomatically { parts.append("starts by itself") }
        if skill.flaggedNeedsReview { parts.append("needed help the last few times, so save it again") }
        return parts.joined(separator: ", ")
    }

    private func rename() {
        guard let name = newName?.trimmingCharacters(in: .whitespacesAndNewlines) else { return }
        if SkillStore.normalizeName(name) != SkillStore.normalizeName(skill.name),
           let found = SkillNamePolicy.problem(
               with: name, wakeWord: AppState.shared.wakeWord, shortcutTriggers: JarvisShortcutStore.shared.allShortcuts().map(\.trigger)
           ) {
            problem = found.message(for: name)
            return
        }
        switch store.renameSkill(from: skill.name, to: name) {
        case .renamed:
            newName = nil
            onChange()
        case .nameTaken: problem = "You already have a skill with that name."
        case .notFound: problem = "That name can\u{2019}t be used."
        }
    }
}
