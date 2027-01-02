import AmbulandoCore
import AmbulandoLocalAgent
import SwiftUI

struct MacRoutineBuilder: View {
  let scope: WorkspaceBoundary
  let devices: [WorkspaceRoutineDevice]
  let initial: RoutineDefinition?
  let onSaved: (RoutineSaveReceipt, String) -> Void

  @Environment(AppModel.self) private var model
  @Environment(\.dismiss) private var dismiss

  @State private var draft: RoutineDefinition
  @State private var inventory: [MemberRecord] = []
  @State private var workspaceAgents: [MemberRecord] = []
  @State private var inventoryDevice = ""
  private var agents: [MemberRecord] {
    inventoryDevice == draft.assignedDeviceId && activeDevices.contains(where: { $0.id == inventoryDevice })
      ? inventory : []
  }
  @State private var localDevice = ""
  @State private var ready = false
  @State private var saving = false
  @State private var saveError = ""
  @State private var newInputKey = ""
  @State private var inputKeyError = ""
  @State private var cancellationRequired = false
  @State private var confirmCancellation = false
  @State private var assignmentHead: CoreJSON?
  @State private var showResolvedPreview = true
  @State private var showScheduleOptions = false
  @State private var showStepChooser = false

  private var isEditing: Bool { initial?.baseVersionId != nil }

  @State private var selectedScope = ""

  private var channels: [ChannelRecord] {
    allChannels.filter { $0.scopeId == selectedScope }
  }

  private var allChannels: [ChannelRecord] {
    model.navigation.value.groups.flatMap(\.channels).filter { $0.workspaceId == scope.workspaceId }
  }

  private var activeDevices: [WorkspaceRoutineDevice] {
    devices.filter { !$0.revoked }
  }

  private func availableAgents(on device: String) async -> [MemberRecord] {
    guard model.fixture == nil, !device.isEmpty, let store = model.store,
      let fingerprint = await AgentRoutineSetup.fingerprint(),
      activeDevices.contains(where: { $0.id == device && $0.fingerprint == fingerprint }),
      let descriptor = MacLocalAgentBridge.loadDescriptor()
    else { return [] }
    let host = LocalAgentHostClient(descriptor: descriptor)
    guard let rows = try? await host.agents() else { return [] }
    var allowed = Set<String>()
    for (npub, matches) in Dictionary(grouping: rows, by: \.agentNpub) {
      guard !Task.isCancelled else { return [] }
      guard matches.count == 1, let row = matches.first, row.desiredState == .enabled,
        let state = try? await host.scoped(to: row.id).state()
      else { continue }
      let bindings = state.bindings.filter {
        $0.enabled && $0.origin == scope.origin && $0.workspaceId == scope.workspaceId &&
          $0.appNpub == scope.appNpub && $0.agentNpub == npub && $0.trustedAuthors.contains(scope.signerNpub)
      }
      if bindings.count == 1 { allowed.insert(npub) }
    }
    return ((try? await store.reader.members(workspaceId: scope.workspaceId)) ?? [])
      .filter { $0.kind == "agent" && allowed.contains($0.npub) }
      .sorted { $0.label.localizedCaseInsensitiveCompare($1.label) == .orderedAscending }
  }

  private var agentNames: [String: String] {
    var names = Dictionary(workspaceAgents.map { ($0.npub, $0.label) }, uniquingKeysWith: { first, _ in first })
    for member in agents { names[member.npub] = member.label }
    return names
  }

  private var starterOptions: [(npub: String, label: String)] {
    var list = workspaceAgents.map { (npub: $0.npub, label: $0.label) }
    let known = Set(list.map(\.npub))
    for npub in draft.allowedStarters where !known.contains(npub) {
      list.append((npub: npub, label: String(npub.prefix(16)) + "…"))
    }
    return list
  }

  private var validationIssues: [RoutineValidationIssue] {
    let allowedAgents = Set(agents.map(\.npub))
    let enrolled = Set(activeDevices.map(\.id))
    return draft.validate(enrolledDevices: enrolled, allowedAgents: allowedAgents)
  }

  private var validationErrors: [RoutineValidationIssue] {
    validationIssues.filter { $0.severity == .error }
  }

  private var validationWarnings: [RoutineValidationIssue] {
    validationIssues.filter { $0.severity == .warning }
  }

  private var hasBrokenRefs: Bool {
    validationErrors.contains {
      $0.id.hasPrefix("step.deps.missing.") || $0.id.hasPrefix("step.deps.self.")
        || $0.id.hasPrefix("step.input.unbound.") || $0.id.hasPrefix("outputs.")
    }
  }

  private var hasOrderWarnings: Bool {
    validationWarnings.contains { $0.id.hasPrefix("step.order.") }
  }

  private var scheduleDateBinding: Binding<Date> {
    Binding(
      get: {
        var comps = DateComponents()
        comps.hour = draft.schedule.hour
        comps.minute = draft.schedule.minute
        return Calendar.current.date(from: comps) ?? Date()
      },
      set: { date in
        let cal = Calendar.current
        draft.schedule.hour = cal.component(.hour, from: date)
        draft.schedule.minute = cal.component(.minute, from: date)
      }
    )
  }

  private var commonTimezones: [String] {
    var zones = [
      TimeZone.current.identifier,
      draft.schedule.timezone,
      "UTC",
      "Australia/Perth",
      "Australia/Sydney",
      "America/Los_Angeles",
      "America/New_York",
      "Europe/London",
      "Europe/Berlin",
      "Asia/Singapore",
      "Asia/Tokyo",
    ]
    var seen = Set<String>()
    zones = zones.filter { !$0.isEmpty && seen.insert($0).inserted }
    return zones
  }

  init(
    scope: WorkspaceBoundary,
    devices: [WorkspaceRoutineDevice],
    initial: RoutineDefinition? = nil,
    defaultChannelId: String = "",
    onSaved: @escaping (RoutineSaveReceipt, String) -> Void
  ) {
    self.scope = scope
    self.devices = devices
    self.initial = initial
    self.onSaved = onSaved
    var starting = initial
        ?? RoutineDefinition.defaultNew(
          channelId: defaultChannelId,
          deviceId: "",
          agentNpub: "",
          timezone: TimeZone.current.identifier
        )
    if initial == nil { starting.scheduleEnabled = false; starting.postScheduledResults = false }
    _draft = State(initialValue: starting)
  }

  var body: some View {
    VStack(spacing: 0) {
      headerBar
      Divider()
      GeometryReader { geo in
        let wide = geo.size.width >= 820
        ScrollView {
          if wide {
            HStack(alignment: .top, spacing: 20) {
              editorColumn.frame(maxWidth: .infinity, alignment: .topLeading)
              previewColumn.frame(width: min(360, max(290, geo.size.width * 0.36)), alignment: .topLeading)
            }
            .padding(20)
          } else {
            VStack(alignment: .leading, spacing: 18) {
              editorColumn
              previewColumn
            }
            .padding(18)
          }
        }
      }
    }
    .frame(minWidth: 740, idealWidth: 980, minHeight: 580, idealHeight: 740)
    .background(Amb.background)
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("routine.builder")
    .task(id: activeDevices.map(\.id)) {
      if !activeDevices.isEmpty, model.fixture == nil, let fingerprint = await AgentRoutineSetup.fingerprint(),
        !Task.isCancelled, let match = activeDevices.first(where: { $0.fingerprint == fingerprint }) {
        localDevice = match.id
        if !isEditing && draft.assignedDeviceId.isEmpty { draft.assignedDeviceId = match.id }
      }
    }
    .task(id: draft.assignedDeviceId) {
      ready = false
      inventory = []
      let device = draft.assignedDeviceId
      let choices = await availableAgents(on: device)
      guard !Task.isCancelled, draft.assignedDeviceId == device else { return }
      inventoryDevice = device
      inventory = choices
      ready = true
    }
    .task {
      selectedScope = allChannels.first { $0.id == draft.channelId }?.scopeId ?? ""
      if !channels.contains(where: { $0.id == draft.channelId }) { draft.channelId = "" }
      if let store = model.store {
        workspaceAgents = ((try? await store.reader.members(workspaceId: scope.workspaceId)) ?? [])
          .filter { $0.kind == "agent" }
          .sorted { $0.label.localizedCaseInsensitiveCompare($1.label) == .orderedAscending }
      }
    }
  }

