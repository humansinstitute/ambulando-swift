import Foundation
import XCTest
@testable import AmbulandoCore

/// Opt-in actual HTTP/Postgres/provider evidence. All identities and processes belong to this test.
final class FreshCoreLiveTests: XCTestCase {
    func testActualInstallDomainRowsPrivateProviderAndSameBuildUpgrade() async throws {
        guard let root = ProcessInfo.processInfo.environment["FRESH_SWIFT_FIXTURE_ROOT"] else { throw XCTSkip("Requires an explicitly owned isolated fresh-core fixture source directory") }
        let fixture = URL(fileURLWithPath: root)
        guard fixture.lastPathComponent == "fresh-swift-fixture", FileManager.default.fileExists(atPath: fixture.appendingPathComponent("fixture.ts").path),
              !FileManager.default.fileExists(atPath: fixture.appendingPathComponent("private/state.json").path) else { throw FreshCoreError("fixture_not_isolated") }
        let identity = try await makeIdentity()
        guard let owner = NostrKeys.npub(publicKeyHex: try await identity.publicKeyHex()) else { throw FreshCoreError("fixture_owner_invalid") }
        let executable = ProcessInfo.processInfo.environment["PATH", default: ""].split(separator: ":").map { String($0) + "/bun" }.first { FileManager.default.isExecutableFile(atPath: $0) }
        guard let executable else { throw FreshCoreError("fixture_bun_missing") }
        let process = Process(); process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = [fixture.appendingPathComponent("fixture.ts").path, "start"]
        var environment = ProcessInfo.processInfo.environment
        environment["OWNER_NPUB"] = owner; environment["FRESH_CORE_FIXTURE_OBJECTS"] = "1"
        process.environment = environment
        let log = fixture.appendingPathComponent("swift-fixture-process.log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        let output = try FileHandle(forWritingTo: log); process.standardOutput = output; process.standardError = output
        try process.run()
        defer {
            let stop = Process(); stop.executableURL = process.executableURL; stop.arguments = [fixture.appendingPathComponent("fixture.ts").path, "stop"]
            stop.standardOutput = FileHandle.nullDevice; stop.standardError = output
            try? stop.run(); stop.waitUntilExit()
            if process.isRunning { process.terminate(); process.waitUntilExit() }
            try? output.close()
        }
        var ready: CoreJSON?
        for _ in 0..<300 {
            if let data = try? Data(contentsOf: fixture.appendingPathComponent("ready.json")), let value = try? CoreJSON.parse(data), value["pid"]?.number == Int64(process.processIdentifier) { ready = value; break }
            if !process.isRunning { throw FreshCoreError("fixture_start_failed") }
            try await Task.sleep(for: .milliseconds(200))
        }
        guard let ready, let port = ready["port"]?.number, let service = ready["service_npub"]?.text else { throw FreshCoreError("fixture_start_timeout") }
        XCTAssertEqual(ready["object_provider_ready"]?.flag, true)
        let transport = FreshFixtureSocketTransport(port: Int(port))
        let origin = try TowerOrigin("https://fresh.example")
        let backendBoundary = try CoreBackendBoundary(origin: origin, signerNpub: owner, serviceNpub: service)
        let backend = try CoreBackendClient(client: TowerClient(origin: origin, transport: transport, signer: identity), boundary: backendBoundary) { backendBoundary }
        let schema = try CoreApplicationSchema.bundled()
        XCTAssertEqual(schema.sha256, CoreApplicationSchema.bundledSHA256)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("swift-core-live-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try LocalStore(directory: directory)
        let intent = try CoreWorkspaceCreateIntent(boundary: backendBoundary, name: "Swift isolated workspace")
        let workspace = try await backend.createWorkspace(intent)
        let connection = try await store.writer.saveConnection(ConnectionRecord(origin: origin, signerNpub: owner, towerNpub: service))
        let record = WorkspaceRecord(id: workspace.id, appNpub: schema.appNpub, label: workspace.name, slug: nil, towerBaseURL: origin.description, role: "owner", ownerNpub: owner, raw: Data())
        let boundary = try WorkspaceBoundary(connection: connection, workspace: record)
        let api = try CoreInstallationClient(backend: backend, boundary: boundary) { boundary }
        let install = CoreInstallationController(api: api, store: SQLiteCoreInstallationStore(store: store))
        let review = try await install.prepare(manifest: schema.manifest, sha256: schema.sha256)
        try await install.approve(reviewedApprovalSha256: review.approvalSha256)
        let app = try CoreApplicationClient(backend: backend, boundary: boundary, schema: schema) { boundary }
        try await app.validateInstallation()
        let operations = CoreNativeOperations(app: app, store: store)
        let emptyCommentary = try await app.send("POST", "/tables/agent_activity_commentary/query", .object(["where": .array([.object(["column": .string("activity_id"), "op": .string("eq"), "value": .string(UUID().uuidString.lowercased())]), .object(["column": .string("sequence"), "op": .string("gt"), "value": .string("0")]), .object(["column": .string("sequence"), "op": .string("lte"), "value": .string("4")])]), "order": .array([.object(["column": .string("sequence"), "direction": .string("asc")])]), "limit": .integer(2), "after": .null]))
        XCTAssertEqual(emptyCommentary["rows"]?.values?.count, 0)

        func uuid() -> String { UUID().uuidString.lowercased() }
        let scope = uuid(), channel = uuid(), task = uuid(), thread = uuid(), message = uuid()
        _ = try await operations.createScope(id: scope, name: "Scope", mutationId: uuid())
        _ = try await operations.createChannel(id: channel, name: "Chat", scopeId: scope, mutationId: uuid())
        _ = try await operations.createTask(id: task, channelId: channel, title: "Swift task", mutationId: uuid())
        _ = try await operations.sendMessage(id: message, threadId: thread, channelId: channel, body: "Actual Swift signed message", mutationId: uuid(), root: true, createdAt: Int(Date().timeIntervalSince1970))
        let read = try await app.read(table: "messages", key: message)
        XCTAssertEqual(read.row["body"]?.text, "Actual Swift signed message")
        // Exercise existing native callers through the fresh adapter, without any typed network route.
        let nativeClient = TowerClient(origin: origin, transport: FreshCoreTransport(app: app, store: store), signer: identity)
        let nativeAPI = TowerAPI(client: nativeClient)
        let nativeScopes = try await nativeAPI.scopes(workspaceId: workspace.id, appNpub: schema.appNpub)
        XCTAssertEqual(nativeScopes.first?.id, scope)
        let nativeChannels = try await nativeAPI.channels(workspaceId: workspace.id, scopeId: scope, appNpub: schema.appNpub)
        XCTAssertEqual(nativeChannels.first?.id, channel)
        let outboxId = uuid()
        let sourceProof = try await MessageInstructionSignature.sign(body: "From native outbox", workspaceId: workspace.id, channelId: channel, threadId: nil, signer: identity)
        let nativeRequest = try JSONSerialization.data(withJSONObject: ["body": "From native outbox", "client_request_id": outboxId, "create_thread": true, "message_signature": sourceProof.requestObject], options: [.sortedKeys])
        let nativeReceipt = try await nativeClient.request(method: "POST", path: "/api/v4/flightdeck-pg/workspaces/\(workspace.id)/channels/\(channel)/messages", appNpub: schema.appNpub, jsonBody: nativeRequest)
        XCTAssertNotNil(try CoreJSON.parse(nativeReceipt)["message"]?["id"]?.text)
        let nativeMessages = try await nativeAPI.messagesPage(workspaceId: workspace.id, appNpub: schema.appNpub, channelId: channel, cursor: nil)
        XCTAssertEqual(nativeMessages.messages.count, 2)
        // Actual provider bytes start at an actor-private row and publish only with the canonical head CAS.
        let doc = uuid(), upload = uuid(), uploadMutation = uuid(), version = uuid()
        let body = Data("# Actual Swift document\nExact UTF-8 body 🦉".utf8)
        let docInsert = try operations.insert("docs", id: doc, data: ["title": .string("Swift document"), "content_type": .string("text/markdown"), "sha256_hex": .string(SHA256Hex.of(body)), "size_bytes": .string(String(body.count)), "content_state": .string("uploading")], container: channel)
        _ = try await operations.mutations.transact(intentId: uuid(), input: docInsert) { [docInsert] }
        let uploadInsert = try operations.insert("private_document_uploads", id: upload, data: ["doc_id": .string(doc), "client_mutation_id": .string(uploadMutation), "content_type": .string("text/markdown"), "sha256_hex": .string(SHA256Hex.of(body)), "size_bytes": .string(String(body.count)), "file_name": .string("body.md"), "content_state": .string("uploading")])
        _ = try await operations.mutations.transact(intentId: uuid(), input: uploadInsert) { [uploadInsert] }
        let prepared = try await app.stagePrivateObject(table: "private_document_uploads", key: upload, mutationId: uploadMutation, bytes: body, fileName: "body.md", contentType: "text/markdown")
        let object = try XCTUnwrap(prepared["object_id"]?.text)
        let privateBytes = try await app.object(table: "private_document_uploads", key: upload, objectId: object, sha256: SHA256Hex.of(body), size: body.count)
        XCTAssertEqual(privateBytes, body)
        _ = try await operations.patch(table: "private_document_uploads", id: upload, data: ["storage_object_id": .string(object), "content_state": .string("ready")], expectedVersion: "1", mutationId: uuid())
        let lease = try await app.acquireEditSession(table: "docs", key: doc, editorSessionId: uuid(), mutationId: uuid())
        _ = try await operations.publishDocument(id: doc, channelId: channel, privateUploadId: upload, objectId: object, versionId: version, expectedVersion: "1", title: "Swift document", bytes: body, mutationId: uuid(), session: lease)
        let publishedBytes = try await app.object(table: "docs", key: doc, objectId: object, sha256: SHA256Hex.of(body), size: body.count)
        XCTAssertEqual(publishedBytes, body)
        let nativeBody = try await nativeAPI.docBody(workspaceId: workspace.id, appNpub: schema.appNpub, docId: doc)
        XCTAssertEqual(nativeBody.body.bytes, body)
        try await app.releaseEditSession(table: "docs", key: doc, session: lease, mutationId: uuid())
        let nativeService = CoreDocumentService(app: app, store: store)
        let nativeSaver = DocumentSaver(store: store, identity: identity, transport: FreshCoreTransport(app: app, store: store), freshDocuments: nativeService)
        let editedBytes = Data("# Native saver roundtrip\nExact saved page".utf8)
        let nativeDraft = DocDraft(connectionId: connection.id, workspaceId: workspace.id, docId: doc, title: "Native saved document", body: editedBytes,
            contentType: "text/markdown", baseRowVersion: nativeBody.doc.rowVersion, baseSha256: nativeBody.body.sha256, baseStorageObjectId: nativeBody.body.storageObjectId, state: .editing)
        let savedNative = await nativeSaver.save(nativeDraft, connection: connection, workspace: record, editorSessionId: uuid())
        guard case .saved(let nativeSavedDoc, let nativeSavedBody) = savedNative else { throw FreshCoreError("native_document_save_failed_\(savedNative)") }
        XCTAssertEqual(nativeSavedBody.bytes, editedBytes)
        XCTAssertEqual(nativeSavedDoc.rowVersion, 3)
        // A current ordinary member receives read only on this channel, never the owner's signing identity.
        let otherIdentity = IdentityService(vaultURL: temporaryDirectory().appendingPathComponent("member-vault.json"), secrets: MemorySecretStore())
        try await otherIdentity.importIdentity(nsec: TestKeys.otherNsec(), pin: TestKeys.pin)
        let memberPublicKey = try await otherIdentity.publicKeyHex()
        let memberNpub = try XCTUnwrap(NostrKeys.npub(publicKeyHex: memberPublicKey))
        let authority = try await app.authority()
        _ = try await backend.send(method: "POST", path: "/api/v5/workspaces/\(workspace.id)/authority-change", body: .object(["client_mutation_id": .string(uuid()), "expected_revision": authority["revision"]!, "ops": .array([.object(["kind": .string("add_member"), "npub": .string(memberNpub), "actor_kind": .string("human")])])]))
        let currentAuthority = try await app.authority()
        let memberActor = try XCTUnwrap(currentAuthority["members"]?.values?.first { $0["npub"]?.text == memberNpub }?["actor_id"]?.text)
        let graph = try await app.graph()
        let channelRevision = try XCTUnwrap(graph["resources"]?.values?.first { $0["id"]?.text == channel }?["revision"]?.text)
        let grant: CoreJSON = .object(["kind": .string("resource_grants"), "resource_id": .string(channel), "expected_revision": .string(channelRevision), "grants": .array([.object(["principal_type": .string("actor"), "principal_id": .string(memberActor), "read": .bool(true), "write": .bool(false), "manage": .bool(false)])])])
        _ = try await operations.mutations.transact(intentId: uuid(), input: grant) { [grant] }
        let memberBackendBoundary = try CoreBackendBoundary(origin: origin, signerNpub: memberNpub, serviceNpub: service)
        let memberBackend = try CoreBackendClient(client: TowerClient(origin: origin, transport: transport, signer: otherIdentity), boundary: memberBackendBoundary) { memberBackendBoundary }
        let memberConnection = ConnectionRecord(origin: origin, signerNpub: memberNpub, towerNpub: service)
        let memberBoundary = try WorkspaceBoundary(connection: memberConnection, workspace: record)
        let memberApp = try CoreApplicationClient(backend: memberBackend, boundary: memberBoundary, schema: schema) { memberBoundary }
        let readerBytes = try await memberApp.object(table: "docs", key: doc, objectId: object, sha256: SHA256Hex.of(body), size: body.count)
        XCTAssertEqual(readerBytes, body)
        do { _ = try await memberApp.object(table: "private_document_uploads", key: upload, objectId: object, sha256: SHA256Hex.of(body), size: body.count); XCTFail("private origin leaked") }
        catch let error as FreshCoreError { XCTAssertEqual(error.status, 404) }
        let memberOperations = CoreNativeOperations(app: memberApp, store: store)
        let memberScope = uuid()
        _ = try await memberOperations.createScope(id: memberScope, name: "Member private resource", mutationId: uuid())
        let memberOwned = try await memberApp.read(table: "scopes", key: memberScope)
        XCTAssertEqual(memberOwned.row["created_by_actor_id"]?.text, memberActor)
        let ownerMessaging = CoreMessagingService(app: app, store: store), memberMessaging = CoreMessagingService(app: memberApp, store: store)
        let ownerDisplay = try await ownerMessaging.ensureDisplayScope(), memberDisplay = try await memberMessaging.ensureDisplayScope()
        let ownerDM = try await ownerMessaging.directMessage(displayScopeId: ownerDisplay.id, participants: [owner, memberNpub], name: "Canonical DM")
        let dm = try await memberMessaging.directMessage(displayScopeId: memberDisplay.id, participants: [memberNpub, owner], name: "Same DM")
        let memberDMGraph = try await memberApp.graph()
        let memberDMPermissions = memberDMGraph["resources"]?.values?.first { $0["id"]?.text == dm.id }?["effective_permissions"]
        XCTAssertEqual(memberDMPermissions?["write"]?.flag, true); XCTAssertEqual(memberDMPermissions?["manage"]?.flag, false)
        XCTAssertEqual(dm.id, ownerDM.id)

        // Shared-writer child provenance: valid signed native mention/attachment; foreign author insertion is refused.
        let attachmentBytes = Data([0x00, 0xff, 0x80, 0x42]), attachmentName = "native.bin"
        let attachmentObject = try await CoreMessageAssets(services: .init(app: app, store: store)).upload(channel: dm.id, id: uuid(), bytes: attachmentBytes, type: "application/octet-stream", name: attachmentName)
        let mention: CoreJSON = .object(["type": .string("person"), "npub": .string(memberNpub), "label": .string("Member")])
        let mentionBody = "Hello @[Member](mention:person:" + memberNpub + ")"
        let attachedMessage = uuid(), attachedThread = uuid()
        let attachment: CoreJSON = .object(["kind": .string("file"), "storage_object_id": .string(attachmentObject), "filename": .string(attachmentName), "mime_type": .string("application/octet-stream"), "size_bytes": .integer(Int64(attachmentBytes.count)), "sha256_hex": .string(SHA256Hex.of(attachmentBytes))])
        _ = try await operations.sendMessage(id: attachedMessage, threadId: attachedThread, channelId: dm.id, body: mentionBody, mutationId: uuid(), root: true, createdAt: Int(Date().timeIntervalSince1970), mentions: [mention], metadata: .object(["attachments": .array([attachment])]))
        let actualMention = try await app.queryRows(table: "message_mentions", column: "message_id", equals: .string(attachedMessage))
        let actualSignatures = try await app.queryRows(table: "message_signatures", column: "message_id", equals: .string(attachedMessage))
        XCTAssertEqual(actualMention.count, 1); XCTAssertEqual(actualSignatures.count, 1)
        let memberNative = TowerAPI(client: TowerClient(origin: origin, transport: FreshCoreTransport(app: memberApp, store: store), signer: otherIdentity))
        let attachmentRead = try await memberNative.storageContent(objectId: attachmentObject)
        XCTAssertEqual(attachmentRead, attachmentBytes)
        let foreignChild = try memberOperations.insert("message_mentions", id: uuid(), data: ["message_id": .string(attachedMessage), "mentioned_actor_id": .string(memberActor), "mentioned_npub": .string(memberNpub), "mention_kind": .string("person")], container: dm.id)
        do { _ = try await memberOperations.mutations.transact(intentId: uuid(), input: foreignChild) { [foreignChild] }; XCTFail("foreign creator mention child accepted") }
        catch let error as FreshCoreError { XCTAssertTrue([404, 409].contains(error.status ?? 0)) }
        // A contributor may resolve a comment while the original body remains author/manager protected.
        let commentFile = uuid(), fileService = CoreFileService(app: app, store: store)
        _ = try await fileService.create(id: commentFile, channelId: dm.id, name: "Review.html", bytes: Data("<p>Review</p>".utf8), contentType: "text/html", mutationId: uuid())
        let fileComments = CoreFileComments(services: .init(app: app, store: store)), contributorComments = CoreFileComments(services: .init(app: memberApp, store: store))
        let originalComment = try await fileComments.create(file: commentFile, body: "Original author body", version: nil, parent: nil, anchor: nil, mutation: uuid())
        let resolved = try await contributorComments.update(file: commentFile, comment: originalComment.id, bodyVersion: originalComment.rowVersion, statusVersion: 0, status: "resolved", body: nil)
        XCTAssertEqual(resolved.body, "Original author body"); XCTAssertEqual(resolved.rowVersion, 1); XCTAssertEqual(resolved.statusRowVersion, 1)
        let signedComment = try await app.read(table: "file_comments", key: originalComment.id)
        let commentProof = try CoreAuthoredComment.verify(row: signedComment.row, table: "file_comments", boundary: boundary, authority: try await app.authority())
        XCTAssertEqual(commentProof.content, "Original author body")
        let editedComment = try await fileComments.update(file: commentFile, comment: originalComment.id, bodyVersion: 1, statusVersion: nil, status: nil, body: "Author changed the body")
        XCTAssertEqual(editedComment.body, "Author changed the body"); XCTAssertTrue(editedComment.isResolved); XCTAssertEqual(editedComment.statusRowVersion, 1)
        do { _ = try await contributorComments.update(file: commentFile, comment: originalComment.id, bodyVersion: 2, statusVersion: nil, status: nil, body: "Foreign body edit"); XCTFail("contributor edited another author's body") }
        catch let error as FreshCoreError { XCTAssertTrue([403, 404].contains(error.status ?? 0)) }
        let freshDoc = uuid(), createdNativeDoc = try await CoreDocumentService(app: app, store: store).create(id: freshDoc, channelId: dm.id, title: "Created natively", bytes: Data("# Native create".utf8), contentType: "text/markdown", mutationId: uuid())
        XCTAssertEqual(createdNativeDoc.id, freshDoc)
        let docComment = uuid(), docCommentRow = try operations.insert("doc_comments", id: docComment, data: ["doc_id": .string(freshDoc), "body": .string("Doc author comment"), "status": .string("open")], container: dm.id)
        _ = try await operations.mutations.transact(intentId: uuid(), input: docCommentRow) { [docCommentRow] }
        let resolvedDoc = try await CoreDocComments(services: .init(app: memberApp, store: store)).resolve(doc: freshDoc, comment: docComment, status: "resolved", expected: 0, mutation: uuid())
        XCTAssertEqual(resolvedDoc["row_version"]?.number, 1); XCTAssertEqual(resolvedDoc["status_row_version"]?.number, 1)
        XCTAssertEqual(resolvedDoc["metadata"]?["comment_status"]?.text, "resolved")
        // Actual generic inbox protocol with native consumer/state/rules, without claiming an Autopilot delivery.
        let inbox = CoreNotifications(services: .init(app: app, store: store))
        try await inbox.initialize()
        let ownerActor = try await app.actor(app.authority()), inboxHead = try await inbox.head(ownerActor)
        let inboxMessage = uuid(), inboxThread = uuid()
        _ = try await operations.sendMessage(id: inboxMessage, threadId: inboxThread, channelId: dm.id, body: "Future native inbox source", mutationId: uuid(), root: true, createdAt: Int(Date().timeIntervalSince1970))
        let inboxSource = try await app.read(table: "messages", key: inboxMessage)
        let sourceEvent = try JSONDecoder().decode(NostrEvent.self, from: Data(inboxSource.row["instruction_event_json"]!.text!.utf8))
        let notification = CoreCanonicalIds.notificationName("ambulando:fresh-notification:item:" + workspace.id + ":" + ownerActor + ":" + sourceEvent.id)
        let item = try operations.insert("notification_items", id: notification, data: ["owner_actor_id": .string(ownerActor), "change_seq": .string("1"), "source_app_id": .string("ambulando"), "category": .string("mention"), "status": .string("active"), "source_table": .string("messages"), "source_id": .string(inboxMessage), "source_event_id": .string(sourceEvent.id), "source_row_version": .string("1"), "source_actor_id": .string(ownerActor), "target_json": .string("{}"), "reasons_json": .string("[\"mention\"]"), "occurred_at": inboxSource.row["created_at"]!])
        let change = try operations.insert("notification_changes", id: CoreCanonicalIds.notificationName("ambulando:fresh-notification:change:" + workspace.id + ":" + ownerActor + ":1"), data: ["owner_actor_id": .string(ownerActor), "change_seq": .string("1"), "item_id": .string(notification), "change_type": .string("upsert"), "item_row_version": .string("1")])
        let inboxOps = [inbox.update("notification_heads", inboxHead, ["head_seq": .string("1")]), item, change]
        _ = try await operations.mutations.transact(intentId: uuid(), input: .array(inboxOps)) { inboxOps }
        let nativeInbox = try await nativeAPI.notificationItems(workspaceId: workspace.id, appNpub: schema.appNpub)
        XCTAssertEqual(nativeInbox.items.first?.body, "Future native inbox source"); XCTAssertEqual(nativeInbox.headSeq, 1)
        let readMutation = uuid()
        let marked = try await nativeAPI.patchNotification(workspaceId: workspace.id, appNpub: schema.appNpub, id: notification, mutationId: readMutation, expectedRowVersion: 1, observedChangeSeq: 1, read: true, dismissed: nil, archived: nil)
        guard case .item(let markedItem) = marked else { throw FreshCoreError("native_notification_state_failed") }
        XCTAssertTrue(markedItem.isRead); XCTAssertEqual(markedItem.changeSeq, 2)
        _ = try await nativeAPI.patchNotification(workspaceId: workspace.id, appNpub: schema.appNpub, id: notification, mutationId: readMutation, expectedRowVersion: 1, observedChangeSeq: 1, read: true, dismissed: nil, archived: nil)
        let off = NotificationRule(sourceAppId: "ambulando", category: "mention", clientAppId: "ambulando", channel: "inbox", mode: "off")
        _ = try await nativeAPI.putNotificationRules(workspaceId: workspace.id, appNpub: schema.appNpub, mutationId: uuid(), [(off, 0)])
        let hiddenInbox = try await nativeAPI.notificationItems(workspaceId: workspace.id, appNpub: schema.appNpub)
        XCTAssertTrue(hiddenInbox.items.isEmpty)
        do { _ = try await memberApp.read(table: "notification_items", key: notification); XCTFail("recipient-private inbox leaked") }
        catch let error as FreshCoreError { XCTAssertEqual(error.status, 404) }
        // An invalid canonical CAS leaves provider bytes private even to a reader knowing the UUID.
        let failedUpload = uuid(), failedMutation = uuid(), failedBytes = Data("private stale bytes".utf8)
        let privateRow = try operations.insert("private_document_uploads", id: failedUpload, data: ["doc_id": .string(doc), "client_mutation_id": .string(failedMutation), "content_type": .string("text/markdown"), "sha256_hex": .string(SHA256Hex.of(failedBytes)), "size_bytes": .string(String(failedBytes.count)), "file_name": .string("stale.md"), "content_state": .string("uploading")])
        _ = try await operations.mutations.transact(intentId: uuid(), input: privateRow) { [privateRow] }
        let failedObject = try await app.stagePrivateObject(table: "private_document_uploads", key: failedUpload, mutationId: failedMutation, bytes: failedBytes, fileName: "stale.md", contentType: "text/markdown")
        let failedId = try XCTUnwrap(failedObject["object_id"]?.text)
        do { _ = try await operations.publishDocument(id: doc, channelId: channel, privateUploadId: failedUpload, objectId: failedId, versionId: uuid(), expectedVersion: "1", title: "Stale", bytes: failedBytes, mutationId: uuid(), session: lease); XCTFail("stale head accepted") }
        catch let error as FreshCoreError { XCTAssertEqual(error.status, 409) }
        do { _ = try await memberApp.object(table: "docs", key: doc, objectId: failedId, sha256: SHA256Hex.of(failedBytes), size: failedBytes.count); XCTFail("failed publication leaked") }
        catch let error as FreshCoreError { XCTAssertEqual(error.status, 404) }
        let retainedPrivate = try await app.object(table: "private_document_uploads", key: failedUpload, objectId: failedId, sha256: SHA256Hex.of(failedBytes), size: failedBytes.count)
        XCTAssertEqual(retainedPrivate, failedBytes)
        // Native Goal v1 Files, exact immutable bytes, stale CAS and editable canvas preserve the existing formats.
        let goal = Goal(name: "Fresh goal", description: "Canonical native Goal v1")
        let createdGoal = try await nativeAPI.createGoal(workspaceId: workspace.id, appNpub: schema.appNpub, channelId: channel, goal: goal)
        XCTAssertEqual(createdGoal.goal, goal)
        let goalBytes = goal.encode()
        let nextGoal = Goal(name: "Fresh goal updated", description: "New immutable version")
        let goalTransport = nativeAPI.goalTransport(workspaceId: workspace.id, appNpub: schema.appNpub, requireSigner: {})
        let goalSave = try await goalTransport.save(createdGoal.id, createdGoal.versionId, nextGoal.encode(), GoalFiles.fileName(nextGoal))
        guard case .saved(let nextGoalVersion) = goalSave else { throw FreshCoreError("native_goal_save_failed") }
        let historicalGoal = try await CoreFileService(app: app, store: store).versionBytes(versionId: createdGoal.versionId)
        XCTAssertEqual(historicalGoal, goalBytes)
        let currentGoal = try await nativeAPI.readGoal(workspaceId: workspace.id, appNpub: schema.appNpub, fileId: createdGoal.id)
        XCTAssertEqual(currentGoal.goal, nextGoal); XCTAssertEqual(currentGoal.versionId, nextGoalVersion)
        let htmlFile = uuid(), files = CoreFileService(app: app, store: store)
        let html = Data("<!doctype html><html><body><img data-asset=badge></body></html>".utf8)
        _ = try await files.create(id: htmlFile, channelId: channel, name: "Native HTML.html", bytes: html, contentType: "text/html", mutationId: uuid())
        let htmlHead = try await app.read(table: "files", key: htmlFile)
        let binary = Data([0x89, 0x50, 0x4e, 0x47, 0x00, 0xff, 0x80, 0x01])
        _ = try await files.save(fileId: htmlFile, baseRowVersion: htmlHead.row["row_version"]!.text!, baseVersionId: htmlHead.row["current_version_id"]!.text!, name: "Native HTML.html", bytes: html, contentType: "text/html", mutationId: uuid(), assets: [.init(path: "badge", bytes: binary, contentType: "image/png")])
        let withAsset = try await app.read(table: "files", key: htmlFile)
        let originalAssets = try await app.queryRows(table: "file_assets", column: "file_version_id", equals: withAsset.row["current_version_id"]!)
        XCTAssertEqual(originalAssets.count, 1)
        let originalAssetObject = try XCTUnwrap(originalAssets.first?.row["storage_object_id"]?.text)
        let loadedHTML = try await nativeAPI.artefactHTML(workspaceId: workspace.id, appNpub: schema.appNpub, fileId: htmlFile)
        let assetStart = try XCTUnwrap(loadedHTML.range(of: "const urls="))
        let assetEnd = try XCTUnwrap(loadedHTML.range(of: ";Object.defineProperty", range: assetStart.upperBound..<loadedHTML.endIndex))
        let deliveredAssets = try CoreJSON.parse(Data(loadedHTML[assetStart.upperBound..<assetEnd.lowerBound].utf8))
        XCTAssertEqual(deliveredAssets["badge"]?.text, "data:image/png;base64," + binary.base64EncodedString())
        _ = try await files.save(fileId: htmlFile, baseRowVersion: withAsset.row["row_version"]!.text!, baseVersionId: withAsset.row["current_version_id"]!.text!, name: "Native HTML.html", bytes: html, contentType: "text/html", mutationId: uuid())
        let carriedHead = try await app.read(table: "files", key: htmlFile)
        let carriedAssets = try await app.queryRows(table: "file_assets", column: "file_version_id", equals: carriedHead.row["current_version_id"]!)
        XCTAssertEqual(carriedAssets.first?.row["storage_object_id"]?.text, originalAssetObject)
        XCTAssertNotEqual(carriedAssets.first?.id, originalAssets.first?.id)
        let canvas = uuid(), element = uuid(), canvasService = CoreCanvasService(app: app, store: store)
        _ = try await canvasService.create(id: canvas, title: "Editable fresh canvas", workspaceVisible: true, mutationId: uuid())
        let layout: CoreJSON = .object(["x": .integer(12), "y": .integer(34), "width": .integer(400), "height": .integer(300), "z": .integer(1), "task_tree": .object(["collapsed": .array([])])])
        _ = try await canvasService.addElement(canvasId: canvas, id: element, kind: "text", sourceType: "inline", sourceId: nil, layout: layout, data: .object(["text": .string("Native editable")]), mutationId: uuid())
        let canvasScene = try CanvasScene.parse(try await canvasService.snapshot(canvasId: canvas).bytes)
        XCTAssertEqual(canvasScene.elements.first?.text, "Native editable")
        do { _ = try await CoreCanvasService(app: memberApp, store: store).rename(canvasId: canvas, title: "Forbidden", expectedVersion: "1", mutationId: uuid()); XCTFail("Read audience obtained layout authority") }
        catch let error as FreshCoreError { XCTAssertEqual(error.status, 403) }
        let personal = CorePersonalService(app: app, store: store)
        _ = try await personal.pin(type: "task", id: task, pinned: true, mutationId: uuid())
        _ = try await personal.scopeOrder(scopeId: scope, position: 2, collapsed: false, mutationId: uuid())
        _ = try await personal.preference(key: "document.opening-mode", text: "edit", flag: nil, integer: nil, mutationId: uuid())
        _ = try await personal.view(type: "task", id: task, observedVersion: "0", mutationId: uuid())
        let ownPins = try await app.queryRows(table: "personal_pins")
        let foreignPins = try await memberApp.queryRows(table: "personal_pins")
        XCTAssertEqual(ownPins.count, 1); XCTAssertTrue(foreignPins.isEmpty)
        let activity = WorkspaceActivity(), writes = WorkspaceActivity(enabled: false)
        await store.writer.bindWorkspaceActivity(activity)
        let runtime = CoreApplicationRuntime(app: app, store: store, activity: activity, writeActivity: writes, connectionId: connection.id)
        try await runtime.catchUp()
        let localTasks = try await store.reader.coreRows(boundary: boundary, table: "tasks")
        XCTAssertTrue(localTasks.contains { $0.id == task })
        XCTAssertTrue(writes.isEnabled)
        let projectedViews = try await store.reader.viewStates(workspaceId: workspace.id)
        XCTAssertTrue(projectedViews.contains { $0.resourceId == task })
        // A genuine app-owned additive update uses the same fixture process and backend build.
        var v2 = schema.manifest.fields!
        v2["version"] = .integer(2)
        var tables = v2["tables"]!.fields!, taskTable = tables["tasks"]!.fields!, columns = taskTable["columns"]!.fields!
        columns["swift_optional_note"] = .object(["type": .string("text"), "max_len": .integer(128), "nullable": .bool(true)])
        taskTable["columns"] = .object(columns); tables["tasks"] = .object(taskTable); v2["tables"] = .object(tables)
        let manifest2 = CoreJSON.object(v2), hash2 = try SHA256Hex.of(manifest2.canonicalData())
        let upgrade = try await install.prepare(manifest: manifest2, sha256: hash2)
        XCTAssertEqual(upgrade.expected.sha256, schema.sha256)
        try await install.approve(reviewedApprovalSha256: upgrade.approvalSha256)
        let status = try await api.status()
        XCTAssertEqual(status.version, 2); XCTAssertEqual(status.sha256, hash2)
        let old = try await app.read(table: "messages", key: message)
        XCTAssertEqual(old.id, message)
        var bundle2: [String: CoreJSON] = ["contract": .string("org.ambulando.schema.v1"), "deployment_mode": .string("fresh_app"), "app_npub": .string(schema.appNpub), "required_contracts": .array(schema.requiredFeatures.sorted { $0.key < $1.key }.map { .object(["id": .string($0.key), "version": .integer($0.value)]) })]
        bundle2["manifest"] = manifest2; bundle2["manifest_sha256"] = .string(hash2)
        let schema2 = try CoreApplicationSchema(bundle: CoreJSON.object(bundle2).canonicalData())
        let app2 = try CoreApplicationClient(backend: backend, boundary: boundary, schema: schema2) { boundary }
        try await app2.validateInstallation()
        let oldTask = try await app2.read(table: "tasks", key: task)
        _ = try await CoreNativeOperations(app: app2, store: store).patch(table: "tasks", id: task, data: ["swift_optional_note": .string("App-owned additive update")], expectedVersion: oldTask.row["row_version"]!.text!, mutationId: uuid())
        let updatedTask = try await app2.read(table: "tasks", key: task)
        XCTAssertEqual(updatedTask.row["swift_optional_note"]?.text, "App-owned additive update")
        let preservedOld = try await CoreFileService(app: app2, store: store).versionBytes(versionId: createdGoal.versionId)
        let preservedNew = try await CoreFileService(app: app2, store: store).versionBytes(versionId: nextGoalVersion)
        XCTAssertEqual(preservedOld, goalBytes); XCTAssertEqual(preservedNew, nextGoal.encode())
        let preservedAsset = try await app2.object(table: "files", key: htmlFile, objectId: originalAssetObject, sha256: SHA256Hex.of(binary), size: binary.count)
        XCTAssertEqual(preservedAsset, binary)
        let postUpgradeAuthority = try await app2.authority()
        XCTAssertTrue(postUpgradeAuthority["members"]?.values?.contains { $0["npub"]?.text == memberNpub } == true)
        XCTAssertTrue(process.isRunning)
        guard testRun?.failureCount == 0 else { throw FreshCoreError("actual_acceptance_assertions_failed") }
        let summary = CoreJSON.object(["actual_http": .bool(true), "provider_started": .bool(true), "private_provider_roundtrip": .bool(true), "stale_publication_private": .bool(true), "native_document_saver": .bool(true), "native_transport_bridge": .bool(true), "personal_actor_isolation": .bool(true), "native_mentions_private_attachments": .bool(true), "foreign_creator_child_denied": .bool(true), "independent_comment_resolution": .bool(true), "native_inbox_protocol": .bool(true), "ordinary_member_resource_create": .bool(true), "canonical_dm": .bool(true), "native_goal_files": .bool(true), "native_canvas": .bool(true), "new_v2_write": .bool(true), "immutable_versions_preserved": .bool(true), "app_v1": .string(schema.sha256), "app_v2": .string(hash2), "same_process": .bool(true), "canonical_message_preserved": .bool(true)])
        try summary.canonicalData().write(to: fixture.appendingPathComponent("swift-result.json"))
    }
}

private struct FreshFixtureSocketTransport: HTTPTransport {
    let port: Int
    func send(_ original: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard original.url?.scheme == "https", original.url?.host == "fresh.example" else { throw FreshCoreError("fixture_origin_mismatch") }
        var request = original
        var components = URLComponents(url: original.url!, resolvingAgainstBaseURL: false)!
        components.scheme = "http"; components.host = "127.0.0.1"; components.port = port
        request.url = components.url!
        return try await URLSessionTransport().send(request)
    }
}
