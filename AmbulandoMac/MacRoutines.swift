import AmbulandoCore
import AmbulandoLocalAgent
import AppKit
import CryptoKit
import SwiftUI

private struct OutputActions: View {
  let text: String
  @State private var failed = false
  var body: some View {
    HStack {
      Button("Copy") {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
      }
      Button("Export output…") {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Routine-output.txt"
        if panel.runModal() == .OK, let url = panel.url {
          do { try text.write(to: url, atomically: true, encoding: .utf8) }
          catch { failed = true }
        }
      }
      if failed { Text("Could not save output.") }
    }
  }
}

private struct PendingPostAction: View {
  @Environment(AppModel.self) private var model
  let boundary: WorkspaceBoundary
  let partition: [String]
  let occurrence: String
  let reload: () async -> Void
  @State private var busy = false
  @State private var failure = ""

  var body: some View {
    VStack(alignment: .leading) {
      Button("Retry delivery only") {
        guard !busy, model.selectedWorkspaceBoundary == boundary else { return }
        busy = true
        Task {
          defer { busy = false }
          do {
            try await AgentRoutineSetup.retryDelivery(boundary: partition, occurrence: occurrence)
            failure = ""
          } catch { failure = error.localizedDescription }
          if model.selectedWorkspaceBoundary == boundary { await reload() }
        }
      }
      .disabled(busy)
      .accessibilityIdentifier("routine.retryDelivery." + occurrence)
      .help("Uses the original destination and permissions. No steps run again.")
      if !failure.isEmpty { Text(verbatim: failure).foregroundStyle(.red) }
    }
  }
}

private struct LocalRoutineOutput: View {
  @Environment(AppModel.self) private var model
  @State private var postedMessage: String?
  @State private var confirmDeletion = false
  let boundary: WorkspaceBoundary
  let service, channel: String
  let routine, version, occurrence: String
  var rawResult: String?
  @State private var answers = [SavedRoutineAnswer]()
  @State private var message = ""
  @State private var sync: RoutineSyncStatus?
  @State private var retrying = false
  private var partition: [String] {
    [boundary.origin, service, boundary.workspaceId, boundary.appNpub, boundary.signerNpub, channel, routine, version]
  }

  private func refresh() async {
    postedMessage = try? await AgentRoutineSetup.postedMessage(boundary: partition, occurrence: occurrence)
    do { sync = try await AgentRoutineSetup.syncStatus(boundary: partition, occurrence: occurrence) }
    catch { message = "Local sync status unavailable." }
  }

  var body: some View {
    VStack(alignment: .leading) {
      if let rawResult, let notice = try? CoreJSON.parse(Data(rawResult.utf8))["local_output"]?.text {
        Text(verbatim: notice).font(.callout)
      }
      if let rawResult, let body = try? CoreJSON.parse(Data(rawResult.utf8))["delivery"]?["body"]?.text,
         body.utf8.count >= 99_997, body.hasSuffix("… (See Run for the full result.)") {
        Text("The reply exceeds the chat size limit. The agent can only post the complete reply. The full answer is saved on the execution Mac.")
          .foregroundStyle(.orange)
      }
      switch sync {
      case .savedLocally:
        Text("Saved locally · Sync stopped. The assignment or signer is unavailable. No channel post confirmed.")
      case .pendingSync:
        Text("Execution finished · Answer saved on this Mac · Sync pending")
      case .deliveryStopped:
        Text("Answer saved and synced · Assignment changed · Channel post unconfirmed")
      case .pendingDelivery:
        Text("Answer saved and synced · Channel delivery unconfirmed")
        if let rawResult, let result = try? CoreJSON.parse(Data(rawResult.utf8)),
           result["delivery"]?["body"]?.text == "The full reply exceeds the chat post size. Open See Run for the result.",
           let step = result["output_step_id"]?.text,
           let reply = result["steps"]?[step]?["result"]?.text, reply.utf8.count > 8000 {
          Text("This older run saved a placeholder instead of the required excerpt. Retrying cannot change the signed result. Copy the saved answer to share it manually.")
            .foregroundStyle(.orange)
        }
      case .posted:
        Text("Answer saved and synced · Channel post confirmed")
      case .privateResult:
        Text("Answer saved and synced · No chat post requested")
      case nil:
        Text("No sync or delivery receipt on this Mac. Check the executing device.")
        if let rawResult, let result = try? CoreJSON.parse(Data(rawResult.utf8)), result["post_to_chat"] == .bool(true) {
          Text("Channel delivery unconfirmed on this Mac")
        }
      }
      if sync == .posted {
        if let postedMessage {
          Button("Open chat post") {
            guard model.selectedWorkspaceBoundary == boundary else { return }
            model.openRecord(kind: "chat", id: channel + "#" + postedMessage)
          }
        } else { Text("The post ID was not retained on this Mac.") }
      }
      if sync == .pendingSync || sync == .pendingDelivery {
        Button(sync == .pendingSync ? "Retry saved result sync" : "Retry delivery only") {
          retrying = true
          Task {
            defer { retrying = false }
            do {
              try await AgentRoutineSetup.retryDelivery(boundary: partition, occurrence: occurrence)
              message = ""
            } catch { message = error.localizedDescription }
            await refresh()
          }
        }.disabled(retrying)
        Text("Uses the original destination and permissions. No steps run again.").font(.caption)
      }
      Button("Show saved answers on this Mac") {
        Task {
          do {
            answers = try await AgentRoutineSetup.savedAnswers(origin: boundary.origin, service: service,
              workspace: boundary.workspaceId, app: boundary.appNpub, owner: boundary.signerNpub,
              channel: channel, routine: routine, version: version, occurrence: occurrence)
            message = answers.isEmpty ? "No saved answers for this run on this Mac." : ""
          } catch { message = "Could not read saved answers on this Mac." }
        }
      }
      if !message.isEmpty { Text(message) }
      if !answers.isEmpty {
        OutputActions(text: answers.map {
          $0.step + "\n" + $0.text + "\n" + String(decoding: $0.data ?? Data(), as: UTF8.self)
        }.joined(separator: "\n\n"))
        if sync == .posted || sync == .privateResult {
          Button("Delete local output…", role: .destructive) { confirmDeletion = true }
            .confirmationDialog("Permanently delete saved answers on this Mac?", isPresented: $confirmDeletion) {
              Button("Delete local answers", role: .destructive) {
                Task {
                  guard model.selectedWorkspaceBoundary == boundary else { return }
                  do {
                    try await AgentRoutineSetup.deleteCompletedAnswers(boundary: partition, occurrence: occurrence)
                    answers = []
                    message = "Local answers deleted. Shared history and chat are unchanged."
                  } catch { message = "Deletion unconfirmed. Refresh and check the Agent Host and run status." }
                  await refresh()
                }
              }
            } message: {
              Text("These may be the only copies. Cancel and export first to keep them. History and chat will remain.")
            }
        }
      }
      ForEach(answers) { answer in
        Text(verbatim: answer.step + (answer.partial ? " · Partial answer" : " · Final answer")).bold()
        Text(verbatim: answer.text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        if let data = answer.data, data != Data("null".utf8) {
          DisclosureGroup("Supporting data") {
            Text(verbatim: String(decoding: data, as: UTF8.self)).textSelection(.enabled)
          }
        }
      }
    }
    .task {
      repeat {
        await refresh()
        do { try await Task.sleep(for: .seconds(5)) } catch { return }
      } while !Task.isCancelled && (sync == .pendingSync || sync == .pendingDelivery || (sync == nil && rawResult == nil))
    }
  }
}

private struct RoutineBuilderSheet: Identifiable {
  let id = UUID()
  let initial: RoutineDefinition?
  let defaultChannelId: String
}

extension CoreJSON {
  fileprivate func label(_ key: String) -> String {
    self[key]?.text ?? self[key]?.number.map(String.init) ?? ""
  }
  fileprivate func stamp(_ field: String) -> String {
    let raw = label(field)
    return ChatTime.date(raw)?.formatted(date: .abbreviated, time: .shortened) ?? raw
  }
  fileprivate var key: String { label("id") }
  fileprivate var json: String {
    (try? String(decoding: canonicalData(), as: UTF8.self)) ?? "Unavailable"
  }
  fileprivate func belongs(to parent: CoreJSON, by field: String) -> Bool {
    label(field) == parent.key && self["container_id"] == parent["container_id"]
  }
}

/// A rejected claim can leave a valid admission with no completion. Merge only
/// within the already authorised channel, Routine and version partition.
enum MacRunHistory {
  static func matches(_ item: CoreJSON, attempt: RoutineAttempt) -> Bool {
    guard let admission = item["admission"] else { return false }
    guard let occurrence = attempt.occurrenceID else {
      return !attempt.source.isEmpty && admission["source_id"]?.text == attempt.source
    }
    return admission["occurrence_id"]?.text == occurrence
  }

  static func parse(_ item: CoreJSON, attempts: [RoutineAttempt], order: [String]) -> RoutineLedgerRun? {
    guard item["completion"]?.text == nil, item["result"]?.fields == nil,
      var fields = item.fields,
      let failed = attempts.first(where: { $0.state == "failed" && matches(item, attempt: $0) })
    else { return RoutineLedgerRun.parse(item, stepOrder: order) }
    fields["error"] = .string(failed.error ?? "Launch failed. Check the assignment and channel access.")
    return RoutineLedgerRun.parse(.object(fields), stepOrder: order)
  }
}

// Runtime ownership bounds lifetime to one signed-in workspace. Only retain
// display rows. Definitions, history and actions require a fresh library.
struct MacRoutineListCache {
  struct Key: Hashable {
    let boundary: WorkspaceBoundary
    let runtime: ObjectIdentifier
    let channel: String?
    let channels: [String: Int]
  }
  struct Row: Identifiable {
    let id, channel, name, state: String
  }
  let key: Key
  let rows: [Row]
  let saved = Date()
}

struct MacRoutines: View {
  @Environment(AppModel.self) private var model
  var chat: ChatTarget?
  var change: ((String) -> Void)?

  var body: some View {
    if let scope = model.selectedWorkspaceBoundary, model.agentAccount != nil,
       let target = model.personalInboxTarget(workspaceId: scope.workspaceId), target.isCurrent,
       target.boundary == scope, !target.entry.navigation.accessLost,
       chat == nil || (chat?.workspaceId == scope.workspaceId && chat?.connectionId == model.connection?.id) {
      let channels = target.entry.navigation.groups.flatMap(\.channels)
      let key = MacRoutineListCache.Key(boundary: scope, runtime: ObjectIdentifier(target.runtime),
        channel: chat?.channelId, channels: Dictionary(channels.map { ($0.id, $0.rowVersion) }, uniquingKeysWith: max))
      RoutineBrowser(chat: chat, change: change, cacheKey: key, runtimeOwner: target.runtime).id(key)
    } else {
      Text("Routines unavailable. Check workspace access.")
    }
  }
}

private struct RoutinePickupHealth: View {
  let boundary: WorkspaceBoundary
  @State private var lastSuccess: Date?
  @State private var problem: String?

  var body: some View {
    VStack(alignment: .leading) {
      if let lastSuccess {
        Text("This Mac last checked for requests \(lastSuccess.formatted())")
      } else {
        Text("This Mac hasn’t completed a request check this session.")
      }
      if let problem { Text(problem).foregroundStyle(.orange) }
    }
    .font(.caption)
    .task(id: boundary) {
      while !Task.isCancelled {
        let status = await MacRoutineExecution.receiver.health(for: boundary)
        guard !Task.isCancelled else { return }
        lastSuccess = status.lastSuccess
        problem = status.problem
        try? await Task.sleep(for: .seconds(3))
      }
    }
  }
}

private struct RoutineBrowser: View {
  @Environment(AppModel.self) private var model
  @Environment(\.dismiss) private var dismiss
  var chat: ChatTarget?
  var change: ((String) -> Void)?
  let cacheKey: MacRoutineListCache.Key
  let runtimeOwner: NativeWorkspaceRuntime
  @State private var pendingRow: MacRoutineListCache.Row?
  @State private var library: RoutineLibrary?
  private enum Page: String, CaseIterable {
    case overview = "Overview", all = "All Routines", schedule = "Schedule"
    case recent = "Runs", functions = "Functions", devices = "Devices"
  }
  @State private var rerun: String?
  @State private var showingRuns = false
  @State private var statusFilter = ""
  @State private var editionFilter = ""
  @State private var deviceFilter = ""
  @State private var showDismissed = false
  @State private var selection = Set<String>()
  @State private var undoDismissal = Set<String>()
  @AppStorage("MacRoutineDismissals.v1") private var hiddenData = Data()
  @State private var page = Page.overview
  private var recent: Bool { page == .recent }
  @State private var routine: CoreJSON?
  @State private var run: CoreJSON?
  @State private var refresh = UUID()
  @State private var busy = true
  @State private var savedNotice = ""
  @State private var notice = ""
  @State private var builderSheet: RoutineBuilderSheet?
  @State private var deletion: CoreJSON?

