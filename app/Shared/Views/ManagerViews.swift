import SwiftUI

/// What the manager keeps between chats: its todos, the chats it delegated, its progress log and
/// its own AGENTS.md. Read-only: the manager maintains them (ask it to change one).
struct ManagerStateSheet: View {
    let session: AgentSession
    @Environment(\.dismiss) private var dismiss

    private var state: AgentSession.ManagerState { session.managerState }

    var body: some View {
        NavigationStack {
            List {
                Section("Todos") {
                    if state.todos.isEmpty { Text("Nothing planned. The manager keeps a list here for work with more than one step.").font(.footnote).foregroundStyle(.secondary) }
                    ForEach(state.todos) { t in
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Image(systemName: symbol(t.status)).foregroundStyle(color(t.status))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(t.text).strikethrough(t.status == "done").foregroundStyle(t.status == "done" ? .secondary : .primary)
                                if let where_ = [t.board, t.chat.map { "chat \($0)" }].compactMap({ $0 }).joined(separator: " · ").nilIfEmpty {
                                    Text(where_).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
                let live = state.tasks.filter { !["done", "accepted", "discarded"].contains($0.status) }
                if !live.isEmpty {
                    Section("Delegated, in progress") {
                        ForEach(live) { t in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(t.title).font(.subheadline.weight(.semibold)).lineLimit(2)
                                Text("\(t.board) · \(t.model) · \(t.status) · \(t.updated.formatted(.relative(presentation: .named)))")
                                    .font(.caption).foregroundStyle(.secondary)
                                if !t.summary.isEmpty { Text(t.summary).font(.footnote).foregroundStyle(.secondary).lineLimit(4) }
                            }
                        }
                    }
                }
                if !state.log.isEmpty {
                    Section("Progress log") {
                        ForEach(Array(state.log.reversed().enumerated()), id: \.offset) { _, line in
                            Text(line.hasPrefix("- ") ? String(line.dropFirst(2)) : line).font(.footnote)
                        }
                    }
                }
                Section {
                    if state.notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text("Empty. The manager writes down here how you like to work, and reads it every turn.").font(.footnote).foregroundStyle(.secondary)
                    } else {
                        Text(state.notes).font(Theme.mono(12)).textSelection(.enabled)
                    }
                } header: { Text("Manager's notes (AGENTS.md)") } footer: {
                    Text("Each board can have its own AGENTS.md too, in its folder; the manager and every worker on that board read it.")
                }
            }
            .navigationTitle("Manager")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .onAppear { session.refreshState() }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 520)
        #endif
    }

    private func symbol(_ status: String) -> String {
        switch status {
        case "done": "checkmark.circle.fill"
        case "in_progress": "circle.dotted.circle"
        case "blocked": "exclamationmark.circle"
        default: "circle"
        }
    }

    private func color(_ status: String) -> Color {
        switch status {
        case "done": Theme.success
        case "in_progress": Theme.accent
        case "blocked": Theme.warning
        default: .secondary
        }
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

/// The manager on the home screen, under the prompt box: the last request, what it is doing and
/// its answer. When it opens a board, the studio's agent panel carries on with the same chat.
struct ManagerHomeStatus: View {
    let session: AgentSession
    @State private var showState = false

    var body: some View {
        let items = session.items
        let lastUser = items.lastIndex { $0.kind == .user }
        let after = lastUser.map { Array(items[($0 + 1)...]) } ?? []
        VStack(alignment: .leading, spacing: 8) {
            if let lastUser {
                Text(items[lastUser].text).font(.footnote.weight(.semibold)).lineLimit(2)
            }
            if session.running {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(after.last(where: { $0.kind == .tool }).map { "\($0.name) \($0.args)" } ?? "Thinking…").lineLimit(1)
                    Spacer(minLength: 0)
                    Button("Stop") { session.cancel() }.buttonStyle(.plain).foregroundStyle(.secondary)
                }
                .font(.footnote).foregroundStyle(.secondary)
            }
            if let reply = after.last(where: { $0.kind == .text && $0.task == nil }) {
                Text(.init(reply.text)).font(.subheadline).textSelection(.enabled)
            }
            if let e = after.last(where: { $0.kind == .error }), !session.running {
                Label(e.text, systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(Theme.warning)
            }
            HStack(spacing: 14) {
                Button { session.refreshState(); showState = true } label: {
                    let n = session.managerState.openTodos
                    Label(n > 0 ? "\(n) todo\(n == 1 ? "" : "s")" : "Todos and progress", systemImage: "checklist")
                }
                if !items.isEmpty {
                    Button { session.newThread() } label: { Label("New chat", systemImage: "square.and.pencil") }.disabled(session.running)
                }
            }
            .font(.footnote).buttonStyle(.plain).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .sheet(isPresented: $showState) { ManagerStateSheet(session: session) }
    }
}
