import AmbulandoCore
import SwiftUI

// The web app's primary navigation on a phone: a drawer with the workspace, Home, "Unread & Active" channels and every
// scope with its channels (collapsible), opened from the menu button in every mode. Choosing Home, a scope or a channel
// sets the shared context that Chat, Tasks, Docs and Files read and write in (sol `sidebar-navigation.js`,
// `index.html` #sol-primary-navigation and `.mobile-scope-switcher`).

/// The menu button that opens the sidebar (toolbar leading item of every mode).
struct SidebarButton: View {
    @Environment(AppModel.self) private var model
    #if os(iOS)
    @Environment(\.tabletNavigation) private var tablet
    #endif
    var body: some View {
        Button {
            #if os(iOS)
            if let tablet, tablet.available {
                tablet.collapsed.toggle()
            } else {
                withAnimation(.snappy) { model.sidebarOpen = true }
            }
            #else
            withAnimation(.snappy) { model.sidebarOpen = true }
            #endif
        } label: {
            Image(systemName: "line.3.horizontal").font(.amb(.body).weight(.semibold)).foregroundStyle(Amb.foreground)
                .frame(width: 32, height: 32)
        }
        .accessibilityLabel("Open navigation")
        .accessibilityIdentifier("sidebar.open")
        #if os(iOS)
        TransferButton()
        #endif
    }
}

/// Context strip under the navigation bar (sol `.mobile-scope-switcher`): workspace avatar (Home), current scope and
/// channel. Tapping it opens the sidebar.
struct ContextBar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let nav = model.navigation.value
        let context = model.context
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button { model.selectContext(.home) } label: { WorkspaceAvatar(label: model.selectedWorkspace?.label ?? "A", workspace: model.selectedWorkspace, size: 26) }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Show all in \(model.selectedWorkspace?.label ?? "workspace")")
                    .accessibilityIdentifier("context.home")
                Button { withAnimation(.snappy) { model.sidebarOpen = true } } label: {
                    HStack(spacing: 6) {
                        Text(nav.scope(context.scopeId)?.name ?? "All scopes")
                            .font(.amb(.subheadline).weight(.semibold)).foregroundStyle(Amb.foreground).lineLimit(1)
                        Text("|").font(.amb(.subheadline)).foregroundStyle(Amb.border).accessibilityHidden(true)
                        Text(nav.channel(context.channelId).map { "#" + nav.label($0) } ?? (model.workspaceHomeSelected ? "Everything" : "All channels"))
                            .font(.amb(.subheadline)).foregroundStyle(Amb.mutedForeground).lineLimit(1)
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.down").font(.amb(.caption).weight(.semibold)).foregroundStyle(Amb.mutedForeground)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(contextDescription(nav, context))
                .accessibilityHint("Opens scopes and channels")
                .accessibilityIdentifier("context.bar")
                // sol `.view-lock-button`: keep this section when choosing a scope or channel (otherwise Deck opens).
                if model.canLockCurrentView {
                    let locked = model.isCurrentViewLocked
                    Button { model.toggleCurrentViewLock() } label: {
                        Image(systemName: locked ? "lock.fill" : "lock.open").font(.amb(.caption).weight(.semibold))
                            .foregroundStyle(locked ? Amb.primaryText : Amb.mutedForeground)
                            .frame(width: 30, height: 28).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(locked ? "Unlock \(model.mode.title) view" : "Keep \(model.mode.title) when changing scope or channel")
                    .accessibilityAddTraits(locked ? .isSelected : [])
                    .accessibilityIdentifier("context.lock")
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 7)
        }
        .background(Amb.background)
        .overlay(alignment: .bottom) { Rectangle().fill(Amb.border.opacity(0.6)).frame(height: 0.5) }
    }

    private func contextDescription(_ nav: NavigationSnapshot, _ context: WorkContext) -> String {
        guard let scope = nav.scope(context.scopeId) else { return "Current context: all scopes" }
        if let channel = nav.channel(context.channelId) { return "Current scope: \(scope.name), channel: \(nav.label(channel))" }
        return "Current scope: \(scope.name), all channels"
    }
}

/// Captures the authority boundary when an existing overflow opens channel settings.
struct ChannelOptionsPresentation: Identifiable {
    let id: String
    let channelId: String

    @MainActor static func key(_ model: AppModel, channelId: String?) -> String {
        [model.connection?.id ?? "", model.connection?.signerNpub ?? "", model.identity.npub ?? "", model.selectedWorkspace?.id ?? "", channelId ?? ""].joined(separator: ":")
    }
}

struct ChannelOptionsAction: View {
    @Environment(AppModel.self) private var model
    let channelId: String?
    @Binding var selection: ChannelOptionsPresentation?