  @State private var togglingState = false
  @State private var confirmEnable = false
  @State private var devices: [WorkspaceRoutineDevice] = []
  @State private var memberNames = [String: String]()
  private func agentName(_ key: String) -> String {
    #if DEBUG
    if MacRoutineFixture.enabled && model.fixture != nil && key == FixtureTower.rick { return "Sample agent" }
    #endif
    guard let name = memberNames[key], !name.isEmpty, name != "Unknown person" else { return "Local agent" }
    return name
  }
  @State private var ledgerPages: [String: CoreJSON] = [:]
  @State private var manualHistory: [CoreJSON] = []
  @State private var historyError = ""
  @State private var historyRequests: [String: UUID] = [:]
  @State private var attempts: [String: [RoutineAttempt]] = [:]
  @State private var downloading: String?

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        if run != nil || routine != nil {
          Button {
            if run != nil { run = nil } else { routine = nil }
          } label: {
            Label("Back", systemImage: "chevron.left")
          }
        }
        Text(
          run != nil
            ? "Run details"
            : routine != nil ? "Routine details" : recent ? "Runs" : "Routines"
        )
        .font(.title2.bold())
        Spacer()
        Button {
          refresh = UUID()
        } label: {
          Label("Refresh", systemImage: "arrow.clockwise")
        }.disabled(busy)
        if chat != nil { Button("Done") { dismiss() } }
      }
      RoutinePickupHealth(boundary: cacheKey.boundary)
      ScrollView(.horizontal, showsIndicators: false) {
        HStack {
          ForEach(Page.allCases, id: \.self) { destination in
            Button(destination.rawValue) { select(destination) }
              .disabled(page == destination && routine == nil && run == nil)
              .accessibilityIdentifier("routines." + String(describing: destination))
          }
        }
      }
      Divider()
      if !notice.isEmpty { Text(notice).foregroundStyle(.secondary) }
      if page == .devices, let scope = model.selectedWorkspaceBoundary {
        ScrollView { RoutineDevicesPanel(scope: scope, changed: { devices = $0 }).id(scope.id) }
      } else if busy {
        if let cache = runtimeOwner.routineListCache, cache.key == cacheKey,
           cache.saved.timeIntervalSinceNow > -120, !cache.rows.isEmpty,
           page == .overview || page == .all {
          ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
              HStack {
                Text("Recent routines").font(.headline)
                ProgressView().controlSize(.small)
                Text("Refreshing…").foregroundStyle(.secondary)
              }
              ForEach(cache.rows) { row in
                Button {
                  pendingRow = row
                } label: {
                  GroupBox {
                    HStack {
                      Text(verbatim: row.name).font(.headline)
                      Text(row.state.capitalized).foregroundStyle(.secondary)
                      Spacer()
                      if pendingRow?.id == row.id { Text("Checking access…") }
                      Image(systemName: "chevron.right")
                    }.padding(6)
                  }
                }.buttonStyle(.plain).accessibilityIdentifier("routine.cached." + row.id)
              }
            }
          }
        } else { ProgressView("Loading Routines…") }
      } else if let library {
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 14) {
            if let run {
              details(run, library)
            } else if let routine {
              history(routine, library)
            } else {
              overview(library)
            }
          }.padding(3)
        }.id(run?.key ?? routine?.key ?? page.rawValue)
      }
      Spacer(minLength: 0)
    }
    .padding(20).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    .background(Amb.background)
    .confirmationDialog("Delete “\(deletion?.label("name") ?? "Routine")”?",
      isPresented: Binding(get: { deletion != nil }, set: { if !$0 { deletion = nil } }),
      titleVisibility: .visible, presenting: deletion) { item in
        Button("Delete Routine", role: .destructive) { toggleRoutineState(item, enable: false, delete: true) }
        Button("Cancel", role: .cancel) {}
      } message: { _ in
        Text("This removes the Routine for everyone and stops future schedules, triggers and manual launches. Runs already underway can finish. Run history and chat are kept.")
      }
    .sheet(item: $builderSheet) { item in
      if let scope = model.selectedWorkspaceBoundary {
        MacRoutineBuilder(
          scope: scope,
          devices: devices,
          initial: item.initial,
          defaultChannelId: item.defaultChannelId
        ) { receipt, outcome in
          savedNotice = "Saved v\(receipt.versionNo) (\(receipt.state)). " + outcome
          model.pendingRoutineTarget = AppModel.RoutineLinkTarget(
            workspaceId: scope.workspaceId, routineId: receipt.routineId)
          refresh = UUID()
        }
        .environment(model)
      }
    }
    .sheet(isPresented: Binding(get: { rerun != nil }, set: { if !$0 { rerun = nil } })) {
      if let library, let version = rerun, let proposal = library.proposals[version], proposal.isCurrent {
        VStack(alignment: .leading) {
          Text("Run again · Review the current edition").font(.headline)
          Text("Running this edition creates a new occurrence. Previous runs remain unchanged.")
          ScrollView { review(proposal, library) }
          Button("Done") { rerun = nil }
        }.padding().frame(minWidth: 600, minHeight: 480)
      } else { Button("Edition unavailable · Close") { rerun = nil }.padding() }
    }
    .task(id: recent) {
      if recent, let library { await ledgerHistory(library) }
    }
    .onChange(of: routine?.key) {
      showingRuns = false
      statusFilter = ""
      editionFilter = ""
      deviceFilter = ""
      selection.removeAll()
    }
    .task(id: routine?.key) {
      if let routine, let library, let channel = routine["container_id"]?.text,
        ledgerPages[channel] == nil
      {
        await ledgerHistory(library, channelOnly: channel)
      }
    }
    .onChange(of: model.pendingRoutineTarget) { _, target in
      guard chat == nil, let target, target.workspaceId == model.selectedWorkspaceBoundary?.workspaceId else { return }
      if !target.edit, let library, openLinkedRoutine(target.routineId, in: library) {
        model.pendingRoutineTarget = nil
      } else {
        refresh = UUID()
      }
    }
    .task(id: refresh) { await load() }
  }

  private func openLinkedRoutine(_ routineId: String, in data: RoutineLibrary) -> Bool {
    guard let match = data.rows["routines", default: []].first(where: {
      $0.label("state") != "archived" && $0.key.lowercased() == routineId.lowercased()
        && (chat == nil || $0.label("container_id") == chat?.channelId)
    }) else { return false }
    page = .overview
    run = nil
    routine = match
    return true
  }

  private func select(_ destination: Page) {
    pendingRow = nil
    page = destination
    routine = nil
    run = nil
  }

  private func load() async {
    busy = true
    devices = []
    library = nil
    ledgerPages = [:]
    manualHistory = []
    historyRequests = [:]
    attempts = [:]
    notice = savedNotice
    savedNotice = ""
    defer {
      if !Task.isCancelled {
        busy = false
      }
    }
    guard let scope = model.selectedWorkspaceBoundary, model.agentAccount != nil,
      chat == nil
        || (chat?.workspaceId == scope.workspaceId && chat?.connectionId == model.connection?.id),
      let target = model.personalInboxTarget(workspaceId: scope.workspaceId), target.isCurrent,
      let runtime = target.typed
    else {
      notice = "Routines unavailable. Sign in to a standard workspace with Routines v6."
      return
    }
    do {
      let validator: RoutineLibrary.Validator = {
        try RoutineEditionReview.validate(
          $0, routine: $1, version: $2, channel: $3, agent: $4, digest: $5)
      }
      #if DEBUG
      if MacRoutineFixture.enabled, model.fixture != nil, MacRoutineFixture.scenario.load() == "slow" {
        try await Task.sleep(for: .milliseconds(900))
      }
      #endif
      let fresh = try await target.runtime.engine.perform("routine-library", priority: .user) {
        try await runtime.routineLibrary(validate: validator)
      }
      guard !Task.isCancelled, target.isCurrent, model.selectedWorkspaceBoundary == scope,
        model.agentAccount != nil
      else { notice = "Workspace changed. Refresh Routines."; return }
      if let old = routine {
        routine = fresh.rows["routines"]?.first {
          $0.label("state") != "archived" && $0.key == old.key && $0["container_id"] == old["container_id"]
        }
      }
      if let old = run {
        run = fresh.runs.first { $0.key == old.key && $0["container_id"] == old["container_id"] }
      }
      guard target.runtime === runtimeOwner else { return }
      let rows = fresh.rows["routines", default: []].compactMap { item -> MacRoutineListCache.Row? in
        let channel = item.label("container_id")
        guard item.label("state") != "archived", cacheKey.channels[channel] != nil,
              chat == nil || chat?.channelId == channel else { return nil }
        return .init(id: item.key, channel: channel, name: item.label("name"), state: item.label("state"))
      }
      runtimeOwner.routineListCache = .init(key: cacheKey, rows: rows)
      library = fresh
      let members = (try? await target.store.reader.members(workspaceId: scope.workspaceId)) ?? []
      guard !Task.isCancelled, target.isCurrent, model.selectedWorkspaceBoundary == scope else { return }
      memberNames = Dictionary(members.map { ($0.npub, $0.label) }, uniquingKeysWith: { first, _ in first })
      if chat == nil, let targetLink = model.pendingRoutineTarget, targetLink.workspaceId == scope.workspaceId {
        if !openLinkedRoutine(targetLink.routineId, in: fresh) {
          notice = "Routine not found or access denied in this workspace."
        }
        if targetLink.edit, let item = routine, item.key == targetLink.routineId {
          if let version = versions(item, fresh).first, let definition = fresh.definitions[version.key] {
            builderSheet = .init(initial: definition, defaultChannelId: definition.channelId)
          } else { notice = "Cannot edit this version. Check access or refresh." }
        }
        model.pendingRoutineTarget = nil
      }
      if let row = pendingRow {
        routine = fresh.rows["routines"]?.first {
          $0.key == row.id && $0.label("container_id") == row.channel && $0.label("state") != "archived"
        }
        pendingRow = nil
      }
      busy = false
      if recent {
        await ledgerHistory(fresh)
      } else if let activeRoutine = routine, let channel = activeRoutine["container_id"]?.text {
        await ledgerHistory(fresh, channelOnly: channel)
      }
      if let rows = try? await target.runtime.engine.perform("routine-device-directory", priority: .user, {
        try await runtime.routineDevices(.list)
      }), !Task.isCancelled, target.isCurrent, model.selectedWorkspaceBoundary == scope {
        devices = rows
      }
    } catch {
      guard !Task.isCancelled else { return }
      runtimeOwner.routineListCache = nil
      pendingRow = nil
      switch (error as? FreshCoreError)?.code {
      case "standard_workspace_required":
        notice = "Routines require a verified standard workspace."
      case "routine_profile_unavailable":
        notice = "The verified Routines v6 service is unavailable."
      default: notice = "Cannot read Routines. Check your channel permissions and connection."
      }
    }
  }

  private func ledgerHistory(_ data: RoutineLibrary, more: String? = nil, channelOnly: String? = nil, polling: Bool = false) async {
    guard let scope = model.selectedWorkspaceBoundary,
      let target = model.personalInboxTarget(workspaceId: scope.workspaceId), target.isCurrent,
      target.runtime === runtimeOwner, scope == cacheKey.boundary,
      let runtime = target.typed else { return }
    let channels = Set((data.rows["routines", default: []] + data.rows["routine_versions", default: []]).compactMap { $0["container_id"]?.text })
    historyError = ""
    if more == nil {
      do {
        let records = try await runtime.manualRunHistory()
      guard !Task.isCancelled, target.isCurrent, model.selectedWorkspaceBoundary == scope else { return }
        manualHistory = records
      } catch {
        guard !Task.isCancelled, target.isCurrent, model.selectedWorkspaceBoundary == scope else { return }
        historyError = "Manual run history unavailable. Check workspace access before retrying."
      }
    }
    for channel in channels.sorted() where (chat == nil || channel == chat?.channelId)
      && (more == nil || more == channel)
      && (channelOnly == nil || channelOnly == channel) {
      let request = UUID()
      historyRequests[channel] = request
      if let service = model.connection?.towerNpub, more == nil, model.fixture == nil {
        for proposal in data.proposals.values where proposal.channel == channel {
          let rows = try? await AgentRoutineSetup.attempts(origin: scope.origin, service: service,
            workspace: scope.workspaceId, app: scope.appNpub, owner: scope.signerNpub,
            channel: channel, routine: proposal.payload.label("routine_id"), version: proposal.version)
          guard !Task.isCancelled, target.isCurrent, model.selectedWorkspaceBoundary == scope else { return }
          guard historyRequests[channel] == request else { return }
          if rows == nil { historyError = "Local launch status is unavailable. Check Recent Runs before retrying." }
          if let rows { attempts[proposal.version] = rows }
        }
      }
      let previous = more == nil ? nil : ledgerPages[channel]
      do {
        let page = try await runtime.routineHistory(channel: channel, cursor: previous?["next_cursor"]?.text)
        guard !Task.isCancelled, target.isCurrent, model.selectedWorkspaceBoundary == scope else { return }
        guard historyRequests[channel] == request else { return }
        let incoming = page["items"]?.values ?? []
        let newIDs = Set(incoming.compactMap { $0["admission"]?["occurrence_id"]?.text })
        var items = (previous?["items"]?.values ?? []).filter {
          !newIDs.contains($0["admission"]?.label("occurrence_id") ?? "")
        } + incoming
        var cursor = page["next_cursor"] ?? .null
        if polling, let old = ledgerPages[channel], let earlier = old["items"]?.values, earlier.count > 10 {
          let ids = Set(items.compactMap { $0["admission"]?["occurrence_id"]?.text })
          items += earlier.dropFirst(10).filter { !ids.contains($0["admission"]?.label("occurrence_id") ?? "") }
          cursor = old["next_cursor"] ?? .null
        }
        ledgerPages[channel] = .object([
          "items": .array(items),
          "next_cursor": cursor
        ])
      } catch {
        guard !Task.isCancelled, historyRequests[channel] == request else { return }
        historyError = "Unable to refresh. Showing available history on this Mac."
      }
    }
  }

  private func activityLabel(_ activity: RoutineActivity) -> String {
    switch activity {
    case .preparing: "Preparing local session"
    case .promptSent: "Prompt sent to local worker"
    case .turnStarted: "Prompt sent · Codex turn started"
    case .modelRequest: "Prompt sent · Model request received by gateway"
    case .toolEvent: "Prompt sent · Tool activity reported"
    }
  }

  private func activeRun(_ run: RoutineLedgerRun, name: String, attempt: RoutineAttempt?,
                         proposal: RoutineProposal?) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Label(attempt?.state == "unconfirmed" ? "Outcome unconfirmed" : run.state == "admitted" ? "Waiting for assigned Mac" : run.displayState, systemImage: "clock").foregroundStyle(Color.accentColor)
        Text(verbatim: name).bold()
        Spacer()
        if attempt?.state != "pendingSync", attempt?.state != "unconfirmed", let date = ChatTime.date(run.recordedAt), date <= Date() {
          Text("Elapsed")
          Text(date, style: .timer).monospacedDigit().fixedSize()
        }
      }.font(.headline)
      if attempt?.state == "unconfirmed" {
        Text("Step output saved on this Mac. No confirmed outcome in run history.")
        if let error = attempt?.error { Text(verbatim: error).font(.caption) }
      } else if attempt?.state == "pendingSync" {
        if let error = attempt?.error { Text(verbatim: error).font(.caption) }
      } else if let sessions = attempt?.sessions, attempt?.state == "running", !sessions.isEmpty {
        ForEach(sessions, id: \.job) { session in
          Text(verbatim: session.step + " · " + agentName(session.agent)).bold()
          Text(activityLabel(session.activity))
          if let id = session.providerSession {
            Text("Session " + id.uuidString.lowercased()).font(.caption.monospaced())
          }
          Text("Local job " + session.job).font(.caption.monospaced())
        }
      } else {
        if let steps = proposal?.payload["steps"]?.values, let first = steps.first {
          let config = try? CoreJSON.parse(Data(first.label("config_json").utf8))
          let agent = config?["agent"]?.text.map { " · " + agentName($0) } ?? ""
          Text(verbatim: "Plan · " + first.stepKey + agent + (steps.count > 1 ? " and " + String(steps.count - 1) + " more" : ""))
        }
        Text("No live step or prompt confirmation available.").foregroundStyle(.secondary)
      }
      if let proposal, let boundary = model.selectedWorkspaceBoundary,
         let service = model.connection?.towerNpub, model.fixture == nil {
        LocalRoutineOutput(boundary: boundary, service: service, channel: proposal.channel,
          routine: run.subjectId, version: run.versionId, occurrence: run.occurrenceId)
          .id([boundary.id, service, proposal.channel, run.subjectId, run.versionId, run.occurrenceId])
      }
      Text("Occurrence " + run.occurrenceId).font(.caption.monospaced()).foregroundStyle(.secondary)
    }
    .textSelection(.enabled).padding(12).background(Color.accentColor.opacity(0.09), in: RoundedRectangle(cornerRadius: 10))
    .accessibilityIdentifier("routine.active." + run.occurrenceId)
  }

  @ViewBuilder private func ledgerRunCard(_ parsed: RoutineLedgerRun, name: String, data: RoutineLibrary, channel: String?, savedLocally: Bool) -> some View {
    let badgeColor: Color = parsed.isFailed ? .red
      : parsed.state == "succeeded" ? .green
      : parsed.state == "claimed" ? .orange : .secondary
    let stateLabel = ["claimed", "admitted"].contains(parsed.state)
      ? (savedLocally ? "Saved locally" : "Outcome unconfirmed") : parsed.displayState
    let edition = data.proposals[parsed.versionId].flatMap {
      $0.channel == channel && $0.payload.label("routine_id") == parsed.subjectId ? $0 : nil
    }
    let stepNames = edition?.payload["steps"]?.values ?? []
    let stamp = ChatTime.date(parsed.recordedAt)?.formatted(date: .abbreviated, time: .shortened) ?? parsed.recordedAt

    DisclosureGroup {
      VStack(alignment: .leading, spacing: 8) {
        let starts = parsed.steps.compactMap { $0.startedAt.flatMap { ChatTime.date($0) } }
        let ends = parsed.steps.compactMap { $0.finishedAt.flatMap { ChatTime.date($0) } }
        if let start = starts.min(), let end = ends.max(), starts.count == parsed.steps.count,
           ends.count == starts.count, end >= start {
          Text("Step duration · " + Duration.seconds(end.timeIntervalSince(start)).formatted(.units(allowed: [.hours, .minutes, .seconds])))
        } else { Text("Full timing was not recorded.") }
        DisclosureGroup("Run identifiers") {
          Text("Routine " + parsed.subjectId + " · Edition " + parsed.versionId)
          Text("\(parsed.kind.capitalized) trigger · Occurrence \(parsed.occurrenceId)")
        }
          .font(.caption.monospaced())
          .foregroundStyle(.secondary)
        if let parent = parsed.parentOccurrenceId {
          Text("Parent run \(parent)").font(.caption.monospaced()).foregroundStyle(.secondary)
        }
        if let err = parsed.error, !err.isEmpty {
          HStack(alignment: .top, spacing: 6) {
            Image(systemName: "exclamationmark.octagon.fill").foregroundStyle(.red)
            VStack(alignment: .leading, spacing: 2) {
              Text(parsed.failedStep.map { "Failed at step \($0)" } ?? "Run failed")
                .font(.caption.bold()).foregroundStyle(.red)
              Text(verbatim: err.contains("assignment_unavailable") ? MacRoutineExecution.message(FreshCoreError("assignment_unavailable")) : err).font(.callout)
              if let code = parsed.errorCode, !code.isEmpty {
                Text("Error code: \(code)").font(.caption2.monospaced()).foregroundStyle(.secondary)
              }
            }
          }
          .padding(8)
          .frame(maxWidth: .infinity, alignment: .leading)
          .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        }
        if let channel, let boundary = model.selectedWorkspaceBoundary,
          let service = model.connection?.towerNpub, model.fixture == nil {
          LocalRoutineOutput(boundary: boundary, service: service, channel: channel, routine: parsed.subjectId,
            version: parsed.versionId, occurrence: parsed.occurrenceId, rawResult: parsed.rawResultJSON)
            .id([boundary.id, service, channel, parsed.subjectId, parsed.versionId, parsed.occurrenceId])
        }
        if !parsed.steps.isEmpty {
          VStack(alignment: .leading, spacing: 8) {
            ForEach(parsed.steps) { step in
              GroupBox {
                VStack(alignment: .leading, spacing: 5) {
                  HStack {
                    let title = stepNames.first { $0.stepKey == step.stepKey }?.label("title")
                    Text(verbatim: title ?? step.stepKey).font(.headline)
                    Text(step.state.capitalized)
                      .font(.caption2.bold())
                      .padding(.horizontal, 6)
                      .padding(.vertical, 2)
                      .background((step.state == "failed" ? Color.red : Color.green).opacity(0.14), in: Capsule())
                      .foregroundStyle(step.state == "failed" ? .red : .green)
                    Spacer()
                  }
                  if let definition = stepNames.first(where: { $0.stepKey == step.stepKey }),
                     let config = try? CoreJSON.parse(Data(definition.label("config_json").utf8)),
                     let agent = config["agent"]?.text {
                    Text("Agent · " + agentName(agent) + " · " + agent)
                  } else { Text("No agent recorded for this step.").foregroundStyle(.secondary) }
                  if step.repairAttempted {
                    Text("Corrective retry attempted")
                      .font(.caption2.bold())
                      .padding(.horizontal, 6)
                      .padding(.vertical, 2)
                      .background(Color.orange.opacity(0.14), in: Capsule())
                      .foregroundStyle(.orange)
                  }
                  if step.inputsJSON == nil { Text("Inputs were not retained.").foregroundStyle(.secondary) }
                  if let start = step.startedAt {
                    let date = ChatTime.date(start)
                    let when = date?.formatted(date: .abbreviated, time: .shortened) ?? start
                    HStack {
                      Text("Started " + when)
                      if let date, let end = step.finishedAt.flatMap({ ChatTime.date($0) }), end >= date {
                        Text("· " + Duration.seconds(end.timeIntervalSince(date)).formatted(.units(allowed: [.hours, .minutes, .seconds])))
                      }
                    }.font(.callout).foregroundStyle(.secondary)
                  }
                  if let raw = step.inputsJSON, let inputs = try? CoreJSON.parse(Data(raw.utf8)).fields,
                     !inputs.isEmpty {
                    Text("Inputs").font(.caption.bold()).foregroundStyle(.secondary)
                    ForEach(inputs.keys.sorted(), id: \.self) { name in
                      if let value = inputs[name] {
                        Text(verbatim: name + " · " + (value.text ?? value.json)).font(.callout)
                      }
                    }
                  }
                  if let reply = step.result, !reply.isEmpty {
                    Divider()
                    Label("Output", systemImage: "text.alignleft").font(.caption.bold()).foregroundStyle(.secondary)
                    OutputActions(text: reply)
                    Text(verbatim: reply).font(.body).accessibilityIdentifier("routine.step." + step.stepKey)
                  }
                  if let err = step.error, !err.isEmpty {
                    Text(verbatim: err + (step.errorCode.map { " (\($0))" } ?? ""))
                      .font(.callout)
                      .foregroundStyle(.red)
                  }
                  if !step.validationErrors.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                      Label(
                        "Validation issues (\(step.validationErrors.count))",
                        systemImage: "exclamationmark.triangle.fill"
                      )
                      .font(.caption.bold())
                      .foregroundStyle(.orange)
                      ForEach(step.validationErrors) { vErr in
                        Text(verbatim: "• \(vErr.path): \(vErr.message) (\(vErr.code))")
                          .font(.caption)
                      }
                      Text("Response and saved data are preserved for review.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                    .accessibilityIdentifier("routine.step.validationErrors." + step.stepKey)
                  }
                  let stepExpectedData: AmbulandoCore.RoutineExpectedData? = {
                    guard let def = stepNames.first(where: { $0.stepKey == step.stepKey }),
                      let cfg = try? CoreJSON.parse(Data(def.label("config_json").utf8)),
                      let rawExpected = cfg["expected_data"], rawExpected != .null
                    else { return nil }
                    return try? AmbulandoCore.RoutineExpectedData.parse(rawExpected)
                  }()
                  if step.dataJSON != nil || step.stepData != nil || step.dataOmitted {
                    RoutineSavedDataSection(
                      step: step,
                      expectedData: stepExpectedData,
                      channel: channel,
                      subjectId: parsed.subjectId,
                      occurrenceId: parsed.occurrenceId,
                      boundary: model.selectedWorkspaceBoundary
                    )
                    .id("\(parsed.occurrenceId):\(step.stepKey):\(step.stepData?.revision ?? 0)")
                  }
                  if !step.files.isEmpty {
                    Text("Files: " + step.files.joined(separator: ", "))
                      .font(.caption).foregroundStyle(.secondary)
                  }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
              }
            }
          }
        }
        if let edition {
          DisclosureGroup("Exact edition · " + parsed.versionId) {
            Text(verbatim: edition.payload.json).font(.caption.monospaced())
          }
        } else { Text("Edition " + parsed.versionId + " is unavailable.") }
        if let raw = parsed.rawResultJSON {
          let outputMapping = edition.flatMap { data.definitions[$0.version]?.effectiveOutputs()["result"] }
          let mappedStep = outputMapping.flatMap { $0.hasSuffix(".result") ? String($0.dropLast(7)) : nil }
          if let result = try? CoreJSON.parse(Data(raw.utf8)),
             let key = result["output_step_id"]?.text ?? mappedStep,
             let output = parsed.steps.first(where: { $0.stepKey == key })?.result {
            DisclosureGroup("Final output") {
              Text(verbatim: output)
              OutputActions(text: output)
            }
          } else { Text("No final output retained in shared history. Check local answers on the executing device.") }
          DisclosureGroup("Raw result JSON") {
            OutputActions(text: raw)
            Text(verbatim: raw).font(.caption.monospaced())
          }
          .font(.caption)
        }
      }
      .padding(.top, 4)
      .textSelection(.enabled)
    } label: {
      HStack(spacing: 8) {
        Text(verbatim: name).font(.headline)
        if let edition { Text("v" + edition.payload.label("version_no")).foregroundStyle(.secondary) }
        Text(parsed.kind.capitalized)
        Text(stateLabel)
          .font(.caption2.bold())
          .padding(.horizontal, 6)
          .padding(.vertical, 2)
          .background(badgeColor.opacity(0.14), in: Capsule())
          .foregroundStyle(badgeColor)
        if !parsed.steps.isEmpty {
          Text("\(parsed.steps.count) \(parsed.steps.count == 1 ? "step" : "steps")")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        Spacer()
        if !stamp.isEmpty { Text(stamp).font(.caption).foregroundStyle(.secondary) }
      }
    }.accessibilityIdentifier("routine.ledger." + parsed.occurrenceId)
  }

  private func outstanding(_ proposal: RoutineProposal) -> [RoutineAttempt] {
    let items = ledgerPages[proposal.channel]?["items"]?.values ?? []
    return (attempts[proposal.version] ?? []).filter { attempt in
      !items.contains { item in
        guard let admission = item["admission"], admission["version_id"]?.text == proposal.version else { return false }
        return admission["subject_id"] == proposal.payload["routine_id"] && MacRunHistory.matches(item, attempt: attempt)
      }
    }
  }

  @ViewBuilder private func attemptCard(_ proposal: RoutineProposal, _ attempt: RoutineAttempt) -> some View {
    let version = proposal.version
    let historical = attempt.error?.contains("assignment_unavailable") == true
    let blocked = attempt.preflightCode != nil || historical || attempt.error?.hasPrefix("Run did not start.") == true
    DisclosureGroup {
      VStack(alignment: .leading, spacing: 6) {
        if let error = attempt.error {
          Label(historical ? MacRoutineExecution.message(FreshCoreError("assignment_unavailable")) : error,
                systemImage: "exclamationmark.triangle").fixedSize(horizontal: false, vertical: true)
        }
        if let occurrence = attempt.occurrenceID, let boundary = model.selectedWorkspaceBoundary,
           let service = model.connection?.towerNpub, model.fixture == nil {
          LocalRoutineOutput(boundary: boundary, service: service, channel: proposal.channel,
            routine: proposal.payload.label("routine_id"), version: version, occurrence: occurrence)
        }
        DisclosureGroup("Technical details") {
          Text("Edition " + version)
          Text("Source " + attempt.source)
          if let id = attempt.occurrenceID { Text("Run " + id) }
          if let code = attempt.preflightCode { Text(code) } else if historical { Text("assignment_unavailable") }
        }.font(.caption.monospaced()).textSelection(.enabled)
      }
    } label: {
        HStack {
          Text(proposal.payload.label("name") + " · v" + proposal.payload.label("version_no")).bold()
          Text(blocked ? "Did not start" : attempt.state == "pendingSync" ? "Sync pending" : attempt.state == "savedLocally" ? "Saved locally" : attempt.state.capitalized)
            .font(.caption.bold()).padding(.horizontal, 8).padding(.vertical, 3)
            .background(Color.secondary.opacity(0.12), in: Capsule())
          Spacer()
          Text(attempt.startedAt.formatted(date: .abbreviated, time: .shortened)).foregroundStyle(.secondary)
        }
    }.font(.callout)
  }

  private struct HistoryRow {
    let digest: String
    let channel, name: String
    let run: RoutineLedgerRun
    let proposal: RoutineProposal?
    let attempt: RoutineAttempt?
    var active: Bool { attempt?.executing == true && !run.isFailed && ["claimed", "admitted"].contains(run.state) }
  }

  private func historyRows(_ data: RoutineLibrary, filter: String?) -> [HistoryRow] {
    var rows = [HistoryRow]()
    for channel in ledgerPages.keys.sorted() {
      for item in ledgerPages[channel]?["items"]?.values ?? [] {
        guard let admission = item["admission"], filter == nil || admission["subject_id"]?.text == filter else { continue }
        let version = admission.label("version_id")
        let proposal = data.proposals[version]
        let scoped = proposal?.channel == channel && proposal?.payload["routine_id"] == admission["subject_id"]
        let local = scoped ? attempts[version] ?? [] : []
        let order = data.definitions[version]?.steps.map(\.stepKey)
          ?? proposal?.payload["steps"]?.values?.map(\.stepKey) ?? []
        guard let run = MacRunHistory.parse(item, attempts: local, order: order) else { continue }
        let name = proposal?.payload.label("name") ?? data.definitions[version]?.name
          ?? data.rows["routines"]?.first(where: { $0.key == run.subjectId })?.label("name") ?? run.subjectId
        rows.append(HistoryRow(digest: item["intent"]?.label("result_sha256") ?? "", channel: channel, name: name, run: run, proposal: scoped ? proposal : nil,
          attempt: local.first { MacRunHistory.matches(item, attempt: $0) }))
      }
    }
    return rows
  }

  private struct Entry: Identifiable {
    let id, version, device, status, channel, subject: String
    let date: Date?
    var occurrence: String { ledger?.run.occurrenceId ?? local?.occurrenceID ?? legacy?.key ?? local?.source ?? id }
    let ledger: HistoryRow?
    let local: RoutineAttempt?
    let legacy: CoreJSON?
    let active, dismissible: Bool
    let fingerprint: String

    var day: Date { date.map { Calendar.current.startOfDay(for: $0) } ?? .distantPast }
  }

  private func timeline(_ data: RoutineLibrary, filter: String?) -> [Entry] {
    var result = [Entry]()
    var seen = Set<String>()
    func append(_ channel: String, _ subject: String, _ version: String, _ occurrence: String,
                _ date: Date?, ledger: HistoryRow? = nil, local: RoutineAttempt? = nil, legacy: CoreJSON? = nil) {
      guard filter == nil || subject == filter, chat == nil || channel == chat?.channelId,
            !occurrence.isEmpty else { return }
      let key = [cacheKey.boundary.id, model.connection?.towerNpub ?? "", channel, subject, version, occurrence]
      let id = key.joined(separator: "/")
      guard seen.insert(id).inserted else { return }
      let proposal = data.proposals[version].flatMap {
        $0.channel == channel && $0.payload.label("routine_id") == subject ? $0 : nil
      }
      let device = legacy?["device_id"]?.text ?? proposal?.payload["assigned_device_id"]?.text ?? "Unknown device"
      let pending = legacy?["owner_manual"] == .bool(true) && legacy?["state"]?.text == "queued"
      let active = ledger?.active ?? (local?.executing == true || legacy?["awaiting_result"] == .bool(true))
      let state = ledger?.run.state ?? legacy?["state"]?.text ?? local?.state ?? ""
      let status: String
      if pending { status = "Queued" }
      else if TypedInboxRuntime.ManualRejection(rawValue: state) != nil { status = "Rejected" }
      else if legacy?["owner_manual"] == .bool(true), state == "claimed" { status = "Acknowledged · Outcome unconfirmed" }
      else if active { status = "Running" }
      else if ledger?.run.isFailed == true || state == "failed" { status = "Failed" }
      else if ["succeeded", "complete", "completed"].contains(state) { status = "Completed" }
      else if local?.state == "pendingSync" { status = "Sync pending" }
      else if local?.state == "savedLocally" { status = "Saved locally" }
      else { status = "Outcome unconfirmed" }
      let settled = ["posted", "privateResult"].contains(local?.localStatus ?? "")
      let safe = !active && local?.executing != true && ["Failed", "Completed"].contains(status) &&
        (local == nil || settled || (local?.state == "failed" && local?.localStatus == nil))
      let signature: [String] = [
        id, device, state, status, local?.localStatus ?? "", ledger?.run.errorCode ?? "",
        ledger?.digest ?? "", local?.error ?? "", legacy?.label("row_version") ?? ""
      ]
      let hash = Data(SHA256.hash(data: Data(signature.joined(separator: "\u{0}").utf8))).base64EncodedString()
      result.append(Entry(id: id, version: version, device: device, status: status, channel: channel, subject: subject,
                          date: date, ledger: ledger, local: local, legacy: legacy,
                          active: active, dismissible: safe, fingerprint: hash))
    }
    for row in historyRows(data, filter: filter) {
      append(row.channel, row.run.subjectId, row.run.versionId, row.run.occurrenceId,
             row.attempt?.startedAt ?? ChatTime.date(row.run.recordedAt) ??
               row.run.steps.compactMap { $0.startedAt.flatMap { ChatTime.date($0) } }.min(),
             ledger: row, local: row.attempt)
    }
    for proposal in data.proposals.values {
      for attempt in outstanding(proposal) {
        append(proposal.channel, proposal.payload.label("routine_id"), proposal.version,
               attempt.occurrenceID ?? "source-" + attempt.source, attempt.startedAt, local: attempt)
      }
    }
    for item in manualHistory + data.runs {
      append(item.label("container_id"), item.label("routine_id"), item.label("version_id"),
             item["occurrence_id"]?.text ?? item.key, ChatTime.date(item.label("started_at")) ?? ChatTime.date(item.label("queued_at")), legacy: item)
    }
    return result.sorted {
      if $0.active != $1.active { return $0.active }
      if $0.date == $1.date { return $0.id < $1.id }
      return ($0.date ?? .distantPast) > ($1.date ?? .distantPast)
    }
  }

  private func receiptLabel(_ value: String) -> String {
    switch RoutineSyncStatus(rawValue: value) {
    case .posted: "Synced · Posted"
    case .privateResult: "Synced · Private"
    case .pendingDelivery: "Synced · Delivery pending"
    case .deliveryStopped: "Synced · Delivery stopped"
    case .savedLocally: "Sync stopped · Delivery unknown"
    case .pendingSync: "Sync pending · Delivery unknown"
    case nil: "Receipt unavailable"
    }
  }

  private func saveHidden(_ values: Set<String>) {
    if let encoded = try? JSONEncoder().encode(values) { hiddenData = encoded }
  }

  private func filterMenu(_ title: String, _ values: [String], _ binding: Binding<String>,
                          label: @escaping (String) -> String = { $0 }) -> some View {
    let choices = Set(values + [binding.wrappedValue]).subtracting([""]).sorted()
    return Picker(title, selection: binding) {
      Text(title).tag("")
      ForEach(choices, id: \.self) { value in Text(verbatim: label(value)).tag(value) }
    }.labelsHidden()
  }

  @ViewBuilder private func entryCard(_ entry: Entry, _ data: RoutineLibrary) -> some View {
    if let row = entry.ledger {
      if row.active {
        activeRun(row.run, name: row.name, attempt: row.attempt, proposal: row.proposal)
      } else {
        ledgerRunCard(row.run, name: row.name, data: data, channel: row.channel,
                      savedLocally: row.attempt?.state == "savedLocally")
      }
    } else if let attempt = entry.local, let proposal = data.proposals[entry.version] {
      attemptCard(proposal, attempt)
    } else if let item = entry.legacy, item["owner_manual"] == .bool(true) {
      Text(verbatim: data.proposals[entry.version]?.payload.label("name") ?? entry.subject).font(.headline)
      if let answer = item["answer"]?.text {
        Text(verbatim: answer).textSelection(.enabled)
      } else if item["state"]?.text == "completed" {
        Text("Completed on the assigned Mac.")
      } else {
        if let reason = TypedInboxRuntime.ManualRejection(rawValue: item.label("state")) {
          Text("Rejected before launch. " + reason.explanation)
        } else if item["state"]?.text == "claimed" {
          Text("The assigned Mac acknowledged the request. Waiting for a confirmed result. Check that Mac before retrying.")
        } else if entry.active {
          Text("Waiting for the assigned Mac. Check its pickup status before retrying.")
        } else {
          Text("No confirmed result. Check the assigned Mac before retrying. This request will not replay automatically.")
        }
      }
    } else if let item = entry.legacy {
      runList([item], data)
    }
  }

  @ViewBuilder private func ledgerList(_ data: RoutineLibrary, routineFilter: String? = nil) -> some View {
    let rows = timeline(data, filter: routineFilter)
    let hidden = (try? JSONDecoder().decode(Set<String>.self, from: hiddenData)) ?? []
    let visible = rows.filter {
      (statusFilter.isEmpty || $0.status == statusFilter) &&
      (deviceFilter.isEmpty || $0.device == deviceFilter) &&
      (editionFilter.isEmpty || $0.version == editionFilter) &&
      (showDismissed || !$0.dismissible || !hidden.contains($0.fingerprint))
    }
    let selected = Set(visible.filter { $0.dismissible }.map(\.fingerprint)).intersection(selection).subtracting(hidden)
    HStack {
      filterMenu("All statuses", rows.map(\.status), $statusFilter)
      filterMenu("All editions", rows.map(\.version), $editionFilter) { id in
        let number = data.proposals[id]?.payload.label("version_no") ?? "?"
        return "v" + number + " · " + String(id.prefix(8))
      }
      filterMenu("All devices", rows.map(\.device), $deviceFilter) { id in
        devices.first { $0.id == id }.map { $0.name + " · " + id.prefix(8) } ?? id
      }
    }
    HStack {
      Button("Refresh status") {
        Task { await ledgerHistory(data, channelOnly: routineFilter == nil ? nil : routine?.label("container_id")) }
      }.accessibilityIdentifier("routine.refreshStatus")
      Toggle("Show dismissed", isOn: $showDismissed).accessibilityIdentifier("routine.showDismissed")
      Button("Dismiss on this Mac (\(selected.count))") {
        undoDismissal = selected
        saveHidden(hidden.union(selected))
        selection.removeAll()
      }.disabled(selected.isEmpty).accessibilityIdentifier("routine.dismiss")
      if !undoDismissal.isEmpty {
        Button("Undo") { saveHidden(hidden.subtracting(undoDismissal)); undoDismissal.removeAll() }
          .accessibilityIdentifier("routine.undo")
      }
    }
    if !historyError.isEmpty { Text(historyError).foregroundStyle(.secondary).accessibilityIdentifier("routine.historyError") }
    if visible.contains(where: { !$0.dismissible }) {
      Text("Active, pending and unconfirmed runs stay visible until their outcome is known.")
        .font(.caption).foregroundStyle(.secondary)
    }
    if visible.isEmpty { Text(rows.isEmpty ? "No available runs." : "No runs match these filters.") }
    ForEach(Array(visible.enumerated()), id: \.element.id) { index, entry in
      if index == 0 || visible[index - 1].active != entry.active || (!entry.active && visible[index - 1].day != entry.day) {
        Text(entry.active ? "Active" : entry.date == nil ? "Time unavailable" :
          entry.day.formatted(date: .complete, time: .omitted)).font(.headline)
      }
      VStack(alignment: .leading) {
        HStack {
          if entry.dismissible && hidden.contains(entry.fingerprint) {
            Button("Restore") { saveHidden(hidden.subtracting([entry.fingerprint])) }
              .accessibilityIdentifier("routine.restore." + entry.occurrence)
          } else if entry.dismissible {
            Toggle("Select", isOn: Binding(get: { selection.contains(entry.fingerprint) }, set: { checked in
              if checked { selection.insert(entry.fingerprint) } else { selection.remove(entry.fingerprint) }
            })).toggleStyle(.checkbox).labelsHidden().accessibilityIdentifier("routine.select." + entry.occurrence)
          }
          if entry.ledger == nil && entry.local == nil { Text(entry.status) }
          if let status = entry.local?.localStatus {
            Text(receiptLabel(status)).foregroundStyle(.secondary)
          }
          if entry.local?.localStatus == RoutineSyncStatus.pendingDelivery.rawValue,
             let occurrence = entry.local?.occurrenceID, let boundary = model.selectedWorkspaceBoundary,
             let service = model.connection?.towerNpub, model.fixture == nil {
            PendingPostAction(boundary: boundary,
              partition: [boundary.origin, service, boundary.workspaceId, boundary.appNpub, boundary.signerNpub,
                          entry.channel, entry.subject, entry.version], occurrence: occurrence) {
                await ledgerHistory(data, channelOnly: entry.channel)
              }
          }
          machine(entry.device, data)
          Spacer()
          if let proposal = data.proposals.values.first(where: {
            $0.isCurrent && $0.channel == entry.channel && $0.payload.label("routine_id") == entry.subject
          }), !entry.active, entry.status != "Outcome unconfirmed",
             entry.legacy?["owner_manual"] != .bool(true) || entry.legacy?["can_rerun"] == .bool(true) {
            Button("Run again…") { rerun = proposal.version }
          }
        }.font(.caption)
        entryCard(entry, data)
      }
      Divider()
    }
    ForEach(Set(rows.filter(\.active).map(\.channel)).sorted(), id: \.self) { channel in
      Color.clear.frame(height: 0).task {
        while !Task.isCancelled {
          do { try await Task.sleep(for: .seconds(5)) } catch { return }
          await ledgerHistory(data, channelOnly: channel, polling: true)
        }
      }
    }
    ForEach(ledgerPages.keys.sorted(), id: \.self) { channel in
      if ledgerPages[channel]?["next_cursor"]?.text != nil {
        Button("Earlier runs") { Task { await ledgerHistory(data, more: channel) } }
      }
    }
  }

  @ViewBuilder private func overview(_ data: RoutineLibrary) -> some View {
    let items = data.rows["routines", default: []].filter { item in
      guard item.label("state") != "archived", chat == nil || item.label("container_id") == chat?.channelId else { return false }
      guard page == .schedule || page == .functions else { return true }
      guard let version = versions(item, data).first else { return false }
      if let payload = data.proposals[version.key]?.payload {
        return page == .schedule
          ? payload["triggers"]?.values?.contains { $0.label("kind") == "schedule" } == true
          : payload["steps"]?.values?.contains { $0.label("kind") == "function" } == true
      }
      if let def = data.definitions[version.key] {
        return page == .schedule
          ? def.scheduleEnabled
          : def.steps.contains { $0.kind == "function" }
      }
      return false
    }

    let runs = data.runs.filter { chat == nil || $0.label("container_id") == chat?.channelId }
    if page == .overview || page == .all {
      let routineCount = items.count == 1 ? "1 routine" : "\(items.count) routines"
      Text(routineCount).font(.headline)
      HStack {
        Button("New Routine") {
          builderSheet = RoutineBuilderSheet(initial: nil, defaultChannelId: chat?.channelId ?? "")
        }
        .buttonStyle(.borderedProminent)
        .accessibilityIdentifier("routines.new")
        Button("Manage Routine Devices") { select(.devices) }
      }
      Text("Build Routines visually or ask an agent via the Ambulando CLI. Run prepares an unassigned version on its selected Mac.")
        .font(.callout).foregroundStyle(.secondary)
    }
    if recent {
      ledgerList(data)
    } else if items.isEmpty {
      Text(page == .schedule ? "No schedules in the latest versions."
        : page == .functions ? "No Fx functions in the latest versions."
        : "No visible Routines yet. Click New Routine to build one, or ask an agent via the Ambulando CLI.").foregroundStyle(.secondary)
    } else {
      if page == .schedule { Text("Latest schedules · Check Agent Host status in Routine details.") }
      if page == .functions { Text("Fx functions · Open a Routine to review the source.") }
      ForEach(items, id: \.key) { item in
        let latest = runs.first { $0.belongs(to: item, by: "routine_id") }
        let version = versions(item, data).first
        let proposal = data.proposals[version?.key ?? ""]
        let definition = data.definitions[version?.key ?? ""]
        let routineState = item.label("state").isEmpty ? "active" : item.label("state")
        HStack {
          Button {
            routine = item
          } label: {
            GroupBox {
              HStack {
                VStack(alignment: .leading, spacing: 5) {
                  HStack(spacing: 8) {
                    Text(verbatim: item.label("name")).font(
                      .headline)
                    Text(routineState == "paused" ? "Paused" : (definition?.scheduleEnabled == true ? "Workspace active" : "Active"))
                      .font(.caption2.bold())
                      .padding(.horizontal, 6)
                      .padding(.vertical, 2)
                      .background((routineState == "paused" ? Color.orange : Color.green).opacity(0.14), in: Capsule())
                      .foregroundStyle(routineState == "paused" ? .orange : .green)
                  }
                  Text(
                    version?.label("state") == "proposed"
                        ? "Saved version"
                        : version?.label("state") == "draft" ? "Draft" : routineState.capitalized
                  )
                  .foregroundStyle(Color.accentColor)
                  if let definition {
                    Text(definition.scheduleEnabled ? definition.schedule.displaySummary : "Manual only")
                      .font(.callout)
                  } else if let proposal {
                    Text(schedule(proposal.payload)).font(.callout)
                  }
                  if page == .functions, let proposal {
                    ForEach(proposal.payload["steps"]?.values ?? [], id: \.stepKey) { step in
                      if step.label("kind") == "function" {
                        Label(step.label("title"), systemImage: "function")
                      }
                    }
                  }
                  machine(
                    proposal?.payload.label("assigned_device_id") ?? version?.label(
                      "assigned_device_id") ?? item.label("assigned_device_id"), data)
                  if let latest {
                    summary(latest)
                  } else {
                    Text("Open execution history").foregroundStyle(.secondary)
                  }
                }
                Spacer()
                Image(systemName: "chevron.right")
              }.padding(6)
            }.contentShape(Rectangle())
          }.buttonStyle(.plain).accessibilityIdentifier("routine.item." + item.key)
          deleteButton(item)
        }
      }
    }
  }

  private func versions(_ item: CoreJSON, _ data: RoutineLibrary) -> [CoreJSON] {
    data.rows["routine_versions", default: []].filter { $0.belongs(to: item, by: "routine_id") }
      .sorted { ($0["version_no"]?.number ?? 0) > ($1["version_no"]?.number ?? 0) }
  }

  private func schedule(_ payload: CoreJSON) -> String {
    guard let trigger = payload["triggers"]?.values?.first(where: { $0.label("kind") == "schedule" })
    else { return "Manual" }
    guard let config = try? CoreJSON.parse(Data(trigger.label("config_json").utf8)),
      let days = config["weekdays"]?.values, let hour = config["hour"]?.number,
      let minute = config["minute"]?.number else { return "Schedule unavailable" }
    let names = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"]
    let weekdays = days.compactMap { day -> String? in
      guard let n = day.number, (1...7).contains(Int(n)) else { return nil }
      return names[Int(n) - 1]
    }.joined(separator: ", ")
    let time = String(format: "%02d:%02d", Int(hour), Int(minute))
    return "Manual · \(weekdays) at \(time) \(config.label("timezone"))"
  }

  private func machine(_ id: String, _ data: RoutineLibrary) -> some View {
    let device = data.rows["devices"]?.first { $0.key == id }
    let seen = device?.stamp("last_seen_at") ?? ""
    let status = seen.isEmpty ? ""
      : device?["status"]?.text.map { "Last reported " + $0 + " · " + seen } ?? "Availability unknown"
    let name = devices.first { $0.id == id }?.name ?? device?["name"]?.text ?? ("Unlisted device " + String(id.prefix(8)) + "…")
    return Label(
      status.isEmpty ? name : name + " · " + status, systemImage: "desktopcomputer"
    )
    .font(.callout).foregroundStyle(.secondary)
  }

  private func deleteButton(_ item: CoreJSON) -> some View {
    Button("Delete Routine…", systemImage: "trash", role: .destructive) { deletion = item }
      .disabled(togglingState)
      .accessibilityIdentifier("routine.delete." + item.key)
  }

  @ViewBuilder private func history(_ item: CoreJSON, _ data: RoutineLibrary) -> some View {
    let list = versions(item, data)
    let latestVersion = list.first
    let latestDef = latestVersion.flatMap { data.definitions[$0.key] }
    let currentState = item.label("state").isEmpty ? "active" : item.label("state")
    let isPaused = currentState == "paused"

    VStack(alignment: .leading, spacing: 10) {
      HStack(alignment: .center, spacing: 10) {
        Text(verbatim: item.label("name")).font(.title.bold())
        Text(isPaused ? "Paused" : (latestDef?.scheduleEnabled == true ? "Workspace active" : "Active"))
          .font(.caption.bold())
          .padding(.horizontal, 8)
          .padding(.vertical, 3)
          .background((isPaused ? Color.orange : Color.green).opacity(0.14), in: Capsule())
          .foregroundStyle(isPaused ? .orange : .green)
        Spacer()
        Button {
          if isPaused && latestDef == nil { notice = "Refresh and review this version before enabling." }
          else if isPaused && latestDef?.scheduleEnabled == true { confirmEnable = true }
          else { toggleRoutineState(item, enable: isPaused) }
        } label: {
          Label(isPaused ? "Enable" : "Pause", systemImage: isPaused ? "play.circle" : "pause.circle")
        }
        .disabled(togglingState)
        .confirmationDialog("Enable unattended runs on this Mac?", isPresented: $confirmEnable) {
          Button("Enable") {
            guard let version = latestVersion, let proposal = data.proposals[version.key], proposal.isCurrent else {
              notice = "Refresh and review the latest version before enabling."
              return
            }
            toggleRoutineState(item, enable: true, scheduled: proposal)
          }
        } message: {
          Text("Assign the current version and run it when due, even after restart or while Ambulando is closed. Existing schedules also resume.")
        }
        .accessibilityIdentifier("routine.toggleState." + item.key)
        Menu {
          Button("Copy reference", systemImage: "link") {
            let token = Mention(type: .routine, npub: item.key, label: item.label("name")).token
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(token, forType: .string)
            notice = "Routine reference copied."
          }.accessibilityIdentifier("routine.copyRef." + item.key)
        } label: {
          Image(systemName: "ellipsis.circle").accessibilityLabel("More actions")
        }.menuStyle(.borderlessButton).fixedSize()
      }
    }

    HStack {
      Button("Overview") { showingRuns = false }
        .disabled(!showingRuns).accessibilityIdentifier("routine.overview")
      if let latestDef {
        Button {
          builderSheet = RoutineBuilderSheet(initial: latestDef, defaultChannelId: item.label("container_id"))
        } label: {
          Label("Edit", systemImage: "pencil")
        }
        .accessibilityIdentifier("routine.edit." + item.key)
      }
      Button("Runs") { showingRuns = true }
        .disabled(showingRuns).accessibilityIdentifier("routine.runs")
      Spacer()
      deleteButton(item)
    }.buttonStyle(.bordered)
    if showingRuns {
      executionHistory(item, data)
    } else {
    Divider()
      ForEach(list, id: \.key) { version in
        if let proposal = data.proposals[version.key] {
          if version.key == list.first?.key {
            review(proposal, data)
          } else {
            DisclosureGroup("Version \(version.label("version_no"))") { review(proposal, data) }
          }
        } else if let draftDef = data.definitions[version.key] {
          GroupBox {
            VStack(alignment: .leading, spacing: 8) {
              HStack {
                Text("Version \(version.label("version_no")) · \(version.label("state").capitalized)").font(.headline)
                Spacer()
                Button("Edit draft") {
                  builderSheet = RoutineBuilderSheet(initial: draftDef, defaultChannelId: draftDef.channelId)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
              }
              Text(draftDef.scheduleEnabled ? draftDef.schedule.displaySummary : "Manual only").font(.callout)
              Text("\(draftDef.steps.count) \(draftDef.steps.count == 1 ? "step" : "steps") · Save a version to test it.")
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(6)
          }
        } else {
          Text(
            "Version \(version.label("version_no")) · \(version.label("state")) · No verified edition available."
          )
        }
      }
      if list.isEmpty { Text("No visible versions.") }
    }
  }

  private func toggleRoutineState(_ item: CoreJSON, enable: Bool, delete: Bool = false, scheduled: RoutineProposal? = nil) {
    guard let scope = model.selectedWorkspaceBoundary,
      let target = model.personalInboxTarget(workspaceId: scope.workspaceId),
      scope == cacheKey.boundary, target.boundary == scope, target.runtime === runtimeOwner,
      target.isCurrent, !togglingState, let runtime = target.typed
    else { return }
    let channel = item.label("container_id")
    togglingState = true
    Task {
      defer { togglingState = false }
      do {
        // The workspace row is the single pause switch for every client. Agent Host schedules stay
        // installed and skip slots while paused, so Enable resumes them without reassignment.
        if delete {
          try await runtime.deleteRoutine(item)
          guard target.isCurrent, model.selectedWorkspaceBoundary == scope else { return }
          runtimeOwner.routineListCache = nil
          savedNotice = "Routine deleted. Run history and chat are kept."
          if routine?.key == item.key { routine = nil }
          refresh = UUID()
          return
        }
        if let scheduled {
          _ = try MacRoutineExecution.hostKey(scheduled, target: target)
          let binding = try await runtime.assignmentDevice(scheduled)
          try await MacRoutineExecution.localCheck(target, model)(binding)
        }
        let state = try await runtime.setRoutineState(routineId: item.key, channel: channel, active: enable)
        guard target.isCurrent, model.selectedWorkspaceBoundary == scope else { return }
        if let scheduled {
          do {
            savedNotice = try await MacRoutineExecution.install(scheduled, target: target, model: model)
          } catch {
            savedNotice = "Workspace active. Schedule unconfirmed. " + MacRoutineExecution.message(error)
          }
          refresh = UUID()
          return
        }
        savedNotice = state == "paused" ? "Routine disabled. Future scheduled runs are paused." : "Routine enabled."
        refresh = UUID()
      } catch {
        guard target.isCurrent, model.selectedWorkspaceBoundary == scope else { return }
        if delete {
          savedNotice = "Deletion unconfirmed. Check access and review the latest Routine before trying again."
          refresh = UUID()
        } else {
          notice = scheduled == nil ? "Could not update Routine state. Check channel permissions and connection." : MacRoutineExecution.message(error)
        }
      }
    }
  }

  @ViewBuilder private func executionHistory(_ item: CoreJSON, _ data: RoutineLibrary) -> some View
  {
    Text("Execution history").font(.headline)
    VStack(alignment: .leading, spacing: 10) { ledgerList(data, routineFilter: item.key) }
  }

  @ViewBuilder private func review(_ proposal: RoutineProposal, _ data: RoutineLibrary) -> some View
  {
    let p = proposal.payload
    VStack(alignment: .leading, spacing: 9) {
      HStack(spacing: 14) {
        Text("v" + p.label("version_no")).font(.headline)
        Label(schedule(p), systemImage: "calendar")
        machine(p.label("assigned_device_id"), data)
      }
      if !p.label("summary").isEmpty { Text(verbatim: p.label("summary")).foregroundStyle(.secondary) }
      if proposal.isCurrent && data.rows["routines"]?.first(where: { $0.key == p.label("routine_id") })?.label("state") == "paused" {
        Text("This Routine is paused. Choose Enable Routine above to assign or test it. Enabling also resumes installed schedules.")
      } else if proposal.isCurrent {
        RoutineRunPanel(model: model, proposal: proposal,
          device: devices.first { $0.id == p.label("assigned_device_id") },
          createHere: { fingerprint in
            guard let match = devices.first(where: { !$0.revoked && $0.fingerprint == fingerprint }),
              var copy = data.definitions[proposal.version] else {
              notice = "Check this Mac’s enrolment in Devices, then reopen the routine."
              return
            }
            copy.assignedDeviceId = match.id
            builderSheet = RoutineBuilderSheet(initial: copy, defaultChannelId: proposal.channel)
          }) {
          Task { await ledgerHistory(data, channelOnly: proposal.channel) }
        }.id((model.selectedWorkspaceBoundary?.id ?? "") + proposal.version)
      }
      Text("Steps").font(.headline).padding(.top, 6)
      ForEach(p["steps"]?.values ?? [], id: \.stepKey) { step in
        GroupBox {
          DisclosureGroup {
            VStack(alignment: .leading, spacing: 6) {
              if let deps = step["depends_on"]?.values, !deps.isEmpty {
                Text("After " + deps.compactMap(\.text).joined(separator: ", "))
              }
              if let permissions = step["permissions"]?.values, !permissions.isEmpty {
                Text("Permissions · " + permissions.map { $0.text ?? $0.json }.joined(separator: ", "))
              }
              if let config = try? CoreJSON.parse(Data(step.label("config_json").utf8)) {
                Text(verbatim: config.label("prompt"))
                if config.label("provider") == "apple_on_device" {
                  Text("Apple on-device model · Requires macOS 26 and available Apple Intelligence · No tools")
                }
                if let action = config["action"] {
                  Text(action.label("kind") == "trigger_routine" ? "Invoke assigned child" : "Read pinned revision").bold()
                  Text(verbatim: action.json).font(.body.monospaced())
                  if let flag = action["whenTrue"]?.text { Text("Requires true input " + flag) }
                }
                if step.label("kind") == "function" {
                  Text(verbatim: "Fx v1 · " + config.label("sha256")).font(.caption.monospaced())
                  Text(verbatim: step.label("function_source")).font(.body.monospaced())
                }
                if let agent = config["agent"]?.text, !agent.isEmpty {
                  Label(agentName(agent), systemImage: "person.circle")
                    .help(agent)
                }
                if let mappings = config["inputs"]?.fields {
                  ForEach(mappings.keys.sorted(), id: \.self) { name in
                    Text(name + " ← " + (mappings[name]?.text ?? ""))
                  }
                }
                if let rawExpected = config["expected_data"], rawExpected != .null,
                   let expected = try? AmbulandoCore.RoutineExpectedData.parse(rawExpected) {
                  VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                      Text("Expected data (Ambulando CLI)").font(.caption.bold())
                      Text(expected.mode == .advanced ? "Advanced JSON" : "Typed fields")
                        .font(.caption2.bold())
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.12), in: Capsule())
                        .foregroundStyle(Color.accentColor)
                      if expected.validate {
                        Text(expected.repairAttempts > 0 ? "Validate · 1 retry" : "Validate · no retry")
                          .font(.caption2.bold())
                          .padding(.horizontal, 6)
                          .padding(.vertical, 2)
                          .background(Color.green.opacity(0.12), in: Capsule())
                          .foregroundStyle(.green)
                      }
                    }
                    ForEach(expected.summaryLines(), id: \.self) { line in
                      Text(verbatim: "• " + line).font(.caption).foregroundStyle(.secondary)
                    }
                    if let schema = expected.effectiveSchema {
                      DisclosureGroup("Generated JSON Schema") {
                        Text(verbatim: schema.prettyPrinted()).font(.caption2.monospaced())
                      }
                      .font(.caption)
                    }
                  }
                  .padding(8)
                  .frame(maxWidth: .infinity, alignment: .leading)
                  .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
                }
              }
            }
          } label: {
            VStack(alignment: .leading, spacing: 3) {
              Text(step.label("title").isEmpty ? step.stepKey : step.label("title")).bold()
              if let config = try? CoreJSON.parse(Data(step.label("config_json").utf8)) {
                if let agent = config["agent"]?.text, !agent.isEmpty {
                  Text(agentName(agent)).font(.caption.bold()).foregroundStyle(Color.accentColor)
                }
                Text(verbatim: config.label("prompt")).lineLimit(2).foregroundStyle(.secondary)
              }
            }
          }.frame(maxWidth: .infinity, alignment: .leading)
        }
      }
      DisclosureGroup("Version details") {
        Text("Version \(proposal.version)\nSHA-256 \(proposal.digest)\nDevice \(p.label("assigned_device_id"))")
        DisclosureGroup("Immutable content") { Text(verbatim: p.json) }
      }.font(.caption.monospaced()).foregroundStyle(.secondary)
      HStack {
        if let change {
          Button("Request change") {
            change(
              "Please revise Routine \(p.label("routine_id")) from version \(proposal.version) (number \(p.label("version_no"))) and save a new version. Requested change: "
            )
          }.accessibilityIdentifier("routine.change." + proposal.version)
        }
      }
    }.textSelection(.enabled)
  }

  @ViewBuilder private func summary(_ row: CoreJSON) -> some View {
    Text("\(row.stamp("queued_at")) · \(row.label("state")) · \(row.label("trigger_kind"))")
      .foregroundStyle(.secondary)
    Text(verbatim: row.label("summary"))
  }

  @ViewBuilder private func runList(_ rows: [CoreJSON], _ data: RoutineLibrary) -> some View {
    if rows.isEmpty { Text("No visible runs yet.").foregroundStyle(.secondary) }
    ForEach(rows, id: \.key) { row in
      Button {
        run = row
      } label: {
        HStack {
          VStack(alignment: .leading, spacing: 4) {
            Text(
              verbatim: data.rows["routines"]?.first(where: {
                row.belongs(to: $0, by: "routine_id")
              })?.label("name") ?? "Routine"
            ).bold()
            Text(row.stamp("queued_at") + " · " + row.label("trigger_kind")).foregroundStyle(.secondary)
            Text(verbatim: row.label("summary"))
          }
          Spacer()
          Image(systemName: "chevron.right")
        }.padding(8).contentShape(Rectangle())
      }.buttonStyle(.plain).accessibilityIdentifier("routine.run." + row.key)
    }
  }

  private func save(_ file: CoreJSON) {
    guard let scope = model.selectedWorkspaceBoundary, model.isUnlocked,
      let target = model.personalInboxTarget(workspaceId: scope.workspaceId), target.isCurrent,
      let runtime = target.typed
    else {
      notice = "File access unavailable."
      return
    }
    let panel = NSSavePanel()
    panel.nameFieldStringValue = "Routine-\(file.key).bin"
    guard panel.runModal() == .OK, let url = panel.url else { return }
    downloading = file.key
    Task {
      defer { downloading = nil }
      do {
        let bytes = try await runtime.routineFile(file)
        guard model.selectedWorkspaceBoundary == scope, target.isCurrent, model.agentAccount != nil
        else { return }
        try await Task.detached { try bytes.write(to: url, options: .atomic) }.value
        notice = "Saved verified file."
      } catch {
        notice =
          "Cannot save this file. Check access and file integrity. Downloads support up to 8 MiB."
      }
    }
  }

  @ViewBuilder private func details(_ row: CoreJSON, _ data: RoutineLibrary) -> some View {
    let edition = data.proposals[row.label("version_id")]
    if let edition, edition.channel == row.label("container_id"),
      edition.payload["routine_id"] == row["routine_id"]
    {
      Text(verbatim: edition.payload.label("name") + " · v" + edition.payload.label("version_no"))
        .font(.title2.bold())
    }
    let complete = ["complete", "completed", "succeeded"].contains(row.label("state"))
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Label(complete ? "Completed" : row.label("state").capitalized,
              systemImage: complete ? "checkmark.circle.fill" : "clock")
          .font(.headline).foregroundStyle(complete ? Color.green : Color.primary)
        Text(row.label("trigger_kind").capitalized + " · " + row.stamp("queued_at")).foregroundStyle(.secondary)
        Spacer()
        machine(row.label("device_id"), data)
      }
      Text(verbatim: row.label("summary")).font(.title3)
      Text("Older run records do not include sync or delivery receipts.")
      if let edition {
        DisclosureGroup("Exact edition · " + edition.version) {
          Text(verbatim: edition.payload.json).font(.caption.monospaced()).textSelection(.enabled)
        }
      }
    }.padding(16).background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
    if row["started_at"]?.text != nil {
      Text(
        "Started \(row.stamp("started_at"))  \(row["finished_at"] == .null ? "" : row.stamp("finished_at"))"
      )
    }
    DisclosureGroup("Run identifiers") {
      Text("Run \(row.key)\nVersion \(row.label("version_id"))\nAssignment \(row.label("approval_id"))")
        .font(.caption.monospaced()).textSelection(.enabled)
    }
    Text("Steps").font(.headline)
    let steps = data.rows["step_results", default: []].filter { $0.belongs(to: row, by: "run_id") }
      .sorted { $0.label("started_at") < $1.label("started_at") }
    if steps.isEmpty { Text("No visible step results.") }
    ForEach(steps, id: \.key) { step in
      VStack(alignment: .leading, spacing: 7) {
        let stepState = step.label("state")
        HStack(spacing: 6) {
          let title = edition?.payload["steps"]?.values?.first(where: { $0.stepKey == step.stepKey })?.label("title")
          Text(title ?? step.stepKey).font(.headline)
          Text("Attempt " + step.label("attempt")).foregroundStyle(.secondary)
          Spacer()
          Text(stepState.capitalized).font(.caption.bold()).foregroundStyle(stepState == "succeeded" ? Color.green : Color.secondary)
          if stepState == "failed" {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
          }
        }
        Text(verbatim: step.label("result"))
          .foregroundStyle(stepState == "failed" ? .red : .primary)
          .accessibilityIdentifier("routine.result")
        if let output = step["result"]?.text { OutputActions(text: output) }
        if let raw = step["data_json"]?.text, !raw.isEmpty {
          let parsedData = try? CoreJSON.parse(Data(raw.utf8))
          let stepExpected: AmbulandoCore.RoutineExpectedData? = {
            guard let def = edition?.payload["steps"]?.values?.first(where: { $0.stepKey == step.stepKey }),
              let cfg = try? CoreJSON.parse(Data(def.label("config_json").utf8)),
              let rawExp = cfg["expected_data"], rawExp != .null
            else { return nil }
            return try? AmbulandoCore.RoutineExpectedData.parse(rawExp)
          }()
          DisclosureGroup("Saved data") {
            if let parsedData {
              RoutineStructuredDataView(value: parsedData, expectedData: stepExpected)
            }
            DisclosureGroup("View saved JSON") {
              OutputActions(text: parsedData?.prettyPrinted() ?? raw)
              Text(verbatim: parsedData?.prettyPrinted() ?? raw)
                .font(.body.monospaced())
                .accessibilityIdentifier("routine.data." + step.key)
            }
          }.accessibilityIdentifier("routine.expand." + step.key)
        }
        let files = data.rows["artifact_refs", default: []].filter {
          step["job_id"]?.text != nil && step["fence"] != nil && $0.belongs(to: row, by: "run_id")
            && $0["producer_job_id"] == step["job_id"]
            && $0["producer_fence"] == step["fence"]
        }
        ForEach(files, id: \.key) { file in
          Label(
            "\(file.label("rel_path")) · \(file.label("state"))",
            systemImage: file.label("kind") == "dir" ? "folder" : "doc")
          DisclosureGroup("File identifiers") {
            Text(file.key + " · " + file.label("object_id")).font(.caption.monospaced())
          }
          if file.label("kind") == "file" {
            if file.label("state") == "stored", file["object_id"]?.text != nil {
              Button(downloading == file.key ? "Verifying…" : "Save file…") {
                save(file)
              }.disabled(downloading != nil)
                .accessibilityLabel("Save \(file.label("rel_path"))")
            } else {
              Text("File content unavailable.")
            }
          }
        }
        if let dir = step["dir_ref_id"]?.text, !files.contains(where: { $0.key == dir }) {
          Text("Directory unavailable · \(dir)")
        }
      }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 12))
        .textSelection(.enabled)
    }
  }
}

