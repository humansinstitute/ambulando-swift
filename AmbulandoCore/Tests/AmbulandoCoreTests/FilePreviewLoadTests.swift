import Foundation
import Testing
@testable import AmbulandoCore

@MainActor
struct FilePreviewLoadTests {
    private func file(_ revision: Int) throws -> FileRecord {
        let id = "00000000-0000-4000-8000-000000000001"
        return try FileRecord(raw: JSONSerialization.data(withJSONObject: [
            "workspace_id": id, "id": id, "channel_id": id, "row_version": revision
        ]))
    }

    @Test func retainedViewRetriesAndIgnoresLateSuccess() async throws {
        let preview = FilePreviewLoad()
        let record = try file(1)
        let started = AsyncStream<Void>.makeStream()
        var iterator = started.stream.makeAsyncIterator()
        var finish: CheckedContinuation<URL, Never>?
        #expect(preview.select(record))
        preview.fetch { _ in
            await withCheckedContinuation {
                finish = $0
                started.continuation.yield()
            }
        }
        let old = try #require(preview.task)
        _ = await iterator.next()
        preview.reset()
        #expect(!preview.loading)
        #expect(preview.select(record))
        let current = URL(fileURLWithPath: "/current")
        let release = AsyncStream<Void>.makeStream()
        preview.fetch { _ in
            for await _ in release.stream { break }
            return current
        }
        #expect(!preview.select(record))
        preview.fetch { _ in Issue.record("Duplicate load"); return current }
        finish?.resume(returning: URL(fileURLWithPath: "/stale"))
        await old.value
        #expect(preview.loading)
        #expect(preview.url == nil)
        release.continuation.finish()
        await preview.task?.value
        #expect(preview.url == current)
        #expect(!preview.loading)
    }

    @Test func replacementRejectsLateErrorAndAllowsRetry() async throws {
        let preview = FilePreviewLoad()
        let first = try file(1), second = try file(2)
        #expect(preview.select(first))
        preview.fetch { _ in
            #expect(preview.select(second))
            throw URLError(.cancelled)
        }
        await preview.task?.value
        #expect(preview.error == nil)
        #expect(!preview.loading)
        preview.fetch { _ in throw URLError(.notConnectedToInternet) }
        await preview.task?.value
        #expect(preview.error != nil)
        let url = URL(fileURLWithPath: "/retry")
        preview.fetch { file in
            #expect(file == second)
            return url
        }
        await preview.task?.value
        #expect(preview.url == url)
        #expect(preview.error == nil)
    }
}