    var body: some View {
        if let channelId, model.navigation.value.channel(channelId) != nil {
            Divider()
            Button {
                selection = ChannelOptionsPresentation(id: ChannelOptionsPresentation.key(model, channelId: channelId), channelId: channelId)
            } label: {
                Label("Channel options", systemImage: "gearshape")
            }
            .accessibilityIdentifier("channel.options")
        }
    }
}

/// Present from the owning screen, leaving its existing Menu and action state in place.
private struct ChannelOptionsSheet: ViewModifier {
    @Environment(AppModel.self) private var model
    let channelId: String?
    @Binding var selection: ChannelOptionsPresentation?

    func body(content: Content) -> some View {
        let key = ChannelOptionsPresentation.key(model, channelId: channelId)
        content
            .sheet(item: $selection) { presentation in
                if presentation.id == key {
                    ChannelSettingsSheet(channelId: presentation.channelId).id(presentation.id)
                }
            }
            .onChange(of: key) { _, _ in selection = nil }
    }
}

extension View {
    func channelOptionsSheet(channelId: String?, selection: Binding<ChannelOptionsPresentation?>) -> some View {
        modifier(ChannelOptionsSheet(channelId: channelId, selection: selection))
    }
}

struct WorkspaceAvatar: View {
    let label: String
    var workspace: WorkspaceRecord? = nil
    var size: CGFloat = 28
    var body: some View {
        let sources = workspace?.logoSources ?? []
        if let workspace, !sources.isEmpty {
            LauncherLogoView(sources: sources, initials: initials, workspace: workspace, size: size)
                .clipShape(RoundedRectangle(cornerRadius: Amb.radiusControl, style: .continuous))
                .accessibilityHidden(true)
        } else {
            // sol `.sidebar-workspace-avatar-fallback`: solid primary with its foreground.
            Text(initials).font(.system(size: size * 0.42, weight: .semibold)).foregroundStyle(Amb.primaryForeground)
                .frame(width: size, height: size)
                .background(Amb.primaryButton, in: RoundedRectangle(cornerRadius: Amb.radiusControl, style: .continuous))
                .accessibilityHidden(true)
        }
    }
    private var initials: String {
        let words = label.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        return String(words.prefix(2).compactMap(\.first)).uppercased().ifEmpty("A")
    }
}

private extension String {
    func ifEmpty(_ fallback: String) -> String { isEmpty ? fallback : self }
}

/// The drawer. Presented over every mode; dismissed by choosing a context, the backdrop, a swipe left or Escape.
struct SidebarDrawer: View {
    @Environment(AppModel.self) private var model
    @State private var dragOffset: CGFloat = 0
    @AccessibilityFocusState private var focused: Bool

    var body: some View {
        GeometryReader { proxy in
            let width = min(proxy.size.width * 0.86, 340)
            ZStack(alignment: .leading) {
                Color.black.opacity(0.32).ignoresSafeArea()
                    .onTapGesture { close() }
                    .accessibilityLabel("Close navigation")
                    .accessibilityAddTraits(.isButton)
                    .accessibilityIdentifier("sidebar.backdrop")
                SidebarContent()
                    .frame(width: width)
                    .frame(maxHeight: .infinity)
                    .background(Amb.card.ignoresSafeArea())
                    .overlay(alignment: .trailing) { Rectangle().fill(Amb.border).frame(width: 0.5).ignoresSafeArea() }
                    .offset(x: min(0, dragOffset))
                    .gesture(DragGesture(minimumDistance: 12)
                        .onChanged { dragOffset = drawerOffset($0.translation) }
                        .onEnded { value in
                            if drawerOffset(value.translation) < -width / 4 { close() }
                            else { withAnimation(.snappy) { dragOffset = 0 } }
                        })
                    .accessibilityAddTraits(.isModal)
                    .accessibilityFocused($focused)
            }
        }
        .transition(.move(edge: .leading).combined(with: .opacity))
        .onAppear { focused = true }
        .onKeyPress(.escape) { close(); return .handled }
    }

    private func drawerOffset(_ translation: CGSize) -> CGFloat {
        #if os(iOS)
        // A diagonal scroll through a compact iPad sidebar can drift past the dismissal threshold.
        if UIDevice.current.userInterfaceIdiom == .pad, abs(translation.width) <= abs(translation.height) {
            return 0
        }
        #endif
        return translation.width
    }

    private func close() {
        withAnimation(.snappy) { model.sidebarOpen = false }
        dragOffset = 0
    }
}

/// Fixed navigation shortcuts share icon and text columns on Mac.
private struct SidebarShortcut<Icon: View>: View {
    let title: String
    let selected: Bool
    let identifier: String
    var unread = false
    @ViewBuilder let icon: Icon
    let action: () -> Void

