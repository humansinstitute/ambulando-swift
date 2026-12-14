// Standalone regression over the production NSViewRepresentable and real AppKit layout.
// swiftc -parse-as-library AmbulandoMac/MacNavigationStrip.swift scripts/tests/mac-navigation-layout.swift -o build/mac-navigation-layout
// build/mac-navigation-layout
import AppKit
import SwiftUI

// Route identity is supplied by AppModel in the app; this harness needs no account or store.
struct SectionStripRoute: Equatable { }

@main struct NavigationLayoutCheck {
    @MainActor static func main() {
        NSApplication.shared.setActivationPolicy(.accessory)
        var clicks = 0
        // Unified Deck underlined text tabs (Deck, Chat, Tasks, Artefacts, Files).
        let tabs = ["Deck", "Chat", "Tasks", "Artefacts", "Files"]
        for fontSize in [13.0, 22.0] {
            for width in [390.0, 1200.0] {
                for dark in [false, true] {
                    let controls = tabs.enumerated().map { index, title in
                        MacNavigationControl(id: "section.\(title.lowercased())", title: title, image: "",
                                             selected: index == 0, underline: true, action: { clicks += 1 })
                    }
                    let strip = MacNavigationStrip(controls: controls, route: SectionStripRoute(), font: .systemFont(ofSize: fontSize), leadingInset: 38)
                    let height = strip.rowHeight
                    let host = NSHostingView(rootView: strip.frame(width: width, height: height))
                    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                                          styleMask: [.borderless], backing: .buffered, defer: false)
                    window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                    host.wantsLayer = true
                    host.layer?.backgroundColor = (dark ? NSColor(calibratedWhite: 0.06, alpha: 1) : NSColor(calibratedWhite: 0.98, alpha: 1)).cgColor
                    window.contentView = host
                    window.orderFront(nil)
                    RunLoop.current.run(until: Date().addingTimeInterval(0.1))
                    host.layoutSubtreeIfNeeded()
                    var buttons: [NSButton] = []
                    func walk(_ view: NSView) {
                        if let button = view as? NSButton { buttons.append(button) }
                        view.subviews.forEach(walk)
                    }
                    walk(host)
                    precondition(buttons.count == controls.count, "All navigation tabs must render")
                    precondition(buttons[0].state == .on, "Selected Deck tab must remain selected")
                    var titleY: CGFloat?
                    for button in buttons {
                        let cell = button.cell as! NSButtonCell
                        precondition(button.frame.minY >= 0 && button.frame.maxY <= height, "Navigation tab clipped by strip")
                        let title = cell.titleRect(forBounds: button.bounds).offsetBy(dx: 0, dy: button.frame.minY)
                        if let titleY { precondition(abs(title.minY - titleY) < 0.5, "Uneven tab title baseline") }
                        titleY = title.minY
                        precondition(button.bounds.contains(cell.titleRect(forBounds: button.bounds)), "Clipped tab label")
                        let measureFont = NSFont.systemFont(ofSize: fontSize, weight: .semibold)
                        let textWidth = (button.title as NSString).size(withAttributes: [.font: measureFont]).width
                        precondition(title.width >= textWidth - 0.5, "Larger text must fit without truncation")
                        precondition(button.frame.width >= 44 && button.frame.height >= 36, "Keep adequate Mac hit targets")
                        precondition(button.accessibilityIdentifier() == button.identifier!.rawValue, "Keep accessibility identifiers")
                        button.performClick(nil)
                    }
                    if let output = ProcessInfo.processInfo.environment["NAVIGATION_CAPTURE_DIR"],
                       let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                        host.cacheDisplay(in: host.bounds, to: bitmap)
                        if let data = bitmap.representation(using: .png, properties: [:]) {
                            try! data.write(to: URL(fileURLWithPath: output).appendingPathComponent("navigation-\(Int(width))-\(Int(fontSize))-\(dark ? "dark" : "light").png"))
                        }
                    }
                    window.orderOut(nil)
                }
            }
        }
        precondition(clicks == tabs.count * 8, "Native tab actions must remain wired")
        print("PASS: underlined unified Mac tabs, larger text, accessibility, clipping, baselines, selection and actions at narrow/wide widths in light/dark appearance")
    }
}
