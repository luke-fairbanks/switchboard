import SwiftUI

/// One chat: what it's asking or waiting on, your note, and its last reply.
struct AgentDetailView: View {
    @EnvironmentObject private var cloud: CloudStore
    let id: String
    @State private var editingNote = false
    @State private var draft = ""
    @State private var snoozing = false

    private var agent: PhoneAgent? { cloud.agents.first { $0.id == id } }

    var body: some View {
        Group {
            if let agent {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        header(agent)
                        if agent.state == "needsYou" { ask(agent) }
                        if agent.isWaitingOnWork { waiting(agent) }
                        if let note = agent.note { card(icon: "note.text", title: "Your note") { Text(note) } }
                        if agent.state != "needsYou", let message = agent.lastMessage { reply(message) }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .background(Color(.systemGroupedBackground))
                .toolbar { actions(agent) }
                .sheet(isPresented: $editingNote) { noteEditor(agent) }
                .confirmationDialog("Snooze until", isPresented: $snoozing, titleVisibility: .visible) {
                    ForEach(SnoozeChoice.allCases) { choice in
                        if let until = choice.date() {
                            Button(choice.title) { cloud.send(PhoneCommand(agent: agent.id, action: .snooze, until: until)) }
                        }
                    }
                }
            } else {
                ContentUnavailableView("Chat closed", systemImage: "xmark.circle",
                                       description: Text("It's no longer on your Mac's strip."))
            }
        }
        .navigationBarTitleDisplayMode(.inline)
    }

    private func header(_ agent: PhoneAgent) -> some View {
        HStack(alignment: .top, spacing: 14) {
            StateGlyph(agent: agent, size: 44)
            VStack(alignment: .leading, spacing: 4) {
                Text(agent.label)
                    .font(.title2.weight(.bold))
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 6) {
                    Text(agent.stateLabel)
                        .foregroundStyle(agent.state == "needsYou" ? AnyShapeStyle(Theme.emberText) : AnyShapeStyle(.secondary))
                        .fontWeight(.semibold)
                    Text("·").foregroundStyle(.tertiary)
                    Text(agent.lastChange, format: .relative(presentation: .named))
                        .foregroundStyle(.secondary)
                }
                .font(.subheadline)
                if !agent.place.isEmpty {
                    Text(agent.place).font(.footnote).foregroundStyle(.tertiary)
                }
                if let until = agent.snoozedUntil, agent.isSnoozed {
                    Label("Snoozed until \(until.formatted(date: .omitted, time: .shortened))", systemImage: "moon.zzz")
                        .font(.footnote)
                        .foregroundStyle(.indigo)
                }
            }
        }
        .padding(.bottom, 4)
    }

    private func ask(_ agent: PhoneAgent) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(agent.question ?? agent.notice ?? agent.summary)
                .font(.body.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
            ForEach(Array(agent.options.enumerated()), id: \.offset) { index, option in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text("\(index + 1)")
                        .font(.caption.weight(.bold).monospacedDigit())
                        .frame(width: 20, height: 20)
                        .background(Circle().fill(Theme.ember.opacity(0.2)))
                    Text(option).font(.subheadline)
                }
            }
            Text("Answer it in \(agent.host ?? "its app") on your Mac.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Theme.ember.opacity(0.12)))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Theme.ember.opacity(0.35), lineWidth: 1))
    }

    private func waiting(_ agent: PhoneAgent) -> some View {
        card(icon: "hourglass", title: "Not finished yet") {
            VStack(alignment: .leading, spacing: 6) {
                Text("It picks up again by itself when this is done:")
                    .foregroundStyle(.secondary)
                ForEach(agent.waits, id: \.self) { wait in
                    Label { Text(wait) } icon: { Image(systemName: "circle.fill").font(.system(size: 5)) }
                }
            }
        }
    }

    private func reply(_ message: String) -> some View {
        card(icon: "text.bubble", title: "Last reply") {
            Text(Self.markdown(message))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func card<Content: View>(icon: String, title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(title, systemImage: icon)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
            content().font(.subheadline)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color(.secondarySystemGroupedBackground)))
    }

    @ToolbarContentBuilder
    private func actions(_ agent: PhoneAgent) -> some ToolbarContent {
        ToolbarItemGroup(placement: .bottomBar) {
            if agent.state == "done" {
                Button { cloud.send(PhoneCommand(agent: agent.id, action: .seen)) } label: {
                    Label("Mark as seen", systemImage: "checkmark").labelStyle(.titleAndIcon)
                }
            }
            Spacer()
            if agent.isSnoozed {
                Button { cloud.send(PhoneCommand(agent: agent.id, action: .unsnooze)) } label: {
                    Label("Wake", systemImage: "sun.max")
                }
            } else {
                Button { snoozing = true } label: { Label("Snooze", systemImage: "moon.zzz") }
            }
            Button { cloud.send(PhoneCommand(agent: agent.id, action: agent.isPinned ? .unpin : .pin)) } label: {
                Label(agent.isPinned ? "Unpin" : "Pin", systemImage: agent.isPinned ? "pin.slash" : "pin")
            }
            Button {
                draft = agent.note ?? ""
                editingNote = true
            } label: {
                Label(agent.note == nil ? "Add note" : "Edit note", systemImage: "square.and.pencil")
            }
        }
    }

    private func noteEditor(_ agent: PhoneAgent) -> some View {
        NavigationStack {
            Form {
                TextField("What are you waiting on?", text: $draft, axis: .vertical)
                    .lineLimit(3...8)
            }
            .navigationTitle("Note")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { editingNote = false } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        cloud.send(PhoneCommand(agent: agent.id, action: .note,
                                                text: draft.trimmingCharacters(in: .whitespacesAndNewlines)))
                        editingNote = false
                    }
                }
            }
        }
        .presentationDetents([.medium])
    }

    /// Agents write Markdown; show bold, code and links, keeping line breaks.
    static func markdown(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(text)
    }
}