    #if os(macOS)
    @State private var hovered = false
    @FocusState private var focused: Bool
    #endif

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                #if os(macOS)
                icon.frame(width: 24, alignment: .center).foregroundStyle(Amb.foreground)
                    .accessibilityHidden(true)
                #else
                icon
                #endif
                Text(title).font(.amb(.subheadline).weight(selected || unread ? .bold : .semibold))
                    .foregroundStyle(selected ? Amb.selectedForeground : Amb.foreground)
                Spacer()
                if unread { Circle().fill(Amb.primary).frame(width: 7, height: 7).accessibilityHidden(true) }
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .frame(minHeight: 36)
            .background(selected ? Amb.selectedFill : Color.clear, in: RoundedRectangle(cornerRadius: Amb.radiusControl))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        #if os(macOS)
        .background(ThreadNavigationTarget(id: identifier, action: action))
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onKeyPress(.space) { action(); return .handled }
        .onKeyPress(.return) { action(); return .handled }
        .onHover { hovered = $0 }
        .background(hovered && !selected ? Amb.muted : Color.clear,
                    in: RoundedRectangle(cornerRadius: Amb.radiusControl))
        .overlay {
            RoundedRectangle(cornerRadius: Amb.radiusControl)
                .strokeBorder(focused ? Amb.foreground : Color.clear, lineWidth: 2)
                .allowsHitTesting(false)
        }
        #endif
        .accessibilityLabel(title + (unread ? ", unread" : ""))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(identifier)
    }
}

struct SidebarContent: View {
    @Environment(AppModel.self) private var model
    @State private var expandedScope: String?
    @State private var directoryExpanded = false
    #if os(macOS)
    @State private var dmSearch = ""
    #endif
    @State private var sheet: SidebarSheet?
    /// A channel created in the New channel sheet, opened in Chat once the sheet has gone (as the web selects it).
    @State private var created: ChannelRecord?

    private func openCreated() {
        guard let channel = created else { return }
        created = nil
        model.selectContext(WorkContext(scopeId: channel.scopeId, channelId: channel.id))
        model.show(.chat)
    }

    // Workspace pages retain the channel for return navigation, but own the selection.
    private var activeChannelId: String? {
        #if os(macOS)
        if model.mode == .agents || model.mode == .toolbox { return nil }
        if model.mode == .deck {
            switch model.deckPath.first {
            case .personalInbox, .workspaceGoals, .loops, .chiefOfStaffTopics: return nil
            default: break
            }
        }
        #endif
        return model.context.channelId
    }

    private var scrollsSolo: Bool {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .pad
        #else
        false
        #endif
    }

    @ViewBuilder private func soloLinks(groups: [SidebarGroup]) -> some View {
        let nav = model.navigation.value
        SidebarHeading(text: "Solo")
        let cos = model.activeChiefOfStaffModel
        let chiefChannel = try? ChiefOfStaffOntologyLogic.existingDeckChannel(
            workspaceId: model.selectedWorkspace?.id ?? "", scopes: groups.map(\.scope),
            channels: groups.flatMap(\.channels), viewerNpub: model.connection?.signerNpub ?? "",
            agentNpub: cos?.assignedAgentNpub ?? "")
        SidebarShortcut(title: cos?.assignedDisplayName ?? "Chief of Staff", selected: false,
                        identifier: "sidebar.chiefOfStaff.dm", unread: chiefChannel.map { nav.unread.contains($0.id) } ?? false) {
            Image(systemName: "person.badge.shield.checkmark").frame(width: 24)
        } action: {
            model.openChiefOfStaffDeck()
        }
        SidebarShortcut(title: "Note to self", selected: false, identifier: "sidebar.self") {
            Image(systemName: "square.and.pencil").frame(width: 24)
        } action: { model.openNoteToSelf() }
        SidebarShortcut(title: "Topics", selected: false, identifier: "sidebar.chiefOfStaff.topics") {
            Image(systemName: "books.vertical").frame(width: 24)
        } action: { model.openChiefOfStaffTopics() }
        Divider().padding(.top, 4)
    }

