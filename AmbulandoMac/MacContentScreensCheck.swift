#if DEBUG
import AppKit
import AmbulandoCore

extension MacThreadRegression {
    private static func allViews(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(allViews) }

    private static func textField(_ window: NSWindow, placeholder: String) throws -> NSTextField {
        let fields = allViews(window.contentView!).compactMap { $0 as? NSTextField }
        guard let field = fields.first(where: { $0.placeholderString == placeholder || $0.placeholderAttributedString?.string == placeholder }) else {
            throw Failure(description: "Missing text field: \(placeholder)")
        }
        return field
    }

    /// Types into a SwiftUI text field the way a person would: focus it, replace its text in the field editor.
    private static func enter(_ window: NSWindow, placeholder: String, _ text: String) async throws {
        let field = try textField(window, placeholder: placeholder)
        window.makeFirstResponder(field)
        await settle()
        guard let editor = field.currentEditor() as? NSTextView else { throw Failure(description: "No field editor for \(placeholder)") }
        editor.selectAll(nil)
        editor.insertText(text, replacementRange: editor.selectedRange())
        await settle()
    }

    private static func labelled(_ object: Any, title: String, depth: Int = 0) -> NSObject? {
        guard depth < 60 else { return nil }
        for key in ["AXTitle", "AXDescription"] where value(object, key) as? String == title && value(object, "AXRole") as? String == "AXButton" {
            return object as? NSObject
        }
        for child in children(object) { if let match = labelled(child, title: title, depth: depth + 1) { return match } }
        return nil
    }

    /// Screen-space vertical order of two controls (true when `a` is above `b`).
    private static func above(_ window: NSWindow, _ a: String, _ b: String) throws -> Bool {
        guard let x = find(window, a), let y = find(window, b) else { throw Failure(description: "Missing row \(a) or \(b)") }
        return frame(of: x).midY > frame(of: y).midY
    }

    private static func setPreference(_ key: String, _ value: String, model: AppModel, workspace: WorkspaceRecord) {
        let preferenceKey = "\(model.connection?.id ?? "")/\(workspace.appNpub)/\(workspace.id)/\(model.identity.npub ?? "")"
        UserDefaults.standard.set(String(decoding: (try? JSONSerialization.data(withJSONObject: [preferenceKey: value])) ?? Data(), as: UTF8.self), forKey: key)
    }