extension CoreJSON {
  fileprivate var stepKey: String { label("step_key") }
}

private struct RoutineSavedDataSection: View {
  @Environment(AppModel.self) private var model
  let step: RoutineLedgerStepResult
  let expectedData: AmbulandoCore.RoutineExpectedData?
  let channel: String?
  let subjectId: String
  let occurrenceId: String
  let boundary: WorkspaceBoundary?

  @State private var loadedResult: RoutineStepDataReadResult?
  @State private var loading = false
  @State private var loadError = ""
  @State private var showRawJSON = false
  @State private var showHistory = false

  private var inlineValue: CoreJSON? {
    guard let raw = step.dataJSON, !raw.isEmpty else { return nil }
    return try? CoreJSON.parse(Data(raw.utf8))
  }

  private var activeValue: CoreJSON? {
    loadedResult?.current?.data ?? inlineValue
  }

  private var activePrettyJSON: String? {
    if let val = activeValue { return val.prettyPrinted() }
    return step.dataJSON
  }

  private var variableCountLabel: String? {
    guard let fields = activeValue?.fields else { return nil }
    return fields.count == 1 ? "1 variable" : "\(fields.count) variables"
  }

  private func formattedBytes(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
  }

  private func revisionTitle(_ rev: AmbulandoCore.RoutineStepDataRecord) -> String {
    var parts = ["Rev \(rev.revision)"]
    if let attempt = rev.attemptNo { parts.append("Attempt \(attempt)") }
    if let size = rev.sizeBytes { parts.append(formattedBytes(size)) }
    return parts.joined(separator: " · ")
  }