    var body: some View {
        let nav = model.navigation.value
        let context = model.context
        let activeChannel = activeChannelId
        let valid = nav.workspaceId == model.selectedWorkspace?.id
        let groups = valid ? nav.groups : []
        let scopes = groups.filter { !$0.isDirectMessages }
        let dms = groups.filter(\.isDirectMessages).flatMap(\.channels)
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                SidebarShortcut(title: "Home", selected: model.workspaceHomeSelected, identifier: "sidebar.home") {
                    Image(systemName: "house")
                        #if os(iOS)
                        .frame(width: 24).foregroundStyle(Amb.primaryText)
                        #endif
                } action: { model.showWorkspaceHome() }
                SidebarShortcut(title: "Inbox", selected: model.personalInboxSelected, identifier: "sidebar.inbox") {
                    Image(systemName: "tray")
                        #if os(iOS)
                        .frame(width: 24).foregroundStyle(Amb.primaryText)
                        #endif
                } action: { model.openPersonalInbox() }
                SidebarShortcut(title: "Goals", selected: model.workspaceGoalsSelected, identifier: "sidebar.goals") {
                    Image(systemName: "target")
                        #if os(iOS)
                        .frame(width: 24).foregroundStyle(Amb.primaryText)
                        #endif
                } action: { model.openGoals() }
                WorkspacePeerLinks()
                Divider().padding(.vertical, 4)
                if !scrollsSolo { soloLinks(groups: groups) }
            }
            .padding(.horizontal, 12).padding(.top, 8)
            .fixedSize(horizontal: false, vertical: true)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if scrollsSolo { soloLinks(groups: groups) }
                    NavigationStatus(state: model.navigationState, compact: true)
                    #if os(macOS)
                    let unread = SidebarNavigation.unreadChannels(groups, unreadChannelIds: nav.unread)
                    #else
                    if !scrollsSolo { SidebarHeading(text: "Scopes") }
                    let unread = SidebarNavigation.unreadChannels(scopes, unreadChannelIds: nav.unread)
                    #endif
                    if !unread.isEmpty {
                        SidebarHeading(text: "Unread & Active")
                        ForEach(unread, id: \.unreadRowId) { channel in
                            ChannelRow(channel: channel, label: nav.label(channel), unread: true,
                                       active: activeChannel == channel.id, identifierPrefix: "sidebar.unread")
                        }
                    }
                    #if os(macOS)
                    SidebarHeading(text: "Scopes")
                    #else
                    if scrollsSolo { SidebarHeading(text: "Scopes") }
                    #endif
                    ForEach(scopes) { group in
                        let collapsed = expandedScope != group.id
                        HStack(spacing: 2) {
                            Button { expandedScope = collapsed ? group.id : nil } label: {
                                Image(systemName: collapsed ? "chevron.right" : "chevron.down")
                                    .font(.amb(.caption).weight(.bold)).foregroundStyle(Amb.mutedForeground)
                                    .frame(width: 28, height: 32)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("\(collapsed ? "Expand" : "Collapse") \(group.scope.name) channels")
                            .accessibilityIdentifier("sidebar.collapse.\(group.scope.name)")
                            let openScope = { model.chooseInSidebar(WorkContext(scopeId: group.id)) }
                            Button(action: openScope) {
                                Text(group.scope.name)
                                    .font(.amb(.footnote).weight(.heavy)).foregroundStyle(context.scopeId == group.id && context.channelId == nil ? Amb.primaryText : Amb.mutedForeground)
                                    .lineLimit(1)
                                    .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
                                    .padding(.horizontal, 4)
                                    .background(context.scopeId == group.id && context.channelId == nil ? Amb.selectedFill : Color.clear,
                                                in: RoundedRectangle(cornerRadius: Amb.radiusControl))
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            #if os(macOS)
                            .background(ThreadNavigationTarget(id: "sidebar.scope.\(group.scope.name)", action: openScope))
                            #endif
                            .accessibilityLabel("Open \(group.scope.name) home")
                            .accessibilityAddTraits(context.scopeId == group.id && context.channelId == nil ? .isSelected : [])
                            .accessibilityIdentifier("sidebar.scope.\(group.scope.name)")
                            // sol `.sidebar-scope-add-channel`: shown where the member may create channels in the scope.
                            if ManagementPermissions.canCreateChannel(in: group.scope, membership: model.membership) {
                                Button { sheet = .newChannel(group.scope) } label: {
                                    Image(systemName: "plus").font(.amb(.caption).weight(.bold)).foregroundStyle(Amb.mutedForeground)
                                        .frame(width: 30, height: 32).contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Create channel in \(group.scope.name)")
                                .accessibilityIdentifier("sidebar.addChannel.\(group.scope.name)")
                            }
                        }
                        .padding(.top, 6)
                        if !collapsed {
                            if group.channels.isEmpty {
                                Text("No channels visible").font(.amb(.caption)).foregroundStyle(Amb.mutedForeground).padding(.leading, 34).padding(.vertical, 4)
                            }
                            ForEach(group.channels) { channel in
                                HStack(spacing: 0) {
                                    ChannelRow(channel: channel, label: nav.label(channel), unread: nav.unread.contains(channel.id),
                                               active: activeChannel == channel.id, identifierPrefix: "sidebar.channel")
                                    // sol `.sidebar-scope-channel-menu`: Channel settings on every channel.
                                    Button { sheet = .channelSettings(channel) } label: {
                                        Image(systemName: "ellipsis").font(.amb(.caption).weight(.bold)).foregroundStyle(Amb.mutedForeground)
                                            .frame(width: 44, height: 44).contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    #if os(macOS)
                                    .help("Manage channel")
                                    .accessibilityLabel("Manage channel \(nav.label(channel))")
                                    #else
                                    .accessibilityLabel("Channel settings for \(nav.label(channel))")
                                    #endif
                                    .accessibilityIdentifier("sidebar.channelSettings.\(nav.label(channel))")
                                }
                                #if os(macOS)
                                .contextMenu { Button("Manage channel") { sheet = .channelSettings(channel) } }
                                #endif
                            }
                        }
                    }
                    Button { sheet = .manageScopes } label: {
                        Label("Manage scopes", systemImage: "slider.horizontal.3")
                            .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading).padding(.horizontal, 10)
                    }.buttonStyle(.plain).accessibilityIdentifier("sidebar.manageScopes")
                    Divider().padding(.vertical, 6)
                    SidebarHeading(text: "DMs")
                    TimelineView(.periodic(from: .now, by: 30)) { clock in
                        let recent = SidebarNavigation.recentDirectMessages(dms, activity: valid ? nav.conversationActivity : [:], now: clock.date)
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(recent) { channel in
                                ChannelRow(channel: channel, label: nav.label(channel), unread: nav.unread.contains(channel.id),
                                           active: activeChannel == channel.id, identifierPrefix: "sidebar.recentDM")
                            }
                        }
                    }
                    Button { directoryExpanded.toggle() } label: {
                        Label("Directory", systemImage: directoryExpanded ? "chevron.down" : "chevron.right")
                            .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading).padding(.horizontal, 10)
                    }.buttonStyle(.plain)
                        .accessibilityLabel(directoryExpanded ? "Collapse DM directory" : "Expand DM directory")
                        .accessibilityIdentifier("sidebar.dmDirectory")
                    if directoryExpanded {
                        #if os(macOS)
                        TextField("Find a conversation", text: $dmSearch).textFieldStyle(.roundedBorder)
                        let matches = GroupDirectory.ranked(dms, query: dmSearch) { [nav.label($0)] + SidebarNavigation.participants($0) }
                        if matches.isEmpty && !dms.isEmpty { Text("No matching conversations").font(.caption) }
                        #else
                        let matches = dms
                        #endif
                        ForEach(matches) { channel in
                            ChannelRow(channel: channel, label: nav.label(channel), unread: nav.unread.contains(channel.id),
                                       active: activeChannel == channel.id, identifierPrefix: "sidebar.dm")
                        }
                        if dms.isEmpty { Text("No direct messages available").font(.amb(.caption)).padding(10) }
                        ForEach(groups.filter(\.isDirectMessages)) { group in
                            if ManagementPermissions.canCreateChannel(in: group.scope, membership: model.membership) {
                                Button("New direct message") { sheet = .newChannel(group.scope) }
                                    .padding(10).accessibilityIdentifier("sidebar.newDM")
                            }
                        }
                    }
                }.padding(.horizontal, 12).padding(.vertical, 8)
            }.accessibilityIdentifier("sidebar.scroll")
            WorkspaceFooter()
        }
        .onChange(of: model.selectedWorkspaceBoundary?.id) { _, _ in
            expandedScope = nil; directoryExpanded = false; sheet = nil; created = nil
            #if os(macOS)
            dmSearch = ""
            #endif
        }
        .onAppear { model.loadMembership() }
        .task(id: model.selectedWorkspaceBoundary?.id) {
            await model.activeChiefOfStaffModel?.refreshPersonal()
        }
        .sheet(item: $sheet, onDismiss: openCreated) { sheet in
            switch sheet {
            case .newChannel(let scope): NewChannelSheet(scope: scope) { created = $0 }
            case .channelSettings(let channel): ChannelSettingsSheet(channelId: channel.id)
            case .manageScopes: ScopeManagementSheet()
            }
        }
    }
}

