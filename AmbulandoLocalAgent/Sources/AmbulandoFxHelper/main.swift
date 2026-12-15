import Foundation
import FxProtocol
import Security

func run() throws {
    guard let task = SecTaskCreateFromSelf(nil),
          SecTaskCopyValueForEntitlement(task, "com.apple.security.app-sandbox" as CFString, nil) as? Bool == true
    else { throw FxError.unavailable }
    var cpu = rlimit(rlim_cur: 2, rlim_max: 2)
    guard setrlimit(RLIMIT_CPU, &cpu) == 0 else { throw FxError.unavailable }
    alarm(4)
    #if DEBUG
    // Standalone sandbox smoke check, unreachable from the request protocol.
    if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--check-denial" {
        guard open(CommandLine.arguments[2], O_RDONLY) == -1, errno == EPERM else { exit(2) }
        return
    }
    #endif
    var bytes = Data()
    while bytes.count <= 196608,
          let part = try FileHandle.standardInput.read(upToCount: 196609 - bytes.count), !part.isEmpty {
        bytes.append(part)
    }
    guard bytes.count <= 196608 else { throw FxError.limit }
    let request = try JSONDecoder().decode(FxRequest.self, from: bytes)
    let program = try FxProgram.parse(request.source, digest: request.digest)
    let response = try JSONEncoder().encode(program.transform(request))
    guard response.count <= 196608 else { throw FxError.limit }
    try FileHandle.standardOutput.write(contentsOf: response)
}
do { try run() } catch { exit(1) }