  private var headerBar: some View {
    HStack(spacing: 12) {
      VStack(alignment: .leading, spacing: 2) {
        Text(isEditing ? "Edit Routine · v\(draft.baseVersionNo + 1)" : "New Routine")
          .font(.title3.bold())
        Text(
          isEditing
            ? "Saving creates a new version and preserves existing advanced configuration. Review any existing assignment before replacing it."
            : "Start with an agent and a prompt. Add steps or an optional schedule."
        )
        .font(.caption)
        .foregroundStyle(.secondary)
      }
      Spacer()
      if saving {
        ProgressView().controlSize(.small)
      }
      Button("Cancel") { dismiss() }
        .disabled(saving)
        .accessibilityIdentifier("routine.builder.cancel")
      Button("Save draft") { save(propose: false) }
        .disabled(saving || !ready || !validationErrors.isEmpty)
        .accessibilityIdentifier("routine.builder.saveDraft")
      Button("Save version") { save(propose: true) }
        .buttonStyle(.borderedProminent)
        .disabled(saving || !ready || !validationErrors.isEmpty)
        .accessibilityIdentifier("routine.builder.savePropose")
    }
    .padding(.horizontal, 20)
    .padding(.vertical, 14)
  }

  private var editorColumn: some View {
    VStack(alignment: .leading, spacing: 14) {
      if !saveError.isEmpty {
        HStack(alignment: .top, spacing: 8) {
          Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
          Text(saveError).font(.callout).textSelection(.enabled)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
      }

      if !validationIssues.isEmpty {
        validationBanner
      }

      basicsCard
      connectorLine
      scheduleCard

      let (waves, _) = draft.topologicalWaves()
      let badgeMap = Dictionary(
        waves.flatMap { wave in
          wave.steps.enumerated().map { idx, step in (step.stepKey, wave.badge(for: idx)) }
        },
        uniquingKeysWith: { first, _ in first }
      )
      let parallelKeys = Set(waves.filter { $0.steps.count > 1 }.flatMap { $0.steps.map(\.stepKey) })

      ForEach(Array(draft.steps.enumerated()), id: \.element.id) { index, step in
        connectorLine
        stepCard(
          index: index,
          step: $draft.steps[index],
          badge: badgeMap[step.stepKey] ?? "\(index + 1)",
          isParallel: parallelKeys.contains(step.stepKey),
          badgeMap: badgeMap
        )
      }

      connectorLine
      addStepCard
    }
  }

  private var validationBanner: some View {
    let hasErr = !validationErrors.isEmpty
    return VStack(alignment: .leading, spacing: 6) {
      HStack {
        Label(
          hasErr
            ? "\(validationErrors.count) validation \(validationErrors.count == 1 ? "issue" : "issues")"
            : "\(validationWarnings.count) ordering \(validationWarnings.count == 1 ? "note" : "notes")",
          systemImage: hasErr ? "exclamationmark.octagon.fill" : "exclamationmark.triangle"
        )
        .font(.callout.bold())
        .foregroundStyle(hasErr ? .red : .orange)
        Spacer()
        if hasBrokenRefs {
          Button("Remove broken references") {
            draft.cleanBrokenReferences()
          }
          .controlSize(.small)
          .accessibilityIdentifier("routine.builder.fixBrokenRefs")
        }
        if hasOrderWarnings {
          Button("Sort by execution order") {
            draft.sortByExecutionOrder()
          }
          .controlSize(.small)
        }
      }
      ForEach(validationIssues.prefix(6)) { issue in
        Text("• " + issue.message)
          .font(.caption)
          .foregroundStyle(issue.severity == .error ? .red : .secondary)
      }
      if validationIssues.count > 6 {
        Text("… and \(validationIssues.count - 6) more")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
    }
    .padding(12)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background((hasErr ? Color.red : Color.orange).opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("routine.builder.validation")
  }

  private var cancellationSummary: String {
    let version = assignmentHead?["intent"]?["version_id"]?.text ?? ""
    let head = assignmentHead?["id"]?.text ?? ""
    return "Version " + version + "\nAssignment head " + head
  }

  @ViewBuilder private var moveControls: some View {
    if draft.movesChannel {
      Text("A move pauses this Routine. Earlier runs stay in the original channel. Cancel its assignment separately before moving.")
        .foregroundStyle(.orange)
    }
    if draft.movesChannel && cancellationRequired {
      Button("Cancel current assignment…", role: .destructive) { cancelAssignment(preview: true) }
        .disabled(saving)
        .confirmationDialog("Stop future runs in the original channel even if the move fails?",
          isPresented: $confirmCancellation) {
            Button("Cancel assignment", role: .destructive) { cancelAssignment(preview: false) }
        } message: {
          Text(verbatim: cancellationSummary)
        }
    }
    Picker("Scope", selection: Binding(get: { selectedScope }, set: { value in
      if value != selectedScope { draft.channelId = "" }
      selectedScope = value
    })) {
      Text("Choose a scope").tag("")
      ForEach(model.navigation.value.groups) { group in
        Text(group.scope.name).tag(group.id)
      }
    }.accessibilityIdentifier("routine.builder.scope")
  }

  private var basicsCard: some View {
    GroupBox {
      VStack(alignment: .leading, spacing: 10) {
        HStack {
          Label("Routine", systemImage: "repeat").font(.headline)
          Spacer()
          if isEditing {
            Text("Base v\(draft.baseVersionNo)")
              .font(.caption.monospaced())
              .foregroundStyle(.secondary)
          }
        }
        TextField("Routine name (e.g. Daily repo review)", text: $draft.name)
          .textFieldStyle(.roundedBorder)
          .accessibilityIdentifier("routine.builder.name")
        TextField("Optional summary", text: $draft.summary)
          .textFieldStyle(.roundedBorder)
          .accessibilityIdentifier("routine.builder.summary")
        moveControls
        HStack(spacing: 12) {
          VStack(alignment: .leading, spacing: 4) {
            Text("Channel").font(.caption).foregroundStyle(.secondary)
            Picker("Channel", selection: $draft.channelId) {
              Text("Choose a channel").tag("")
              ForEach(channels) { channel in
                Text(model.navigation.value.label(channel)).tag(channel.id)
              }
            }
            .labelsHidden()
            .disabled(selectedScope.isEmpty)
            .accessibilityIdentifier("routine.builder.channel")
          }
          .frame(maxWidth: .infinity, alignment: .leading)

          VStack(alignment: .leading, spacing: 4) {
            Text("Run on device").font(.caption).foregroundStyle(.secondary)
            Picker("Run on device", selection: $draft.assignedDeviceId) {
              Text("Choose an enrolled Mac").tag("")
              ForEach(activeDevices) { device in
                Text(device.name + (device.id == localDevice ? " · This Mac" : " · " + String(device.fingerprint.prefix(8)))).tag(device.id)
              }
              if !draft.assignedDeviceId.isEmpty
                && !activeDevices.contains(where: { $0.id == draft.assignedDeviceId })
              {
                Text("Current device (\(draft.assignedDeviceId.prefix(8))…)").tag(draft.assignedDeviceId)
              }
            }
            .labelsHidden()
            .accessibilityIdentifier("routine.builder.device")
            if localDevice.isEmpty {
              Text("To run here, unlock Agents and check this Mac in Devices.").font(.caption)
            } else if draft.assignedDeviceId == localDevice {
              Text("Saving prepares this Mac if unassigned. Schedules stay unchanged.").font(.caption)
            }
          }
          .frame(maxWidth: .infinity, alignment: .leading)
        }
        if activeDevices.isEmpty {
          Text("No enrolled Routine Devices found. Enrol this Mac under the Devices tab before running.")
            .font(.caption)
            .foregroundStyle(.orange)
        }
        Divider()
        routineInputsSection
        if draft.hasExplicitOutputs {
          Text("Preserves explicit routine outputs (\(draft.outputs.count)).")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
      }
      .padding(6)
    }
  }

  private var routineInputsSection: some View {
    VStack(alignment: .leading, spacing: 6) {
      Text("Routine inputs (optional)")
        .font(.caption.bold())
        .foregroundStyle(.secondary)
      Text("Plain input keys passed when starting this Routine (e.g. brief, branch, task_id).")
        .font(.caption)
        .foregroundStyle(.secondary)
      if !draft.inputs.isEmpty {
        FlowLayout(spacing: 6) {
          ForEach(draft.inputs, id: \.self) { key in
            HStack(spacing: 4) {
              Text(key).font(.caption.monospaced())
              Button {
                draft.removeRoutineInput(key)
                inputKeyError = ""
              } label: {
                Image(systemName: "xmark.circle.fill")
                  .font(.caption)
              }
              .buttonStyle(.plain)
              .help("Remove input \(key)")
              .accessibilityIdentifier("routine.builder.input.remove." + key)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Color.accentColor.opacity(0.12), in: Capsule())
          }
        }
      }
      HStack(spacing: 8) {
        TextField("Add input key (e.g. brief)", text: $newInputKey)
          .textFieldStyle(.roundedBorder)
          .onSubmit { addRoutineInputKey() }
          .accessibilityIdentifier("routine.builder.inputField")
        Button("Add") { addRoutineInputKey() }
          .disabled(newInputKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
          .accessibilityIdentifier("routine.builder.addInput")
      }
      if !inputKeyError.isEmpty {
        Text(inputKeyError)
          .font(.caption)
          .foregroundStyle(.red)
      }
    }
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("routine.builder.inputs")
  }

  private func addRoutineInputKey() {
    let trimmed = newInputKey.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    if draft.inputs.contains(trimmed) {
      inputKeyError = "Input '\(trimmed)' is already listed."
      return
    }
    guard draft.addRoutineInput(trimmed) != nil else {
      inputKeyError = "Use lowercase letters, numbers, and underscores starting with a letter (e.g. brief, task_id)."
      return
    }
    newInputKey = ""
    inputKeyError = ""
  }

  @State private var customInterval = false

  private var repetition: Binding<Int> {
    Binding(get: {
      guard let interval = draft.schedule.intervalMinutes else {
        return draft.schedule.weekdays.count == 7 ? 0 : -1
      }
      return customInterval || ![15, 30, 45, 60].contains(interval) ? -2 : interval
    }, set: { choice in
      customInterval = choice == -2
      if choice == -2 {
        draft.schedule.intervalMinutes = draft.schedule.intervalMinutes ?? 90
      } else if choice > 0 {
        draft.schedule.intervalMinutes = choice
      } else {
        draft.schedule.intervalMinutes = nil
        draft.schedule.endMinute = nil
        if choice == 0 {
          draft.schedule.weekdays = Array(1...7)
        } else if draft.schedule.weekdays.count == 7 {
          draft.schedule.weekdays = [1]
        }
      }
    })
  }

  private var repeatControls: some View {
    VStack(alignment: .leading) {
      Picker("Repeat", selection: repetition) {
        ForEach([15, 30, 45], id: \.self) { Text("Every \($0) minutes").tag($0) }
        Text("Hourly").tag(60)
        Text("Daily").tag(0)
        Text("Weekly on selected days").tag(-1)
        Text("Custom interval").tag(-2)
      }
      if repetition.wrappedValue == -2 {
        HStack {
          Text("Every")
          TextField("Minutes", value: Binding(
            get: { draft.schedule.intervalMinutes ?? 90 },
            set: { draft.schedule.intervalMinutes = $0 }), format: .number)
            .frame(width: 70)
          Text("minutes (15–1439)")
        }
      }
      if draft.schedule.intervalMinutes != nil {
        HStack {
          Toggle("Set end time", isOn: Binding(
            get: { draft.schedule.endMinute != nil },
            set: { draft.schedule.endMinute = $0 ? max(1020, min(1439, draft.schedule.hour * 60 + draft.schedule.minute + 60)) : nil }))
          if let end = draft.schedule.endMinute {
            DatePicker("End time", selection: Binding(get: {
              Calendar.current.date(from: DateComponents(hour: end / 60, minute: end % 60)) ?? Date()
            }, set: { date in
              draft.schedule.endMinute = Calendar.current.component(.hour, from: date) * 60
                + Calendar.current.component(.minute, from: date)
            }), displayedComponents: .hourAndMinute).labelsHidden()
          }
        }
      }
    }
  }

  private var schedulePreview: some View {
    TimelineView(.everyMinute) { context in
      let schedule = draft.schedule
      let dates = schedule.upcoming(after: context.date)
      if dates.isEmpty {
        Text("Check selected days, interval and start/end times.").foregroundStyle(.orange)
      } else {
        VStack(alignment: .leading, spacing: 4) {
          Text(schedule.displaySummary).fontWeight(.medium)
          Text("Next three scheduled times").foregroundStyle(.secondary)
          ForEach(dates, id: \.self) { date in
            Text(date, format: .dateTime.weekday().month().day().hour().minute())
          }
        }
        .environment(\.timeZone, TimeZone(identifier: schedule.timezone) ?? .current)
        .font(.caption)
      }
    }
  }

  private var scheduleCard: some View {
    GroupBox {
      VStack(alignment: .leading, spacing: 10) {
        HStack {
          Label("Schedule", systemImage: "clock").font(.headline)
          Spacer()
          Toggle("Include a schedule", isOn: $draft.scheduleEnabled)
            .toggleStyle(.switch)
            .accessibilityIdentifier("routine.builder.scheduleToggle")
        }
        if draft.scheduleEnabled {
          repeatControls
          Text("New scheduled routines start paused. Enable on the selected Mac to authorise unattended runs.").font(.caption)
          HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
              Text("Start time").font(.caption).foregroundStyle(.secondary)
              DatePicker("Start time", selection: scheduleDateBinding, displayedComponents: .hourAndMinute)
                .labelsHidden()
                .accessibilityIdentifier("routine.builder.time")
            }
            VStack(alignment: .leading, spacing: 4) {
              Text("Timezone").font(.caption).foregroundStyle(.secondary)
              Picker("Timezone", selection: $draft.schedule.timezone) {
                ForEach(commonTimezones, id: \.self) { tz in
                  Text(tz).tag(tz)
                }
              }
              .labelsHidden()
              .accessibilityIdentifier("routine.builder.timezone")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
          }

          VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
              Text("Days").font(.caption).foregroundStyle(.secondary)
              Spacer()
              Button("Every day") { draft.schedule.weekdays = [1, 2, 3, 4, 5, 6, 7] }.controlSize(.mini)
              Button("Weekdays") { draft.schedule.weekdays = [1, 2, 3, 4, 5] }.controlSize(.mini)
              Button("Weekends") { draft.schedule.weekdays = [6, 7] }.controlSize(.mini)
            }
            HStack(spacing: 6) {
              let dayLabels = [(1, "Mon"), (2, "Tue"), (3, "Wed"), (4, "Thu"), (5, "Fri"), (6, "Sat"), (7, "Sun")]
              ForEach(dayLabels, id: \.0) { day, label in
                let selected = draft.schedule.weekdays.contains(day)
                Button {
                  if selected {
                    draft.schedule.weekdays.removeAll { $0 == day }
                  } else {
                    draft.schedule.weekdays = (draft.schedule.weekdays + [day]).sorted()
                  }
                } label: {
                  Text(label).padding(.vertical, 5).frame(minWidth: 40)
                    .foregroundStyle(selected ? Color.white : Color.primary)
                    .background(selected ? Color.purple : Color.secondary.opacity(0.14),
                                in: RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
              }
            }
          }

          schedulePreview
          DisclosureGroup("Schedule options", isExpanded: $showScheduleOptions) {
            HStack(spacing: 14) {
              Picker("Missed run", selection: $draft.schedule.missed) {
                Text("Catch up once").tag("catch_up_once")
                Text("Skip missed").tag("skip")
                Text("Catch up all").tag("catch_up_all")
              }
              Stepper("Max concurrent: \(draft.schedule.runs)", value: $draft.schedule.runs, in: 1...10)
            }
            .padding(.top, 4)
          }
          .font(.caption)
        } else {
          Text("Manual only. Use Run in Routine details.")
            .font(.callout)
            .foregroundStyle(.secondary)
        }

        Divider()
        allowedStartersSection

        if !draft.extraTriggers.isEmpty {
          HStack(spacing: 6) {
            Image(systemName: "lock.shield").foregroundStyle(.secondary)
            Text(
              "Preserved triggers: "
                + draft.extraTriggers.map { "\($0.kind) (\($0.triggerKey))" }.joined(separator: ", ")
            )
            .font(.caption)
            .foregroundStyle(.secondary)
          }
        }
      }
      .padding(6)
    }
  }

  private var allowedStartersSection: some View {
    VStack(alignment: .leading, spacing: 6) {
      Label("Allowed starters", systemImage: "person.badge.key")
        .font(.subheadline.bold())
      Text("Owner is always allowed. Select workspace agents authorised to start this Routine remotely.")
        .font(.caption)
        .foregroundStyle(.secondary)
      if starterOptions.isEmpty {
        Text("No workspace agents available yet.")
          .font(.caption)
          .foregroundStyle(.secondary)
      } else {
        FlowLayout(spacing: 10) {
          ForEach(starterOptions, id: \.npub) { option in
            let selected = draft.allowedStarters.contains(option.npub)
            Toggle(option.label, isOn: Binding(
              get: { selected },
              set: { enabled in
                var current = draft.allowedStarters
                if enabled {
                  if !current.contains(option.npub), current.count < 32 {
                    current.append(option.npub)
                  }
                } else {
                  current.removeAll { $0 == option.npub }
                }
                draft.allowedStarters = current
              }
            ))
            .toggleStyle(.checkbox)
            .disabled(!selected && draft.allowedStarters.count >= 32)
            .accessibilityIdentifier("routine.builder.allowedStarter." + option.npub)
          }
        }
      }
    }
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("routine.builder.allowedStarters")
  }

  @ViewBuilder
  private func stepCard(
    index: Int,
    step: Binding<RoutineStepDraft>,
    badge: String,
    isParallel: Bool,
    badgeMap: [String: String]
  ) -> some View {
    let current = step.wrappedValue
    let otherSteps = draft.steps.filter { $0.id != current.id }
    let stepIssues = validationIssues.filter { $0.stepKey == current.stepKey }

    GroupBox {
      VStack(alignment: .leading, spacing: 10) {
        HStack(spacing: 8) {
          Text(badge)
            .font(.callout.bold())
            .foregroundStyle(Color.accentColor)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(Color.accentColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
          Text(current.kind == "agent" ? "Agent session" : current.kind.capitalized)
            .font(.headline)
          if isParallel {
            Text("Parallel")
              .font(.caption.bold())
              .padding(.horizontal, 6)
              .padding(.vertical, 2)
              .background(Color.accentColor.opacity(0.12), in: Capsule())
              .foregroundStyle(Color.accentColor)
          }
          if current.dependsOn.count >= 2 {
            Text("Joins \(current.dependsOn.count) steps")
              .font(.caption.bold())
              .padding(.horizontal, 6)
              .padding(.vertical, 2)
              .background(Color.blue.opacity(0.12), in: Capsule())
              .foregroundStyle(.blue)
          }
          Spacer()
          Text(current.stepKey).font(.caption.monospaced()).foregroundStyle(.secondary)
          Button {
            draft.moveStep(id: current.id, direction: -1)
          } label: {
            Image(systemName: "arrow.up")
          }
          .buttonStyle(.borderless)
          .disabled(index == 0)
          .help("Move step up")
          .accessibilityIdentifier("routine.builder.step.up." + current.stepKey)

          Button {
            draft.moveStep(id: current.id, direction: 1)
          } label: {
            Image(systemName: "arrow.down")
          }
          .buttonStyle(.borderless)
          .disabled(index >= draft.steps.count - 1)
          .help("Move step down")
          .accessibilityIdentifier("routine.builder.step.down." + current.stepKey)

          Button(role: .destructive) {
            draft.removeStep(id: current.id)
          } label: {
            Image(systemName: "trash")
          }
          .buttonStyle(.borderless)
          .help("Remove step")
          .accessibilityIdentifier("routine.builder.step.remove." + current.stepKey)
        }

        if !stepIssues.isEmpty {
          VStack(alignment: .leading, spacing: 2) {
            ForEach(stepIssues) { issue in
              Text(issue.message)
                .font(.caption)
                .foregroundStyle(issue.severity == .error ? .red : .orange)
            }
          }
        }

        if current.kind == "agent" {
          HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
              Text("Agent").font(.caption).foregroundStyle(.secondary)
              Picker("Agent", selection: step.agentNpub) {
                Text("Choose an agent").tag("")
                ForEach(agents) { member in
                  Text(member.label).tag(member.npub)
                }
                if !current.agentNpub.isEmpty && !agents.contains(where: { $0.npub == current.agentNpub }) {
                  Text("Unavailable · " + String(current.agentNpub.prefix(16)) + "…").tag(current.agentNpub).disabled(true)
                }
              }
              .labelsHidden()
              .accessibilityIdentifier("routine.builder.step.agent." + current.stepKey)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(alignment: .leading, spacing: 4) {
              Text("Step label").font(.caption).foregroundStyle(.secondary)
              TextField("Step title", text: step.title)
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("routine.builder.step.title." + current.stepKey)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
          }

          if ready && agents.isEmpty {
            Text(localDevice.isEmpty || localDevice != draft.assignedDeviceId ? "Open this Routine on its enrolled Mac to verify agents." : "Enable an agent for this workspace in Agent Host, then reopen the Routine.").font(.caption).foregroundStyle(.orange)
          }

          if !draft.inputs.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
              Text("Routine inputs passed to this step")
                .font(.caption.bold())
                .foregroundStyle(.secondary)
              FlowLayout(spacing: 6) {
                ForEach(draft.inputs, id: \.self) { inputKey in
                  let active = current.isReceivingRoutineInput(inputKey)
                  Button {
                    var updated = step.wrappedValue
                    updated.setRoutineInput(inputKey, enabled: !active)
                    step.wrappedValue = updated
                  } label: {
                    HStack(spacing: 4) {
                      Image(systemName: active ? "checkmark.circle.fill" : "circle")
                      Text("input.\(inputKey)")
                    }
                    .font(.caption.monospaced())
                  }
                  .buttonStyle(.bordered)
                  .tint(active ? .accentColor : .secondary)
                  .controlSize(.small)
                  .accessibilityIdentifier("routine.builder.step.routineInput.\(current.stepKey).\(inputKey)")
                }
              }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
          }

          if !otherSteps.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
              Text("Input from earlier steps (Final reply · result.result)")
                .font(.caption.bold())
                .foregroundStyle(.secondary)
              let lists = otherSteps.flatMap { $0.listSources }
              if !lists.isEmpty || !current.iterationSource.isEmpty {
                Picker("Run once per list item", selection: step.iterationSource) {
                  Text("Off").tag("")
                  ForEach(lists, id: \.self) { source in Text(source).tag(source) }
                }
                if !current.iterationSource.isEmpty {
                  Text("Use {{item}} in instructions. Sessions run in parallel and return replies in list order.")
                    .font(.caption)
                }
              }
              FlowLayout(spacing: 6) {
                ForEach(otherSteps) { upstream in
                  let active = current.isReceivingFinalReply(from: upstream.stepKey)
                  let upName = agentNames[upstream.agentNpub] ?? upstream.title
                  let upBadge = badgeMap[upstream.stepKey] ?? upstream.stepKey
                  Button {
                    var updated = step.wrappedValue
                    updated.setFinalReply(from: upstream.stepKey, enabled: !active)
                    step.wrappedValue = updated
                  } label: {
                    HStack(spacing: 4) {
                      Image(systemName: active ? "checkmark.circle.fill" : "circle")
                      Text("\(upBadge) · \(upName) → Final reply")
                    }
                    .font(.caption)
                  }
                  .buttonStyle(.bordered)
                  .tint(active ? .accentColor : .secondary)
                  .controlSize(.small)
                  .accessibilityIdentifier("routine.builder.step.input.\(current.stepKey).\(upstream.stepKey)")
                }
              }
              DisclosureGroup("How does this work?") {
                Text(
                  "Select one earlier step to pass its final reply (`<step_key>.result` / `result.result`) into this session, or select multiple steps to wait for all of them and join their replies."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
              }
              .font(.caption)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.accentColor.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
          }

          VStack(alignment: .leading, spacing: 4) {
            Text(current.dependsOn.isEmpty ? "Opening prompt" : "Instructions")
              .font(.caption)
              .foregroundStyle(.secondary)
            TextField(
              current.dependsOn.isEmpty
                ? "What should this agent do? (e.g. Review activity across repos in /Users/pw/code since yesterday.)"
                : "What should this agent do with the received reply?",
              text: step.prompt,
              axis: .vertical
            )
            .lineLimit(3...8)
            .textFieldStyle(.roundedBorder)
            .accessibilityIdentifier("routine.builder.step.prompt." + current.stepKey)
          }

          StepExpectedDataEditor(
            routineName: draft.name,
            step: step,
            upstreamDataSteps: current.dependsOn.filter { depKey in
              draft.steps.first(where: { $0.stepKey == depKey })?.expectedData != nil
            }
          )
          .id(current.id)

          HStack(spacing: 8) {
            if current.finalReplySources.isEmpty {
              Button {
                let nextAgent = agents.first(where: { $0.npub != current.agentNpub })?.npub ?? agents.first?.npub ?? ""
                draft.addAgentStep(agentNpub: nextAgent, after: [current.stepKey])
              } label: {
                Label("Add follow-up agent", systemImage: "arrow.turn.down.right")
              }
              .controlSize(.small)
              .accessibilityIdentifier("routine.builder.step.followup." + current.stepKey)
            } else {
              Button {
                let nextAgent = agents.first(where: { $0.npub != current.agentNpub })?.npub ?? agents.first?.npub ?? ""
                draft.addAgentStep(agentNpub: nextAgent, after: current.finalReplySources)
              } label: {
                Label("Add parallel recipient", systemImage: "arrow.triangle.branch")
              }
              .controlSize(.small)
              .accessibilityIdentifier("routine.builder.step.parallel." + current.stepKey)
            }
            Spacer()
            if !current.extraConfig.isEmpty || !current.permissions.isEmpty {
              Text(
                "Preserves \(current.extraConfig.count) advanced config field(s) & \(current.permissions.count) permission(s)"
              )
              .font(.caption2)
              .foregroundStyle(.secondary)
            }
          }
        } else {
          VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: current.title).font(.subheadline.bold())
            if !RoutineDefinition.supportedStepKinds.contains(current.kind) {
              Text("Unsupported step kind '\(current.kind)'. Saving is blocked to prevent silent data loss.")
                .font(.caption)
                .foregroundStyle(.red)
            } else {
              Text("Preserved \(current.kind) step from existing definition.")
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            if !current.prompt.isEmpty {
              Text(verbatim: current.prompt).font(.caption).foregroundStyle(.secondary)
            }
            if !current.functionSource.isEmpty {
              Text(verbatim: current.functionSource)
                .font(.caption.monospaced())
                .lineLimit(6)
            }
          }
        }
      }
      .padding(6)
    }
    .accessibilityIdentifier("routine.builder.step." + current.stepKey)
  }

  private var addStepCard: some View {
    GroupBox {
      VStack(alignment: .leading, spacing: 10) {
        HStack {
          Button {
            showStepChooser.toggle()
          } label: {
            Label("Add step", systemImage: "plus.circle.fill")
          }
          .buttonStyle(.borderedProminent)
          .accessibilityIdentifier("routine.builder.addStep")
          .popover(isPresented: $showStepChooser, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 8) {
              Text("Choose a step type").font(.headline)
              Button {
                showStepChooser = false
                addNewAgentStep()
              } label: {
                HStack(spacing: 10) {
                  Image(systemName: "person.crop.circle.badge.checkmark")
                    .foregroundStyle(Color.accentColor)
                  VStack(alignment: .leading, spacing: 2) {
                    Text("Agent").font(.body.bold())
                    Text("Start an agent session with a prompt and optional upstream replies.")
                      .font(.caption).foregroundStyle(.secondary)
                  }
                  Spacer()
                }
                .padding(8)
                .contentShape(Rectangle())
              }
              .buttonStyle(.plain)
              .accessibilityIdentifier("routine.builder.chooser.agent")

              Divider()

              Button {} label: {
                HStack(spacing: 10) {
                  Image(systemName: "function").foregroundStyle(.secondary)
                  VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                      Text("Function").font(.body.bold())
                      Text("Coming soon")
                        .font(.caption2.bold())
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.secondary.opacity(0.15), in: Capsule())
                    }
                    Text("Run a deterministic Fx function step.")
                      .font(.caption).foregroundStyle(.secondary)
                  }
                  Spacer()
                }
                .padding(8)
                .opacity(0.55)
              }
              .buttonStyle(.plain)
              .disabled(true)
              .accessibilityIdentifier("routine.builder.chooser.function")
            }
            .padding(14)
            .frame(width: 320)
          }

          Divider().frame(height: 20)

          Button {
            addNewAgentStep()
          } label: {
            Label("Agent", systemImage: "person.crop.circle")
          }
          .buttonStyle(.bordered)
          .accessibilityIdentifier("routine.builder.addAgent")

          Button {} label: {
            Label("Function (Coming soon)", systemImage: "function")
          }
          .buttonStyle(.bordered)
          .disabled(true)
          .accessibilityIdentifier("routine.builder.addFunction")

          Spacer()
        }
        Text("Add sequential follow-ups, parallel recipients from the same reply, or a step joining multiple replies.")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
      .padding(6)
    }
  }