/// Management sheets opened from the sidebar.
enum SidebarSheet: Identifiable {
    case newChannel(ScopeRecord)
    case channelSettings(ChannelRecord)
    case manageScopes
    var id: String {
        switch self {
        case .newChannel(let scope): "new:\(scope.id)"
        case .channelSettings(let channel): "settings:\(channel.id)"
        case .manageScopes: "scopes"
        }
    }
}

private struct SidebarHeading: View {
    let text: String
    var body: some View {
        Text(text).font(.amb(.footnote).weight(.heavy)).foregroundStyle(Amb.mutedForeground)
            .padding(.horizontal, 10).padding(.top, 4).padding(.bottom, 2)
            .accessibilityAddTraits(.isHeader)
    }
}

/// One channel in the sidebar (sol `.sidebar-scope-channel-row`).
private struct ChannelRow: View {
    @Environment(AppModel.self) private var model
    let channel: ChannelRecord
    let label: String
    let unread: Bool
    let active: Bool
    let identifierPrefix: String
    #if os(macOS)
    @FocusState private var focused: Bool
    #endif

    private func openChannel() {
        #if os(macOS)
        // A plain button click otherwise leaves keyboard focus on the previous shortcut.
        focused = true
        #endif
        model.chooseInSidebar(WorkContext(scopeId: channel.scopeId, channelId: channel.id))
    }

