#if DEBUG
import AppKit
import SwiftUI
import AmbulandoCore

/// `-AmbulandoMacVisualFoundationsCheck` (with `-AmbulandoMacThreadRegression -AmbulandoUITestFixture` on the isolated Debug
/// or Test app): the visual foundations in the real app. Requires Geist and Geist Mono to resolve from the bundle, then
/// renders the fixture window's own view hierarchy (no screen recording) in light and dark across the main sections, at
/// larger text sizes and at a narrow width, requires each bitmap to hold real content, and emits it as `SNAPSHOT_BASE64`.
extension MacThreadRegression {
    static func visualFoundationsCheck(_ window: NSWindow, model: AppModel) async throws {
        AmbFonts.ensureRegistered()
        for name in ["Geist-Regular", "Geist-SemiBold", "GeistMono-Regular"] {
            try require(NSFont(name: name, size: 13) != nil, "\(name) resolves from the app bundle")
        }
        let original = window.frame
        defer { UserDefaults.standard.removeObject(forKey: "appearance"); window.appearance = nil; window.setFrame(original, display: true); TextScale.shared.reset() }

        func snapshot(_ name: String) async throws {
            try await Task.sleep(for: .milliseconds(900))
            guard let view = window.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
                throw Failure(description: "Cannot render window")
            }
            view.cacheDisplay(in: view.bounds, to: rep)
            var colours = Set<Int>()
            for y in stride(from: 0, to: rep.pixelsHigh, by: 4) {
                for x in stride(from: 0, to: rep.pixelsWide, by: 4) {
                    guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                    colours.insert(Int(c.redComponent * 31) << 10 | Int(c.greenComponent * 31) << 5 | Int(c.blueComponent * 31))
                }
            }
            try require(colours.count >= 12, "\(name) renders real content (\(colours.count) colours)")
            guard let png = rep.representation(using: .png, properties: [:]) else { throw Failure(description: "Cannot encode \(name)") }
            print("SNAPSHOT_BASE64 \(name) \(png.base64EncodedString())"); fflush(stdout)
        }

        // The app's own Appearance setting (what `.preferredColorScheme` reads), so SwiftUI re-resolves every dynamic colour.
        let appearances: [(String, AppearancePreference)] = [("light", .light), ("dark", .dark)]
        for (label, appearance) in appearances {
            UserDefaults.standard.set(appearance.rawValue, forKey: "appearance")
            for mode in [AppMode.deck, .chat, .tasks, .docs, .files] {
                model.mode = mode
                try await snapshot("\(label)-\(mode.rawValue)")
            }
        }
        model.mode = .chat
        for (label, appearance) in appearances {
            UserDefaults.standard.set(appearance.rawValue, forKey: "appearance")
            TextScale.shared.reset()
            TextScale.shared.increase(); TextScale.shared.increase(); TextScale.shared.increase()
            try await snapshot("\(label)-chat-text130")
            TextScale.shared.increase(); TextScale.shared.increase()
            try await snapshot("\(label)-chat-text175")
            TextScale.shared.reset()
            TextScale.shared.decrease()
            try await snapshot("\(label)-chat-text85")
            TextScale.shared.reset()
            var frame = window.frame
            frame.size = NSSize(width: 760, height: 640)
            window.setFrame(frame, display: true)
            try await snapshot("\(label)-chat-narrow")
            window.setFrame(original, display: true)
        }
        print("PASS: visual foundations rendered (fonts, light/dark, sections, text sizes, narrow width)")
    }
}
#endif