  private func addNewAgentStep() {
    let defaultAgent = agents.first?.npub ?? ""
    let previous = draft.steps.last?.stepKey
    draft.addAgentStep(agentNpub: defaultAgent, after: previous.map { [$0] } ?? [])
  }

  private var previewColumn: some View {
    let (waves, cyclic) = draft.topologicalWaves()
    let previews = draft.preview(agentNames: agentNames)
    let deviceLabel = activeDevices.first(where: { $0.id == draft.assignedDeviceId })?.name ?? "No device selected"

    return GroupBox {
      VStack(alignment: .leading, spacing: 12) {
        HStack {
          Text("Routine preview").font(.headline)
          Spacer()
          Text("\(draft.steps.count) \(draft.steps.count == 1 ? "session" : "sessions")")
            .font(.caption.bold())
            .foregroundStyle(Color.accentColor)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Color.accentColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
        }
        Divider()

        let starterLabels = draft.allowedStarters.map { agentNames[$0] ?? String($0.prefix(12)) + "…" }
        let triggerSubtitle = starterLabels.isEmpty
          ? deviceLabel
          : deviceLabel + " · Starters: Owner, " + starterLabels.joined(separator: ", ")
        previewNode(
          title: draft.scheduleEnabled ? draft.schedule.displaySummary : "Manual trigger",
          subtitle: triggerSubtitle,
          accent: false
        )
        if !draft.inputs.isEmpty {
          Text("Inputs: " + draft.inputs.joined(separator: ", "))
            .font(.caption.monospaced())
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
        }

        if !cyclic.isEmpty {
          Label("Dependency cycle: \(cyclic.joined(separator: ", "))", systemImage: "exclamationmark.triangle.fill")
            .font(.caption)
            .foregroundStyle(.red)
        } else {
          ForEach(waves) { wave in
            connectorLine
            if wave.id > 0 {
              let incoming = Array(Set(wave.steps.flatMap(\.finalReplySources))).sorted()
              if !incoming.isEmpty {
                let label = wave.steps.count > 1 ? "Final reply · sent in parallel" : (incoming.count > 1 ? "Joined final replies" : "Final reply")
                Text(label)
                  .font(.caption.bold())
                  .foregroundStyle(Color.accentColor)
                  .frame(maxWidth: .infinity)
                  .padding(.vertical, 4)
                  .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                connectorLine
              }
            }
            if wave.steps.count > 1 {
              HStack(alignment: .top, spacing: 8) {
                ForEach(Array(wave.steps.enumerated()), id: \.element.id) { idx, step in
                  let label = agentNames[step.agentNpub] ?? (step.agentNpub.isEmpty ? "Choose agent" : "Agent")
                  previewNode(title: "\(wave.badge(for: idx)) · \(label)", subtitle: step.title, accent: true)
                }
              }
            } else if let step = wave.steps.first {
              let label = agentNames[step.agentNpub] ?? (step.agentNpub.isEmpty ? "Choose agent" : "Agent")
              previewNode(title: "\(wave.badge(for: 0)) · \(label)", subtitle: step.title, accent: false)
            }
          }
        }

        Divider()
        Toggle("Preview resolved inputs", isOn: $showResolvedPreview)
          .font(.callout.bold())
          .accessibilityIdentifier("routine.builder.previewToggle")

        if showResolvedPreview {
          VStack(alignment: .leading, spacing: 10) {
            Text("Illustrative preview · No agents run yet")
              .font(.caption)
              .foregroundStyle(.secondary)
            ForEach(previews) { item in
              VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                  Text("\(item.badge) · \(item.agentLabel)")
                    .font(.caption.bold())
                    .foregroundStyle(Color.accentColor)
                  if item.isParallel {
                    Text("Parallel").font(.caption2).foregroundStyle(.secondary)
                  }
                  if item.isJoin {
                    Text("Join").font(.caption2).foregroundStyle(.blue)
                  }
                }
                if !item.resolvedInputs.isEmpty {
                  ForEach(item.resolvedInputs) { input in
                    Text("Receives \(input.friendlySource) (`\(input.sourceToken)`)")
                      .font(.caption2)
                      .foregroundStyle(.secondary)
                  }
                }
                Text(verbatim: item.renderedPrompt)
                  .font(.caption)
                  .textSelection(.enabled)
                  .padding(8)
                  .frame(maxWidth: .infinity, alignment: .leading)
                  .background(Color.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 6))
                if let cliInstruction = item.cliInstructionPreview {
                  VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                      Text("Added automatically")
                        .font(.caption2.bold())
                      Text("Read only")
                        .font(.caption2.bold())
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.14), in: Capsule())
                        .foregroundStyle(Color.accentColor)
                      Spacer()
                    }
                    Text(verbatim: cliInstruction)
                      .font(.caption.monospaced())
                      .textSelection(.enabled)
                    if let schemaJSON = item.generatedSchemaJSON {
                      DisclosureGroup("View generated JSON") {
                        Text(verbatim: schemaJSON)
                          .font(.caption2.monospaced())
                          .textSelection(.enabled)
                          .frame(maxWidth: .infinity, alignment: .leading)
                          .padding(.top, 4)
                      }
                      .font(.caption2)
                    }
                  }
                  .padding(8)
                  .frame(maxWidth: .infinity, alignment: .leading)
                  .background(Color.accentColor.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
                }
              }
              .padding(.leading, 8)
              .overlay(alignment: .leading) {
                Rectangle().fill(Color.accentColor.opacity(0.5)).frame(width: 2)
              }
            }
          }
          .accessibilityIdentifier("routine.builder.resolvedPreview")
        }

        Divider()
        Text("When finished").font(.headline)
        if draft.terminalKeys.count > 1 {
          Picker("Final step answer", selection: $draft.outputStepID) {
            Text("Choose a final step").tag("")
            ForEach(draft.terminalKeys, id: \.self) { Text($0).tag($0) }
          }
        }
        if let key = draft.finalAnswerStep {
          Text("Final step answer · " + (draft.steps.first { $0.stepKey == key }?.title ?? key))
        }
        Picker("Destination", selection: Binding(
          get: { draft.postScheduledResults ? draft.channelId : "" },
          set: { destination in
            draft.postScheduledResults = !destination.isEmpty
            if !destination.isEmpty { draft.channelId = destination }
          })) {
          Text("Keep private").tag("")
          ForEach(channels) { channel in
            Text("Post to " + model.navigation.value.label(channel)).tag(channel.id)
          }
        }.accessibilityIdentifier("routine.builder.destination")
        if draft.postScheduledResults, let channel = channels.first(where: { $0.id == draft.channelId }) {
          Text("Scheduled runs and Run & post send the final answer to " + model.navigation.value.label(channel) + ". This is also the Routine’s channel.")
        } else {
          Text("Keep the answer in run history without a chat post.")
        }
        Text("Preview never posts the result. Channel readers can see run history. Changes require a new assignment.")
          .font(.caption)
      }
      .padding(8)
    }
    .accessibilityIdentifier("routine.builder.preview")
  }

  private func previewNode(title: String, subtitle: String, accent: Bool) -> some View {
    VStack(spacing: 2) {
      Text(verbatim: title).font(.callout.bold()).multilineTextAlignment(.center)
      if !subtitle.isEmpty {
        Text(verbatim: subtitle).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
      }
    }
    .padding(.horizontal, 10)
    .padding(.vertical, 8)
    .frame(maxWidth: .infinity)
    .background(
      (accent ? Color.accentColor.opacity(0.12) : Color.secondary.opacity(0.09)),
      in: RoundedRectangle(cornerRadius: 9)
    )
  }

  private var connectorLine: some View {
    Rectangle()
      .fill(Color.accentColor.opacity(0.35))
      .frame(width: 2, height: 14)
      .frame(maxWidth: .infinity)
  }

  private func cancelAssignment(preview: Bool) {
    guard !saving, let target = model.personalInboxTarget(workspaceId: scope.workspaceId),
      target.boundary == scope, target.isCurrent, let runtime = target.typed
    else { saveError = "Workspace unavailable. Reopen the editor."; return }
    let pending = draft
    saving = true
    Task {
      defer { saving = false }
      do {
        if preview {
          let head = try await runtime.assignmentForMove(pending)
          guard target.isCurrent, model.selectedWorkspaceBoundary == scope else { return }
          assignmentHead = head
          confirmCancellation = true
          return
        }
        guard let assignmentHead else { throw FreshCoreError("assignment_changed") }
        try await runtime.cancelForMove(pending, expected: assignmentHead)
        cancellationRequired = false
        saveError = "Assignment cancelled. Save the new version to move this Routine."
      } catch {
        saveError = "Cannot confirm cancellation. Check active runs, the assigned version and channel management access."
      }
    }
  }

  private func save(propose: Bool) {
    guard let target = model.personalInboxTarget(workspaceId: scope.workspaceId),
      target.boundary == scope, target.isCurrent, let runtime = target.typed
    else {
      saveError = "Workspace unavailable. Sign in to a standard Routines v6 workspace."
      return
    }
    guard channels.contains(where: { $0.id == draft.channelId }) else {
      saveError = "Choose an accessible scope and channel."
      return
    }
    if draft.terminalKeys.count == 1 { draft.outputStepID = draft.terminalKeys[0] }
    if !draft.terminalKeys.contains(draft.outputStepID) {
      draft.outputStepID = ""
      if draft.postScheduledResults {
        saveError = "Choose the final step to post."
        return
      }
    }
    draft.manualTriggerConfig["scope_id"] = .string(selectedScope)
    draft.manualTriggerConfig["channel_id"] = .string(draft.channelId)
    draft.manualTriggerConfig["post_to_chat"] = .bool(draft.postScheduledResults)
    saving = true
    saveError = ""
    let toSave = draft
    Task {
      defer { saving = false }
      do {
        let choices = await availableAgents(on: toSave.assignedDeviceId)
        guard target.isCurrent, model.selectedWorkspaceBoundary == scope else { return }
        guard draft == toSave else { saveError = "Draft changed. Save again."; return }
        inventory = choices
        guard validationErrors.isEmpty else {
          saveError = "Check the selected device and its enabled agents before saving."
          return
        }
        if propose, !toSave.assignedDeviceId.isEmpty {
          do {
            _ = try await runtime.verifyRoutineDevice(id: toSave.assignedDeviceId, channel: toSave.channelId)
          } catch {
            saveError = "Routine not saved. " + MacRoutineExecution.message(error)
            return
          }
          guard target.isCurrent, model.selectedWorkspaceBoundary == scope else { return }
          guard draft == toSave else { saveError = "Draft changed. Save again."; return }
        }
        let receipt = try await runtime.saveRoutine(
          toSave, propose: propose,
          validate: MacRoutineExecution.validator)
        guard target.isCurrent, model.selectedWorkspaceBoundary == scope else { return }
        var outcome = ""
        if propose, !toSave.assignedDeviceId.isEmpty {
          let needsLocalPrep = !( !isEditing && toSave.scheduleEnabled )
            && (toSave.assignedDeviceId == localDevice || (isEditing && initial?.assignedDeviceId == toSave.assignedDeviceId))
          if !isEditing && toSave.scheduleEnabled {
            outcome = "Paused. Choose Enable on the selected Mac to start scheduled runs."
          }
          do {
            let library = try await runtime.routineLibrary(validate: MacRoutineExecution.validator)
            guard let proposal = library.proposals[receipt.versionId], proposal.digest == receipt.digest,
              proposal.payload["routine_id"]?.text == receipt.routineId,
              proposal.payload["assigned_device_id"]?.text == toSave.assignedDeviceId,
              proposal.channel == toSave.channelId else { throw FreshCoreError("edition_changed") }
            if model.fixture == nil {
              do {
                try await runtime.publishRoutineEditionDeclaration(proposal)
              } catch let err as FreshCoreError where err.code == "routine_profile_unavailable" {
                // Workspace has not enabled profile v10 yet; continue with legacy assignment path.
              }
            }
            if needsLocalPrep {
              _ = try await runtime.routineExecution(proposal, assigning: false,
                prepareLocal: MacRoutineExecution.localCheck(target, model, allowRequest: isEditing), validate: MacRoutineExecution.validator)
              outcome = toSave.assignedDeviceId == localDevice
                ? "Assigned to this Mac. Use Run when ready." : "Device assignment preserved. Use Run to request execution."
            } else if outcome.isEmpty {
              outcome = "Signed edition published for the selected Mac."
            }
          } catch {
            outcome = "Setup incomplete. " + MacRoutineExecution.message(error)
          }
        }
        guard target.isCurrent, model.selectedWorkspaceBoundary == scope else { return }
        onSaved(receipt, outcome)
        dismiss()
      } catch let err as FreshCoreError {
        switch err.code {
        case "cancel_assignment_before_move":
          cancellationRequired = true
          saveError = "The original assignment is still active. Cancel it separately, then save again."
        case "stale_routine_version":
          saveError = "This Routine was updated elsewhere. Refresh and reopen before saving."
        case "device_revoked":
          saveError = "Selected Routine Device is revoked. Pick an active enrolled device."
        case "routine_agent_unavailable":
          saveError = "One or more selected agents are not active members of this workspace."
        case "routine_validation_failed":
          saveError = "Fix the highlighted validation issues before saving."
        default:
          saveError = "Could not save Routine (\(err.code)). Check channel permissions and connection."
        }
      } catch {
        saveError = "Could not save Routine. Check channel permissions and connection."
      }
    }
  }
}

