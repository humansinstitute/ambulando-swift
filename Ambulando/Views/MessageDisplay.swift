import AmbulandoCore
import Foundation
import SwiftUI

/// Display values of a message that are costly to derive (mention styling, attachment JSON, time label). They are
/// prepared off the main actor when a screen's snapshot loads and cached by message version, so row bodies, which
/// SwiftUI may evaluate many times while scrolling or sizing a list, only look them up.
struct MessageDisplay: Sendable {
    /// nil for plain text (no Markdown, mentions or links): rendered as verbatim `Text`, which skips Markdown parsing
    /// and attributed-string resolution, the dominant per-row cost when a channel opens.
    let blocks: [RenderBlock]?
    let preview: [RenderBlock]?
    let time: String
    let attachments: [MessageAttachment]
    let routineRun: RoutineRunLink?
}

/// Bounded, thread-safe memo shared by all chat screens. At the limit it evicts the least recently used message, one
/// at a time (it used to drop every entry, so the next screen re-derived all its rows at once); a new version of a
/// message replaces its older version.
final class MessageDisplayCache: @unchecked Sendable {
    static let shared = MessageDisplayCache()

    struct Key: Hashable, Sendable { let workspace: String; let id: String; let rowVersion: Int; let updatedAt: String; let day: Int }
    struct Record: Hashable, Sendable { let workspace: String; let id: String }
    private let entries: BoundedMemo<Key, Record, MessageDisplay>

    init(limit: Int = 3000) { entries = BoundedMemo(limit: limit) }

    private func key(_ m: MessageRecord, day: Int = ChatTime.dayStamp()) -> Key {
        Key(workspace: m.workspaceId, id: m.id, rowVersion: m.rowVersion, updatedAt: m.updatedAt, day: day)
    }

    func display(_ message: MessageRecord) -> MessageDisplay {
        let k = key(message)
        if let hit = entries.value(k) { return hit }
        let made = Self.make(message)
        entries.store(made, for: k, family: Record(workspace: message.workspaceId, id: message.id))
        return made
    }

    /// Called from snapshot loads (reader side, off the main actor).
    func prepare(_ messages: [MessageRecord]) {
        let day = ChatTime.dayStamp()
        let keyed = messages.map { (key($0, day: day), $0) }
        let missing = Set(entries.missing(keyed.map(\.0)))
        for (k, m) in keyed where missing.contains(k) {
            entries.store(Self.make(m), for: k, family: Record(workspace: m.workspaceId, id: m.id))
        }
    }

    var count: Int { entries.count }

    static func make(_ m: MessageRecord) -> MessageDisplay {
        let all = MessageAttachment.from(messageRaw: m.raw)
        var attachments = StorageMarkdown.standalone(all, body: m.body)
        // Inline links do not carry size or digest. Keep a verified download action for large attachments.
        for item in all where (item.sizeBytes ?? 0) > (8 << 20) && !attachments.contains(where: { $0.storageObjectId == item.storageObjectId }) {
            attachments.append(item)
        }
        let blocks = MessageText.blocks(m.body)
        return MessageDisplay(blocks: blocks, preview: MessagePreview.make(blocks, plain: m.body), time: ChatTime.label(m.createdAt), attachments: attachments, routineRun: RoutineRunLink(m))
    }
}

/// Message bodies as the web renders them: Markdown with line breaks, mentions and record references as typed runs.
enum MessageText {
    static func isPlain(_ body: String) -> Bool { MarkdownBlocks.isPlainText(body) }

    /// Display blocks, or nil when the body can be shown verbatim.
    static func blocks(_ body: String) -> [RenderBlock]? {
        isPlain(body) ? nil : MarkdownBlocks.parse(body)
    }

    private final class Entry { let blocks: [RenderBlock]?; init(_ blocks: [RenderBlock]?) { self.blocks = blocks } }
    nonisolated(unsafe) private static let memo: NSCache<NSString, Entry> = { let c = NSCache<NSString, Entry>(); c.countLimit = 500; return c }()

    /// `blocks(_:)` memoised by text, for views that render a body directly (task descriptions, comments, outbox rows).
    static func cachedBlocks(_ body: String) -> [RenderBlock]? {
        if let hit = memo.object(forKey: body as NSString) { return hit.blocks }
        let made = blocks(body)
        memo.setObject(Entry(made), forKey: body as NSString)
        return made
    }
}

/// Estimate wrapping once per message revision. Keep tables, lists and code intact.
enum MessagePreview {
    static func make(_ blocks: [RenderBlock]?, plain: String) -> [RenderBlock]? {
        #if os(macOS)
        let width = 84
        #else
        let width = 44
        #endif
        if blocks == nil && plain.utf8.count < 21 { return nil }
        let source = blocks ?? [.paragraph(runs: [InlineRun(text: plain)])]
        var remaining = 20 * width
        var preview = [RenderBlock]()
        for block in source {
            switch block {
            case .paragraph(let runs), .heading(_, let runs):
                var visible = [InlineRun]()
                for var run in runs {
                    var end = run.text.startIndex
                    while end < run.text.endIndex && remaining > 0 {
                        remaining -= run.text[end].isNewline ? width : 1
                        run.text.formIndex(after: &end)
                    }
                    if end != run.text.endIndex {
                        if !preview.isEmpty { return preview }
                        run.text = String(run.text[..<end])
                        visible.append(run)
                        return [.paragraph(runs: visible)]
                    }
                    visible.append(run)
                }
                remaining -= width
            case .list(_, _, let items): remaining -= items.count * width
            case .code(_, let text): remaining -= (text.prefix(2000).filter(\.isNewline).count + 1) * width
            case .table(let rows): remaining -= rows.count * width
            case .quote(let children): remaining -= children.count * width
            default: remaining -= width
            }
            if remaining < 0 && !preview.isEmpty { return preview }
            preview.append(block)
            if remaining <= 0 { break }
        }
        return preview.count < source.count ? preview : nil
    }
}