    var body: some View {
        Button(action: openChannel) {
            HStack(spacing: 6) {
                if SidebarNavigation.isDirectMessageChannel(channel) {
                    Image(systemName: "person.2").font(.amb(.caption)).foregroundStyle(Amb.mutedForeground).frame(width: 14)
                } else {
                    Text("#").font(.amb(.subheadline)).foregroundStyle(Amb.mutedForeground).frame(width: 14)
                }
                // sol `.sidebar-scope-channel-row.active`: muted fill, primary bold label.
                Text(label).font(.amb(.subheadline).weight(active ? .bold : unread ? .semibold : .regular))
                    .foregroundStyle(active ? Amb.selectedForeground : unread ? Amb.foreground : Amb.mutedForeground).lineLimit(1)
                Spacer(minLength: 0)
                if unread { Circle().fill(Amb.primary).frame(width: 7, height: 7).accessibilityHidden(true) }
            }
            .padding(.leading, 28).padding(.trailing, 10)
            .frame(minHeight: 36)
            .background(active ? Amb.selectedFill : Color.clear, in: RoundedRectangle(cornerRadius: Amb.radiusControl))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        #if os(macOS)
        .background(ThreadNavigationTarget(id: "\(identifierPrefix).\(label)", action: openChannel))
        .focusable()
        .focused($focused)
        .onKeyPress(.space) { openChannel(); return .handled }
        .onKeyPress(.return) { openChannel(); return .handled }
        #endif
        .accessibilityLabel(label + (unread ? ", unread" : ""))
        .accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityIdentifier("\(identifierPrefix).\(label)")
    }
}

/// Workspace switcher at the bottom of the sidebar (sol `.sidebar-workspace-footer`).
struct WorkspaceFooter: View {
    @Environment(AppModel.self) private var model
    @State private var showManagement = false
    @State private var showSelection = false
    @State private var showConnection = false
    #if os(macOS)
    @State private var menuPresenter = NativeMessageActions.Coordinator(items: [])
    #endif
    var body: some View {
        workspaceMenu
        .sheet(isPresented: $showSelection) { WorkspaceSelectionView() }
        .sheet(isPresented: $showConnection) {
            NavigationStack {
                ConnectView().navigationTitle("Add NStack")
                    .toolbar { ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { model.cancelPendingTowerSelection(); showConnection = false }
                            .accessibilityIdentifier("addworkspace.done")
                    } }
            }.frame(idealWidth: 560, idealHeight: 620)
        }
        .sheet(isPresented: $showManagement) {
            if let workspace = model.selectedWorkspace, let connection = model.connection {
                WorkspaceManagementView(workspace: workspace, connection: connection)
                    .id("\(connection.id):\(workspace.id)")
            }
        }
        .padding(12)
        .overlay(alignment: .top) { Rectangle().fill(Amb.border).frame(height: 0.5) }
    }

    @ViewBuilder private var workspaceMenu: some View {
        #if os(macOS)
        Button { menuPresenter.openAtAnchor() } label: { footerLabel }
            .buttonStyle(.plain)
            .accessibilityLabel("Switch workspace, current \(model.selectedWorkspace?.label ?? "none")")
            .accessibilityIdentifier("sidebar.workspace")
            .background(NativeMenuAnchor(items: workspaceActions, presenter: menuPresenter, identifier: "sidebar.workspace.anchor"))
        #else
        Menu {
            ForEach(model.enabledWorkspaceEntries) { entry in
                Button { model.openWorkspace(entry) } label: {
                    if model.selectedWorkspaceBoundary == entry.boundary {
                        Label(entry.workspace.label, systemImage: "checkmark")
                    } else { Text(entry.workspace.label) }
                }
            }
            Divider()
            Button("Add NStack connection…", systemImage: "plus") { showConnection = true }
                .disabled(!model.isUnlocked)
            Button("Choose workspaces…", systemImage: "checklist") { showSelection = true }
            if let entry = model.enabledWorkspaceEntries.first(where: { $0.boundary == model.selectedWorkspaceBoundary }) {
                Button(entry.collapsed ? "Expand workspace" : "Collapse workspace", systemImage: entry.collapsed ? "chevron.down" : "chevron.up") {
                    model.toggleWorkspaceCollapsed(entry)
                }
            }
            Divider()
            if model.selectedWorkspace != nil { Button("Manage Workspace", systemImage: "gearshape.2") { showManagement = true } }
        } label: {
            footerLabel
        }
        .fullLabelMenu()
        .accessibilityLabel("Switch workspace, current \(model.selectedWorkspace?.label ?? "none")")
        .accessibilityIdentifier("sidebar.workspace")
        #endif
    }

