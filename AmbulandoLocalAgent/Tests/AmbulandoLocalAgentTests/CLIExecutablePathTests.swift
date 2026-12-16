import Foundation
import Testing
@testable import AmbulandoLocalAgent

@Test func hiddenCLIPathAndProviderPersistence() throws {
    let fm = FileManager.default
    let home = fm.temporaryDirectory.appendingPathComponent("CLI test " + UUID().uuidString).path
    let bin = home + "/.bun/bin"
    try fm.createDirectory(atPath: bin, withIntermediateDirectories: true)
    defer { try? fm.removeItem(atPath: home) }
    let tool = home + "/actual tool"
    try Data("#!/bin/sh\nexit 1".utf8).write(to: URL(fileURLWithPath: tool))
    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool)
    let link = bin + "/codex"
    try fm.createSymbolicLink(atPath: link, withDestinationPath: tool)
    try fm.createSymbolicLink(atPath: bin + "/broken", withDestinationPath: home + "/missing")
    try Data().write(to: URL(fileURLWithPath: bin + "/plain"))

    #expect(CLIExecutablePath.completions("~/", home: home).contains("~/.bun/"))
    #expect(CLIExecutablePath.completions("~/.bu", home: home) == ["~/.bun/"])
    #expect(CLIExecutablePath.completions(bin + "/") == [link])
    #expect(CLIExecutablePath.completions("~/.bun/bin/co", home: home) == ["~/.bun/bin/codex"])
    #expect(CLIExecutablePath.validated(tool) == tool)
    let selected = try #require(CLIExecutablePath.validated("~/.bun/bin/codex", home: home))
    #expect(selected == link)
    let file = home + "/provider.sqlite"
    let db = try LocalAgentDatabase(path: file)
    var config = ProviderConfiguration(mode: .byoCLISDK, modelId: "cli", cliKind: .codex, cliExecutablePath: selected)
    try db.setProviderConfig(config)
    func reload() throws -> ProviderConfiguration { try LocalAgentDatabase(path: file).providerConfig() }
    #expect(try reload() == config)
    for invalid in ["", "codex", "~other/tool", bin, bin + "/broken", bin + "/plain", link + "\0suffix", link + "/"] {
        #expect(CLIExecutablePath.validated(invalid, home: home) == nil)
        var bad = config
        bad.cliExecutablePath = invalid
        #expect(throws: CocoaError.self) { try db.setProviderConfig(bad) }
        #expect(try reload() == config)
    }
    config.cliExecutablePath = nil
    try db.setProviderConfig(config)
    #expect(try reload() == config)
}