private struct FlowLayout: Layout {
  var spacing: CGFloat = 6

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let maxWidth = proposal.width ?? .infinity
    var x: CGFloat = 0
    var y: CGFloat = 0
    var rowHeight: CGFloat = 0
    for view in subviews {
      let size = view.sizeThatFits(.unspecified)
      if x > 0 && x + size.width > maxWidth {
        x = 0
        y += rowHeight + spacing
        rowHeight = 0
      }
      rowHeight = max(rowHeight, size.height)
      x += size.width + spacing
    }
    return CGSize(width: min(maxWidth, x), height: y + rowHeight)
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    var x = bounds.minX
    var y = bounds.minY
    var rowHeight: CGFloat = 0
    for view in subviews {
      let size = view.sizeThatFits(.unspecified)
      if x > bounds.minX && x + size.width > bounds.maxX {
        x = bounds.minX
        y += rowHeight + spacing
        rowHeight = 0
      }
      view.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
      rowHeight = max(rowHeight, size.height)
      x += size.width + spacing
    }
  }
}

private struct StepExpectedDataEditor: View {
  let routineName: String
  @Binding var step: RoutineStepDraft
  let upstreamDataSteps: [String]

  @State private var advancedText = ""
  @State private var advancedError = ""
  @State private var preservedAdvancedSchema: CoreJSON?
  @State private var preservedAdvancedText: String?
  @State private var hasCustomAdvancedDraft = false
  @State private var lastValidPreviewSchema: CoreJSON?
  @State private var showPromptPreview = false
  @State private var showGeneratedJSON = false
  @State private var initialized = false