  private var headerRow: some View {
    HStack(spacing: 8) {
      Label("Saved data", systemImage: "tray.full")
        .font(.caption.bold())
      if let countLabel = variableCountLabel {
        Text(countLabel)
          .font(.caption2.bold())
          .padding(.horizontal, 6)
          .padding(.vertical, 2)
          .background(Color.green.opacity(0.14), in: Capsule())
          .foregroundStyle(.green)
      }
      if let ref = step.stepData {
        let sizeText = ref.sizeBytes > 0 ? " · \(formattedBytes(ref.sizeBytes))" : ""
        Text("Rev \(ref.revision)\(sizeText) · NStack")
          .font(.caption2.monospaced())
          .foregroundStyle(.secondary)
      }
      Spacer()
      if loading {
        ProgressView().controlSize(.mini)
      }
    }
  }

  @ViewBuilder
  private var dataContent: some View {
    if let value = activeValue {
      RoutineStructuredDataView(value: value, expectedData: expectedData)
    } else if step.dataOmitted || step.stepData != nil {
      VStack(alignment: .leading, spacing: 6) {
        Text(
          step.dataOmitted
            ? "Inline data was omitted from the 64 KB run summary. The full structured output is stored in NStack."
            : "Structured output is stored in NStack."
        )
        .font(.caption)
        .foregroundStyle(.secondary)
        Button(loading ? "Loading from NStack…" : "Load saved data from NStack") {
          Task { await fetchDurableData(includeHistory: false) }
        }
        .controlSize(.small)
        .disabled(loading || channel == nil)
        .accessibilityIdentifier("routine.step.loadData." + step.stepKey)
      }
    }
  }

