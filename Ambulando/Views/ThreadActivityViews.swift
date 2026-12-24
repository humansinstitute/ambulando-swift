import SwiftUI
import AmbulandoCore

/// The open conversation's agent lifecycles (design "Tower-backed live agent activity" §11): liveness is the header,
/// commentary is history. A live turn shows its state and its newest public commentary as work happens; a turn whose
/// lease passed shows "Stopped responding" (never finished); a finished turn collapses to "Earlier activity". Durable
/// final replies are ordinary messages above and are never touched here.
struct ThreadActivitySnapshot: Sendable, Equatable {
    struct Item: Sendable, Equatable, Identifiable {
        let record: AgentActivityRecord
        let agent: String
        let commentary: [AgentCommentaryEntry]
        var id: String { record.id }
    }
    var items: [Item] = []
}

struct ThreadActivityStrip: View {
    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    let target: ChatTarget
    let workspace: WorkspaceRecord
    let store: LocalStore
    /// Reports the newest shown activity line, so the list can follow it when the reader is at the newest message.
    var inspect: (AgentSessionLink) -> Void
    var onTail: (String) -> Void = { _ in }
    @State private var snapshot = LiveQuery<ThreadActivitySnapshot>(initial: ThreadActivitySnapshot())

    /// Lifecycles shown: the newest few, and only those still current (live, or stopped within the display window) or the
    /// latest finished one.
    static let shown = 3

    var body: some View {
        // Re-evaluated against Tower's clock on every render: on foreground (scene phase), every few seconds while a turn
        // is live, and exactly at the next clear point (deadline + grace), so expired text never stays current.
        let _ = scenePhase
        let origin = model.connection.flatMap { try? TowerOrigin($0.origin).description }
        TimelineView(ActivitySchedule(items: snapshot.value.items.map(\.record), origin: origin)) { _ in
            #if os(macOS)
            let _ = MacHangDiagnostics.shared.mark("activity.render")
            #endif
            let now = ServerClock.shared.now(origin: origin)
            let visible = Self.visible(snapshot.value.items, now: now)
            VStack(spacing: 6) {
                ForEach(visible) { item in ThreadActivityCard(item: item, now: now, inspect: { inspect(AgentSessionLink(id: item.id, agent: item.record.agentNpub, turn: item.record.turnId, row: item.id)) }) }
            }
            .padding(.horizontal, 12)
            .padding(.top, visible.isEmpty ? 0 : 6)
            .onChange(of: Self.tail(visible, now: now)) { _, tail in onTail(tail) }
        }
        .task(id: target.threadId) { start() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active, let thread = target.threadId { model.openThreadActivity(thread, channelId: target.channelId, in: workspace) }
        }
    }

    static func visible(_ items: [ThreadActivitySnapshot.Item], now: Date) -> [ThreadActivitySnapshot.Item] {
        var shownTerminal = false
        // Newer same-agent work in this thread retires that agent's older failed/stopped attempts from the strip.
        let superseded = AgentLiveness.supersededFailures(items.map(\.record), now: now)
        return items.filter { !superseded.contains($0.id) }.prefix(shown).filter { item in
            let phase = AgentLiveness.phase(item.record, now: now)
            if phase.isLive { return true }
            if phase == .stopped {
                // A turn that stopped responding stays readable for the display window, then leaves the header.
                guard let clear = AgentLiveness.clearsAt(item.record) ?? item.record.leaseExpiresAt else { return false }
                return now.timeIntervalSince(clear) < AgentLiveness.stoppedDisplayWindow
            }
            // Only the newest finished turn, and only if it said something.
            guard !shownTerminal, !item.commentary.isEmpty else { return false }
            shownTerminal = true
            return true
        }
    }

    static func tail(_ items: [ThreadActivitySnapshot.Item], now: Date) -> String {
        items.map { "\($0.id):\($0.commentary.last?.sequence ?? -1):\(AgentLiveness.phase($0.record, now: now).isLive)" }.joined(separator: ",")
    }