  private var isAppleOnDevice: Bool {
    step.extraConfig["provider"]?.text == "apple_on_device"
  }

  private var isEnabled: Bool {
    step.expectedData != nil
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 8) {
        Text("Expected Data")
          .font(.callout.bold())
        Text("Optional")
          .font(.caption2.bold())
          .padding(.horizontal, 6)
          .padding(.vertical, 2)
          .background(Color.accentColor.opacity(0.12), in: Capsule())
          .foregroundStyle(Color.accentColor)
        Spacer()
        if isAppleOnDevice {
          if isEnabled {
            Button("Remove", role: .destructive) {
              step.expectedData = nil
            }
            .controlSize(.small)
          }
        } else {
          Toggle("Expected Data", isOn: Binding(
            get: { step.expectedData != nil },
            set: { enabled in
              if enabled {
                if step.expectedData == nil {
                  step.expectedData = AmbulandoCore.RoutineExpectedData(
                    mode: .fields,
                    fields: [RoutineExpectedField(key: "", label: "", type: .text, required: true)],
                    validate: false,
                    repairAttempts: 0
                  )
                }
              } else {
                step.expectedData = nil
                advancedError = ""
              }
            }
          ))
          .toggleStyle(.switch)
          .labelsHidden()
          .controlSize(.small)
          .accessibilityIdentifier("routine.builder.step.expectedToggle." + step.stepKey)
        }
      }

