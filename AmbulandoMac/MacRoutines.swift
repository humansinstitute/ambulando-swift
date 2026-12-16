import AmbulandoCore
import AmbulandoLocalAgent
import SwiftUI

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

struct MacRoutines: View {
  @Environment(AppModel.self) private var model
  @Environment(\.dismiss) private var dismiss
  var chat: ChatTarget?
  var change: ((String) -> Void)?
  @State private var library: RoutineLibrary?
  @State private var recent = false
  @State private var routine: CoreJSON?
  @State private var run: CoreJSON?
  @State private var confirmation: RoutineProposal?
  @State private var approval: RoutineProposal?
  @State private var refresh = UUID()
  @State private var busy = true
  @State private var notice = ""
  @State private var setup = false
  @State private var ledgerPages: [String: CoreJSON] = [:]
  @State private var historyError = ""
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
            : routine != nil ? "Routine details" : recent ? "Recent Runs" : "Routines"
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
      HStack {
        Button("Routines") { select(false) }.disabled(!recent && routine == nil && run == nil)
        Button("Recent Runs") { select(true) }.disabled(recent && run == nil)
          .accessibilityIdentifier("routines.recent")
        Spacer()
        Button("Machine setup") { setup = true }
        Label("Verified machines only", systemImage: "lock").foregroundStyle(.secondary)
      }
      Divider()
      if !notice.isEmpty { Text(notice).foregroundStyle(.secondary) }
      if busy {
        ProgressView(approval == nil ? "Loading Routines…" : "Checking version and reviewer…")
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
        }.id(run?.key ?? routine?.key ?? String(recent))
      }
      Spacer(minLength: 0)
    }
    .padding(20).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    .background(Amb.background)
    .sheet(isPresented: $setup) {
      MachineSetup(model: model, channel: chat?.channelId ?? routine?["container_id"]?.text)
    }
    .task(id: recent) {
      if recent, let library { await ledgerHistory(library) }
    }
    .task(id: refresh) { await load() }
    .alert(
      "Approve this exact version?",
      isPresented: Binding(get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }),
      presenting: confirmation
    ) { proposal in
      Button("Approve Routine") {
        approval = proposal
        refresh = UUID()
      }
      Button("Cancel", role: .cancel) {}
    } message: { proposal in
      Text("Version \(proposal.version)\nSHA-256 \(proposal.digest)\nRunning requires separate consent.")
    }
  }

  private func select(_ activity: Bool) {
    recent = activity
    routine = nil
    run = nil
  }

  private func load() async {
    busy = true
    library = nil
    ledgerPages = [:]
    notice = ""
    let pending = approval
    approval = nil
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
      if let pending {
        _ = try await runtime.routineLibrary(approving: pending, validate: validator)
        notice = "Approval recorded. Running requires separate consent."
      }
      let fresh = try await runtime.routineLibrary(validate: validator)
      guard !Task.isCancelled, target.isCurrent, model.selectedWorkspaceBoundary == scope,
        model.agentAccount != nil
      else { return }
      if let old = routine {
        routine = fresh.rows["routines"]?.first {
          $0.key == old.key && $0["container_id"] == old["container_id"]
        }
      }
      if let old = run {
        run = fresh.runs.first { $0.key == old.key && $0["container_id"] == old["container_id"] }
      }
      library = fresh
      busy = false
      if recent { await ledgerHistory(fresh) }
    } catch {
      guard !Task.isCancelled else { return }
      if pending == nil {
        switch (error as? FreshCoreError)?.code {
        case "standard_workspace_required":
          notice = "Routines require a verified standard workspace."
        case "routine_profile_unavailable":
          notice = "The verified Routines v6 service is unavailable."
        default: notice = "Cannot read Routines. Check your channel permissions and connection."
        }
        return
      }
      notice =
        notice.isEmpty
        ? "Approval unconfirmed. The proposal or your access may have changed. Refresh before trying again."
        : notice + " Refresh to reload history."
    }
  }

  private func ledgerHistory(_ data: RoutineLibrary, more: String? = nil) async {
    guard let scope = model.selectedWorkspaceBoundary,
      let target = model.personalInboxTarget(workspaceId: scope.workspaceId), target.isCurrent,
      let runtime = target.typed else { return }
    let channels = Set(data.rows["routines", default: []].compactMap { $0["container_id"]?.text })
    historyError = ""
    for channel in channels.sorted() where (chat == nil || channel == chat?.channelId)
      && (more == nil || more == channel) {
      let previous = more == nil ? nil : ledgerPages[channel]
      do {
        let page = try await runtime.routineHistory(channel: channel, cursor: previous?["next_cursor"]?.text)
        guard !Task.isCancelled, target.isCurrent, model.selectedWorkspaceBoundary == scope, recent else { return }
        ledgerPages[channel] = .object([
          "items": .array((previous?["items"]?.values ?? []) + (page["items"]?.values ?? [])),
          "next_cursor": page["next_cursor"] ?? .null
        ])
      } catch {
        if !Task.isCancelled { historyError = "Some execution history is unavailable." }
      }
    }
  }

  @ViewBuilder private func ledgerList(_ data: RoutineLibrary) -> some View {
    if !historyError.isEmpty { Text(historyError).foregroundStyle(.secondary) }
    ForEach(ledgerPages.keys.sorted(), id: \.self) { channel in
      let items = ledgerPages[channel]?["items"]?.values ?? []
      ForEach(items.indices, id: \.self) { index in
        let item = items[index]
        if let record = item["admission"] {
          let name = data.proposals[record.label("version_id")]?.payload.label("name") ?? record.label("subject_id")
          let state = item["completion"]?.text != nil ? "Completed" : item["claim_id"]?.text != nil ? "Claimed" : "Admitted"
          DisclosureGroup(name + " · " + state + " · " + record.stamp("recorded_at")) {
            VStack(alignment: .leading) {
              Text(record.label("kind") + " · " + record.label("occurrence_id"))
              if let parent = item["parent_occurrence_id"]?.text { Text("Parent run " + parent) }
              if let result = item["result"], result != .null {
                Text(verbatim: result.json).font(.body.monospaced())
              }
            }.textSelection(.enabled)
          }
        }
      }
      if ledgerPages[channel]?["next_cursor"]?.text != nil {
        Button("Earlier runs") { Task { await ledgerHistory(data, more: channel) } }
      }
    }
  }

  @ViewBuilder private func overview(_ data: RoutineLibrary) -> some View {
    let items = data.rows["routines", default: []].filter {
      chat == nil || $0.label("container_id") == chat?.channelId
    }
    let runs = data.runs.filter { chat == nil || $0.label("container_id") == chat?.channelId }
    if recent {
      ledgerList(data)
      if !runs.isEmpty || ledgerPages.values.allSatisfy({ $0["items"]?.values?.isEmpty != false }) {
        runList(runs, data)
      }
    } else if items.isEmpty {
      Text("No visible Routines. Ask an agent in chat to propose one.").foregroundStyle(.secondary)
    } else {
      Text("Latest run per Routine").font(.headline)
      ForEach(items, id: \.key) { item in
        let latest = runs.first { $0.belongs(to: item, by: "routine_id") }
        let version = versions(item, data).first
        let proposal = data.proposals[version?.key ?? ""]
        Button {
          routine = item
        } label: {
          GroupBox {
            HStack {
              VStack(alignment: .leading, spacing: 5) {
                Text(verbatim: proposal?.payload.label("name") ?? item.label("name")).font(
                  .headline)
                Text(
                  proposal?.decision != nil
                    ? "Approved version"
                    : version?.label("state") == "proposed"
                      ? "Review proposal" : item.label("state")
                )
                .foregroundStyle(Color.accentColor)
                if let proposal { Text(schedule(proposal.payload)).font(.callout) }
                machine(
                  proposal?.payload.label("assigned_device_id") ?? version?.label(
                    "assigned_device_id") ?? item.label("assigned_device_id"), data)
                if let latest {
                  summary(latest)
                } else {
                  Text("No runs yet").foregroundStyle(.secondary)
                }
              }
              Spacer()
              Image(systemName: "chevron.right")
            }.padding(6)
          }.contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityIdentifier("routine.item." + item.key)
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
    let status = seen.isEmpty ? "Availability unknown"
      : device?["status"]?.text.map { "Last reported " + $0 + " · " + seen } ?? "Availability unknown"
    let name = device?["name"]?.text ?? (id.isEmpty ? "Machine unknown" : id)
    return Label(
      "\(name) · \(status)", systemImage: "desktopcomputer"
    )
    .font(.callout).foregroundStyle(.secondary)
  }

  @ViewBuilder private func history(_ item: CoreJSON, _ data: RoutineLibrary) -> some View {
    let list = versions(item, data)
    Text(verbatim: item.label("name")).font(.title.bold())
    if chat == nil { executionHistory(item, data) }
    Divider()
    Text("Configuration and approvals").font(.headline)
    ForEach(list, id: \.key) { version in
      if let proposal = data.proposals[version.key] {
        if version.key == list.first?.key {
          review(proposal, data)
        } else {
          DisclosureGroup("Version \(version.label("version_no"))") { review(proposal, data) }
        }
      } else {
        Text(
          "Version \(version.label("version_no")) · \(version.label("state")) · No verified edition available for approval."
        )
      }
    }
    if list.isEmpty { Text("No visible versions.") }
    if chat != nil { executionHistory(item, data) }
  }

  @ViewBuilder private func executionHistory(_ item: CoreJSON, _ data: RoutineLibrary) -> some View
  {
    Text("Execution history").font(.headline)
    runList(data.runs.filter { $0.belongs(to: item, by: "routine_id") }, data)
  }

  @ViewBuilder private func review(_ proposal: RoutineProposal, _ data: RoutineLibrary) -> some View
  {
    let p = proposal.payload
    VStack(alignment: .leading, spacing: 9) {
      Text(verbatim: "\(p.label("name")) · v\(p.label("version_no"))").font(.headline)
      Text(verbatim: schedule(p))
      Text("No automatic failover. Changing the schedule or machine requires fresh review.").font(.callout)
      Text(verbatim: p.label("summary"))
      machine(p.label("assigned_device_id"), data)
      Text(
        "Concurrent runs  \(p.label("max_concurrent_runs")) · Missed schedule  \(p.label("missed_schedule").replacingOccurrences(of: "_", with: " "))"
      )
      .foregroundStyle(.secondary)
      Text("Machine ID \(p.label("assigned_device_id"))")
      Text("Inputs  \(p.label("inputs_json"))")
      Text("Outputs  \(p.label("outputs_json"))")
      Text("Permissions  \(p["permissions"]?.json ?? "Unavailable")").bold()
      ForEach(p["triggers"]?.values ?? [], id: \.json) { trigger in
        Text(verbatim: trigger.label("kind") + "  " + trigger.label("config_json"))
      }
      Text("Approval covers all listed effects. A changed target, condition or trigger needs a new approval.")
      ForEach(p["steps"]?.values ?? [], id: \.stepKey) { step in
        GroupBox {
          VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: step.stepKey + " · " + step.label("title")).bold()
            Text(
              "Depends on \(step["depends_on"]?.json ?? "[]") · Permissions \(step["permissions"]?.json ?? "[]")"
            )
            if let config = try? CoreJSON.parse(Data(step.label("config_json").utf8)) {
              Text(verbatim: config.label("prompt"))
              if config.label("provider") == "apple_on_device" {
                Text("Apple on-device model · Requires macOS 26 and available Apple Intelligence · No tools")
              }
              if let action = config["action"] {
                Text(action.label("kind") == "trigger_routine" ? "Invoke approved child" : "Read pinned revision").bold()
                Text(verbatim: action.json).font(.body.monospaced())
                if let flag = action["whenTrue"]?.text { Text("Requires true input " + flag) }
              }
              if step.label("kind") == "function" {
                Text(verbatim: "Fx v1 · " + config.label("sha256")).font(.caption.monospaced())
                Text(verbatim: step.label("function_source")).font(.body.monospaced())
              }
              Text("Agent  \(config.label("agent"))").font(.caption.monospaced())
              Text("Inputs  \(config["inputs"]?.json ?? "{}")")
            }
          }.frame(maxWidth: .infinity, alignment: .leading)
        }
      }
      Text("Version \(proposal.version)\nSHA-256 \(proposal.digest)").font(.caption.monospaced())
      DisclosureGroup("Immutable content") { Text(verbatim: p.json).font(.body.monospaced()) }
      if let decision = proposal.decision {
        Text("Approval recorded · \(decision)")
        RoutineRunPanel(model: model, proposal: proposal).id(proposal.version)
      } else if !proposal.canApprove {
        Text(
          "Approval unavailable. Requires the latest proposal and a separate authorised human reviewer."
        )
      }
      if let change {
        HStack {
          Button("Approve Routine") { confirmation = proposal }.buttonStyle(.borderedProminent)
            .disabled(!proposal.canApprove).accessibilityIdentifier(
              "routine.approve." + proposal.version)
          Button("Request change") {
            change(
              "Please revise Routine \(p.label("routine_id")) from version \(proposal.version) (number \(p.label("version_no"))) and propose a new version. Requested change: "
            )
          }.accessibilityIdentifier("routine.change." + proposal.version)
        }
      } else {
        Text(
          "Open Routines in the originating channel’s chat composer to approve or request changes. Channel \(proposal.channel)"
        )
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
            summary(row)
            machine(row.label("device_id"), data)
          }
          Spacer()
          Image(systemName: "chevron.right")
        }.padding(8).contentShape(Rectangle())
      }.buttonStyle(.plain).accessibilityIdentifier("routine.run." + row.key)
      Divider()
    }
  }

  private func save(_ file: CoreJSON) {
    guard let scope = model.selectedWorkspaceBoundary, model.agentAccount != nil,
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
    summary(row)
    machine(row.label("device_id"), data)
    if row["started_at"]?.text != nil {
      Text(
        "Started \(row.stamp("started_at"))  \(row["finished_at"] == .null ? "" : row.stamp("finished_at"))"
      )
    }
    Text("Version \(row.label("version_id"))\nApproval \(row.label("approval_id"))").textSelection(
      .enabled)
    Text("Steps").font(.headline)
    let steps = data.rows["step_results", default: []].filter { $0.belongs(to: row, by: "run_id") }
      .sorted { $0.label("started_at") < $1.label("started_at") }
    if steps.isEmpty { Text("No visible step results.") }
    ForEach(steps, id: \.key) { step in
      VStack(alignment: .leading, spacing: 7) {
        Text("\(step.stepKey) · Attempt \(step.label("attempt")) · \(step.label("state"))").bold()
        Text(verbatim: step.label("result")).accessibilityIdentifier("routine.result")
        if let raw = step["data_json"]?.text {
          DisclosureGroup("Supporting data") {
            Text(verbatim: raw).font(.body.monospaced()).accessibilityIdentifier(
              "routine.data." + step.key)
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
          Text("Reference \(file.key) · \(file.label("object_id"))").font(.caption.monospaced())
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
      }.textSelection(.enabled)
      Divider()
    }
  }
}

extension CoreJSON {
  fileprivate var stepKey: String { label("step_key") }
}

private struct MachineSetup: View {
  let model: AppModel
  let channel: String?
  @Environment(\.dismiss) private var dismiss
  @State private var fingerprint = ""
  @State private var comparison = ""
  @State private var executor = ""
  @State private var reviewer = ""
  @State private var granting = false
  @State private var message = ""
  @State private var enrolling = false
  @State private var working = false
  @State private var attempted = false

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      Text("Routine machine setup").font(.title2.bold())
      Text("This Mac keeps a separate Nostr key in the encrypted Agent vault. Creating a key does not enrol this machine or approve a Routine.")
      if fingerprint.isEmpty {
        Button("Retry setup") { Task { await inspect() } }
      } else {
        Text("nostr-v1").bold()
        Text(verbatim: fingerprint).font(.body.monospaced()).textSelection(.enabled)
        if let channel, let scope = model.selectedWorkspaceBoundary {
          Text(verbatim: scope.origin + "\nWorkspace " + scope.workspaceId + "\nChannel " + channel)
          TextField("Executor agent npub", text: $executor)
          TextField("Full SHA-256 from independent verification", text: $comparison)
          Button("Enrol this Mac…") { enrolling = true }
            .disabled(comparison != fingerprint || executor.isEmpty || attempted)
            .confirmationDialog("Enrol this machine for " + executor + " in channel " + channel + "?",
              isPresented: $enrolling) {
              Button("Enrol machine") { enroll(channel, scope) }
            }
        } else { Text("Open Routines in the target channel to enrol this Mac.") }
      }
      if let channel, let scope = model.selectedWorkspaceBoundary {
        Divider()
        Text("Channel reviewer").font(.headline)
        Text("A custodian can grant another human permission to approve Routines in this channel.")
        TextField("Reviewer npub", text: $reviewer)
        Button("Grant reviewer access…") { granting = true }
          .disabled(reviewer.isEmpty || reviewer == scope.signerNpub)
          .confirmationDialog("Allow " + reviewer + " to approve Routines in channel " + channel + "?",
            isPresented: $granting) {
            Button("Grant access") {
              guard let target = model.personalInboxTarget(workspaceId: scope.workspaceId),
                target.boundary == scope, target.isCurrent, let runtime = target.typed else { return }
              working = true
              Task {
                defer { working = false }
                do {
                  try await runtime.grantRoutineReview(channel: channel, reviewer: reviewer)
                  message = "Reviewer grant verified. The reviewer can now inspect proposals in this channel."
                } catch { message = "Grant unconfirmed. Check current access before retrying." }
              }
            }
          }
      }
      Text(verbatim: message).textSelection(.enabled)
      Button("Done") { dismiss() }
    }.disabled(working).padding(24).frame(width: 560)
      .interactiveDismissDisabled(working)
      .task { await inspect() }
  }

  private func inspect() async {
    guard !working else { return }
    working = true
    defer { working = false }
    message = "Checking this Mac and preparing a local key if needed…"
    (fingerprint, message) = await AgentRoutineSetup.ensureMachine()
  }

  private func enroll(_ channel: String, _ scope: WorkspaceBoundary) {
    guard !attempted, comparison == fingerprint, !fingerprint.isEmpty, model.selectedWorkspaceBoundary == scope,
      let service = model.connection?.towerNpub, let target = model.personalInboxTarget(workspaceId: scope.workspaceId),
      target.isCurrent, let runtime = target.typed else { message = "Check the active workspace and service."; return }
    attempted = true
    working = true
    let digest = fingerprint
    Task {
      defer { working = false }
      do {
        let id = try await runtime.enrollRoutineMachine(channel: channel, agent: executor, fingerprint: digest) { actor in
          try await AgentRoutineSetup.enrollment(.init(service: service, workspace: scope.workspaceId, app: scope.appNpub,
            signer: scope.signerNpub, channel: channel, actor: actor, fingerprint: digest))
        }
        guard target.isCurrent, model.selectedWorkspaceBoundary == scope else { return }
        message = "Verified binding " + id + ". Use it as the assigned device in a new proposal."
      } catch { message = "Enrolment unconfirmed. Check the binding with the custodian before retrying." }
    }
  }
}

