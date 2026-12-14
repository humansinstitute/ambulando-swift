import Foundation
import Testing
@testable import AmbulandoCore

@Suite struct ScreeningRoomTests {
    let workspace = Fixtures.workspaceId
    let channel = Fixtures.channel1
    let projectID = UUID().uuidString.lowercased()
    let submission = UUID().uuidString.lowercased()
    let movie = UUID().uuidString.lowercased()
    let submitted = UUID().uuidString.lowercased()
    let latest = UUID().uuidString.lowercased()

    func file(_ id: String, channel: String = Fixtures.channel1) -> [String: Any] {
        ["workspace_id": workspace, "channel_id": channel, "id": id, "current_version_id": id == projectID ? submission : latest,
         "display_name": id == projectID ? "Review.screening.json" : "Movie.mp4",
         "content_type": id == projectID ? "application/json" : "video/mp4", "row_version": 1]
    }
    func manifest(channel: String = Fixtures.channel1, count: Int = 1) -> Data {
        Fixtures.json(["workspace_id": workspace, "channel_id": channel, "schema": "ambulando.screening.v1",
                       "title": "Review", "videos": Array(repeating: ["file_id": movie, "version_id": submitted, "title": "Movie"], count: count)])
    }
    func revision(_ id: String) -> [String: Any] {
        let bytes = id == submission ? manifest() : Data(id.utf8)
        return ["workspace_id": workspace, "file_id": id == submission ? projectID : movie, "id": id,
                "version_number": id == latest ? 2 : 1, "content_type": id == submission ? "application/json" : "video/mp4",
                "sha256_hex": SHA256Hex.of(bytes), "size_bytes": bytes.count]
    }

    @Test func validatesChannelIdentityCountAndUniqueness() throws {
        let source = try FileRecord(raw: Fixtures.json(file(projectID)))
        for invalid in [manifest(channel: Fixtures.channel2), manifest(count: 0), manifest(count: 2), manifest(count: 33)] {
            #expect(throws: ScreeningError.self) { try ScreeningProject(bytes: invalid, file: source, version: submission) }
        }
        let content = try ScreeningProject(bytes: manifest(), file: source, version: submission)
        #expect(content.films.first?.submitted == submitted)
        #expect(content.detail.isEmpty)
        let video = try FileRecord(raw: Fixtures.json(file(movie)))
        #expect(throws: ScreeningError.self) { try ScreeningCut(row: revision(submission), file: video, head: latest) }
        let cut = try ScreeningCut(row: revision(submitted), file: video, head: latest)
        #expect(throws: ScreeningError.self) { try cut.verify(Data(latest.utf8)) }
    }

    @Test func browsingReadsLocalFilesBeforeAnyNetworkWork() async throws {
        let h = try await WorkHarness.make()
        let otherFiles = try (0..<520).map { _ in try FileRecord(raw: Fixtures.json(file(UUID().uuidString.lowercased()))) }
        let source = try FileRecord(raw: Fixtures.json(file(projectID)))
        _ = try await h.store.writer.upsertFiles(workspaceId: workspace, otherFiles + [source])
        let before = h.transport.recorded.count
        #expect(try await h.store.reader.screeningFiles(workspaceId: workspace).map(\.id) == [projectID])
        #expect(try await h.store.reader.screeningFiles(workspaceId: Fixtures.workspaceId2).isEmpty)
        #expect(h.transport.recorded.count == before)
    }

    @Test func playExactHistoricalRevisionAndRejectChangedGrant() async throws {
        let h = try await WorkHarness.make()
        h.transport.setHandler { [self] request in
            let path = request.url!.path
            if path.hasSuffix("/files/" + projectID) { return (200, ["file": file(projectID)]) }
            if path.hasSuffix("/files/" + movie) { return (200, ["file": file(movie)]) }
            if path.hasSuffix(projectID + "/versions") {
                return (200, ["file_id": projectID, "current_version_id": submission, "versions": [revision(submission)]])
            }
            if path.hasSuffix(movie + "/versions") {
                return (200, ["file_id": movie, "current_version_id": latest, "versions": [revision(submitted), revision(latest)]])
            }
            if path.hasSuffix(submission + "/object") { return (200, manifest()) }
            if path.hasSuffix(submitted + "/object") { return (200, Data(submitted.utf8)) }
            return (404, [:])
        }
        let source = try FileRecord(raw: Fixtures.json(file(projectID)))
        let project = try await h.sync.screeningProject(h.connection, h.workspace, file: source)
        let film = try #require(project.films.first)
        let cuts = try await h.sync.screeningCuts(h.connection, h.workspace, project: project, film: film)
        #expect(cuts.map(\.id) == [latest, submitted])
        let cut = try #require(cuts.first { $0.id == film.submitted })
        let media = try await h.sync.screeningMedia(h.connection, h.workspace, project: project, film: film, cut: cut)
        #expect(try await media.read(4..<10) == Data(submitted.utf8).subdata(in: 4..<10))
        await #expect(throws: ScreeningError.self) { try await media.read(0..<50) }
        h.transport.setHandler { [self] request in
            if request.url!.path.hasSuffix(projectID) { return (200, ["file": file(projectID)]) }
            return (200, ["file": file(movie, channel: Fixtures.channel2)])
        }
        await #expect(throws: ScreeningError.self) {
            try await h.sync.screeningMedia(h.connection, h.workspace, project: project, film: film, cut: cut)
        }
        h.transport.setHandler { _ in (403, [:]) }
        await #expect(throws: (any Error).self) {
            try await h.sync.screeningMedia(h.connection, h.workspace, project: project, film: film, cut: cut)
        }
        #expect(h.transport.recorded.filter { $0.url?.path.hasSuffix(submitted + "/object") == true }.count == 1)
    }
}
