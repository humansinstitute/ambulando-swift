import AmbulandoCore
import SwiftUI
import UniformTypeIdentifiers

struct AddWorkspaceView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var flow: AddWorkspaceFlow?
    @State private var chooseQrImage = false
    @State private var qrError: String?
    var onOpened: (() -> Void)?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                BrandHeader(subtitle: model.identity.npub.map { "Signed in as \(shortNpub($0))" }).padding(.top, 32)
                if let flow {
                    AddWorkspaceCard(flow: flow, chooseQrImage: $chooseQrImage, qrError: qrError)
                    #if os(iOS)
                    if flow.onFips {
                        VStack(alignment: .leading, spacing: 12) {
                            FipsVPNControls(vpn: model.fipsVPN)
                        }
                        .ambCard()
                    }
                    #endif
                }
            }
            .padding(20)
        }
        .onAppear {
            // SwiftUI can keep this view's state between sheet presentations; reload the resume draft either way.
            if let flow { flow.start(); return }
            let next = AddWorkspaceFlow(model: model)
            next.onOpened = { [onOpened] in onOpened?(); dismiss() }
            flow = next
            next.start()
        }
        .onDisappear { flow?.leave() }
        .fileImporter(isPresented: $chooseQrImage, allowedContentTypes: [.image]) { result in
            do { qrError = nil; flow?.submit(try QRImageReader.read(try result.get())) }
            catch { qrError = error.localizedDescription }
        }
    }
}