@MainActor
enum MacRoutineExecution {
  static let validator: RoutineLibrary.Validator = {
    try RoutineEditionReview.validate($0, routine: $1, version: $2, channel: $3, agent: $4, digest: $5)
  }

  static func launch(_ proposal: RoutineProposal, target: PersonalInboxTarget, model: AppModel,
                     inputs: Data, source: String, assigning: Bool = false,
                     trigger: String = "manual", slot: Date? = nil, subject: String? = nil,
                     sourceVersion: String? = nil, scheduleKey: String? = nil, previous: String? = nil) async throws -> Data {
    let scope = target.boundary
    guard target.isCurrent, model.isUnlocked, let runtime = target.typed,
      let service = target.entry.connection.towerNpub, proposal.decision != nil
    else { throw FreshCoreError("workspace_unavailable") }
    let record = try await runtime.routineExecution(proposal, assigning: assigning, replacing: previous, validate: validator)
    if assigning { return Data() }
    guard let binding = record["binding"] else { throw FreshCoreError("binding_mismatch") }
    let legacy = binding["device_suite"]?.text == "p256-sha256-v2"
    let local = legacy ? await RoutineSetup.fingerprint() : await AgentRoutineSetup.fingerprint()
    guard let digest = local,
      digest == binding["verified_fingerprint"]?.text, target.isCurrent, model.isUnlocked,
      model.agentAccount != nil else { throw FreshCoreError("binding_mismatch") }
    try Task.checkCancellation()
    func prepare(_ proposal: RoutineProposal, _ record: CoreJSON, depth: Int) async throws -> RoutineLaunch {
      guard depth < 8, let decision = proposal.decision, let binding = record["binding"],
        binding["verified_fingerprint"]?.text == digest else { throw FreshCoreError("binding_mismatch") }
      var request = try RoutineLaunch(origin: scope.origin, service: service, workspace: scope.workspaceId,
      app: scope.appNpub, channel: proposal.channel, owner: scope.signerNpub, executor: record.label("agent"),
      point: binding.label("public_key"), fingerprint: digest, routine: proposal.payload.label("routine_id"),
      binding: binding.label("binding_id"), decision: decision, version: proposal.version, grant: record.label("grant"),
      digest: proposal.digest, creator: record.label("creator"), reviewer: record.label("reviewer"),
      edition: proposal.payload.canonicalData(), inputs: inputs, source: source,
      trigger: depth == 0 ? trigger : "manual", subject: subject, sourceVersion: sourceVersion, slot: depth == 0 ? slot : nil)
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
      guard try await AgentRoutineSetup.schedule(scheduleKey, enable: true, request: request)
      else { throw FreshCoreError("schedule_unconfirmed") }
      return Data()
    }
    if legacy { return try await RoutineSetup.execute(request) }
    return try await AgentRoutineSetup.execute(request)
  }
}