    #if os(macOS)
    private var workspaceActions: [NativeMessageAction] {
        Self.actions(model: model, choose: { showSelection = true }, manage: { showManagement = true }, add: { showConnection = true })
    }

    static func actions(model: AppModel, choose: @escaping () -> Void, manage: @escaping () -> Void, add: @escaping () -> Void = {}) -> [NativeMessageAction] {
        var actions = model.enabledWorkspaceEntries.map { entry in
            var action = NativeMessageAction(entry.workspace.label, "square.stack.3d.up") { model.openWorkspace(entry) }
            action.selected = model.selectedWorkspaceBoundary == entry.boundary
            return action
        }
        actions.append(.separator)
        actions.append(NativeMessageAction("Choose workspaces…", "checklist", perform: choose))
        if model.isUnlocked { actions.append(NativeMessageAction("Add NStack connection…", "plus", perform: add)) }
        if let entry = model.enabledWorkspaceEntries.first(where: { $0.boundary == model.selectedWorkspaceBoundary }) {
            actions.append(NativeMessageAction(entry.collapsed ? "Expand workspace" : "Collapse workspace", "chevron.up.chevron.down") {
                model.toggleWorkspaceCollapsed(entry)
            })
        }
        if model.selectedWorkspace != nil {
            actions.append(NativeMessageAction("Manage Workspace", "gearshape.2", perform: manage))
        }
        return actions
    }
    #endif

    private var footerLabel: some View {
        HStack(spacing: 10) {
            WorkspaceAvatar(label: model.selectedWorkspace?.label ?? "A", workspace: model.selectedWorkspace, size: 32)
            VStack(alignment: .leading, spacing: 1) {
                Text("Workspace").font(.amb(.caption2)).foregroundStyle(Amb.mutedForeground)
                Text(model.selectedWorkspace?.label ?? "Ambulando").font(.amb(.subheadline).weight(.semibold)).foregroundStyle(Amb.foreground).lineLimit(1)
            }
            Spacer()
            Image(systemName: "chevron.up.chevron.down").font(.amb(.caption).weight(.semibold)).foregroundStyle(Amb.mutedForeground)
        }
        .padding(10)
        .background(Amb.muted, in: RoundedRectangle(cornerRadius: Amb.radiusControl))
    }
}

/// The Chat root when the context is Home or a scope: that context's channels, grouped like the sidebar. Choosing one
/// sets the context to it, which opens its conversation.
struct ChannelDirectoryView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let nav = model.navigation.value
        let context = model.context
        let groups = nav.groups.filter { context.scopeId == nil || $0.id == context.scopeId }
        List {
            ForEach(groups) { group in
                Section {
                    if group.channels.isEmpty {
                        Text("No channels visible").font(.amb(.footnote)).foregroundStyle(Amb.mutedForeground)
                    }
                    ForEach(group.channels) { channel in
                        Button { model.selectContext(WorkContext(scopeId: group.id, channelId: channel.id)) } label: {
                            HStack(spacing: 8) {
                                Image(systemName: SidebarNavigation.isDirectMessageChannel(channel) ? "person.2" : "number")
                                    .foregroundStyle(Amb.mutedForeground).frame(width: 20)
                                Text(nav.label(channel)).foregroundStyle(Amb.foreground)
                                    .fontWeight(nav.unread.contains(channel.id) ? .semibold : .regular)
                                Spacer()
                                if nav.unread.contains(channel.id) { Circle().fill(Amb.primary).frame(width: 8, height: 8).accessibilityLabel("Unread") }
                                Image(systemName: "chevron.right").font(.amb(.caption).weight(.semibold)).foregroundStyle(Amb.border)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .appRowTextSize()
                        .accessibilityIdentifier("channel.\(nav.label(channel))")
                    }
                } header: {
                    Text(group.scope.name).font(.amb(.subheadline).weight(.semibold)).foregroundStyle(Amb.itemHeading).textCase(nil)
                }
            }
        }
        .groupedList()
        .scrollContentBackground(.hidden)
        .onChange(of: nav.groups.isEmpty, initial: true) { _, empty in if !empty { model.markCachedListShown() } }
        .safeAreaInset(edge: .top, spacing: 0) {
            if case .ready(let error?) = model.navigationState {
                NavigationStatus(state: .ready(refreshError: error), compact: true).padding(.horizontal, 16).padding(.top, 6)
            }
        }
        .overlay {
            if case .ready = model.navigationState {
                if groups.isEmpty {
                    ContentUnavailableView("No channels here", systemImage: "number", description: Text("This scope has no channels you can see."))
                }
            } else {
                NavigationStatus(state: model.navigationState, compact: false).padding(24)
            }
        }
        .refreshable { model.refresh(force: true) }
    }
}

