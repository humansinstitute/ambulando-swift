import Foundation

enum RoutinePiSave {
    static func write(_ bytes: Data, revision: Int, lease: HostLaunchBridge.Lease) async throws {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let bin = home.appendingPathComponent(".local/bin")
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("ambulando-cli-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: scratch) }
        let input = scratch.appendingPathComponent("data")
        try bytes.write(to: input)
        let handle = try FileHandle(forReadingFrom: input)
        defer { try? handle.close() }
        let process = Process()
        process.executableURL = bin.appendingPathComponent("ambulando")
        process.arguments = ["routines", "step-data", "set", "--json-file", "-",
                             "--expected-revision", String(revision), "--json"]
        process.environment = lease.environment.merging([
            "PATH": bin.path + ":/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin",
            "HOME": scratch.path, "TMPDIR": scratch.path, "AMBULANDO_HOME": scratch.path
        ]) { current, _ in current }
        process.currentDirectoryURL = scratch
        process.standardInput = handle
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try Task.checkCancellation()
        try process.run()
        lease.attach(pid: process.processIdentifier)
        defer { if process.isRunning { process.terminate() } }
        let deadline = ContinuousClock.now + .seconds(60)
        while process.isRunning {
            guard ContinuousClock.now < deadline else { throw RoutineError.writeUnconfirmed }
            try await Task.sleep(for: .milliseconds(50))
        }
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            throw RoutineError.writeUnconfirmed
        }
    }
}
