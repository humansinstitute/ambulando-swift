import XCTest
@testable import AmbulandoLocalAgent

final class OpenRouterTests: XCTestCase {
    func testNumesSelectionKeepsModelsSeparate() throws {
        let original = ProviderConfiguration(mode: .byoOpenRouter, modelId: "open/example")
        var numes = original.switching(to: .byoNumes)
        XCTAssertEqual(numes.mode.rawValue, "byo_numes")
        XCTAssertTrue(numes.modelId.isEmpty)
        numes.modelId = "numes/example"
        numes.routerContext = 32768
        let returned = numes.switching(to: .byoOpenRouter)
        XCTAssertNil(returned.routerContext)
        XCTAssertEqual(returned.modelId, original.modelId)
        XCTAssertEqual(returned.switching(to: .byoNumes).modelId, numes.modelId)
    }

    func testLeaseRotationAndLock() async throws {
        let access = RouterAccess()
        _ = try await access.replace("a", revision: 1)
        let first = await access.current()
        XCTAssertEqual(first, "a")
        _ = try await access.replace("b", revision: 2)
        let second = await access.current()
        XCTAssertEqual(second, "b")
        _ = try await access.replace(nil, revision: 2)
        let locked = await access.current()
        XCTAssertNil(locked)
        let restarted = await RouterAccess().current()
        XCTAssertNil(restarted)
    }

    func testCatalogueFiltersToolsAndText() throws {
        let data = Data(#"""
        {"data":[
          {"id":"example/chat","name":"Chat","context_length":32768,"architecture":{"input_modalities":["text","image"],"output_modalities":["text"]},"pricing":{"prompt":"0.000001","completion":"0.000002"},"supported_parameters":["tools"]},
          {"id":"example/unsupported","name":"No tools","context_length":32768,"architecture":{"input_modalities":["text"],"output_modalities":["text"]},"supported_parameters":[]}
        ]}
        """#.utf8)
        let models = try RouterModel.catalogue(data)
        XCTAssertEqual(models.map(\.id), ["example/chat"])
        let first = try XCTUnwrap(models.first)
        XCTAssertTrue(first.vision)
        XCTAssertTrue(first.details.contains("$1 in / $2 out"))
    }
}

extension OpenRouterTests {
    func testOverrideScopeAndClear() throws {
        let store = InMemorySecretStore()
        func slot(_ origin: String = "a", _ owner: String = "b", _ agent: String = "c", _ numes: Bool = true) -> RouterOverrideSlot {
            .init(origin: origin, owner: owner, agent: agent, numes: numes, store: store)
        }
        try slot().save("first", models: ["model": 8192])
        XCTAssertEqual(try slot().read()?.models["model"], 8192)
        XCTAssertNil(try slot("other").read())
        XCTAssertNil(try slot("a", "other").read())
        XCTAssertNil(try slot("a", "b", "other").read())
        XCTAssertNil(try slot("a", "b", "c", false).read())
        try slot().save("second", models: [:])
        XCTAssertEqual(try slot().read()?.token, "second")
        try slot().clear()
        XCTAssertNil(try slot().read())
    }
}

extension OpenRouterTests {
    @MainActor func testRejectedOverrideRestartAndConfirmedDeletion() async throws {
        let store = InMemorySecretStore()
        func slot(_ numes: Bool, owner: String = "owner") -> RouterOverrideSlot {
            .init(origin: "origin", owner: owner, agent: "agent", numes: numes, store: store)
        }
        for numes in [false, true] {
            try slot(numes).save("old", models: [:])
            try slot(numes, owner: "other").save("other", models: [:])
            for token in ["invalid", nil] {
                var restored = false
                do {
                    try await slot(numes).commit(token, models: [:]) {
                        XCTAssertEqual(try slot(numes).read()?.token, "old")
                        throw CancellationError()
                    } rollback: { restored = true }
                    XCTFail("Rejected change committed")
                } catch is CancellationError {}
                XCTAssertTrue(restored)
                XCTAssertEqual(try slot(numes).read()?.token, "old")
            }
            try await slot(numes).commit("new", models: [:], acknowledge: {}, rollback: { XCTFail() })
            XCTAssertEqual(try slot(numes).read()?.token, "new")
        }
        do {
            try await RouterOverrideSlot.deleteAgent(origin: "origin", owner: "owner", agent: "agent", store: store) {
                throw CancellationError()
            }
            XCTFail()
        } catch is CancellationError {}
        for numes in [false, true] { XCTAssertEqual(try slot(numes).read()?.token, "new") }
        try await RouterOverrideSlot.deleteAgent(origin: "origin", owner: "owner", agent: "agent", store: store) {}
        for numes in [false, true] {
            XCTAssertNil(try slot(numes).read())
            XCTAssertEqual(try slot(numes, owner: "other").read()?.token, "other")
        }
    }

    func testMalformedKeysRejected() async {
        do { try await RouterDirectory.validate("invalid"); XCTFail() } catch {}
        do { _ = try await RouterDirectory.numesModels("invalid"); XCTFail() } catch {}
    }
}
