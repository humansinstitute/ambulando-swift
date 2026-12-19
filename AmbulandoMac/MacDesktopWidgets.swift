import AmbulandoCore
import AppKit
import SwiftUI

struct WidgetPlacement: Codable, Equatable {
    let app: String
    var frame: CGRect
    var floating = false

    func fitted(to displays: [CGRect]) -> CGRect {
        guard let first = displays.first else { return frame }
        let best = displays.max { overlap($0) < overlap($1) } ?? first
        let screen = overlap(best) > 0 ? best : first
        let width = min(screen.width, max(240, frame.width))
        let height = min(screen.height, max(160, frame.height))
        return CGRect(x: max(screen.minX, min(frame.minX, screen.maxX - width)),
                      y: max(screen.minY, min(frame.minY, screen.maxY - height)),
                      width: width, height: height)
    }

    private func overlap(_ screen: CGRect) -> CGFloat {
        let area = screen.intersection(frame)
        return area.width * area.height
    }
}

/// The app delegate's model outlives the main SwiftUI window. Observe it even while that window is closed.
@MainActor
final class MacDesktopWidgets: NSObject {
    static let shared = MacDesktopWidgets()
    private(set) var windows: [String: DesktopWidget] = [:]
    private var key: String?
    private weak var model: AppModel?
    var openMain: (() -> Void)?

    static func storageKey(_ c: NappletRuntimeContext, connection: String) -> String {
        let fields = [connection, c.origin, c.tower, c.service, c.workspace, c.app, c.viewer]
        return "desktop.napplets.v1." + WorkspaceBoundary.digest(fields)
    }

    static func scope(_ model: AppModel) -> String? {
        guard model.isUnlocked, model.canRead, let w = model.selectedWorkspace,
              let c = model.connection, let sync = model.sync,
              let context = try? sync.runtimeContext(c, w) else { return nil }
        return storageKey(context, connection: c.id)
    }

    func bind(_ model: AppModel, open: @escaping () -> Void) {
        openMain = open
        guard self.model == nil else { return }
        self.model = model
        NotificationCenter.default.addObserver(self, selector: #selector(displaysChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        observeScope()
    }

    private func observeScope() {
        guard let model else { return }
        let next = withObservationTracking {
            Self.scope(model)
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeScope() }
        }
        guard next != key else { return }
        retire()
        key = next
        guard let next, let data = UserDefaults.standard.data(forKey: next),
              let saved = try? JSONDecoder().decode([WidgetPlacement].self, from: data) else { return }
        for placement in saved { show(placement) }
    }

    private func retire() {
        key = nil
        for widget in windows.values { widget.retire() }
        windows.removeAll()
    }

    @objc private func displaysChanged() {
        for widget in windows.values { widget.fit() }
    }

    func push(_ id: String) {
        let screen = NSScreen.main?.visibleFrame ?? .zero
        let offset = CGFloat(windows.count % 8) * 32
        show(WidgetPlacement(app: id, frame: CGRect(x: screen.midX - 210 + offset,
            y: screen.midY - 160 - offset, width: 420, height: 320)))
        save()
    }

    func reloadAfterApproval(_ app: String) {
        guard let widget = windows[app], widget.runtime?.page == nil, let model,
              let workspace = model.selectedWorkspace, Self.scope(model) == widget.scope else { return }
        widget.contentView = nil
        widget.mount(model, workspace: workspace)
    }

    private func show(_ placement: WidgetPlacement) {
        guard let model, let key, key == Self.scope(model), let workspace = model.selectedWorkspace,
              NappletRuntimeManifest.name(placement.app) else { return }
        if let existing = windows[placement.app] { existing.orderFront(nil); return }
        let widget = DesktopWidget(placement, scope: key)
        windows[placement.app] = widget
        widget.mount(model, workspace: workspace)
    }

    func remove(_ widget: DesktopWidget) {
        guard windows[widget.placement.app] === widget else { return }
        windows[widget.placement.app] = nil
        widget.retire()
        save()
    }

    func save() {
        guard let key else { return }
        let placements = windows.values.map(\.placement)
        UserDefaults.standard.set(try? JSONEncoder().encode(placements), forKey: key)
    }

    func interceptExit(_ resume: @escaping () -> Void) -> Bool {
        for widget in windows.values where widget.guardClose(resume) { return true }
        return false
    }
}