      if isAppleOnDevice {
        Text("Expected data uses the Ambulando CLI and is incompatible with Apple on-device steps.")
          .font(.caption)
          .foregroundStyle(.secondary)
      } else if let expected = step.expectedData {
        Picker("Mode", selection: Binding(
          get: { expected.mode },
          set: { switchMode(to: $0) }
        )) {
          Text("Fields").tag(RoutineExpectedDataMode.fields)
          Text("Advanced").tag(RoutineExpectedDataMode.advanced)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .frame(maxWidth: 240)
        .accessibilityIdentifier("routine.builder.step.expectedMode." + step.stepKey)

        if expected.mode == .fields {
          fieldsEditor(expected)
        } else {
          advancedEditor(expected)
        }

        Divider()
        validationControls(expected)

        if let convention = previewConvention(for: expected) {
          Divider()
          DisclosureGroup("Agent prompt preview (Ambulando CLI)", isExpanded: $showPromptPreview) {
            VStack(alignment: .leading, spacing: 8) {
              VStack(alignment: .leading, spacing: 2) {
                Text("YOUR PROMPT")
                  .font(.caption2.bold())
                  .foregroundStyle(.secondary)
                Text(verbatim: step.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "(No instructions yet)" : step.prompt)
                  .font(.caption)
              }
              Divider()
              HStack(spacing: 6) {
                Text("Added automatically")
                  .font(.caption.bold())
                Text("Read only")
                  .font(.caption2.bold())
                  .padding(.horizontal, 6)
                  .padding(.vertical, 2)
                  .background(Color.accentColor.opacity(0.14), in: Capsule())
                  .foregroundStyle(Color.accentColor)
              }
              Text(verbatim: convention)
                .font(.caption.monospaced())
                .textSelection(.enabled)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 6))

              if let previewSchema = expected.effectiveSchema ?? lastValidPreviewSchema {
                DisclosureGroup("View generated JSON", isExpanded: $showGeneratedJSON) {
                  Text(verbatim: previewSchema.prettyPrinted())
                    .font(.caption2.monospaced())
                    .textSelection(.enabled)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 6))
                }
                .font(.caption)
              }
            }
            .padding(.top, 6)
          }
          .font(.caption.bold())
          .accessibilityIdentifier("routine.builder.step.promptPreview." + step.stepKey)
        }
      } else {
        Text("Optionally define structured variables for this agent to save with the Ambulando CLI.")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
    }
    .padding(10)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(Color.secondary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
    .onAppear { syncInitialState() }
  }

  @ViewBuilder
  private func fieldsEditor(_ expected: AmbulandoCore.RoutineExpectedData) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      if hasCustomAdvancedDraft && preservedAdvancedSchema != nil {
        HStack(spacing: 6) {
          Image(systemName: "info.circle").foregroundStyle(Color.accentColor)
          Text("Nested Advanced schema is preserved if you switch back to Advanced mode. Saving in Fields mode uses the typed fields below.")
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
      }

      HStack(spacing: 8) {
        Text("Variable name").font(.caption2.bold()).foregroundStyle(.secondary)
          .frame(maxWidth: .infinity, alignment: .leading)
        Text("Type").font(.caption2.bold()).foregroundStyle(.secondary)
          .frame(width: 120, alignment: .leading)
        Text("Req").font(.caption2.bold()).foregroundStyle(.secondary)
          .frame(width: 34, alignment: .center)
        Color.clear.frame(width: 24, height: 1)
      }

      ForEach(Array(expected.fields.enumerated()), id: \.element.id) { idx, field in
        VStack(alignment: .leading, spacing: 2) {
          HStack(spacing: 8) {
            TextField("Name (e.g. Ideas)", text: Binding(
              get: { field.label.isEmpty ? field.key : field.label },
              set: { newValue in
                guard var updated = step.expectedData, updated.fields.indices.contains(idx) else { return }
                let oldDerived = RoutineExpectedField.deriveKey(from: updated.fields[idx].label)
                let wasAutoDerived = updated.fields[idx].key.isEmpty || updated.fields[idx].key == oldDerived
                updated.fields[idx].label = newValue
                if wasAutoDerived {
                  updated.fields[idx].key = RoutineExpectedField.deriveKey(from: newValue)
                }
                step.expectedData = updated
                if let derived = updated.effectiveSchema { lastValidPreviewSchema = derived }
              }
            ))
            .textFieldStyle(.roundedBorder)
            .accessibilityIdentifier("routine.builder.step.fieldName.\(step.stepKey).\(idx)")

            Picker("Type", selection: Binding(
              get: { field.type },
              set: { newType in
                guard var updated = step.expectedData, updated.fields.indices.contains(idx) else { return }
                updated.fields[idx].type = newType
                step.expectedData = updated
                if let derived = updated.effectiveSchema { lastValidPreviewSchema = derived }
              }
            )) {
              ForEach(RoutineExpectedFieldType.allCases, id: \.self) { t in
                Text(t.displayName).tag(t)
              }
            }
            .labelsHidden()
            .frame(width: 120)
            .accessibilityIdentifier("routine.builder.step.fieldType.\(step.stepKey).\(idx)")

            Toggle("Required", isOn: Binding(
              get: { field.required },
              set: { req in
                guard var updated = step.expectedData, updated.fields.indices.contains(idx) else { return }
                updated.fields[idx].required = req
                step.expectedData = updated
                if let derived = updated.effectiveSchema { lastValidPreviewSchema = derived }
              }
            ))
            .toggleStyle(.checkbox)
            .labelsHidden()
            .frame(width: 34)
            .help("Require this variable during validation")

            Button(role: .destructive) {
              guard var updated = step.expectedData, updated.fields.indices.contains(idx) else { return }
              updated.fields.remove(at: idx)
              step.expectedData = updated
              if let derived = updated.effectiveSchema { lastValidPreviewSchema = derived }
            } label: {
              Image(systemName: "minus.circle")
            }
            .buttonStyle(.borderless)
            .frame(width: 24)
            .help("Remove variable")
          }

          HStack(spacing: 6) {
            if !field.key.isEmpty {
              Text("Key: \(field.key)")
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
            }
            if field.type == .percentage {
              Text("0–100")
                .font(.caption2)
                .foregroundStyle(.secondary)
            } else if field.type == .list {
              Text("List of text values")
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
          }
        }
      }

      Button {
        guard var updated = step.expectedData else { return }
        updated.fields.append(RoutineExpectedField(key: "", label: "", type: .text, required: true))
        step.expectedData = updated
      } label: {
        Label("Add variable", systemImage: "plus")
      }
      .controlSize(.small)
      .accessibilityIdentifier("routine.builder.step.addVariable." + step.stepKey)
    }
  }

  @ViewBuilder
  private func advancedEditor(_ expected: AmbulandoCore.RoutineExpectedData) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack {
        Text("Define nested JSON Schema for the agent (e.g. lists of objects). Switching views preserves your nested schema.")
          .font(.caption)
          .foregroundStyle(.secondary)
        Spacer()
        if !expected.fields.isEmpty {
          Button("Sync from fields") {
            let seeded = AmbulandoCore.RoutineExpectedData.derivedSchema(from: expected.fields)
            let formatted = seeded.prettyPrinted()
            advancedText = formatted
            preservedAdvancedText = formatted
            preservedAdvancedSchema = seeded
            lastValidPreviewSchema = seeded
            hasCustomAdvancedDraft = false
            advancedError = ""
            if var updated = step.expectedData {
              updated.schema = seeded
              step.expectedData = updated
            }
          }
          .controlSize(.mini)
        }
        Button("Format JSON") {
          if let parsed = try? CoreJSON.parse(Data(advancedText.utf8)) {
            let formatted = parsed.prettyPrinted()
            advancedText = formatted
            preservedAdvancedText = formatted
            preservedAdvancedSchema = parsed
            lastValidPreviewSchema = parsed
          }
        }
        .controlSize(.mini)
        .disabled((try? CoreJSON.parse(Data(advancedText.utf8))) == nil)
      }

      TextEditor(text: Binding(
        get: { advancedText },
        set: { updateAdvancedText($0) }
      ))
      .font(.caption.monospaced())
      .frame(minHeight: 130, maxHeight: 240)
      .padding(4)
      .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
      .overlay(
        RoundedRectangle(cornerRadius: 6)
          .stroke(advancedError.isEmpty ? Color.secondary.opacity(0.25) : Color.red.opacity(0.6), lineWidth: 1)
      )
      .accessibilityIdentifier("routine.builder.step.advancedJson." + step.stepKey)

      if !advancedError.isEmpty {
        Text(verbatim: advancedError)
          .font(.caption)
          .foregroundStyle(.red)
      }
    }
  }

  @ViewBuilder
  private func validationControls(_ expected: AmbulandoCore.RoutineExpectedData) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack {
        VStack(alignment: .leading, spacing: 2) {
          Text("Validate saved data").font(.callout.bold())
          Text(
            expected.validate
              ? "Check the saved values against the schema before the next step starts."
              : "The next step starts without checking the saved values or asking the agent to retry."
          )
          .font(.caption)
          .foregroundStyle(.secondary)
        }
        Spacer()
        Toggle("Validate saved data", isOn: Binding(
          get: { expected.validate },
          set: { enabled in
            guard var updated = step.expectedData else { return }
            updated.validate = enabled
            updated.repairAttempts = enabled ? max(1, updated.repairAttempts == 0 ? 1 : updated.repairAttempts) : 0
            step.expectedData = updated
          }
        ))
        .toggleStyle(.switch)
        .labelsHidden()
        .controlSize(.small)
        .accessibilityIdentifier("routine.builder.step.validateToggle." + step.stepKey)
      }

      if expected.validate {
        HStack(spacing: 10) {
          Text("Corrective retry").font(.caption).foregroundStyle(.secondary)
          Picker("Corrective retry", selection: Binding(
            get: { expected.repairAttempts },
            set: { attempts in
              guard var updated = step.expectedData else { return }
              updated.repairAttempts = attempts
              step.expectedData = updated
            }
          )) {
            Text("1 retry (default)").tag(1)
            Text("No retry (0)").tag(0)
          }
          .labelsHidden()
          .frame(width: 150)
          .accessibilityIdentifier("routine.builder.step.repairAttempts." + step.stepKey)
          Spacer()
        }
        Text(
          expected.repairAttempts > 0
            ? "If validation fails, the agent gets one corrective retry to fix only the saved data. Output and data are preserved if retry fails."
            : "If validation fails, the step stops and preserves its output and saved data for review."
        )
        .font(.caption2)
        .foregroundStyle(.secondary)
      }
    }
  }

  private func syncInitialState() {
    guard !initialized else { return }
    initialized = true
    guard let expected = step.expectedData else { return }
    if expected.mode == .advanced, let schema = expected.schema {
      let pretty = schema.prettyPrinted()
      advancedText = pretty
      preservedAdvancedText = pretty
      preservedAdvancedSchema = schema
      hasCustomAdvancedDraft = true
      lastValidPreviewSchema = schema
    } else if let schema = expected.effectiveSchema {
      lastValidPreviewSchema = schema
    }
  }

  private func switchMode(to newMode: RoutineExpectedDataMode) {
    guard var updated = step.expectedData, updated.mode != newMode else { return }
    switch newMode {
    case .advanced:
      updated.mode = .advanced
      if hasCustomAdvancedDraft, let draft = preservedAdvancedText {
        advancedText = draft
        updated.schema = try? CoreJSON.parse(Data(draft.utf8))
        validateCurrentAdvancedText()
      } else {
        let seeded = AmbulandoCore.RoutineExpectedData.derivedSchema(from: updated.fields)
        updated.schema = seeded
        let pretty = seeded.prettyPrinted()
        advancedText = pretty
        preservedAdvancedText = pretty
        preservedAdvancedSchema = seeded
        lastValidPreviewSchema = seeded
        advancedError = ""
      }
    case .fields:
      if updated.mode == .advanced {
        if let schema = updated.schema {
          preservedAdvancedSchema = schema
        }
        if !advancedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
          preservedAdvancedText = advancedText
        }
      }
      updated.mode = .fields
      if updated.fields.isEmpty {
        let inferred = AmbulandoCore.RoutineExpectedData.inferredFields(from: updated.schema ?? preservedAdvancedSchema)
        updated.fields = inferred.isEmpty
          ? [RoutineExpectedField(key: "", label: "", type: .text, required: true)]
          : inferred
      }
      advancedError = ""
    }
    step.expectedData = updated
  }

  private func updateAdvancedText(_ text: String) {
    advancedText = text
    preservedAdvancedText = text
    hasCustomAdvancedDraft = true
    guard var updated = step.expectedData else { return }
    do {
      let parsed = try CoreJSON.parse(Data(text.utf8))
      let subsetErrors = AmbulandoCore.RoutineExpectedData.validateSchemaSubset(parsed)
      updated.schema = parsed
      preservedAdvancedSchema = parsed
      if subsetErrors.isEmpty {
        lastValidPreviewSchema = parsed
        advancedError = ""
      } else {
        advancedError = subsetErrors.first ?? "Unsupported JSON Schema keyword."
      }
    } catch {
      updated.schema = nil
      advancedError = "Enter a valid JSON object. Preview keeps the last valid structure."
    }
    step.expectedData = updated
  }

  private func validateCurrentAdvancedText() {
    guard let parsed = try? CoreJSON.parse(Data(advancedText.utf8)) else {
      advancedError = "Enter a valid JSON object. Preview keeps the last valid structure."
      return
    }
    let subsetErrors = AmbulandoCore.RoutineExpectedData.validateSchemaSubset(parsed)
    advancedError = subsetErrors.first ?? ""
  }

  private func previewConvention(for expected: AmbulandoCore.RoutineExpectedData) -> String? {
    var previewCopy = expected
    if previewCopy.mode == .advanced && previewCopy.schema == nil {
      previewCopy.schema = lastValidPreviewSchema
    }
    return AmbulandoCore.RoutineExpectedData.promptConventionText(
      routineName: routineName,
      stepKey: step.stepKey,
      expectedData: previewCopy,
      upstreamDataSteps: upstreamDataSteps
    )
  }
}