  private var actionButtons: some View {
    HStack(spacing: 8) {
      if step.stepData != nil && activeValue != nil && loadedResult == nil {
        Button("Reload from NStack") {
          Task { await fetchDurableData(includeHistory: false) }
        }
        .controlSize(.mini)
        .disabled(loading || channel == nil)
        .accessibilityIdentifier("routine.step.reloadData." + step.stepKey)
      }
      if let ref = step.stepData, (ref.revision > 1 || step.repairAttempted || loadedResult != nil) {
        Button(showHistory ? "Hide revision history" : "Revision history") {
          showHistory.toggle()
          if showHistory && (loadedResult?.history.isEmpty ?? true) {
            Task { await fetchDurableData(includeHistory: true) }
          }
        }
        .controlSize(.mini)
        .disabled(loading || channel == nil)
        .accessibilityIdentifier("routine.step.historyData." + step.stepKey)
      }
    }
  }

  @ViewBuilder
  private var historySection: some View {
    if showHistory, let history = loadedResult?.history, !history.isEmpty {
      VStack(alignment: .leading, spacing: 6) {
        Text("Saved revisions (\(history.count))")
          .font(.caption2.bold())
          .foregroundStyle(.secondary)
        ForEach(history) { rev in
          DisclosureGroup(revisionTitle(rev)) {
            if let data = rev.data {
              RoutineStructuredDataView(value: data, expectedData: expectedData)
            } else {
              Text("No payload attached to this revision entry.").font(.caption2).foregroundStyle(.secondary)
            }
          }
          .font(.caption)
        }
      }
      .padding(8)
      .background(Color.secondary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
    }
  }

  @ViewBuilder
  private var rawJSONSection: some View {
    if let pretty = activePrettyJSON, !pretty.isEmpty {
      DisclosureGroup("View saved JSON", isExpanded: $showRawJSON) {
        VStack(alignment: .leading, spacing: 6) {
          OutputActions(text: pretty)
          Text(verbatim: pretty)
            .font(.caption.monospaced())
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.top, 4)
      }
      .font(.caption)
      .accessibilityIdentifier("routine.step.rawJson." + step.stepKey)
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      headerRow
      dataContent
      if !loadError.isEmpty {
        Text(verbatim: loadError)
          .font(.caption)
          .foregroundStyle(.red)
      }
      actionButtons
      historySection
      rawJSONSection
    }
    .padding(10)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
    .accessibilityIdentifier("routine.step.savedData." + step.stepKey)
    .task {
      if activeValue == nil && (step.dataOmitted || step.stepData != nil) && loadedResult == nil && !loading && loadError.isEmpty {
        await fetchDurableData(includeHistory: false)
      }
    }
  }

  private func fetchDurableData(includeHistory: Bool) async {
    guard !loading, let channel, let scope = boundary,
      let target = model.personalInboxTarget(workspaceId: scope.workspaceId),
      target.isCurrent, target.boundary == scope, let runtime = target.typed
    else {
      loadError = "Workspace unavailable. Refresh Routines to load step data."
      return
    }
    loading = true
    loadError = ""
    defer { loading = false }
    guard let reference = step.stepData else { loadError = "No saved revision was recorded for this step."; return }
    let key = "routine-step-data-\(occurrenceId)-\(step.stepKey)-\(includeHistory ? "hist" : "cur")"
    do {
      let result = try await target.runtime.engine.perform(key, priority: .user) {
        try await runtime.routineStepDataRead(
          channel: channel,
          subjectId: subjectId,
          occurrenceId: occurrenceId,
          stepKey: step.stepKey,
          reference: reference,
          includeHistory: includeHistory
        )
      }
      guard !Task.isCancelled, target.isCurrent, model.selectedWorkspaceBoundary == scope else { return }
      loadedResult = result
      if result.current == nil && result.history.isEmpty {
        loadError = "No saved step data found in NStack for this step."
      }
    } catch let err as FreshCoreError {
      guard !Task.isCancelled else { return }
      switch err.code {
      case "step_data_not_found":
        loadError = "No saved step data found in NStack (or server does not yet expose step-data storage)."
      default:
        let suffix = err.status.map { " (HTTP \($0))" } ?? ""
        loadError = "Could not load saved data from NStack\(suffix). Check channel access and connection."
      }
    } catch {
      guard !Task.isCancelled else { return }
      loadError = "Could not load saved data from NStack. Check connection and try again."
    }
  }
}

private struct RoutineStructuredDataView: View {
  let value: CoreJSON
  let expectedData: AmbulandoCore.RoutineExpectedData?

