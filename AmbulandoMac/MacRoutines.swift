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
        Label("Execution disabled", systemImage: "pause.circle").foregroundStyle(.secondary)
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
      Text("Version \(proposal.version)\nSHA-256 \(proposal.digest)\nExecution remains disabled.")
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
        notice = "Approval recorded. Execution remains disabled."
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

  @ViewBuilder private func overview(_ data: RoutineLibrary) -> some View {
    let items = data.rows["routines", default: []].filter {
      chat == nil || $0.label("container_id") == chat?.channelId
    }
    let runs = data.runs.filter { chat == nil || $0.label("container_id") == chat?.channelId }
    if recent {
      runList(runs, data)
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
      Text("Execution disabled · No automatic failover. Changing the schedule or machine requires fresh review.").font(.callout)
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
      ForEach(p["steps"]?.values ?? [], id: \.stepKey) { step in
        GroupBox {
          VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: step.stepKey + " · " + step.label("title")).bold()
            Text(
              "Depends on \(step["depends_on"]?.json ?? "[]") · Permissions \(step["permissions"]?.json ?? "[]")"
            )
            if let config = try? CoreJSON.parse(Data(step.label("config_json").utf8)) {
              Text(verbatim: config.label("prompt"))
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