    private static func capture(_ window: NSWindow, _ name: String) async throws {
        try await Task.sleep(for: .milliseconds(700))
        guard let view = window.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { throw Failure(description: "Cannot render \(name)") }
        view.cacheDisplay(in: view.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else { throw Failure(description: "Cannot encode \(name)") }
        print("SNAPSHOT_BASE64 \(name) \(png.base64EncodedString())"); fflush(stdout)
    }

    /// `-AmbulandoMacContentScreensCheck` (with `-AmbulandoMacThreadRegression -AmbulandoUITestFixture -AmbulandoFixtureArtefacts` on the
    /// isolated Test app): the Mac Tasks, Files and Docs tables, the compact composer, the task and file screens, with real
    /// AX presses, native field-editor edits, window resizes, light/dark and 175% text snapshots. Synthetic Tower only.
    static func contentScreensCheck(_ window: NSWindow, model: AppModel) async throws {
        try require(Bundle.main.bundleIdentifier == "studio.otherstuff.ambulando.mac.test", "isolated synthetic app")
        guard let fixture = model.fixture, let store = model.store, let workspace = model.selectedWorkspace else { throw Failure(description: "Missing sample environment") }
        let original = window.frame
        defer {
            UserDefaults.standard.removeObject(forKey: "appearance"); window.setFrame(original, display: true); TextScale.shared.reset()
            for key in ["tasks.list.group.v1", "tasks.list.sort.v1", "files.list.group.v1", "docs.list.group.v1"] { UserDefaults.standard.removeObject(forKey: key) }
        }
        window.setContentSize(NSSize(width: 1360, height: 860)); await settle()
        model.selectContext(.home)

        // MARK: Pure table logic
        let tasks = try await store.reader.tasks(workspaceId: workspace.id, context: .home)
        let names = try await store.reader.people(workspaceId: workspace.id).names
        let tasksSnapshot = TasksSnapshot(rows: tasks.map { TaskRow(task: $0, writes: []) }, choice: try await scopeChoice(store, workspace.id), names: names)
        func titles(_ groups: [MacTaskGroup]) -> [String] { groups.flatMap(\.rows).map(\.title) }
        let byState = MacTaskTable.groups(tasksSnapshot, query: "", sort: .updated, grouping: .status, me: nil)
        try require(byState.first?.kind == .status && byState.contains { $0.state == .inProgress }, "status groups carry their status")
        let sizeRows = MacTaskTable.groups(tasksSnapshot, query: "", sort: .size, grouping: .none, me: nil).flatMap(\.rows)
        let ranks = sizeRows.map { MacTaskTable.sizeRank($0.priority) }
        try require(ranks == ranks.sorted() && Set(ranks).count >= 2, "Size sort puts Rock before Pebble before Sand: \(sizeRows.map(\.title))")
        let byTitle = titles(MacTaskTable.groups(tasksSnapshot, query: "", sort: .title, grouping: .none, me: nil))
        try require(byTitle == byTitle.sorted { $0.localizedStandardCompare($1) == .orderedAscending }, "Title sort is alphabetical")
        try require(titles(MacTaskTable.groups(tasksSnapshot, query: "inbox", sort: .updated, grouping: .none, me: nil)) == ["Review the native inbox"], "search matches titles")
        try require(titles(MacTaskTable.groups(tasksSnapshot, query: "white backing", sort: .updated, grouping: .none, me: nil)) == ["Passage mark spacing"], "search matches descriptions")
        let sized = tasksSnapshot.rows.first { $0.title == "Dark mode contrast pass" }!
        let sizeIntent = try require(sized.sizeIntent("rock"), "size change intent")
        try require(sizeIntent.kind == .taskPatch && sizeIntent.payload["base_row_version"] as? Int == sized.task.rowVersion, "size change is version-checked")
        try require((sizeIntent.payload["patch"] as? [String: String]) == ["priority": "rock"], "size change patches the wire priority field")
        try require(sized.sizeIntent(sized.priority) == nil && sized.assignIntent(sized.assignee) == nil, "unchanged values make no write")
        let assign = try require(sized.assignIntent(FixtureTower.ana), "assign intent")
        try require(assign.kind == .taskAssign && assign.payload["base_row_version"] as? Int == sized.task.rowVersion, "assignment is version-checked")
        let agentless = TaskBoardAction.ready.intent(for: sized.task, agent: nil)
        try require(agentless == nil, "Ready without a default agent makes no write")

        // MARK: Tasks table
        try await goSection(window, "tasks")
        try await waitFor(window, "task.Review the native inbox", "sample task row")
        for id in ["tasks.search", "tasks.sort", "tasks.group", "tasks.selectAll", "tasks.layout", "tasks.new", "table.group.toggle.in_progress", "table.group.toggle.blocked"] {
            try require(find(window, id) != nil, "task table shows \(id)")
        }
        try require(find(window, "task.select.Review the native inbox") != nil, "rows have tick boxes")
        try snapshot(window, model: model, name: "tasks-table-status")
        try press(window, "table.group.toggle.in_progress"); await settle()
        try require(find(window, "task.Write release notes for build 3") == nil, "a folded group hides its rows")
        try press(window, "table.group.toggle.in_progress"); await settle()
        try require(find(window, "task.Write release notes for build 3") != nil, "unfolding shows them again")

        setPreference("tasks.list.group.v1", "none", model: model, workspace: workspace); await settle()
        try press(window, "tasks.sort.title"); await settle()
        try require(try above(window, "task.Archive old sync notes", "task.Passage mark spacing"), "sorting by title orders rows")
        try press(window, "tasks.sort.size"); await settle()
        try require(try above(window, "task.Review the native inbox", "task.Write release notes for build 3") && (try above(window, "task.Write release notes for build 3", "task.Dark mode contrast pass")), "sorting by size puts Rock above Pebble above Sand")
        try snapshot(window, model: model, name: "tasks-table-size")

        // Ticking, select all, clear.
        try press(window, "task.select.Dark mode contrast pass"); await settle()
        try require(find(window, "tasks.bulk") != nil && find(window, "tasks.bulk.status") != nil && find(window, "tasks.bulk.assignee") != nil
                    && find(window, "tasks.bulk.size") != nil && find(window, "tasks.actions") != nil && find(window, "tasks.bulk.archive") != nil, "ticking shows the bulk bar with every action")
        try snapshot(window, model: model, name: "tasks-bulk-bar")
        try press(window, "tasks.selectAll"); await settle()
        try press(window, "tasks.bulk.clear"); await settle()
        try require(find(window, "tasks.bulk") == nil, "clearing hides the bulk bar")

        // Destructive archive asks first, then queues the board's archive for the ticked task only.
        try press(window, "task.select.Dark mode contrast pass"); await settle()
        try press(window, "tasks.bulk.archive"); await settle()
        let dialog = window.attachedSheet ?? window
        guard let confirm = labelled(dialog, title: "Archive selected") else { throw Failure(description: "Archive did not ask for confirmation") }
        let darkId = try requiredTaskId("Dark mode contrast pass", tasks)
        try require(fixture.tower.work.task(darkId)?["state"] as? String == "new", "nothing archived before confirmation")
        let pressSelector = NSSelectorFromString("accessibilityPerformPress")
        typealias Action = @convention(c) (AnyObject, Selector) -> Bool
        _ = unsafeBitCast(confirm.method(for: pressSelector), to: Action.self)(confirm, pressSelector)
        for _ in 0..<30 where fixture.tower.work.task(darkId)?["state"] as? String == "new" { try? await Task.sleep(for: .milliseconds(300)) }
        try require(["archive", "archived"].contains(fixture.tower.work.task(darkId)?["state"] as? String ?? ""), "confirmed archive reached Tower: \(String(describing: fixture.tower.work.task(darkId)?["state"]))")
        try require(fixture.tower.work.task(try requiredTaskId("Passage mark spacing", tasks))?["state"] as? String == "ready", "other tasks are untouched")
        setPreference("tasks.list.group.v1", "status", model: model, workspace: workspace); await settle()

        // MARK: Composer
        try press(window, "tasks.new"); await settle()
        try await waitFor(window, "newtask.title", "compact composer")
        for id in ["newtask.status", "newtask.size", "newtask.assignee", "newtask.channel", "newtask.more", "newtask.add", "newtask.cancel"] {
            try require(find(window.attachedSheet ?? window, id) != nil, "composer shows \(id)")
        }
        try snapshot(window, model: model, name: "task-composer")
        let sheet = window.attachedSheet ?? window
        try await enter(sheet, placeholder: "Task title", "Content screens check")
        try press(sheet, "newtask.add"); await settle(); await settle()
        var created: TaskRecord?
        for _ in 0..<30 where created == nil {
            created = try await store.reader.tasks(workspaceId: workspace.id, context: .home).first { $0.title == "Content screens check" }
            if created == nil { try? await Task.sleep(for: .milliseconds(300)) }
        }
        guard let created else { throw Failure(description: "Composer did not create the task") }
        try require(created.state == "new" && created.priority == "sand" && created.description == nil && created.assignedToNpub == nil, "composer writes the default payload")
        try require(window.attachedSheet == nil, "composer closes after Create")

        // MARK: Task screen
        try press(window, "task.Review the native inbox"); await settle()
        try await waitFor(window, "task.title", "task screen")
        try require(find(window, "task.rail") != nil, "wide window shows the properties rail")
        for id in ["task.state", "task.priority", "task.assignee", "task.description", "task.subtasks.add", "comment.field", "comment.send"] {
            try require(find(window, id) != nil, "task screen keeps \(id)")
        }
        try snapshot(window, model: model, name: "task-screen-wide")
        window.setContentSize(NSSize(width: 1040, height: 800)); await settle()
        try require(find(window, "task.rail") == nil && find(window, "task.state") != nil, "narrow window folds the rail into a grid")
        try snapshot(window, model: model, name: "task-screen-narrow")
        window.setContentSize(NSSize(width: 1360, height: 860)); await settle()
        let reviewId = try requiredTaskId("Review the native inbox", tasks)
        try await enter(window, placeholder: "Task title", "Review the native inbox (edited)")
        window.makeFirstResponder(nil); await settle(); await settle()
        for _ in 0..<30 where fixture.tower.work.task(reviewId)?["title"] as? String != "Review the native inbox (edited)" { try? await Task.sleep(for: .milliseconds(300)) }
        try require(fixture.tower.work.task(reviewId)?["title"] as? String == "Review the native inbox (edited)", "inline title edit reached Tower through the version-checked patch")
        try press(window, "task.description"); await settle()
        try await waitFor(window, "edittask.description", "inline description editor")
        guard let editor = allViews(window.contentView!).compactMap({ $0 as? NSTextView }).first else { throw Failure(description: "No description editor") }
        window.makeFirstResponder(editor); editor.selectAll(nil); editor.insertText("Edited inline.", replacementRange: editor.selectedRange()); await settle()
        try press(window, "edittask.save"); await settle()
        for _ in 0..<30 where fixture.tower.work.task(reviewId)?["description"] as? String != "Edited inline." { try? await Task.sleep(for: .milliseconds(300)) }
        try require(fixture.tower.work.task(reviewId)?["description"] as? String == "Edited inline.", "inline description edit reached Tower")
        // Comments keep mentions: the picker opens in the task screen's composer, the pick is canonical, and Send reaches Tower.
        let boxes = allViews(window.contentView!).compactMap { $0 as? NSTextView }
        guard let box = boxes.last else { throw Failure(description: "No comment composer") }
        window.makeFirstResponder(box)
        box.insertText("Please check @ric", replacementRange: box.selectedRange()); await settle()
        try await waitFor(window, "mention.rick", "actor picker in the task screen", seconds: 8)
        try click(window, "mention.rick"); await settle()
        let actor = Mention(type: .agent, npub: FixtureTower.rick, label: "rick")
        try require(box.string.contains(actor.token), "picked mention is the canonical token: \(box.string)")
        try press(window, "comment.send"); await settle()
        for _ in 0..<30 where !fixture.tower.work.taskComments(reviewId).contains(where: { ($0["body"] as? String)?.contains(actor.token) == true }) { try? await Task.sleep(for: .milliseconds(300)) }
        guard let sent = fixture.tower.work.taskComments(reviewId).first(where: { ($0["body"] as? String)?.contains(actor.token) == true }) else { throw Failure(description: "Comment did not reach Tower") }
        try require((sent["metadata"] as? [String: Any])?["mentions"] as? [[String: String]] == [actor.requestObject], "comment keeps the exact selected npub and actor type")
        try press(window, "task.subtasks.add"); await settle()
        try await waitFor(window, "newtask.title", "subtask composer")
        try require(find(window.attachedSheet ?? window, "newtask.channel") != nil, "subtask composer opens")
        try press(window.attachedSheet ?? window, "newtask.cancel"); await settle()

        // MARK: Files
        model.selectContext(.home)
        try await goSection(window, "files")
        try await waitFor(window, "file.sync-results.txt", "file row")
        for id in ["files.search", "files.sort", "files.group", "files.upload", "files.sort.name", "folder.Reports", "file.palette.png"] {
            try require(find(window, id) != nil, "file table shows \(id)")
        }
        try snapshot(window, model: model, name: "files-table")
        try press(window, "folder.Reports"); await settle()
        try require(find(window, "file.q3-summary.csv") != nil, "a folder opens in place")
        try press(window, "file.sync-results.txt"); await settle()
        try await waitFor(window, "file.name", "file screen")
        try await waitFor(window, "file.previewView", "inline text preview", seconds: 20)
        for id in ["file.download", "file.preview", "file.saveAs", "file.openExternally"] { try require(find(window, id) != nil, "file screen keeps \(id)") }
        try snapshot(window, model: model, name: "file-screen-text")
        try press(window, "file.download")
        try await waitFor(window, "file.saved", "download completion", seconds: 20)
        if let saved = find(window, "file.saved") { print("SAVED_LABEL \(value(saved, "AXValue") ?? "")") }
        let downloads = try FileManager.default.url(for: .downloadsDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
        let savedCopy = downloads.appendingPathComponent("sync-results.txt")
        try require(try Data(contentsOf: savedCopy) == Data("Sync storm: 20,000 rows, no dropped keystrokes.\n".utf8), "Download saved the exact bytes")
        try? FileManager.default.removeItem(at: savedCopy)
        // A File screen hides the section strip by design (macFocusedArtefact), so go back as Back does.
        model.popToRoot(.files); await settle()
        try await waitFor(window, "file.palette.png", "file list after Back")
        try press(window, "file.palette.png"); await settle()
        try await waitFor(window, "file.previewView", "inline image preview", seconds: 20)
        try snapshot(window, model: model, name: "file-screen-image")

        // MARK: Docs (mixed artefacts)
        model.popToRoot(.files); await settle()
        model.selectContext(.home)
        try await goSection(window, "docs")
        try await waitFor(window, "doc.Native app plan", "document row")
        for id in ["docs.search", "artefacts.type", "docs.sort", "docs.group", "docs.new", "doc.Theme notes (Markdown)"] {
            try require(find(window, id) != nil, "docs table shows \(id)")
        }
        let artefacts = try await store.reader.files(workspaceId: workspace.id, context: .home).filter { ArtefactType.file($0) != nil }
        try require(artefacts.count >= 2, "fixture has whiteboard and HTML artefacts")
        for file in artefacts { try require(find(window, "artefact.\(file.id)") != nil, "the table lists artefact \(file.displayName)") }
        try snapshot(window, model: model, name: "docs-table")
        try press(window, "doc.Native app plan"); await settle()
        await settle()
        if case .doc? = model.docsPath.last {} else { throw Failure(description: "A document row opens the document route, not an artefact screen: \(String(describing: model.docsPath.last))") }

        // MARK: Snapshots: dark, large text, narrow
        for mode in [AppMode.tasks, .files, .docs] { model.popToRoot(mode) }
        await settle()
        for (label, mode) in [("dark", "dark"), ("light", "light")] {
            UserDefaults.standard.set(mode, forKey: "appearance")
            for (section, ready) in [("tasks", "task.Review the native inbox (edited)"), ("files", "file.palette.png"), ("docs", "doc.Native app plan")] {
                model.selectContext(.home)
                try await goSection(window, section)
                if find(window, ready) == nil { try await goSection(window, section) }
                try await capture(window, "\(label)-\(section)")
                TextScale.shared.reset(); for _ in 0..<5 { TextScale.shared.increase() }
                try await capture(window, "\(label)-\(section)-text175")
                window.setContentSize(NSSize(width: 820, height: 760)); try await capture(window, "\(label)-\(section)-text175-narrow")
                TextScale.shared.reset()
                try await capture(window, "\(label)-\(section)-narrow")
                window.setContentSize(NSSize(width: 1360, height: 860)); await settle()
            }
        }
        print("PASS: content-screen tables, composer, task and file screens")
    }

    /// Opens a sidebar section with a real click, waiting for its control (a detail screen can briefly rebuild the tree).
    private static func goSection(_ window: NSWindow, _ name: String) async throws {
        try await waitFor(window, "section.\(name)", "section \(name)", seconds: 10)
        try click(window, "section.\(name)"); await settle()
    }

    private static func requiredTaskId(_ title: String, _ tasks: [TaskRecord]) throws -> String {
        guard let id = tasks.first(where: { $0.title == title })?.id else { throw Failure(description: "Missing sample task \(title)") }
        return id
    }

    @discardableResult
    private static func require<T>(_ value: T?, _ message: String) throws -> T {
        guard let value else { throw Failure(description: message) }
        return value
    }
}
#endif