  private var fieldByKey: [String: RoutineExpectedField] {
    guard let fields = expectedData?.fields else { return [:] }
    return Dictionary(fields.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
  }

  private func orderedKeys(for map: [String: CoreJSON]) -> [String] {
    var ordered: [String] = []
    if let fields = expectedData?.fields {
      for field in fields where map[field.key] != nil {
        if !ordered.contains(field.key) { ordered.append(field.key) }
      }
    }
    for key in map.keys.sorted() where !ordered.contains(key) {
      ordered.append(key)
    }
    return ordered
  }

  private func label(for key: String) -> String {
    if let field = fieldByKey[key] { return field.displayLabel }
    let spaced = key.replacingOccurrences(of: "_", with: " ")
    guard let first = spaced.first else { return key }
    return first.uppercased() + spaced.dropFirst()
  }

  var body: some View {
    if let map = value.fields {
      if map.isEmpty {
        Text("Empty object `{}`").font(.caption).foregroundStyle(.secondary)
      } else {
        VStack(alignment: .leading, spacing: 6) {
          let keys = orderedKeys(for: map)
          ForEach(Array(keys.enumerated()), id: \.element) { idx, key in
            if idx > 0 { Divider() }
            if let entry = map[key] {
              RoutineDataEntryRow(
                label: label(for: key),
                value: entry,
                fieldType: fieldByKey[key]?.type,
                depth: 0
              )
            }
          }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
      }
    } else {
      RoutineDataEntryRow(label: "Value", value: value, fieldType: nil, depth: 0)
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
    }
  }
}

private struct RoutineDataEntryRow: View {
  let label: String
  let value: CoreJSON
  let fieldType: RoutineExpectedFieldType?
  let depth: Int

  private func scalarText(_ val: CoreJSON) -> String {
    switch val {
    case .string(let s): return s
    case .integer(let i):
      return fieldType == .percentage ? "\(i)%" : String(i)
    case .decimal(let d):
      return fieldType == .percentage ? "\(d)%" : d
    case .bool(let b): return b ? "true" : "false"
    case .null: return "null"
    case .array, .object: return val.prettyPrinted()
    }
  }

  var body: some View {
    switch value {
    case .array(let items):
      if items.isEmpty {
        HStack(alignment: .top) {
          Text(verbatim: label).font(.callout.bold())
          Spacer()
          Text("0 items").font(.callout).foregroundStyle(.secondary)
        }
      } else if depth >= 4 {
        VStack(alignment: .leading, spacing: 2) {
          Text(verbatim: label).font(.callout.bold())
          Text(verbatim: value.prettyPrinted()).font(.caption.monospaced())
        }
      } else {
        DisclosureGroup {
          VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(items.enumerated()), id: \.offset) { idx, item in
              if let nestedMap = item.fields {
                VStack(alignment: .leading, spacing: 4) {
                  Text("\(idx + 1).").font(.caption.bold()).foregroundStyle(.secondary)
                  ForEach(nestedMap.keys.sorted(), id: \.self) { subKey in
                    if let subVal = nestedMap[subKey] {
                      RoutineDataEntryRow(
                        label: subKey.replacingOccurrences(of: "_", with: " ").capitalized,
                        value: subVal,
                        fieldType: nil,
                        depth: depth + 1
                      )
                    }
                  }
                }
                .padding(6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
              } else {
                HStack(alignment: .top, spacing: 6) {
                  Text("\(idx + 1).").font(.callout).foregroundStyle(.secondary).monospacedDigit()
                  Text(verbatim: scalarText(item)).font(.callout).textSelection(.enabled)
                }
              }
            }
          }
          .padding(.top, 4)
        } label: {
          HStack {
            Text(verbatim: label).font(.callout.bold())
            Spacer()
            Text("\(items.count) \(items.count == 1 ? "item" : "items")")
              .font(.caption.bold())
              .foregroundStyle(Color.accentColor)
          }
        }
      }
    case .object(let map):
      if map.isEmpty {
        HStack(alignment: .top) {
          Text(verbatim: label).font(.callout.bold())
          Spacer()
          Text("{}").font(.callout.monospaced()).foregroundStyle(.secondary)
        }
      } else if depth >= 4 {
        VStack(alignment: .leading, spacing: 2) {
          Text(verbatim: label).font(.callout.bold())
          Text(verbatim: value.prettyPrinted()).font(.caption.monospaced())
        }
      } else {
        DisclosureGroup {
          VStack(alignment: .leading, spacing: 4) {
            ForEach(map.keys.sorted(), id: \.self) { subKey in
              if let subVal = map[subKey] {
                RoutineDataEntryRow(
                  label: subKey.replacingOccurrences(of: "_", with: " ").capitalized,
                  value: subVal,
                  fieldType: nil,
                  depth: depth + 1
                )
              }
            }
          }
          .padding(.top, 4)
        } label: {
          HStack {
            Text(verbatim: label).font(.callout.bold())
            Spacer()
            Text("\(map.count) \(map.count == 1 ? "field" : "fields")")
              .font(.caption.bold())
              .foregroundStyle(Color.accentColor)
          }
        }
      }
    default:
      HStack(alignment: .top, spacing: 12) {
        Text(verbatim: label).font(.callout.bold())
        Spacer()
        Text(verbatim: scalarText(value))
          .font(.callout)
          .multilineTextAlignment(.trailing)
          .textSelection(.enabled)
      }
    }
  }
}

struct RoutineDevicesPanel: View {
  @Environment(AppModel.self) private var model
  @Environment(MacUI.self) private var ui: MacUI?
  let scope: WorkspaceBoundary
  var group: AdministrationRow?
  var changed: ([WorkspaceRoutineDevice]) -> Void = { _ in }
  @State private var devices: [WorkspaceRoutineDevice] = []
  @State private var groups = LiveQuery<[AdministrationRow]>(initial: [])
  @State private var name = Host.current().localizedName ?? "My Mac"
  @State private var fingerprint = ""
  @State private var missing: String?
  @State private var replace = false
  @State private var recovery: String?
  private var manager: Bool {
    model.membership?.isAdmin == true || model.selectedWorkspace?.ownerNpub == scope.signerNpub
  }
  @State private var notice = ""
  @State private var busy = false
  @State private var confirmed = false
  @State private var pending: RoutineDeviceCommand?
  @State private var question = ""
  @State private var operation = UUID()
  @State private var request = RoutineDeviceCommand.list

  private var local: WorkspaceRoutineDevice? {
    devices.first { $0.fingerprint == fingerprint && !$0.revoked }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        Label("Routine Devices", systemImage: "desktopcomputer").font(.headline)
        Spacer()
        Button("Refresh devices") { start(.list) }
      }
      Text("Devices use only their group permissions. Grant channel read and write access for runs and separate read access for inputs.")
        .foregroundStyle(.secondary)
      if group == nil {
        Text(verbatim: (model.selectedWorkspace?.label ?? "") + " · " + scope.origin)
        if let local {
          Label("This Mac is enrolled as \(local.name)", systemImage: "checkmark.circle")
        } else if !manager {
          Text("A workspace manager must authorise this Mac and manage device groups.")
        } else if let missing {
          if confirmed && canReplace(missing, in: devices) {
            Button("Replace lost key…") { replace = true }
              .confirmationDialog("Create a new installation key for this Mac?", isPresented: $replace,
                                  titleVisibility: .visible) {
                Button("Replace missing key") {
                  recovery = missing
                  start(.list)
                }
              } message: {
                Text("The old device was revoked here. Revoke the lost key in every other workspace too. Enrol the new key separately in each workspace and review assignments.")
              }
          } else {
            Text("The installation key is missing. Revoke the matching device before replacing the key.")
          }
          Text(verbatim: missing).font(.caption.monospaced())
        } else if fingerprint.isEmpty {
          Text("Unlock Ambulando and turn on Agents to prepare this Mac’s encrypted key.")
        } else {
          TextField("Device name", text: $name)
          Text(verbatim: "Installation fingerprint  " + fingerprint).font(.caption.monospaced())
          Button("Enrol in workspace") {
            let label = name.trimmingCharacters(in: .whitespacesAndNewlines)
            ask(.enroll(name: label, fingerprint: fingerprint),
                "Enrol “\(label)” in \(model.selectedWorkspace?.label ?? scope.workspaceId) on \(scope.origin)? This creates a new device without group access.")
          }.buttonStyle(.borderedProminent).disabled(!confirmed || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || name.utf16.count > 80)
            .accessibilityIdentifier("routines.enroll")
        }
      }
      if busy { ProgressView().controlSize(.small) }
      if !notice.isEmpty { Text(notice).foregroundStyle(.secondary) }
      if confirmed && devices.isEmpty { Text("No Routine Devices enrolled in this workspace.") }
      ForEach(devices) { device in
        GroupBox {
          VStack(alignment: .leading, spacing: 8) {
            HStack {
              Text(verbatim: device.name).bold().accessibilityIdentifier("routine.device." + device.id)
              if device.revoked { Text("Revoked") }
              Spacer()
              if manager && group == nil && !device.revoked {
                Button("Revoke…", role: .destructive) {
                  ask(.revoke(device: device.id), "Revoke \(device.name) in this workspace and remove all its group access?")
                }
              }
            }
            Text(verbatim: device.fingerprint).font(.caption.monospaced()).textSelection(.enabled)
            if manager && !device.revoked {
              let choices = group.map { [$0] } ?? groups.value.filter { $0.fields["kind"] != "system" }
              if choices.isEmpty { Text("Open Groups to create or refresh a group.") }
              ForEach(choices) { choice in
                let member = device.groups.contains(choice.id)
                HStack {
                  Label(choice.title, systemImage: member ? "checkmark.circle.fill" : "circle")
                  Spacer()
                  Button(member ? "Remove from group…" : "Add to group…") {
                    ask(.membership(device: device.id, group: choice.id, add: !member),
                        member ? "Remove \(device.name) from \(choice.title)?" : "Give \(device.name) the channel permissions of \(choice.title)?")
                  }
                }
              }
            }
          }.frame(maxWidth: .infinity, alignment: .leading)
        }.disabled(!confirmed)
      }
    }
    .disabled(busy)
    .confirmationDialog(question, isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
                        titleVisibility: .visible, presenting: pending) { command in
      Button("Confirm") { start(command) }
      Button("Cancel", role: .cancel) {}
    }
    .task(id: operation) { await perform(request) }
    .task {
      guard group == nil, model.selectedWorkspaceBoundary == scope, let connection = model.connection,
            let workspace = model.selectedWorkspace, let store = model.store else { return }
      model.loadMembership(force: true)
      groups.start(store: store, matches: { $0.table == .appState || $0.table == .access }) {
        try await store.reader.administrationRows(connection: connection.id, workspace: scope.workspaceId, list: .groups)
      }
      if let manager = model.manager { try? await manager.refreshAdministration(connection, workspace, list: .groups) }
    }
    .onDisappear { groups.stop() }
  }

  private func ask(_ command: RoutineDeviceCommand, _ description: String) {
    question = description
    pending = command
  }

  private func start(_ command: RoutineDeviceCommand) {
    request = command
    operation = UUID()
  }

  private func canReplace(_ fingerprint: String, in rows: [WorkspaceRoutineDevice]) -> Bool {
    let matching = rows.filter { $0.fingerprint == fingerprint }
    return !matching.isEmpty && matching.allSatisfy { $0.revoked && $0.groups.isEmpty }
  }

  private func perform(_ command: RoutineDeviceCommand) async {
    let replacing = recovery
    recovery = nil
    request = .list // A view reappearance must never repeat a mutation.
    guard model.selectedWorkspaceBoundary == scope, model.isUnlocked,
      let target = model.personalInboxTarget(workspaceId: scope.workspaceId), target.boundary == scope,
      target.isCurrent, let service = target.entry.connection.towerNpub, let runtime = target.typed
    else { notice = "Sign in to a standard Routines workspace."; return }
    busy = true
    confirmed = false
    notice = ""
    defer { busy = false }
    if group == nil, case .list = command {
      #if AMBULANDO_TEST
      // Isolated UI checks must never contact an installed Agent Host.
      fingerprint = MacRoutineFixture.fingerprint
      #else
      fingerprint = await AgentRoutineSetup.fingerprint() ?? ""
      missing = fingerprint.isEmpty ? await AgentRoutineSetup.missingKeyFingerprint() : nil
      #endif
    }
    guard !Task.isCancelled, target.isCurrent, model.selectedWorkspaceBoundary == scope else { return }
    do {
      let rows = try await target.runtime.engine.perform("routine-devices-" + operation.uuidString, priority: .user) {
        try await runtime.routineDevices(command) { nonce in
          guard case let .enroll(name, digest) = command else { throw FreshCoreError("invalid_enrollment") }
          #if AMBULANDO_TEST
          throw FreshCoreError("fixture_only")
          #else
          return try await AgentRoutineSetup.workspaceEnrollment(.init(service: service, workspace: scope.workspaceId,
            app: scope.appNpub, signer: scope.signerNpub, name: name, fingerprint: digest, nonce: nonce))
          #endif
        }
      }
      guard !Task.isCancelled, target.isCurrent, model.selectedWorkspaceBoundary == scope else { return }
      if let replacing {
        guard manager, missing == replacing, canReplace(replacing, in: rows) else {
          throw FreshCoreError("recovery_unconfirmed")
        }
        fingerprint = try await AgentRoutineSetup.replaceMissingKey(revoked: replacing)
        missing = nil
        notice = "New key ready. Enrol this Mac to request fresh access."
      }
      devices = rows
      confirmed = true
      changed(rows)
      switch command {
      case .list: break
      case .enroll, .membership, .revoke:
        if let ui {
          await ui.agentDefinitions.reads.invalidate(boundary: scope)
          ui.agentDefinitions.requestRefresh(workspaceId: scope.workspaceId)
        }
        await MacRoutineExecution.receiver.notifyEligibilityChanged(boundary: scope)
      }
    } catch {
      guard !Task.isCancelled else { return }
      notice = "Device access unconfirmed. Check workspace management permission, the standard v6 service and your connection. Refresh before retrying."
    }
  }
}


@MainActor
enum MacRoutineExecution {
  static let validator: RoutineLibrary.Validator = {
    try RoutineEditionReview.validate($0, routine: $1, version: $2, channel: $3, agent: $4, digest: $5)
  }

  static func localCheck(_ target: PersonalInboxTarget, _ model: AppModel, allowRequest: Bool = false) -> @Sendable (CoreJSON) async throws -> Void {
    let scope = target.boundary
    return { @MainActor binding in
      guard target.isCurrent, model.selectedWorkspaceBoundary == scope, model.isUnlocked,
        let bytes = Data(hex: binding.label("public_key")),
        AmbulandoCore.SHA256Hex.of(bytes) == binding["verified_fingerprint"]?.text
      else { throw FreshCoreError("binding_mismatch") }
      if allowRequest, binding.label("device_suite") == "nostr-v1", binding["executor_id"] == binding["binding_id"] { return }
      let key = binding.label("device_suite") == "p256-sha256-v2"
        ? await RoutineSetup.fingerprint() : await AgentRoutineSetup.fingerprint()
      guard target.isCurrent, model.selectedWorkspaceBoundary == scope, model.agentAccount != nil,
            let key else { throw FreshCoreError("local_key_missing") }
      guard key == binding["verified_fingerprint"]?.text else { throw FreshCoreError("other_mac") }
    }
  }

  static func requiresRequest(_ binding: CoreJSON, local: String?, agentsEnabled: Bool) throws -> Bool {
    guard let fingerprint = binding["verified_fingerprint"]?.text, !fingerprint.isEmpty
    else { throw FreshCoreError("binding_mismatch") }
    guard local == fingerprint else { return true }
    guard agentsEnabled else { throw FreshCoreError("local_agents_disabled") }
    return false
  }

  static func preflightCode(_ error: Error) -> String? {
    if let check = error as? RoutinePreflightError {
      return (check.check == .binding ? "binding" : "inspect") + "_http_" + String(check.status)
    }
    guard let problem = error as? FreshCoreError else { return nil }
    switch problem.code {
    case "routine_ledger_unavailable": return "assign_http_" + String(problem.status ?? 0)
    case "local_agents_disabled", "other_mac", "local_key_missing", "assignment_cancelled",
         "assignment_unavailable", "binding_mismatch", "routine_paused", "edition_changed", "assignment_unconfirmed":
      return problem.code
    default: return nil
    }
  }