private struct RoutineRunPanel: View {
  let model: AppModel
  let proposal: RoutineProposal
  @State private var inputs = "{}"
  @State private var assigning = false
  @State private var predecessor: String?
  @State private var assignmentDetail = ""
  @State private var running = false
  @State private var working = false
  @State private var status = ""
  @State private var attempted = false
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
          guard intent["decision_id"]?.text != proposal.decision else {
            status = "Already assigned. For an interrupted claim, check Recent Runs and approve a new edition before reassignment."
            return
          }
          assignmentDetail = "Replace " + intent.label("action") + " " + predecessor
            + " on binding " + intent.label("binding_id") + ". Check Recent Runs for earlier effects. History is preserved."
        } else { assignmentDetail = "Create the initial assignment." }
        assignmentDetail += "\nApproved binding " + proposal.payload.label("assigned_device_id") + "\nEdition " + proposal.version
        assigning = true
      } catch { status = "Could not verify the assignment. Check approval and channel access." }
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
          _ = try await MacRoutineExecution.launch(proposal, target: target, model: model, inputs: Data("{}".utf8),
            source: UUID().uuidString.lowercased(), scheduleKey: key)
        } else {
          guard try await !AgentRoutineSetup.schedule(key, enable: false) else { throw FreshCoreError("stop_unconfirmed") }
        }
        guard scheduleKey == key else { return }
        enabledKey = enable ? key : nil
        status = enable ? "Agent Host will run this schedule with empty JSON inputs. Check Recent Runs for results." : "Schedule stopped."
      } catch { status = "Schedule change unconfirmed. Check Agents and the current machine assignment." }
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("Run on this Mac").font(.headline)
      Text("Requires a verified binding and running local agent. Pi uses the configured OpenRouter model. Apple on-device steps require macOS 26 and Apple Intelligence. No agent tools. Results are inline up to 64 KiB. Attachment uploads are unavailable.")
      TextField("JSON inputs", text: $inputs).textFieldStyle(.roundedBorder)
      HStack {
        Button("Assign approved edition…") { reviewAssignment() }
          .confirmationDialog("Assign this approved edition?", isPresented: $assigning) {
            Button(predecessor == nil ? "Assign" : "Reassign") { execute(true) }
          } message: { Text(verbatim: assignmentDetail) }
        Button("Run once…") { running = true }.disabled(attempted)
          .confirmationDialog("Run this edition and store the inputs and results in this channel?", isPresented: $running) {
            Button("Run once") { execute(false) }
          } message: { Text(verbatim: proposal.digest + "\n" + inputs) }
      }
      if let key = scheduleKey {
        Group {
          if enabledKey == key {
            Button("Stop Agent Host schedule") { changeSchedule(key, enable: false) }
          } else {
            Button("Enable Agent Host schedule…") { confirmSchedule = true }
              .confirmationDialog("Run this edition with empty inputs whenever due, including after restart and while Ambulando is closed?",
                isPresented: $confirmSchedule) {
                Button("Enable schedule on this Mac") { changeSchedule(key, enable: true) }
              }
          }
        }.task(id: key) {
          do {
            let state = try await AgentRoutineSetup.scheduleStatus(key)
            if !Task.isCancelled && !working {
              enabledKey = state.enabled ? key : nil
              status = state.message
            }
          } catch { status = "Cannot check this schedule. Unlock Ambulando and start Agents." }
        }
      }
      if let scope = model.selectedWorkspaceBoundary, proposal.payload["triggers"]?.values?.contains(where: {
        ["api", "nstack_event"].contains($0.label("kind"))
      }) == true {
        let key = scope.id + proposal.digest
        let watches = MacRoutineWatches.shared
        if watches.active(key) {
          Button("Stop automatic runs") { watches.stop(key) }
          Text(watches.messages[key] ?? "Checking access…")
        } else {
          Button("Enable automatic runs…") { watch = true }
            .confirmationDialog("Allow API and event triggers until lock or quit?",
              isPresented: $watch) {
              Button("Enable on this Mac") { watches.start(proposal, model: model, key: key) }
            }
        }
      }
      if working { ProgressView() }
      if !status.isEmpty { Text(verbatim: status).textSelection(.enabled) }
    }.disabled(working)
  }

  private func execute(_ assign: Bool) {
    guard let scope = model.selectedWorkspaceBoundary,
      let target = model.personalInboxTarget(workspaceId: scope.workspaceId) else { return }
    working = true
    let source = UUID().uuidString.lowercased()
    if !assign { attempted = true }
    Task {
      defer { working = false }
      do {
        let result = try await MacRoutineExecution.launch(proposal, target: target, model: model,
          inputs: Data(inputs.utf8), source: source, assigning: assign, previous: assign ? predecessor : nil)
        guard target.isCurrent, model.selectedWorkspaceBoundary == scope else { return }
        status = assign ? "Assignment verified." : "Stored result\n" + String(decoding: result, as: UTF8.self)
      } catch {
        status = assign ? "Assignment unconfirmed. Refresh and check custodian access, the latest decision and any active lease."
          : "Run unconfirmed. Check Recent Runs before starting another run. Source " + source
      }
    }
  }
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
