#if DEBUG
import AppKit
import AmbulandoCore

/// The focused thread's header menu (web `.thread-title-menu`) through the real AppKit menu: it sits with pin, full
/// screen and close, copies this thread's own reference and first message, and full screen still toggles.
extension MacThreadRegression {
    static func threadMenuCheck(_ window: NSWindow, model: AppModel) async throws {
        guard let focus = model.focusedThread, let workspace = model.selectedWorkspace, let store = model.store else {
            throw Failure(description: "Missing focused thread for the header menu")
        }
        for id in ["pin.toggle", "thread.focus.actions", "thread.focus.expand", "thread.focus.close"] {
            try require(find(window, id) != nil, "thread header shows " + id)
        }
        let record = try await store.reader.thread(workspaceId: workspace.id, id: focus.threadId)
        let rows = try await store.reader.threadMessages(workspaceId: workspace.id, threadId: focus.threadId, limit: 500)
        guard let channel = record?.channelId ?? focus.channelId,
              let rootId = record?.sourceMessageId ?? rows.first(where: { $0.threadSourceId == $0.id })?.id,
              let root = rows.first(where: { $0.id == rootId }) else {
            throw Failure(description: "Missing stored root for the header menu")
        }

        NSPasteboard.general.clearContents()
        try await menuAction(window, title: "Copy reference", button: "thread.focus.actions")
        let reference = "@[Chat thread](mention:chat:\(channel)#\(rootId))"
        try require(NSPasteboard.general.string(forType: .string) == reference, "thread menu copies this thread’s reference")
        try require(model.focusedThread == focus, "copying keeps the thread open")

        NSPasteboard.general.clearContents()
        try await menuAction(window, title: "Copy message", button: "thread.focus.actions")
        try require(NSPasteboard.general.string(forType: .string) == MentionCodec.plain(root.body), "Copy message copies the first message")

        // Rename thread: the menu opens the rename sheet; the same call the sheet makes updates the header and the stored title.
        try await menuAction(window, title: "Rename thread", button: "thread.focus.actions")
        for _ in 0..<10 where window.attachedSheet == nil { await settle() }
        guard let sheet = window.attachedSheet else { throw Failure(description: "Rename thread must open its sheet") }
        try require(find(sheet, "thread.rename.field") != nil, "the rename sheet has a title field")
        try await renameSheetLayoutCheck(sheet, parent: window)
        try press(window.attachedSheet ?? sheet, "thread.rename.cancel"); await settle()
        try require(window.attachedSheet == nil && model.focusedThread == focus, "Cancel closes the sheet and keeps the thread")
        let editBase = try await model.store?.reader.thread(workspaceId: workspace.id, id: focus.threadId)
        try await model.renameThread(focus.threadId, to: "Renamed from the Mac", in: workspace, originalTitle: editBase?.title, rowVersion: editBase?.rowVersion)
        await settle()
        let renamed = try await store.reader.thread(workspaceId: workspace.id, id: focus.threadId)
        try require(renamed?.title == "Renamed from the Mac", "the stored thread title follows the rename")
        try require(containsText(window, "Renamed from the Mac"), "the header shows the new title")
        print("THREAD_RENAME_PASS title=\(renamed?.title ?? "")")

        for _ in 0..<2 {
            try press(window, "thread.focus.expand"); await settle()
            try require(model.focusedThread == focus, "full screen keeps the thread")
        }
        print("THREAD_MENU_PASS thread=\(focus.threadId) ref=\(reference)")
    }

    /// The shared modal-form layout (docs/modal-forms.md) on the sheet from Pete's screenshot: sized to its content with no
    /// blank band, the label above a field spanning the sheet, Save disabled until the title changes, Escape closing it
    /// without saving. Light and dark captures are written for review.
    private static func renameSheetLayoutCheck(_ sheet: NSWindow, parent: NSWindow) async throws {
        guard let field = find(sheet, "thread.rename.field"), let save = find(sheet, "thread.rename.save"), let cancel = find(sheet, "thread.rename.cancel") else {
            throw Failure(description: "rename sheet controls")
        }
        let sheetFrame = sheet.frame, fieldFrame = frame(of: field), saveFrame = frame(of: save), cancelFrame = frame(of: cancel)
        print("RENAME_SHEET_FRAME sheet=\(sheetFrame.size) field=\(fieldFrame.size) save=\(saveFrame.size)")
        try require(sheetFrame.height <= 240, "the sheet is sized to its content (\(sheetFrame.height)pt tall)")
        try require(fieldFrame.width >= sheetFrame.width * 0.8, "the field spans the sheet under its label")
        try require(fieldFrame.minX - sheetFrame.minX >= 20 && sheetFrame.maxX - fieldFrame.maxX >= 20, "the field keeps its inset from the sheet edge")
        try require(containsText(sheet, "Thread title"), "the field has a visible label")
        try require(saveFrame.maxY <= fieldFrame.minY && cancelFrame.maxX <= saveFrame.minX, "Cancel then Save sit under the field, Save last")
        try require(!enabled(save), "Save is disabled while the title is unchanged")
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            NSApp.appearance = NSAppearance(named: appearance); await settle()
            try captureSheet(sheet, name: appearance == .aqua ? "rename-light" : "rename-dark")
        }
        NSApp.appearance = nil
        guard let editor = sheet.firstResponder as? NSTextView else { throw Failure(description: "the title field is focused when the sheet opens") }
        editor.selectAll(nil)
        editor.insertText("Edited in the sheet", replacementRange: editor.selectedRange())
        await settle()
        try require(enabled(save), "a changed title enables Save")
        try captureSheet(sheet, name: "rename-edited")
        guard let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                            windowNumber: sheet.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                                            isARepeat: false, keyCode: 53) else { throw Failure(description: "Escape event") }
        if !sheet.performKeyEquivalent(with: escape) { sheet.sendEvent(escape) }
        await settle()
        try require(parent.attachedSheet == nil, "Escape closes the sheet")
        try require(!containsText(parent, "Edited in the sheet"), "Escape does not save")
        try await menuAction(parent, title: "Rename thread", button: "thread.focus.actions")
        for _ in 0..<10 where parent.attachedSheet == nil { await settle() }
        guard parent.attachedSheet != nil else { throw Failure(description: "Rename thread reopens") }
        print("RENAME_SHEET_LAYOUT_PASS")
    }

    private static func enabled(_ node: NSObject) -> Bool {
        let selector = NSSelectorFromString("isAccessibilityEnabled")
        guard node.responds(to: selector) else { return true }
        typealias Enabled = @convention(c) (AnyObject, Selector) -> Bool
        return unsafeBitCast(node.method(for: selector), to: Enabled.self)(node, selector)
    }

    private static func captureSheet(_ sheet: NSWindow, name: String) throws {
        guard let view = sheet.contentView?.superview, let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            throw Failure(description: "sheet capture")
        }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else { throw Failure(description: "sheet capture encoding") }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ambulando-modal-forms", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(name + ".png")
        try png.write(to: url)
        print("SNAPSHOT_FILE \(name) \(url.path)")
    }
}
#endif