  static func message(_ error: Error, testing: Bool = false) -> String {
    if let check = error as? RoutinePreflightError, !testing {
      return check.localizedDescription.replacingOccurrences(of: "Run did not start. ", with: "")
    }
    guard let problem = error as? FreshCoreError else { return error.localizedDescription }
    switch problem.code {
    case "routine_ledger_unavailable":
      switch problem.status {
      case 401: return "Sign in again to assign this version (HTTP 401)."
      case 403: return "Assignment denied (HTTP 403). Check channel grant management access and server support for direct assignment."
      case 404: return "Assignment unavailable (HTTP 404). Ask a channel manager to check grant access, the selected version and device, and server support for direct assignment."
      case 409: return "The assignment changed (HTTP 409). Check Recent Runs before reviewing again."
      default: return "Assignment unconfirmed (HTTP \(problem.status ?? 0)). Refresh before retrying."
      }
    case "manual_request_unconfirmed": return "Request unconfirmed. Check Recent Runs and channel management access before retrying."
    case "assignment_unconfirmed": return "Could not verify the saved assignment. Refresh and review it before retrying."
    case "assignment_changed", "invalid_head": return "The assignment changed or could not be verified. Refresh before reviewing it again."
    case "workspace_unavailable": return "Sign in and reopen this workspace."
    case "choose_final_step": return "Choose the final step in Edit Routine before posting."
    case "schedule_inputs": return "Choose a scheduled version without required inputs."
    case "stop_unconfirmed", "schedule_unconfirmed": return "Check the schedule in Agents before changing it again."
    case "assignment_cancelled": return "Assignment cancelled. Open Technical details to review it before restoring."
    case "assignment_unavailable": return "No matching assignment. Use Run to prepare an unassigned version. Open Technical details to review an existing assignment."
    case "legacy_assignment_unavailable": return "The original approval could not be verified. Ask a channel manager to review the assignment."
    case "routine_scope_mismatch": return "The saved scope or channel no longer matches. Check the routine in Edit Routine."
    case "child_unavailable": return "A linked routine is unavailable. Check the linked version and its channel."
    case "binding_mismatch": return "Check the device enrolment and step agents in this workspace."
    case "local_agents_disabled": return "Run did not start. This Routine targets this Mac. Unlock Ambulando and check your workspace sign-in and Agents on this Mac."
    case "local_key_missing": return "Unlock Ambulando, start Agents and check this Mac in Devices."
    case "other_mac": return "This version names another Mac. Use that Mac or edit the routine and save a new version for this one."
    case "edition_changed": return "Refresh and review the current version."
    case "routine_paused": return "Routine paused. Enabling it also resumes installed schedules."
    default: return problem.code + " · Check Recent Runs before retrying."
    }
  }

  struct QueuedRun: Error {}

  /// Coalesced, backoff-aware coordinator for manual Routine pickup across unlocked workspaces.
  static let receiver = RoutineRequestReceiver()

  static func receiveRequests(_ model: AppModel) async {
    guard model.isUnlocked else {
      await receiver.reset()
      return
    }
    await receiver.runLoop(
      isRunning: { await MainActor.run { model.isUnlocked } },
      snapshot: {
        await MainActor.run {
          let eligible = model.isUnlocked && model.fixture == nil && model.agentAccount != nil
          let targets = model.enabledWorkspaceEntries.map { entry in
            RoutineRequestReceiver.WorkspaceTarget(
              boundary: entry.boundary,
              eligible: entry.enabled && entry.runtime != nil && entry.runtime?.personalInbox != nil && entry.runtime?.typedInbox != nil
            )
          }
          return (eligible, targets)
        }
      },
      fingerprint: { await AgentRoutineSetup.enrolledFingerprint() },
      poll: { boundary, key, cursor in
        let resolved: (entry: EnabledWorkspaceEntry, runtime: NativeWorkspaceRuntime, sender: PersonalInboxSender, typed: TypedInboxRuntime)? = await MainActor.run {
          guard model.isUnlocked, model.fixture == nil, model.agentAccount != nil,
                let entry = model.enabledWorkspaceEntries.first(where: { $0.boundary == boundary }),
                entry.enabled, let runtime = entry.runtime, let sender = runtime.personalInbox, let typed = runtime.typedInbox
          else { return nil }
          return (entry, runtime, sender, typed)
        }
        guard let resolved else { return .transientFailure }
        // Read the signed queue independently of the optional legacy endpoint.
        var failure: String?
        var requests: [CoreJSON] = []
        do { requests = try await resolved.typed.pendingDeclarations(fingerprint: key) }
        catch { failure = "Read signed requests" }
        var next: String?
        do {
          let page = try await resolved.typed.pendingManualRuns(fingerprint: key, cursor: cursor)
          requests += page.rows
          next = page.cursor
        } catch {
          if ![404, 405, 501].contains((error as? FreshCoreError)?.status ?? 0) {
            failure = failure ?? "Read legacy requests"
          }
        }
        if !requests.isEmpty {
          let target = await MainActor.run { PersonalInboxTarget(entry: resolved.entry, runtime: resolved.runtime, sender: resolved.sender) }
          let library: RoutineLibrary
          do { library = try await resolved.typed.routineLibrary(validate: validator) }
          catch { return .failed(stage: "Load Routine library") }
          for row in requests {
            guard await MainActor.run(body: { !Task.isCancelled && target.isCurrent && model.isUnlocked }) else {
              return .transientFailure
            }
            var stage = "Validate Routine version"
            do {
              guard let proposal = library.proposals[row.label("version_id")] else {
                throw FreshCoreError("routine_unavailable")
              }
              guard proposal.isCurrent, proposal.channel == row.label("channel_id"),
                    proposal.payload["routine_id"] == row["subject_id"] else { throw FreshCoreError("edition_changed") }
              guard let occurrence = row["occurrence_id"]?.text, UUID(uuidString: occurrence) != nil,
                    let post = row["post_to_chat"], post == .bool(true) || post == .bool(false)
              else { throw FreshCoreError("invalid_pending_runs") }
              stage = "Decrypt run inputs"
              let inputs = try await resolved.typed.manualInputs(row)
              stage = "Prepare or execute run"
              _ = try await launch(proposal, target: target, model: model, inputs: inputs, source: occurrence,
                postToChat: post == .bool(true), queued: row)
            } catch {
              let reason: TypedInboxRuntime.ManualRejection?
              switch (error as? FreshCoreError)?.code {
              case "routine_paused": reason = .paused
              case "assignment_changed", "routine_scope_mismatch": reason = .changed
              case "edition_changed" where stage == "Validate Routine version": reason = .changed
              case "invalid_pending_runs", "choose_final_step": reason = .invalid
              default: reason = nil
              }
              if let reason, row["type"]?.text == "ambulando.routine.manual.v1" {
                do { try await resolved.typed.rejectDeclaration(row, reason: reason, sign: AgentRoutineSetup.manualReceipt) }
                catch { failure = "Record signed rejection" }
              } else {
                failure = await preflightCode(error) ?? stage
              }
            }
          }
        }
        if let failure { return .failed(stage: failure) }
        return .healthy(nextCursor: next)
      }
    )
  }

  static func hostKey(_ proposal: RoutineProposal, target: PersonalInboxTarget) throws -> String {
    let scope = target.boundary
    guard target.isCurrent, let service = target.entry.connection.towerNpub,
          try RoutineTestInputs(payload: proposal.payload).names.isEmpty,
          try RoutineDefinition.fromEditionPayload(proposal.payload, channelId: proposal.channel).scheduleEnabled
    else { throw FreshCoreError("schedule_inputs") }
    return try AgentRoutineSetup.scheduleKey(origin: scope.origin, service: service, workspace: scope.workspaceId,
      app: scope.appNpub, owner: scope.signerNpub, channel: proposal.channel, edition: proposal.version, digest: proposal.digest)
  }

  static func install(_ proposal: RoutineProposal, target: PersonalInboxTarget, model: AppModel) async throws -> String {
    let key = try hostKey(proposal, target: target)
    let current = try await AgentRoutineSetup.scheduleStatus(key)
    if current.enabled { return current.message }
    _ = try await launch(proposal, target: target, model: model, inputs: Data("{}".utf8),
      source: UUID().uuidString.lowercased(), scheduleKey: key)
    let result = try await AgentRoutineSetup.scheduleStatus(key)
    guard result.enabled else { throw FreshCoreError("schedule_unconfirmed") }
    return result.message
  }

  static func launch(_ proposal: RoutineProposal, target: PersonalInboxTarget, model: AppModel,
                     inputs: Data, source: String, testRun: Bool = false, assigning: Bool = false, postToChat: Bool = false,
                     trigger: String = "manual", slot: Date? = nil, subject: String? = nil,
                     sourceVersion: String? = nil, scheduleKey: String? = nil, previous: String? = nil, queued: CoreJSON? = nil) async throws -> Data {
    let scope = target.boundary
    guard target.isCurrent, model.isUnlocked, let runtime = target.typed,
      let service = target.entry.connection.towerNpub, proposal.isCurrent
    else { throw FreshCoreError("workspace_unavailable") }
    let declared = queued?["type"]?.text == "ambulando.routine.manual.v1"
    let record = try await runtime.routineExecution(proposal, assigning: assigning,
      queuedManual: queued != nil && trigger == "manual", ownerManual: testRun || declared, freshSchedule: scheduleKey != nil, replacing: previous,
      prepareLocal: scheduleKey != nil ? localCheck(target, model) : (testRun ? localCheck(target, model, allowRequest: true) : nil), validate: validator)
    if assigning { await MacRemoteAgentEditorConsent.afterAssign(proposal, target: target); return Data() }
    guard let binding = record["binding"] else { throw FreshCoreError("binding_mismatch") }
    let legacy = binding["device_suite"]?.text == "p256-sha256-v2"
    let local: String?
    if legacy { local = await RoutineSetup.fingerprint() }
    else if testRun && record["workspace_device"] == .bool(true) { local = await AgentRoutineSetup.enrolledFingerprint() }
    else { local = await AgentRoutineSetup.fingerprint() }
    guard target.isCurrent, model.isUnlocked else { throw FreshCoreError("workspace_unavailable") }
    if testRun, !legacy, record["workspace_device"] == .bool(true),
      try requiresRequest(binding, local: local, agentsEnabled: model.agentAccount != nil) {
      guard let decision = record["decision"]?.text else { throw FreshCoreError("assignment_unavailable") }
      if record["owner_manual"] == .bool(true) {
        guard let scopeID = model.navigation.value.groups.flatMap(\.channels).first(where: {
          $0.workspaceId == scope.workspaceId && $0.id == proposal.channel
        })?.scopeId else { throw FreshCoreError("routine_scope_mismatch") }
        try await runtime.declareManualRun(proposal, fingerprint: binding.label("verified_fingerprint"), scopeID: scopeID,
          inputs: inputs, post: postToChat)
      } else {
        try await runtime.requestManualRun(proposal, decision: decision, inputs: inputs, post: postToChat)
      }
      throw QueuedRun()
    }
    guard let digest = local else {
      throw FreshCoreError("Cannot verify this Mac’s Routine key. Unlock Ambulando, enable Agents and check Routine Devices. Reopen Ambulando after updates.")
    }
    guard digest == binding["verified_fingerprint"]?.text, target.isCurrent, model.isUnlocked,
      model.agentAccount != nil else { throw FreshCoreError("binding_mismatch") }
    try Task.checkCancellation()
    func prepare(_ proposal: RoutineProposal, _ record: CoreJSON, depth: Int) async throws -> RoutineLaunch {
      guard depth < 8, let decision = record["decision"]?.text, let binding = record["binding"],
        binding["verified_fingerprint"]?.text == digest else { throw FreshCoreError("binding_mismatch") }
      var request = try RoutineLaunch(origin: scope.origin, service: service, workspace: scope.workspaceId,
      app: scope.appNpub, channel: proposal.channel, owner: scope.signerNpub, executor: record.label("agent"),
      point: binding.label("public_key"), fingerprint: digest, routine: proposal.payload.label("routine_id"),
      binding: binding.label("binding_id"), decision: decision, version: proposal.version, grant: record.label("grant"),
      digest: proposal.digest, creator: record.label("creator"), reviewer: record.label("reviewer"),
      edition: proposal.payload.canonicalData(), inputs: inputs, source: source,
      trigger: depth == 0 ? trigger : "manual", subject: subject, sourceVersion: sourceVersion, slot: depth == 0 ? slot : nil,
      workspaceDevice: record["workspace_device"] == .bool(true))
      let definition = try RoutineDefinition.fromEditionPayload(proposal.payload, channelId: proposal.channel)
      let scopeID = queued?["scope_id"]?.text ?? model.navigation.value.groups.flatMap(\.channels).first(where: {
        $0.workspaceId == scope.workspaceId && $0.id == proposal.channel
      })?.scopeId
      guard let scopeID, definition.manualTriggerConfig["scope_id"].map({ $0 == .string(scopeID) }) ?? true,
        definition.manualTriggerConfig["channel_id"].map({ $0 == .string(proposal.channel) }) ?? true
      else { throw FreshCoreError("routine_scope_mismatch") }
      if depth == 0, let queued, declared {
        guard record["owner_manual"] == .bool(true), queued["digest"]?.text == proposal.digest,
          queued["fingerprint"] == binding["verified_fingerprint"], queued["binding_id"] == binding["binding_id"]
        else { throw FreshCoreError("assignment_changed") }
      } else if depth == 0, let queued {
        guard queued["decision_id"] == record["decision"] else { throw FreshCoreError("assignment_changed") }
        request.requestedOccurrence = source
      }
      request.scopeID = scopeID
      request.postToChat = depth == 0 && (scheduleKey != nil ? definition.postScheduledResults : postToChat)
      request.outputStepID = definition.finalAnswerStep
      if request.postToChat == true && !definition.terminalKeys.contains(request.outputStepID ?? "") {
        throw FreshCoreError("choose_final_step")
      }
      for step in proposal.payload["steps"]?.values ?? [] where step.label("kind") == "trigger_routine" {
        let config = try CoreJSON.parse(Data(step.label("config_json").utf8))
        let library = try await runtime.routineLibrary(validate: validator)
        guard let child = library.proposals[config.label("child_version_id")],
          child.channel == proposal.channel, child.digest == config["action"]?["digest"]?.text
        else { throw FreshCoreError("child_unavailable") }
        let pins = try await runtime.routineExecution(child, assigning: false, validate: validator)
        request.children.append(try await prepare(child, pins, depth: depth + 1))
      }
      return request
    }
    let request = try await prepare(proposal, record, depth: 0)
    guard target.isCurrent, model.isUnlocked else { throw FreshCoreError("workspace_unavailable") }
    if let scheduleKey {
      try await AgentRoutineSetup.startLocalSchedule(scheduleKey, request: request)
      return Data()
    }
    if record["owner_manual"] == .bool(true) {
      guard let queued else { return try await AgentRoutineSetup.executeOwnerManual(request) }
      let claimed = try await runtime.claimDeclaration(queued, sign: AgentRoutineSetup.manualReceipt)
      let result: Data
      do {
        try Task.checkCancellation()
        guard target.isCurrent, model.isUnlocked, model.agentAccount != nil else { throw FreshCoreError("workspace_unavailable") }
        result = try await AgentRoutineSetup.executeOwnerManual(request)
      }
      catch {
        try await runtime.finishDeclaration(claimed, result: nil, sign: AgentRoutineSetup.manualReceipt)
        throw error
      }
      try await runtime.finishDeclaration(claimed, result: result, sign: AgentRoutineSetup.manualReceipt)
      return result
    }
    if legacy { return try await RoutineSetup.execute(request) }
    return try await AgentRoutineSetup.execute(request)
  }
}

private struct RoutinePrimaryButton: ButtonStyle {
  @Environment(\.isEnabled) private var enabled
  func makeBody(configuration: Configuration) -> some View {
    HStack(spacing: 6) {
      Image(systemName: "play.fill").font(.caption)
      configuration.label
    }.font(.body.weight(.semibold)).foregroundStyle(.white)
      .padding(.horizontal, 14).padding(.vertical, 7)
      .background(Color(red: 0.36, green: 0.21, blue: 0.74), in: RoundedRectangle(cornerRadius: 8))
      .opacity(enabled ? (configuration.isPressed ? 0.75 : 1) : 0.55)
  }
}

private struct RoutineRunPanel: View {
  let model: AppModel
  let proposal: RoutineProposal
  let device: WorkspaceRoutineDevice?
  let createHere: (String) -> Void
  let onCompleted: () -> Void
  @State private var values = [String: String]()
  @State private var deviceCheck: String? = "Checking the selected Mac…"
  @State private var elsewhere = false
  @State private var assignment = "Checking assignment…"
  @State private var assignmentRefresh = UUID()
  @State private var scheduleMessage = ""
  private var schema: RoutineTestInputs? { try? RoutineTestInputs(payload: proposal.payload) }
  @State private var showTechnical = false
  @State private var assigning = false
  @State private var predecessor: String?
  @State private var assignmentDetail = ""
  @State private var running = false
  @State private var working = false
  @State private var status = ""
  private var destination: String? {
    guard let definition = try? RoutineDefinition.fromEditionPayload(proposal.payload, channelId: proposal.channel),
      definition.manualTriggerConfig["post_to_chat"] == .bool(true),
      let channel = model.navigation.value.groups.flatMap(\.channels).first(where: {
        $0.id == proposal.channel && $0.workspaceId == model.selectedWorkspaceBoundary?.workspaceId
      }) else { return nil }
    return model.navigation.value.label(channel)
  }
  private var launchKey: String { (model.selectedWorkspaceBoundary?.id ?? "") + proposal.version }
  private var launches: RoutineLaunchState { .shared }
  @State private var watch = false
  @State private var confirmSchedule = false
  @State private var enabledKey: String?

  private var scheduleKey: String? {
    guard proposal.payload["triggers"]?.values?.contains(where: { $0.label("kind") == "schedule" }) == true,
          let scope = model.selectedWorkspaceBoundary, let service = model.connection?.towerNpub else { return nil }
    return try? AgentRoutineSetup.scheduleKey(origin: scope.origin, service: service, workspace: scope.workspaceId,
      app: scope.appNpub, owner: scope.signerNpub, channel: proposal.channel, edition: proposal.version, digest: proposal.digest)
  }