    private func start() {
        guard let threadId = target.threadId else { return }
        let w = target.workspaceId, store = store, target = target
        snapshot.start(store: store, keepingValue: true, matches: { key in
            (key.workspaceId == w || key.workspaceId == nil) && [.agents, .members, .profiles].contains(key.table)
        }) {
            let records = try await store.reader.threadAgentActivities(workspaceId: w, threadId: threadId, limit: Self.shown + 2)
            let history = try await store.reader.agentCommentary(workspaceId: w, activityRowIds: records.map(\.id))
            let people = try await store.reader.people(connectionId: target.connectionId, workspaceId: w)
            return ThreadActivitySnapshot(items: records.map { record in
                var lines = history[record.id] ?? []
                // A lifecycle whose history is not stored yet still shows the snapshot's newest public line.
                if lines.isEmpty, record.state == "working", let text = record.latestText {
                    lines = [AgentCommentaryEntry(activityRowId: record.id, turnId: record.turnId, sequence: record.sequence, deliveryCursor: nil,
                                                  label: nil, summary: nil, body: text, createdAt: record.updatedAt)]
                }
                return .init(record: record, agent: people.name(record.agentNpub), commentary: lines)
            })
        }
        model.openThreadActivity(threadId, channelId: target.channelId, in: workspace)
    }
}

/// Refreshes while anything is live: every `AgentLiveness.refreshInterval` and exactly at each clear point.
private struct ActivitySchedule: TimelineSchedule {
    let items: [AgentActivityRecord]
    let origin: String?

    func entries(from startDate: Date, mode: TimelineScheduleMode) -> AnyIterator<Date> {
        let now = ServerClock.shared.now(origin: origin)
        let clears = items.compactMap(AgentLiveness.clearsAt).filter { $0 > now }.map { ServerClock.shared.local($0, origin: origin) }
        let live = !clears.isEmpty
        // Stopped turns also leave the header after their display window.
        let windows = items.compactMap { a -> Date? in
            guard AgentLiveness.phase(a, now: now) == .stopped, let clear = AgentLiveness.clearsAt(a) ?? a.leaseExpiresAt else { return nil }
            let end = clear.addingTimeInterval(AgentLiveness.stoppedDisplayWindow)
            return end > now ? ServerClock.shared.local(end, origin: origin) : nil
        }
        var pending = (clears + windows).sorted()
        var next = startDate
        var first = true
        return AnyIterator {
            if first { first = false; return startDate }
            guard live || !pending.isEmpty else { return nil }
            let periodic = live ? next.addingTimeInterval(AgentLiveness.refreshInterval) : .distantFuture
            if let exact = pending.first, exact <= periodic {
                pending.removeFirst()
                next = exact
                return exact
            }
            guard live else { return nil }
            next = periodic
            return periodic
        }
    }
}

private struct ThreadActivityCard: View {
    let item: ThreadActivitySnapshot.Item
    let now: Date
    let inspect: () -> Void
    @State private var expanded: Bool?

    var body: some View {
        let phase = AgentLiveness.phase(item.record, now: now)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Button {
                    expanded = !open(phase)
                } label: {
                    Image(systemName: open(phase) ? "chevron.down" : "chevron.right")
                        .frame(width: 28, height: 28).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(open(phase) ? "Collapse updates" : "Expand updates")
                .accessibilityIdentifier("thread.activity.disclosure")
                Button(action: inspect) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        if phase == .working {
                            ProgressView().controlSize(.mini).accessibilityHidden(true)
                        } else {
                            Image(systemName: icon(phase)).font(.amb(.caption)).foregroundStyle(tint(phase)).accessibilityHidden(true)
                        }
                        Text(item.agent).font(.amb(.caption).weight(.semibold)).foregroundStyle(Amb.foreground).lineLimit(1)
                        Text(status(phase)).font(.amb(.caption)).foregroundStyle(tint(phase)).lineLimit(1)
                            .accessibilityIdentifier("thread.activity.status")
                        Spacer(minLength: 0)
                        Label("View session", systemImage: "arrow.up.right.square").lineLimit(1).font(.amb(.caption))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("thread.activity.header")
            }
            if open(phase) {
                let lines = expanded == true ? item.commentary : Array(item.commentary.suffix(3))
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(lines) { entry in
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(entry.text).font(.amb(.caption)).foregroundStyle(phase.isLive ? Amb.foreground : Amb.mutedForeground)
                                .lineLimit(nil).multilineTextAlignment(.leading).textSelection(.enabled)
                            Spacer(minLength: 4)
                            Text(ChatTime.label(entry.createdAt)).font(.amb(.caption2)).foregroundStyle(Amb.mutedForeground)
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("thread.activity.line")
                    }
                }
                .padding(.leading, 20)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Amb.muted.opacity(phase.isLive ? 0.6 : 0.3), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("thread.activity")
    }