private extension ChannelRecord {
    var unreadRowId: String { "unread:" + id }
}

/// The sidebar's (and the Chat channel list's) account of scopes and channels when they are not simply listed: loading,
/// a failure with Retry, a locked identity, or a list that may be out of date. An empty list is never shown without one.
struct NavigationStatus: View {
    @Environment(AppModel.self) private var model
    let state: NavigationLoadState
    /// Sidebar row style; otherwise a centred placeholder for the Chat channel list.
    let compact: Bool

    var body: some View {
        switch state {
        case .ready(nil):
            EmptyView()
        case .loading, .findingWorkspaces:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(state == .loading ? "Loading scopes and channels…" : "Finding your workspaces…")
                    .font(.amb(.footnote)).foregroundStyle(Amb.mutedForeground)
                    .accessibilityIdentifier("sidebar.state.loading")
            }
            .frame(maxWidth: .infinity, alignment: compact ? .leading : .center)
            .padding(.horizontal, compact ? 10 : 0)
        case .failed(let error), .workspacesFailed(let error):
            message(tone: .error, text: (state == .failed(error) ? "Couldn't load scopes and channels. " : "Couldn't load your workspaces. ") + error,
                    identifier: "sidebar.state.error", retry: true)
        case .ready(let error?):
            message(tone: .warning, text: "Couldn't refresh; showing scopes saved on this \(Device.name). " + error,
                    identifier: "sidebar.state.stale", retry: true)
        case .locked:
            message(tone: .info, text: model.identity == .unavailable
                    ? "Scopes and channels load once this \(Device.name) is unlocked."
                    : "Unlock your identity to load scopes and channels.", identifier: "sidebar.state.locked", retry: false)
        case .empty:
            message(tone: .info, text: "No scopes are shared with you in this workspace yet.", identifier: "sidebar.state.empty", retry: true)
        case .noWorkspaces:
            message(tone: .info, text: "This identity isn't a member of any workspace on this Tower yet.", identifier: "sidebar.state.empty", retry: true)
        }
    }

    private func message(tone: Notice.Tone, text: String, identifier: String, retry: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(text).font(.amb(.footnote))
                .foregroundStyle(tone == .error ? Amb.destructive : tone == .warning ? Amb.warning : Amb.mutedForeground)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier(identifier)
            if retry {
                Button { model.retryNavigation() } label: { Label("Retry", systemImage: "arrow.clockwise").font(.amb(.footnote).weight(.semibold)) }
                    .buttonStyle(.bordered).controlSize(.small)
                    .accessibilityIdentifier("sidebar.retry")
            }
        }
        .padding(10)
        .frame(maxWidth: compact ? .infinity : 360, alignment: .leading)
        .background(tone == .error ? Amb.destructiveBackground : tone == .warning ? Amb.warningBackground : Amb.muted,
                    in: RoundedRectangle(cornerRadius: Amb.radiusControl, style: .continuous))
        .padding(.bottom, compact ? 6 : 0)
    }
}


struct WorkspacePeerLinks: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        #if os(macOS)
        SidebarShortcut(title: "Routines", selected: model.loopsSelected, identifier: "sidebar.loops") {
            Image(systemName: "repeat")
        } action: { model.openLoops() }
        #else
        Button { model.openLoops() } label: {
            Label("Routines", systemImage: "repeat")
                .font(.amb(.subheadline).weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading).padding(.horizontal, 10)
        }
        .buttonStyle(.plain)
        .background(model.loopsSelected ? Amb.selectedFill : Color.clear, in: RoundedRectangle(cornerRadius: Amb.radiusControl))
        .accessibilityAddTraits(model.loopsSelected ? .isSelected : [])
        .accessibilityIdentifier("sidebar.loops")
        #endif
        SidebarShortcut(title: "Apps", selected: model.mode == .toolbox, identifier: "sidebar.apps") {
            Image(systemName: "square.grid.2x2").frame(width: 24)
        } action: { model.popToRoot(.toolbox); model.show(.toolbox) }
        #if os(macOS)
        // Always visible on Mac: this Mac's agents, with the purple + to create one (the iPhone/iPad keep the Settings toggle).
        SidebarShortcut(title: "Agents", selected: model.mode == .agents, identifier: "sidebar.agents") {
            Image(systemName: "sparkles").frame(width: 24)
        } action: { model.popToRoot(.agents); model.show(.agents) }
        #endif
    }
}