  private func reviewAssignment() {
    guard let scope = model.selectedWorkspaceBoundary,
          let target = model.personalInboxTarget(workspaceId: scope.workspaceId), let runtime = target.typed else { return }
    working = true
    Task {
      defer { working = false }
      do {
        let head = try await runtime.routineExecution(proposal, assigning: true, previewAssignment: true,
          validate: MacRoutineExecution.validator)
        guard target.isCurrent, scope == model.selectedWorkspaceBoundary else { return }
        predecessor = head["id"]?.text
        if head != .null {
          guard let predecessor, let intent = head["intent"] else { throw FreshCoreError("invalid_head") }
          assignmentDetail = "Replace the existing assignment? Its earlier schedule can no longer use that assignment. Check Recent Runs first. History is preserved.\nCurrent device " + String(intent.label("binding_id").prefix(8)) + " · " + String(predecessor.prefix(8))
        } else { assignmentDetail = "Create the initial assignment." }
        let destination = device?.name ?? ("device " + String(proposal.payload.label("assigned_device_id").prefix(8)))
        assignmentDetail += "\nAssign v" + proposal.payload.label("version_no") + " to " + destination
          + " · " + String(proposal.digest.prefix(10))
        assigning = true
      } catch { status = MacRoutineExecution.message(error) }
    }
  }

  private func changeSchedule(_ key: String, enable: Bool) {
    guard key == scheduleKey, let scope = model.selectedWorkspaceBoundary,
          let target = model.personalInboxTarget(workspaceId: scope.workspaceId) else { return }
    working = true
    Task {
      defer { working = false }
      do {
        if enable {
          scheduleMessage = try await MacRoutineExecution.install(proposal, target: target, model: model)
        } else {
          guard try await !AgentRoutineSetup.schedule(key, enable: false) else { throw FreshCoreError("stop_unconfirmed") }
        }
        guard scheduleKey == key else { return }
        enabledKey = enable ? key : nil
        if !enable { scheduleMessage = "Schedule stopped." }
        else { assignmentRefresh = UUID() }
      } catch { status = MacRoutineExecution.message(error) }
    }
  }

  @ViewBuilder private func testControls(_ schema: RoutineTestInputs) -> some View {
    if schema.names.isEmpty {
      Label("No inputs required", systemImage: "checkmark.circle").foregroundStyle(.secondary)
    } else {
      ForEach(schema.names, id: \.self) { name in
        let label = name.replacingOccurrences(of: "_", with: " ").capitalized
        if schema.flags.contains(name) {
          Toggle("Confirm " + label + " (required)", isOn: Binding(get: { values[name] == "true" },
            set: { values[name] = String($0) }))
        } else {
          Text(label).font(.callout.bold())
          TextField("Required", text: Binding(get: { values[name] ?? "" }, set: { values[name] = $0 }), axis: .vertical)
            .textFieldStyle(.roundedBorder).lineLimit(1...5).help(name)
        }
      }
    }
    HStack {
      Button("Run…") {
        do { _ = try schema.encode(values); status = ""; running = true }
        catch { status = (error as? FreshCoreError)?.code ?? error.localizedDescription }
      }.disabled(launches.active.contains(launchKey) || running)
        .buttonStyle(RoutinePrimaryButton())
        .accessibilityIdentifier("routine.testRun." + proposal.version)
      if status.isEmpty && launches.messages[launchKey] == nil {
        Text(assignment).font(.callout).foregroundStyle(.secondary)
      }
    }
    if running {
      Divider()
      Text("Run v" + proposal.payload.label("version_no") + " once with real agent and folder access? Only the assigned Mac will execute it. If offline, the request waits. Schedules stay unchanged.")
        .fixedSize(horizontal: false, vertical: true)
      Text("Channel readers can see inputs and results in run history.").font(.callout)
      if let destination {
        Text("Scheduled runs and Run & post send the final answer to " + destination + ". Preview runs all steps without posting the result.")
      } else {
        Text("Run privately without a chat post. Preview also runs all steps.")
      }
      HStack {
        Button(destination == nil ? "Run privately" : "Run & post") {
          running = false
          execute(false, post: destination != nil)
        }.buttonStyle(.borderedProminent).accessibilityIdentifier("routine.confirmRun")
        Button("Preview") { running = false; execute(false) }
          .accessibilityIdentifier("routine.preview")
        Button("Cancel") { running = false }
      }
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      GroupBox {
        VStack(alignment: .leading, spacing: 12) {
          HStack {
            Label(elsewhere ? "Request on assigned Mac" : "Test on this Mac", systemImage: "play.circle.fill").font(.headline).foregroundStyle(Color.accentColor)
            if let channel = model.navigation.value.channel(proposal.channel) {
              Text(model.navigation.value.label(channel)).foregroundStyle(.secondary)
            }
            Spacer()
            if launches.active.contains(launchKey) { ProgressView().controlSize(.small) }
          }
          if let deviceCheck {
            Text(deviceCheck).fixedSize(horizontal: false, vertical: true)
            if elsewhere {
              Button("Create a version for this Mac…") {
                Task {
                  if let key = await AgentRoutineSetup.fingerprint() { createHere(key) }
                  else { status = MacRoutineExecution.message(FreshCoreError("local_key_missing")) }
                }
              }.buttonStyle(.borderedProminent).accessibilityIdentifier("routine.createHere")
            }
          } else if let schema {
            if elsewhere {
              Text("The request waits for the assigned Mac. You can follow it in Recent Runs.")
                .font(.callout).foregroundStyle(.secondary)
            }
            testControls(schema)
          } else { Text("Cannot read the inputs for this version. Refresh Routines.") }
          if !running && status.isEmpty, let progress = launches.messages[launchKey] {
            let done = progress.hasPrefix("Execution completed")
            Label(progress, systemImage: done ? "checkmark.circle.fill" : "info.circle.fill")
              .foregroundStyle(done ? Color.green : Color.primary)
              .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
              .accessibilityIdentifier("routine.test.status")
          }
          if !status.isEmpty {
            Text(verbatim: status).font(.callout).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
          }
        }.padding(8).frame(maxWidth: .infinity, alignment: .leading)
      }.task(id: launchKey) {
        #if DEBUG
        if MacRoutineFixture.enabled && model.fixture != nil {
          elsewhere = MacRoutineFixture.scenario.load() == "otherMac"
          deviceCheck = elsewhere ? MacRoutineExecution.message(FreshCoreError("other_mac")) : nil
          return
        }
        #endif
        guard let scope = model.selectedWorkspaceBoundary,
          let target = model.personalInboxTarget(workspaceId: scope.workspaceId),
          let runtime = target.typed else { deviceCheck = "Sign in to check this Mac."; return }
        do {
          let edition = proposal
          let binding = try await target.runtime.engine.perform("routine-binding-" + edition.version) {
            try await runtime.assignmentDevice(edition)
          }
          try await MacRoutineExecution.localCheck(target, model, allowRequest: true)(binding)
          if binding["executor_id"] == binding["binding_id"], binding.label("device_suite") == "nostr-v1" {
            let fingerprint = await AgentRoutineSetup.enrolledFingerprint()
            elsewhere = try MacRoutineExecution.requiresRequest(binding, local: fingerprint, agentsEnabled: model.agentAccount != nil)
          }
          if !Task.isCancelled { deviceCheck = nil }
        } catch {
          guard !Task.isCancelled else { return }
          elsewhere = (error as? FreshCoreError)?.code == "other_mac"
          deviceCheck = MacRoutineExecution.message(error)
        }
      }.task(id: assignmentRefresh) {
        guard let scope = model.selectedWorkspaceBoundary,
          let target = model.personalInboxTarget(workspaceId: scope.workspaceId),
          let runtime = target.typed else { assignment = "Sign in to check access"; return }
        #if DEBUG
        if MacRoutineFixture.enabled && model.fixture != nil {
          assignment = MacRoutineFixture.execution.load() == nil || MacRoutineFixture.scenario.load() == "rejected"
            ? "Ready to set up on this Mac" : "Assigned to this Mac"
          return
        }
        #endif
        do {
          let edition = proposal
          let result = try await target.runtime.engine.perform("routine-assignment-" + edition.version) {
            try await runtime.assignmentSummary(edition)
          }
          guard !Task.isCancelled, target.isCurrent, scope == model.selectedWorkspaceBoundary else { return }
          assignment = result == "Unassigned · Test Run will request assignment" ? "Run will request assignment" : result
        } catch {
          if !Task.isCancelled { assignment = MacRoutineExecution.message(error) }
        }
      }
      DisclosureGroup("Technical details", isExpanded: $showTechnical) {
        Button("Review assignment…") { reviewAssignment() }
          .disabled(running)
        .confirmationDialog("Assign this edition?", isPresented: $assigning) {
          Button(predecessor == nil ? "Assign" : "Reassign") { execute(true) }
        } message: { Text(verbatim: assignmentDetail) }
      }.font(.callout).foregroundStyle(.secondary)
        .accessibilityIdentifier("routine.assign." + proposal.version)
      if !elsewhere, let key = scheduleKey {
        Divider()
        Label("Schedule", systemImage: "clock").font(.headline)
        if !scheduleMessage.isEmpty { Text(scheduleMessage).font(.callout).foregroundStyle(.secondary) }
        Group {
          if enabledKey == key {
            if scheduleMessage == "Scheduled in Agent Host.",
              let definition = try? RoutineDefinition.fromEditionPayload(proposal.payload, channelId: proposal.channel),
              let next = definition.schedule.upcoming(after: Date()).first {
              Text("Next run on this Mac · " + next.formatted(date: .abbreviated, time: .shortened))
            }
            Button("Stop Agent Host schedule") { changeSchedule(key, enable: false) }
          } else if schema?.names.isEmpty != true {
            Text("Schedules need a version without manual inputs.").foregroundStyle(.secondary)
          } else {
            Text("Schedule unconfirmed on this Mac. Enable to verify assignment and register the schedule.").foregroundStyle(.orange)
            Button("Enable on this Mac…") { confirmSchedule = true }
              .confirmationDialog("Run this edition without inputs whenever due, including after restart and while Ambulando is closed?",
                isPresented: $confirmSchedule) {
                Button("Enable") { changeSchedule(key, enable: true) }
              }
          }
        }.task(id: key) {
          do {
            let state = try await AgentRoutineSetup.scheduleStatus(key)
            if !Task.isCancelled && !working {
              enabledKey = state.enabled ? key : nil
              scheduleMessage = state.message
            }
          } catch { scheduleMessage = "Cannot check this schedule. Unlock Ambulando and start Agents." }
        }
      }
      if !elsewhere, let scope = model.selectedWorkspaceBoundary, proposal.payload["triggers"]?.values?.contains(where: {
        ["api", "nstack_event"].contains($0.label("kind"))
      }) == true {
        let key = scope.id + proposal.digest
        let watches = MacRoutineWatches.shared
        if watches.active(key) {
          Button("Stop automatic runs") { watches.stop(key) }
          Text(watches.messages[key] ?? "Checking access…")
        } else if schema?.names.isEmpty != true {
          Text("Automatic runs require a version without manual inputs.").foregroundStyle(.secondary)
        } else {
          Button("Enable automatic runs…") { watch = true }
            .confirmationDialog("Allow API and event triggers until lock or quit?",
              isPresented: $watch) {
              Button("Enable on this Mac") { watches.start(proposal, model: model, key: key) }
            }
        }
      }
      if working { ProgressView().controlSize(.small) }
    }.disabled(working)
  }

  private func execute(_ assign: Bool, post: Bool = false) {
    let key = launchKey
    guard !working, !launches.active.contains(key) else { return }
    guard let scope = model.selectedWorkspaceBoundary,
      let target = model.personalInboxTarget(workspaceId: scope.workspaceId), target.isCurrent
    else { status = "Workspace unavailable. Sign in and reopen Routines."; return }
    working = true
    let source = UUID().uuidString.lowercased()
    let data: Data
    do { data = assign ? Data() : try RoutineTestInputs(payload: proposal.payload).encode(values) }
    catch { working = false; status = (error as? FreshCoreError)?.code ?? error.localizedDescription; return }
    if !assign {
      launches.active.insert(key)
      launches.messages[key] = "Checking this version and its assignment…"
    }
    Task {
      defer {
        working = false
        assignmentRefresh = UUID()
        if !assign {
          launches.active.remove(key)
          if target.isCurrent, model.selectedWorkspaceBoundary == scope { onCompleted() }
        }
      }
      do {
        #if DEBUG
        if MacRoutineFixture.enabled && model.fixture != nil && !assign {
          launches.messages[key] = "Running on this Mac…"
          try await MacRoutineFixture.execute(source, inputs: data, post: post)
        } else {
          try await launch()
        }
        #else
        try await launch()
        #endif
        if assign { status = "Assignment verified."; launches.messages[key] = nil }
        else { launches.messages[key] = "Execution completed · Check delivery in run history." }
      } catch {
        if assign {
          status = MacRoutineExecution.message(error)
        } else if error is MacRoutineExecution.QueuedRun {
          launches.messages[key] = "Requested · Waiting for the assigned Mac. Check Recent Runs."
        } else if error is RoutineReplyLost {
          launches.messages[key] = error.localizedDescription
        } else {
          if let code = (error as? FreshCoreError)?.code,
             ["assignment_cancelled", "assignment_unavailable"].contains(code) {
            showTechnical = true
          }
          let failure = MacRoutineExecution.message(error, testing: true)
          launches.messages[key] = failure
          if let service = target.entry.connection.towerNpub, model.fixture == nil {
            do {
              try await AgentRoutineSetup.recordFailure(origin: scope.origin, service: service,
                workspace: scope.workspaceId, app: scope.appNpub, owner: scope.signerNpub,
                channel: proposal.channel, routine: proposal.payload.label("routine_id"),
                version: proposal.version, source: source, message: failure,
                preflightCode: MacRoutineExecution.preflightCode(error))
            } catch {
              launches.messages[key] = failure + " Could not save local status. Source " + source
            }
          }
        }
      }

      @MainActor func launch() async throws {
        let progress = Task { @MainActor in
          guard !assign, let service = target.entry.connection.towerNpub else { return }
          while !Task.isCancelled, target.isCurrent, model.selectedWorkspaceBoundary == scope {
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            let rows = try? await AgentRoutineSetup.attempts(origin: scope.origin, service: service,
              workspace: scope.workspaceId, app: scope.appNpub, owner: scope.signerNpub,
              channel: proposal.channel, routine: proposal.payload.label("routine_id"), version: proposal.version)
            guard !Task.isCancelled else { return }
            if rows?.contains(where: { $0.source == source && $0.state == "running" }) == true {
              launches.messages[key] = "Running on this Mac…"
              onCompleted()
              return
            }
          }
        }
        defer { progress.cancel() }
        _ = try await MacRoutineExecution.launch(proposal, target: target, model: model,
          inputs: data, source: source, testRun: !assign, assigning: assign, postToChat: post, previous: assign ? predecessor : nil)
      }
    }
  }
}

@MainActor @Observable
private final class RoutineLaunchState {
  static let shared = RoutineLaunchState()
  var active = Set<String>()
  var messages = [String: String]()
}

/// Automation consent lives only for this unlocked session. The server's
/// admission key survives process restarts and is checked before any work.
@MainActor @Observable
final class MacRoutineWatches {
  static let shared = MacRoutineWatches()
  private var watches = [String: Task<Void, Never>]()
  private(set) var messages = [String: String]()

  func active(_ key: String) -> Bool { watches[key] != nil }

  func stop(_ key: String) {
    watches.removeValue(forKey: key)?.cancel()
    messages[key] = nil
  }

  func stopAll() {
    for key in Array(watches.keys) { stop(key) }
  }

  func start(_ proposal: RoutineProposal, model: AppModel, key: String) {
    guard let scope = model.selectedWorkspaceBoundary,
      let target = model.personalInboxTarget(workspaceId: scope.workspaceId), target.isCurrent,
      let runtime = target.typed, target.entry.connection.towerNpub != nil,
      !active(key) else { return }
    let start = Date()
    let triggers = proposal.payload["triggers"]?.values ?? []
    watches[key] = Task {
      var seen = Set<String>()
      while !Task.isCancelled && model.isUnlocked && target.isCurrent {
        do {
          for trigger in triggers {
            try Task.checkCancellation()
            let kind = trigger.label("kind")
            let raw = Data(trigger.label("config_json").utf8)
            let config = try CoreJSON.parse(raw)
            var source = UUID().uuidString.lowercased()
            switch kind {
            case "api": break
            case "nstack_event":
              var pageCursor: String?
              var event: String?
              repeat {
                let page = try await runtime.routineHistory(channel: proposal.channel, cursor: pageCursor)
                for item in page["items"]?.values ?? [] {
                  guard let admission = item["admission"], let time = ChatTime.date(admission.label("recorded_at")),
                    time >= start, admission["subject_id"] == config["subject_id"],
                    admission["version_id"] == config["version_id"],
                    let id = item["completion"]?.text, !seen.contains(id) else { continue }
                  event = id
                }
                pageCursor = page["next_cursor"]?.text
                if let last = page["items"]?.values?.last?["admission"],
                   let date = ChatTime.date(last.label("recorded_at")), date < start { break }
                try Task.checkCancellation()
              } while pageCursor != nil && event == nil
              guard let event else { continue }
              source = event
            default: continue
            }
            _ = try await MacRoutineExecution.launch(proposal, target: target, model: model,
              inputs: Data("{}".utf8), source: source, trigger: kind,
              subject: config[kind == "api" ? "actor_id" : "subject_id"]?.text,
              sourceVersion: config["version_id"]?.text)
            if kind == "nstack_event" { seen.insert(source) }
          }
          try Task.checkCancellation()
          messages[key] = "Listening on this Mac until stopped, locked or quit."
        } catch {
          if Task.isCancelled { return }
          messages[key] = "Waiting for verified access. Check Recent Runs for interrupted work."
        }
        do { try await Task.sleep(for: .seconds(30)) } catch { return }
      }
      if !Task.isCancelled { stop(key) }
    }
  }
}