private struct AddWorkspaceCard: View {
    @State private var privateCode = ""
    @Environment(AppModel.self) private var model
    @Bindable var flow: AddWorkspaceFlow
    @Binding var chooseQrImage: Bool
    var qrError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add a workspace").font(Amb.editorial).foregroundStyle(Amb.itemHeading)
            switch flow.phase {
            case .entry: entry
            case .confirm: confirm
            case .connecting: connecting
            case .choose: choose
            case .review: review
            case .ownerMustSetUp: ownerMustSetUp
            case .opening(let name): opening(name)
            case .problem: problemCard
            }
            if flow.phase != .problem, flow.phase != .entry, let failure = model.addWorkspaceFipsFailure { fipsCard(failure, headline: true) }
        }
        .ambCard()
    }

    // MARK: Entry

    @ViewBuilder private var entry: some View {
        Text("Paste a connection code from your NStack, or enter its address.").font(.amb(.footnote)).foregroundStyle(Amb.mutedForeground)
        TextField("Paste a connection code", text: $flow.input)
            .urlEntry().autocorrectionDisabled()
            .padding(10).background(Amb.muted, in: RoundedRectangle(cornerRadius: Amb.radiusControl))
            .onSubmit { flow.submit(flow.input) }
            .accessibilityIdentifier("addworkspace.input")
        if let message = flow.entryError ?? qrError { Notice(tone: .error, text: message) }
        if !flow.input.isEmpty, !flow.input.hasPrefix("nstack:") {
            Button("Continue") { flow.continueTapped() }.buttonStyle(PrimaryButtonStyle()).accessibilityIdentifier("addworkspace.continue")
        }
        HStack {
            #if os(macOS)
            Button("Paste from clipboard") { flow.pasteFromClipboard() }.accessibilityIdentifier("addworkspace.paste")
            #endif
            Button("Choose QR image…") { chooseQrImage = true }.accessibilityIdentifier("addworkspace.qr")
        }
        if let draft = flow.resumeDraft {
            VStack(alignment: .leading, spacing: 6) {
                Text("Continue setting up \(draft.workspaceName)").font(.amb(.headline))
                HStack {
                    Button("Continue") { flow.resume() }.buttonStyle(PrimaryButtonStyle()).accessibilityIdentifier("addworkspace.resume")
                    Button("Not now") { flow.dismissResume() }
                }
            }
        }
        if let failure = model.addWorkspaceFipsFailure { fipsCard(failure, headline: true) }
        if model.towerDiscoveryBusy { ProgressView("Looking for your NStacks…") }
        if let error = model.towerDiscoveryError { Notice(tone: .error, text: error) }
        if !model.discoveredTowers.isEmpty {
            Text("Found for your account").font(.amb(.headline))
            ForEach(model.discoveredTowers, id: \.self) { tower in
                Button(AddWorkspaceCopy.serverName(origin: tower)) { flow.chooseFound(tower) }
                    .buttonStyle(PrimaryButtonStyle()).accessibilityIdentifier("addworkspace.found")
            }
        }
        DisclosureGroup("Other ways to connect") {
            VStack(alignment: .leading, spacing: 8) {
                OnboardingEntry(origin: (try? TowerOrigin(flow.input).description) ?? "")
                Button("Look for NStacks again") { Task { await model.discoverTowers() } }
                    .disabled(model.towerDiscoveryBusy)
            }.padding(.top, 6)
        }.accessibilityIdentifier("addworkspace.other")
    }

    // MARK: Confirm

    @ViewBuilder private var confirm: some View {
        if let code = flow.workspaceCode {
            Text(code.name ?? "NStack workspace").font(.amb(.headline))
            Text("on \(flow.serverName)").font(.amb(.subheadline)).foregroundStyle(Amb.mutedForeground)
        } else {
            Text(flow.serverName).font(.amb(.headline)).textSelection(.enabled)
        }
        Text(flow.onFips ? "Connecting over FIPS" : "Connecting over HTTPS").font(.amb(.subheadline))
        if let identity = serviceNpub { Text("Server identity \(AddWorkspaceCopy.shortId(identity))").font(.amb(.caption)).foregroundStyle(Amb.mutedForeground) }
        if flow.workspaceCode != nil {
            Text("Confirm only if you trust where this code came from. Your account must already have access.").font(.amb(.caption)).foregroundStyle(Amb.mutedForeground)
        }
        Button("Continue") { flow.continueTapped() }.buttonStyle(PrimaryButtonStyle()).accessibilityIdentifier("addworkspace.continue")
        DisclosureGroup("Connection options") {
            VStack(alignment: .leading, spacing: 8) {
                if flow.routes.count > 1 {
                    Picker("Route", selection: Binding(get: { flow.onFips ? "fips" : "https" }, set: { flow.changeRoute($0) })) {
                        ForEach(flow.routes, id: \.self) { Text(AddWorkspaceRoutes.label($0)).tag($0) }
                    }.pickerStyle(.segmented)
                    Text("Ambulando uses only the route you choose here and never switches on its own.").font(.amb(.caption)).foregroundStyle(Amb.mutedForeground)
                }
                if let origin = flow.origin { Text(origin.description).font(.amb(.caption)).textSelection(.enabled) }
                if let identity = serviceNpub { Text("Server identity: \(identity)").font(.amb(.caption)).textSelection(.enabled) }
            }.padding(.top, 6)
        }
        Button("Cancel") { flow.input = "" }.accessibilityIdentifier("addworkspace.cancel")
    }

    private var serviceNpub: String? {
        switch flow.source {
        case .instance(let code, _): code.service_npub
        case .workspace(let code, _): code.service_npub
        default: nil
        }
    }

    // MARK: Connecting

    @ViewBuilder private var connecting: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(flow.steps) { step in
                HStack(spacing: 8) {
                    switch step.state {
                    case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(Amb.success)
                    case .running: ProgressView().controlSize(.small)
                    case .pending: Image(systemName: "circle").foregroundStyle(Amb.mutedForeground)
                    }
                    Text(step.title).font(.amb(.body))
                }
            }
        }.accessibilityElement(children: .contain).accessibilityIdentifier("addworkspace.progress")
        Button("Cancel") { flow.cancel() }.accessibilityIdentifier("addworkspace.cancel")
    }

    // MARK: Choose

    @ViewBuilder private var choose: some View {
        Text("Choose a workspace on \(flow.serverName)").font(.amb(.headline))
        if let flowWorkspaces = Optional(flow.workspaces), !flowWorkspaces.isEmpty {
            ForEach(flowWorkspaces, id: \.id) { workspace in
                Button { Task { await flow.choose(workspace) } } label: {
                    HStack {
                        Text(workspace.name).font(.amb(.body).weight(.medium))
                        Spacer(minLength: 8)
                        if let chip = flow.chips[workspace.id] { Chip(chip: chip) }
                    }.frame(maxWidth: .infinity, minHeight: 36).contentShape(Rectangle())
                }
                .buttonStyle(.plain).padding(.horizontal, 10)
                .background(Amb.muted, in: RoundedRectangle(cornerRadius: Amb.radiusControl))
                .accessibilityIdentifier("addworkspace.row.\(workspace.name)")
            }
        } else if flow.flow == nil {
            ForEach(flow.legacyEntries) { entry in
                Button(entry.workspace.label) { flow.openLegacy(entry) }
                    .buttonStyle(PrimaryButtonStyle()).accessibilityIdentifier("addworkspace.row.\(entry.workspace.label)")
            }
        }
        if flow.workspaces.isEmpty, flow.flow != nil || flow.legacyEntries.isEmpty {
            Text("You're connected to \(flow.serverName), but your account\(flow.accountShort.map { " (\($0))" } ?? "") isn't in any workspace yet. Ask the NStack admin to add you.")
                .font(.amb(.callout))
            HStack {
                Button("Copy my account ID") { flow.copyAccount() }.accessibilityIdentifier("addworkspace.copyAccount")
                Button("Check again") { flow.checkAgain() }.accessibilityIdentifier("addworkspace.checkAgain")
            }
        }
        if flow.flow != nil {
            if flow.showCreate {
                TextField("New workspace name", text: $flow.newName)
                    .padding(10).background(Amb.muted, in: RoundedRectangle(cornerRadius: Amb.radiusControl))
                    .accessibilityIdentifier("addworkspace.newName")
                HStack {
                    Button("Create workspace") { flow.create() }
                        .disabled(flow.newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || flow.creating)
                        .accessibilityIdentifier("addworkspace.create")
                    Button("Cancel") { flow.showCreate = false }
                }
            } else {
                Button("Create a new workspace") { flow.showCreate = true }.accessibilityIdentifier("addworkspace.showCreate")
            }
        }
        if flow.canCreateEncrypted {
            VStack(alignment: .leading, spacing: 4) {
                if let id = flow.createdEncryptedId {
                    if let entry = flow.legacyEntries.first(where: { $0.workspace.id == id }) {
                        Button("Open encrypted workspace") { flow.openLegacy(entry) }
                    }
                } else {
                    SecureField("Private invitation code", text: $privateCode)
                    Button("Join encrypted workspace") {
                        flow.createEncrypted(code: privateCode)
                        privateCode = ""
                    }.disabled(flow.creating || privateCode.isEmpty)
                    Button("Create encrypted workspace") { flow.createEncrypted() }
                        .disabled(flow.creating).accessibilityIdentifier("addworkspace.createEncrypted")
                }
                if let notice = flow.encryptedNotice { Text(notice).font(.amb(.callout)) }
                Text("Encryption is optional when creating a workspace. Keep private invitations secret. Anyone with the code can redeem it.")
                    .font(.amb(.caption)).foregroundStyle(.secondary)
            }
        }
        Button("Back") { flow.cancel() }.accessibilityIdentifier("addworkspace.back")
    }

    // MARK: Set up

    @ViewBuilder private var review: some View {
        if let state = flow.review, let selected = flow.selected {
            let update = flow.status?.installed == true
            Text(update ? "Update Ambulando in \(selected.name)" : "Set up Ambulando in \(selected.name)").font(.amb(.headline))
            Text(AddWorkspaceCopy.changes(state.review)).font(.amb(.callout))
            Text(AddWorkspaceCopy.permissions(state.review)).font(.amb(.callout))
            if state.phase == .submitted {
                Notice(tone: .warning, text: "Setup was started but not confirmed. Try again checks first, then repeats the same request.")
            }
            Button(state.phase == .submitted ? "Try again" : update ? "Update and open" : "Set up and open") { flow.setUpAndOpen() }
                .buttonStyle(PrimaryButtonStyle()).accessibilityIdentifier("addworkspace.setUpAndOpen")
            DisclosureGroup("Technical details") {
                VStack(alignment: .leading, spacing: 6) {
                    Text("App: \(state.review.boundary.appNpub)\nWorkspace: \(state.review.boundary.workspaceId)\nYour account: \(state.review.boundary.signerNpub)\nServer identity: \(state.review.serviceNpub)\nData model version: \(state.review.version)\nDigest: \(state.review.sha256)\nApproval digest: \(state.review.approvalSha256)")
                        .font(.amb(.caption)).textSelection(.enabled)
                    Text(String(decoding: (try? state.review.changes.canonicalData()) ?? Data(), as: UTF8.self)).font(.amb(.caption)).textSelection(.enabled)
                }.padding(.top, 6)
            }
            Button("Not now") { flow.notNow() }.accessibilityIdentifier("addworkspace.notNow")
        }
    }

    @ViewBuilder private var ownerMustSetUp: some View {
        if let selected = flow.selected {
            let update = flow.status?.installed == true
            Text(update ? "\(selected.name) needs an Ambulando update" : "Ambulando isn't set up in \(selected.name) yet").font(.amb(.headline))
            Text("Only its owner can do that. Send them a request, or choose another workspace.").font(.amb(.callout))
            HStack {
                Button("Copy request for owner") { flow.copyOwnerRequest() }.accessibilityIdentifier("addworkspace.copyRequest")
                Button("Choose another workspace") { flow.backToList() }.accessibilityIdentifier("addworkspace.another")
            }
        }
    }

    private func opening(_ name: String) -> some View {
        HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Opening \(name)…").font(.amb(.body)) }
            .accessibilityIdentifier("addworkspace.opening")
    }

    // MARK: Problems

    @ViewBuilder private var problemCard: some View {
        if let problem = flow.problem {
            VStack(alignment: .leading, spacing: 8) {
                Text(problem.title).font(.amb(.headline)).foregroundStyle(Amb.destructive)
                Text(problem.detail).font(.amb(.callout))
                if flow.onFips, problem.kind == .unreachable || problem.kind == .other || problem.kind == .interrupted, !problem.detail.contains("didn't switch") {
                    Text("Ambulando didn't switch to another route.").font(.amb(.callout))
                }
                HStack {
                    switch problem.kind {
                    case .notOwner, .needsNewerApp, .notAvailable:
                        if problem.kind == .notOwner { Button("Copy request for owner") { flow.copyOwnerRequest() } }
                        Button("Choose another workspace") { flow.backToList() }
                    case .createRefused:
                        Button("Choose an existing workspace") { flow.backToList() }
                    case .serverIdentityDiffers:
                        Button("Cancel") { flow.cancel() }
                    case .interrupted:
                        Button("Start again") { flow.restart() }
                    case .unsupportedServer:
                        Button("Copy details") { flow.copyDetails() }
                        Button("Try again") { flow.tryAgain() }.accessibilityIdentifier("addworkspace.tryAgain")
                        if flow.canUseHTTPSInstead { Button("Use HTTPS instead") { flow.useHTTPSInstead() }.accessibilityIdentifier("addworkspace.useHTTPS") }
                    case .noAccess:
                        Button("Copy my account ID") { flow.copyAccount() }
                        Button("Try again") { flow.tryAgain() }.accessibilityIdentifier("addworkspace.tryAgain")
                    case .noRoute:
                        Button("Cancel") { flow.cancel() }
                    case .unreachable, .pendingOutcome, .other:
                        Button("Try again") { flow.tryAgain() }.accessibilityIdentifier("addworkspace.tryAgain")
                        if flow.canUseHTTPSInstead { Button("Use HTTPS instead") { flow.useHTTPSInstead() }.accessibilityIdentifier("addworkspace.useHTTPS") }
                    }
                    Button("Cancel") { flow.cancel() }.accessibilityIdentifier("addworkspace.cancel")
                }
                if flow.onFips, let failure = model.addWorkspaceFipsFailure { fipsCard(failure, headline: false) }
                DisclosureGroup("Technical details") { Text(problem.technical).font(.amb(.caption)).textSelection(.enabled).padding(.top, 4) }
            }.accessibilityElement(children: .contain).accessibilityIdentifier("addworkspace.problem")
        }
    }

    /// Kept visible until a later FIPS attempt succeeds, on every step and after cancelling.
    @ViewBuilder private func fipsCard(_ failure: AddWorkspaceFipsFailure, headline: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if headline {
                Text("Couldn't reach \(failure.server) over FIPS.").font(.amb(.subheadline).weight(.semibold))
                Text("Ambulando didn't switch to another route.").font(.amb(.caption))
            }
            #if os(macOS)
            Button("Copy FIPS report") { flow.copyFipsReport() }.accessibilityIdentifier("addworkspace.copyFipsReport")
            #endif
            Text("Installed build \(flow.installedBuild)").font(.amb(.caption)).foregroundStyle(Amb.mutedForeground)
                .accessibilityIdentifier("addworkspace.build")
        }
        .padding(10).frame(maxWidth: .infinity, alignment: .leading)
        .background(Amb.warningBackground, in: RoundedRectangle(cornerRadius: Amb.radiusControl))
        .accessibilityElement(children: .contain).accessibilityIdentifier("addworkspace.fips")
    }
}

private struct Chip: View {
    let chip: AddWorkspaceChip
    var body: some View {
        let ready = chip == .ready
        Text(chip.label).font(.amb(.caption).weight(.medium))
            .padding(.horizontal, 8).padding(.vertical, 2)
            .foregroundStyle(ready ? Amb.success : Amb.warning)
            .background(ready ? Amb.successBackground : Amb.warningBackground, in: Capsule())
    }
}
