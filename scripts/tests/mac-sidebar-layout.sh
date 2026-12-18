#!/bin/bash
# Exercise the production pane and divider in an isolated window without AX permission.
set -eo pipefail
cd "$(dirname "$0")/../.."
{
echo 'import SwiftUI'
sed -n '/^struct MacSidebarPane/,/^\/\/\/ Only commit a horizontal gesture/p' AmbulandoMac/MacWorkspaceShell.swift
cat <<'SWIFT'
@Observable final class StateModel { var visible = true }
struct Marker: NSViewRepresentable {
    let view: NSView
    func makeNSView(context: Context) -> NSView { view }
    func updateNSView(_ view: NSView, context: Context) {}
}
struct Fixture: View {
    let header: NSView
    let state: StateModel
    var body: some View {
        HSplitView {
            MacSidebarPane(visible: state.visible) {
                VStack {
                    ForEach(0..<9) { _ in
                        Text("Unread & Active").fixedSize(horizontal: false, vertical: true)
                    }
                    ScrollView { Text("Scopes") }
                    Text("Workspace")
                }
            }
            VStack(spacing: 0) {
                Button("Toggle") { state.visible.toggle() }.frame(height: 40).background(Marker(view: header))
                Color.gray
            }.frame(minWidth: 580, maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
func splitView(_ view: NSView) -> NSSplitView? {
    if let split = view as? NSSplitView { return split }
    return view.subviews.compactMap(splitView).first
}
_ = NSApplication.shared
let state = StateModel()
let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
                      styleMask: [.borderless], backing: .buffered, defer: false)
let header = NSView()
let host = NSHostingView(rootView: Fixture(header: header, state: state))
window.contentView = host
window.alphaValue = 0.01
window.ignoresMouseEvents = true
window.orderBack(nil)
func settle() {
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
    host.layoutSubtreeIfNeeded()
}
settle()
let split = splitView(host)!
for (width, height) in [(900,600), (1920,600), (900,1080), (1448,815), (1920,1080)] {
    window.setContentSize(NSSize(width: width, height: height))
    for _ in 0..<5 { settle() }
    split.setPosition(255, ofDividerAt: 0)
    for _ in 0..<5 { settle() }
    for _ in 0..<20 {
        state.visible.toggle()
        let expected: CGFloat = state.visible ? 255 : 0
        // AppKit applies the split constraints and restores the divider on separate turns.
        for _ in 0..<40 {
            settle()
            if abs(split.arrangedSubviews[0].frame.width - expected) < 1 { break }
        }
        let panes = split.arrangedSubviews
        let detail = panes[1].convert(panes[1].bounds, to: host)
        let toggle = header.convert(header.bounds, to: host)
        precondition(header.window === window && toggle.height == 40 && host.bounds.contains(toggle),
                     "Toggle outside window \(toggle)")
        precondition(abs(panes[0].frame.width - expected) < 1, "sidebar \(panes[0].frame)")
        precondition(abs(detail.minY) < 1 && abs(detail.maxY - CGFloat(height)) < 1 &&
                     abs(detail.maxX - CGFloat(width)) < 1, "detail \(detail)")
    }
    print("\(width)x\(height) passed 20 toggles")
}
SWIFT
} | swift -