    private func open(_ phase: AgentActivityPhase) -> Bool { expanded ?? phase.isLive }

    private func status(_ phase: AgentActivityPhase) -> String {
        switch phase {
        case .working:
            if let last = lastUpdate ?? Self.time(item.record.createdAt), now.timeIntervalSince(last) >= AgentLiveness.quietThreshold {
                return "Still working · no update for \(Int(now.timeIntervalSince(last) / 60)) min"
            }
            return "Working…"
        case .waiting: return "Waiting for you"
        case .queued(let position): return position.map { "Queued · position \($0)" } ?? "Queued"
        case .stopped:
            let at = (lastUpdate ?? Self.time(item.record.updatedAt)).map { " · last update \(Self.clock.string(from: $0))" } ?? ""
            return "Stopped responding\(at)"
        case .completed: return "Earlier activity · completed"
        case .failed: return "Earlier activity · failed"
        case .cancelled: return "Earlier activity · cancelled"
        }
    }

    /// The newest public line's time (Tower's clock).
    private var lastUpdate: Date? { (item.commentary.last?.createdAt).flatMap(Self.time) }

    private static func time(_ text: String) -> Date? { AgentLiveness.serverDate(text) }

    private func icon(_ phase: AgentActivityPhase) -> String {
        switch phase {
        case .queued: "clock"
        case .waiting: "hand.raised"
        case .stopped: "exclamationmark.circle"
        case .failed: "xmark.circle"
        case .cancelled: "slash.circle"
        default: "checkmark.circle"
        }
    }

    private func tint(_ phase: AgentActivityPhase) -> Color {
        switch phase {
        case .working, .waiting: Amb.primaryText
        case .stopped, .failed: Amb.destructive
        default: Amb.mutedForeground
        }
    }

    private static let clock: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()
}

struct AgentSessionLink: Sendable, Equatable, Identifiable {
    let id: String
    let agent: String
    let turn: String?
    let row: String?

    nonisolated static func reply(_ message: MessageRecord) -> Self? {
        guard !message.deleted, let agent = message.senderNpub,
              message.raw.range(of: Data("ambulando_local_agent_job_id".utf8)) != nil,
              let object = try? JSONSerialization.jsonObject(with: message.raw) as? [String: Any],
              let metadata = object["metadata"] as? [String: Any],
              let job = metadata["ambulando_local_agent_job_id"] as? String, !job.isEmpty else { return nil }
        return Self(id: message.id, agent: agent, turn: job, row: nil)
    }
}

