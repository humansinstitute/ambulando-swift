import Foundation
import FxProtocol
import Security

/// Broker resolves exactly one immutable object or directory member. Stage
/// fresh, private JSON output for publication only by the fenced completion.
protocol FxStorage: ManualRoutineDriver {
    func read(scope: RoutineAuthority, lease: RoutineAuthority.Head, step: String,
              object: String, member: String?, maximum: Int) async throws -> Data
    func stage(scope: RoutineAuthority, lease: RoutineAuthority.Head, step: String,
               file: String, folder: String?, json: Data) async throws -> (file: String, folder: String?)
}

struct FxWorker: Sendable {
    var executable = Bundle.main.bundleURL.appendingPathComponent(
        "Contents/Helpers/AmbulandoFxHelper.app/Contents/MacOS/AmbulandoFxHelper")
    var expectedIdentifier = Bundle.main.object(forInfoDictionaryKey: "AmbulandoFxIdentifier") as? String
        ?? "studio.otherstuff.ambulando.mac.fx"
    var timeout: Duration = .seconds(3)

    func execute(_ source: String, inputs: Data, driver: any ManualRoutineDriver,
                 scope: RoutineAuthority, lease: RoutineAuthority.Head, step: String,
                 verify: () async throws -> Void) async throws -> RoutineResult {
        // RoutinePlan has already compared the rebuilt edition (including
        // this exact digest) with the reviewed snapshot.
        let digest = FxProgram.digest(source)
        let program = try FxProgram.parse(source, digest: digest)
        let storage = driver as? any FxStorage
        var content: Data?
        if let object = program.file ?? program.directory {
            guard let storage else { throw FxError.unavailable }
            content = try await storage.read(scope: scope, lease: lease, step: step,
                object: object, member: program.member, maximum: 32768)
        }
        try await verify()
        let reply = try await invoke(FxRequest(source: source, digest: digest, arguments: inputs, content: content))
        var result = RoutineResult(result: reply.result, data: reply.data)
        _ = try result.fields()
        if let output = program.output {
            guard let storage else { throw FxError.unavailable }
            try await verify()
            let refs = try await storage.stage(scope: scope, lease: lease, step: step,
                file: output, folder: program.folder, json: reply.data)
            guard (refs.folder == nil) == (program.folder == nil) else { throw FxError.invalid }
            result.files = [refs.file]
            result.dir = refs.folder
        }
        return result
    }

    func invoke(_ request: FxRequest) async throws -> FxReply {
        try Task.checkCancellation()
        let bytes = try JSONEncoder().encode(request)
        guard bytes.count <= 196608 else { throw FxError.limit }
        var code: SecStaticCode?
        var info: CFDictionary?
        let flags = SecCSFlags()
        guard SecStaticCodeCreateWithPath(executable as CFURL, flags, &code) == errSecSuccess,
              let code, SecStaticCodeCheckValidity(code, flags, nil) == errSecSuccess,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let fields = info as? [String: Any],
              fields[kSecCodeInfoIdentifier as String] as? String == expectedIdentifier,
              fields[kSecCodeInfoEntitlementsDict as String] as? [String: Bool] == ["com.apple.security.app-sandbox": true]
        else { throw FxError.unavailable }

        let child = Process()
        child.executableURL = executable
        child.environment = [:]
        child.currentDirectoryURL = URL(fileURLWithPath: "/")
        child.standardError = FileHandle.nullDevice
        let input = Pipe(), output = Pipe()
        child.standardInput = input
        child.standardOutput = output
        let writer = input.fileHandleForWriting, reader = output.fileHandleForReading
        let fd = writer.fileDescriptor, out = reader.fileDescriptor
        guard fcntl(fd, F_SETNOSIGPIPE, 1) == 0,
              fcntl(fd, F_SETFL, O_NONBLOCK) == 0, fcntl(out, F_SETFL, O_NONBLOCK) == 0
        else { throw FxError.unavailable }
        let deadline = ContinuousClock.now + timeout
        try child.run()
        defer {
            if child.isRunning { kill(child.processIdentifier, SIGKILL) }
            child.waitUntilExit()
            try? writer.close()
            try? reader.close()
        }
        // Never block cancellation on a full pipe, even before the helper starts.
        var sent = 0, response = Data()
        var buffer = [UInt8](repeating: 0, count: 16384)
        while true {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw FxError.timeout }
            if sent < bytes.count {
                let n = bytes.withUnsafeBytes {
                    write(fd, $0.baseAddress!.advanced(by: sent), bytes.count - sent)
                }
                if n > 0 {
                    sent += n
                    if sent == bytes.count { try writer.close() }
                    continue
                }
                if n < 0 && errno != EAGAIN && errno != EINTR { throw FxError.invalid }
            }
            let n = read(out, &buffer, buffer.count)
            if n > 0 {
                guard response.count + n <= 196608 else { throw FxError.limit }
                response.append(contentsOf: buffer.prefix(n))
                continue
            }
            if n < 0 && errno != EAGAIN && errno != EINTR { throw FxError.invalid }
            if n == 0 && !child.isRunning { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        guard sent == bytes.count, child.terminationReason == .exit, child.terminationStatus == 0
        else { throw FxError.invalid }
        return try JSONDecoder().decode(FxReply.self, from: response)
    }
}