final class DesktopWidget: NSWindow, NSWindowDelegate {
    private(set) var placement: WidgetPlacement
    let scope: String
    weak var runtime: NappletRuntimeHost?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    init(_ placement: WidgetPlacement, scope: String) {
        self.placement = placement
        self.scope = scope
        super.init(contentRect: placement.fitted(to: NSScreen.screens.map(\.visibleFrame)),
                   styleMask: [.borderless, .resizable], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        minSize = NSSize(width: 240, height: 160)
        isRestorable = false
        isExcludedFromWindowsMenu = true
        collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        delegate = self
        applyLevel()
    }

    func mount(_ model: AppModel, workspace: WorkspaceRecord) {
        let host = NSHostingView(rootView: DesktopContent(window: self, workspace: workspace)
            .environment(model).environment(\.scenePhase, .active))
        host.sizingOptions = []
        contentView = host
        orderFront(nil)
        placement.frame = frame
    }

    func fit() {
        let target = placement.fitted(to: NSScreen.screens.map(\.visibleFrame))
        if target != frame { setFrame(target, display: true) }
    }

    func toggleLevel() {
        placement.floating.toggle()
        applyLevel()
        MacDesktopWidgets.shared.save()
    }

    private func applyLevel() {
        level = placement.floating ? .floating :
            NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)
    }

    func windowDidMove(_ notification: Notification) { recordFrame() }
    func windowDidResize(_ notification: Notification) { recordFrame() }
    private func recordFrame() {
        placement.frame = frame
        MacDesktopWidgets.shared.save()
    }

    func guardClose(_ resume: @escaping () -> Void) -> Bool {
        guard let runtime else { return false }
        if runtime.busy { return true }
        guard runtime.dirty else { return false }
        makeKeyAndOrderFront(nil)
        let alert = NSAlert()
        alert.messageText = "Discard unsaved widget changes?"
        alert.addButton(withTitle: "Keep Editing")
        alert.addButton(withTitle: "Discard")
        alert.beginSheetModal(for: self) { [weak runtime] result in
            if result == .alertSecondButtonReturn, runtime?.busy != true {
                runtime?.destroy()
                resume()
            }
        }
        return true
    }

    func remove() {
        let action = { MacDesktopWidgets.shared.remove(self) }
        if !guardClose(action) { action() }
    }

    func retire() {
        delegate = nil
        runtime?.destroy()
        contentView = nil
        close()
    }
}

private struct DesktopContent: View {
    @Environment(AppModel.self) private var model
    let window: DesktopWidget
    let workspace: WorkspaceRecord
    @State private var floating = false

    var body: some View {
        VStack(spacing: 0) {
            if MacDesktopWidgets.scope(model) == window.scope {
                NappletRuntimeView(workspace: workspace, id: window.placement.app, desktop: window)
            }
            HStack {
                WidgetGrip().accessibilityLabel("Move widget")
                Menu {
                    Button(floating ? "Move to Desktop" : "Float Above Windows") {
                        window.toggleLevel()
                        floating = window.placement.floating
                    }
                    Button("Internet Access…") { window.runtime?.network?.review() }
                    Button("Open in Ambulando") {
                        guard MacDesktopWidgets.scope(model) == window.scope else { return }
                        MacDesktopWidgets.shared.openMain?()
                        NSApp.activate(ignoringOtherApps: true)
                        model.push(.webContent(workspaceId: workspace.id, source: .runtimeApp(
                            id: window.placement.app, title: window.title)), in: model.mode)
                    }
                    Button("Remove from Desktop") { window.remove() }
                } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton).fixedSize().accessibilityLabel("Widget options")
            }.padding(.horizontal, 10).frame(height: 24).background(.regularMaterial)
        }
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .onAppear { floating = window.placement.floating }
    }
}

private struct WidgetGrip: NSViewRepresentable {
    final class Grip: NSView {
        override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
        override func draw(_ dirtyRect: NSRect) {
            NSColor.secondaryLabelColor.setFill()
            NSBezierPath(roundedRect: CGRect(x: bounds.midX - 18, y: bounds.midY - 2,
                width: 36, height: 4), xRadius: 2, yRadius: 2).fill()
        }
    }
    func makeNSView(context: Context) -> Grip { Grip() }
    func updateNSView(_ nsView: Grip, context: Context) {}
}