struct AgentSessionSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppModel.self) private var model
    let key: AgentSessionLink
    let target: ChatTarget
    let store: LocalStore
    let messages: [MessageRecord]
    let sessions: [String: AgentSessionLink]
    private struct History: Equatable, Sendable {
        var record: AgentActivityRecord?
        var prompt: MessageRecord?
        var lines: [AgentCommentaryEntry] = []
    }
    @State private var history = LiveQuery<History>(initial: History())

    var body: some View {
        VStack(alignment: .leading) {
            HStack {
                Text("Agent session").font(.headline)
                Spacer()
                Button("Done") { dismiss() }
            }
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    Text("Showing available public updates. Earlier history may be incomplete.").font(.caption).foregroundStyle(.secondary)
                    if let record = history.value.record {
                        let origin = model.connection.flatMap { try? TowerOrigin($0.origin).description }
                        TimelineView(.periodic(from: .now, by: 5)) { _ in
                            Text(status(record, now: ServerClock.shared.now(origin: origin))).font(.subheadline.bold())
                        }
                        if let prompt = history.value.prompt { entry("Request", prompt.createdAt, prompt.body) }
                        ForEach(history.value.lines) { line in
                            let text = details(line.label, line.summary, line.body)
                            entry(isTool(text) ? "Tool call" : "Update", line.createdAt, text)
                        }
                        let snapshot = details(record.label, record.summary, record.body)
                        if !snapshot.isEmpty && !history.value.lines.contains(where: {
                            details($0.label, $0.summary, $0.body) == snapshot
                        }) {
                            entry(isTool(snapshot) ? "Tool call" : "Latest", record.updatedAt, snapshot)
                        }
                    } else if history.loaded {
                        Text("No activity saved for this session.")
                    } else { ProgressView() }
                    ForEach(messages) { message in
                        if message.workspaceId == target.workspaceId, message.channelId == target.channelId,
                           message.threadId == target.threadId, message.senderNpub == key.agent,
                           let turn = key.turn, sessions[message.id]?.turn == turn,
                           key.row != nil || message.id == key.id {
                            entry("Reply", message.createdAt, message.body)
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            }
        }
        .padding()
        #if os(macOS)
        .frame(minWidth: 590, idealWidth: 900, minHeight: 460, idealHeight: 720)
        #endif
        .task(id: key.id) {
            guard let thread = target.threadId else { return }
            let w = target.workspaceId, channel = target.channelId, store = store, key = key
            history.start(store: store, keepingValue: false, matches: {
                ($0.workspaceId == w || $0.workspaceId == nil) && [.agents, .messages].contains($0.table)
            }) {
                let matches = try await store.reader.sessionActivities(workspaceId: w, threadId: thread, channel: channel, agent: key.agent, turn: key.turn, row: key.row).filter {
                    $0.channelId == channel && $0.agentNpub == key.agent && $0.turnId == key.turn && (key.row == nil || key.row == $0.id)
                }
                guard matches.count == 1, let record = matches.first else { return History() }
                var result = History(record: record)
                if let id = record.triggerMessageId, let prompt = try await store.reader.message(workspaceId: w, id: id),
                   !prompt.deleted, prompt.channelId == channel, prompt.threadId == thread { result.prompt = prompt }
                let lines = try await store.reader.agentCommentary(workspaceId: w, activityRowIds: [record.id], perActivity: 50)
                result.lines = (lines[record.id] ?? []).filter { $0.turnId == record.turnId }.sorted { $0.sequence < $1.sequence }
                return result
            }
        }
    }

    private func details(_ fields: String?...) -> String {
        var seen = Set<String>()
        return fields.compactMap { $0 }.filter { !$0.isEmpty && seen.insert($0).inserted }.joined(separator: "\n")
    }

    private func isTool(_ text: String) -> Bool {
        let tools = ["Read file", "Write file", "Edit file", "Search files", "Run command",
                     "Fetch web page", "Search the web", "Check workspace", "Tool"]
        return text.split(separator: "\n").contains { line in
            let parts = String(line).components(separatedBy: " · ")
            return parts.count == 2 && tools.contains(parts[0]) && ["started", "completed", "failed"].contains(parts[1])
        }
    }

    private func entry(_ title: String, _ time: String, _ body: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("\(title) · \(ChatTime.label(time))").font(.caption).foregroundStyle(.secondary)
            Text(verbatim: body).font(title == "Tool call" ? .system(.body, design: .monospaced) : .body)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Amb.muted.opacity(0.4), in: RoundedRectangle(cornerRadius: 10))
        .overlay(alignment: .leading) {
            Capsule().fill(title == "Tool call" ? Color.orange : Color.accentColor).frame(width: 3)
        }
    }

    private func status(_ record: AgentActivityRecord, now: Date) -> String {
        let phase = AgentLiveness.phase(record, now: now)
        let title: String = switch phase {
        case .working: "Working"
        case .waiting: "Waiting for you"
        case .queued: "Queued"
        case .completed: "Completed"
        case .cancelled: "Cancelled"
        case .failed: "Failed"
        case .stopped: "Stopped responding"
        }
        guard let start = ChatTime.date(record.createdAt),
              let end = phase.isLive ? now : ChatTime.date(record.terminalAt ?? record.updatedAt) else { return title }
        let seconds = max(0, Int(end.timeIntervalSince(start)))
        return "\(title) · \(seconds / 60)m \(seconds % 60)s"
    }
}
