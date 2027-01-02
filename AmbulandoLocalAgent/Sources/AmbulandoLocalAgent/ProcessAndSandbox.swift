import Darwin
import Foundation

/// Process-tree discovery and cleanup derived from PiMacCore's ProcessKit.
public enum ProcessScan {
    struct Entry {
        var parent: pid_t
        var start: UInt64
    }

    static func snapshot() -> [pid_t: Entry] {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        var size = 0
        guard sysctl(&mib, 4, nil, &size, nil, 0) == 0, size > 0 else { return [:] }
        var buffer = [UInt8](repeating: 0, count: size + size / 4)
        size = buffer.count
        guard sysctl(&mib, 4, &buffer, &size, nil, 0) == 0 else { return [:] }
        let stride = MemoryLayout<kinfo_proc>.stride
        var table: [pid_t: Entry] = [:]
        buffer.withUnsafeBytes { raw in
            for idx in 0..<(size / stride) {
                let info = raw.loadUnaligned(fromByteOffset: idx * stride, as: kinfo_proc.self)
                let started = UInt64(info.kp_proc.p_starttime.tv_sec) * 1_000_000 + UInt64(info.kp_proc.p_starttime.tv_usec)
                table[info.kp_proc.p_pid] = Entry(parent: info.kp_eproc.e_ppid, start: started)
            }
        }
        return table
    }

    static func descendants(in table: [pid_t: Entry], of root: pid_t) -> Set<pid_t> {
        var found = Set<pid_t>()
        var frontier: [pid_t] = [root]
        while let next = frontier.popLast() {
            for (pid, entry) in table where entry.parent == next && pid != root && found.insert(pid).inserted {
                frontier.append(pid)
            }
        }
        return found
    }

    static func environment(of pid: pid_t) -> Data? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        size = buffer.count
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return nil }
        return Data(buffer.prefix(size))
    }

    public static func pids(withMarker marker: String) -> Set<pid_t> {
        guard !marker.isEmpty else { return [] }
        let needle = Data(("AMBULANDO_AGENT_RUN=" + marker).utf8)
        var found = Set<pid_t>()
        for pid in snapshot().keys where pid > 1 && pid != getpid() {
            if let data = environment(of: pid), data.range(of: needle) != nil {
                found.insert(pid)
            }
        }
        return found
    }

    public static func alive(_ pid: pid_t) -> Bool {
        guard kill(pid, 0) == 0 || errno == EPERM else { return false }
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return false }
        return info.kp_proc.p_stat != SZOMB
    }

    /// Sweeps any orphaned processes carrying an earlier host's run marker prefix.
    @discardableResult
    public static func sweepOrphans(markerPrefix: String) -> Int {
        guard !markerPrefix.isEmpty else { return 0 }
        let needle = Data(("AMBULANDO_AGENT_RUN=" + markerPrefix).utf8)
        var killed = 0
        for pid in snapshot().keys where pid > 1 && pid != getpid() {
            if let data = environment(of: pid), data.range(of: needle) != nil, alive(pid) {
                kill(pid, SIGKILL)
                killed += 1
            }
        }
        return killed
    }
}

public final class FamilyTracker: @unchecked Sendable {
    let root: pid_t
    let marker: String
    private let lock = NSLock()
    private var tracked: [pid_t: UInt64] = [:]
    private var stopped = false
    private var lastRecorded = Date.distantPast

    public init(root: pid_t, marker: String) {
        self.root = root
        self.marker = marker
    }

    public func start(while alive: @escaping @Sendable () -> Bool) {
        Thread.detachNewThread { [self] in
            while alive() && !isStopped {
                record()
                usleep(50_000)
            }
        }
    }

    private var isStopped: Bool {
        lock.lock(); defer { lock.unlock() }
        return stopped
    }

    public func stop() {
        lock.lock(); stopped = true; lock.unlock()
    }

    public func recordIfStale() {
        lock.lock()
        let due = Date().timeIntervalSince(lastRecorded) > 0.005
        lock.unlock()
        if due { record() }
    }

    public func record() {
        lock.lock(); lastRecorded = Date(); lock.unlock()
        let table = ProcessScan.snapshot()
        let found = ProcessScan.descendants(in: table, of: root)
        lock.lock()
        for member in found {
            if let entry = table[member] { tracked[member] = entry.start }
        }
        lock.unlock()
    }

    public func living() -> Set<pid_t> {
        let table = ProcessScan.snapshot()
        lock.lock(); let remembered = tracked; lock.unlock()
        var all = ProcessScan.descendants(in: table, of: root).union(ProcessScan.pids(withMarker: marker))
        all.insert(root)
        for (member, start) in remembered where table[member]?.start == start {
            all.insert(member)
        }
        return all.filter { $0 > 1 && $0 != getpid() && ProcessScan.alive($0) }
    }

    @discardableResult
    public func killAll() -> Int {
        let family = living()
        for member in family { kill(member, SIGKILL) }
        return family.count
    }
}

struct LineBuffer {
    var data = Data()
    mutating func append(_ chunk: Data) -> [String] {
        var lines: [String] = []
        var start = chunk.startIndex
        for idx in chunk.indices where chunk[idx] == 10 {
            data.append(chunk[start..<idx])
            if let text = String(data: data, encoding: .utf8) { lines.append(text) }
            data.removeAll()
            start = chunk.index(after: idx)
        }
        data.append(chunk[start...])
        return lines
    }
}

/// Child process in its own process group with line-oriented stdout/stdin and deterministic family cleanup.
public final class ManagedProcess: @unchecked Sendable {
    public let pid: pid_t
    public let marker: String
    public let lines: AsyncStream<String>
    private let input: Int32
    private let lock = NSLock()
    private var exitStatus: Int32?
    private var waiters: [CheckedContinuation<Int32, Never>] = []
    private var inputOpen = true
    private var diagnosticsFinished = false
    private var _stderrTail = ""
    private let family: FamilyTracker
    private let continuation: AsyncStream<String>.Continuation

    public static func launch(
        executable: String,
        arguments: [String],
        environment: [String: String],
        directory: String?,
        marker: String = "host-" + UUID().uuidString.lowercased()
    ) throws -> ManagedProcess {
        var inPipe: [Int32] = [0, 0]
        var outPipe: [Int32] = [0, 0]
        var errPipe: [Int32] = [0, 0]
        guard pipe(&inPipe) == 0, pipe(&outPipe) == 0, pipe(&errPipe) == 0 else {
            throw LocalAgentError.message("Cannot create process pipes.")
        }
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer {
            posix_spawn_file_actions_destroy(&actions)
            posix_spawnattr_destroy(&attributes)
        }
        posix_spawn_file_actions_adddup2(&actions, inPipe[0], 0)
        posix_spawn_file_actions_adddup2(&actions, outPipe[1], 1)
        posix_spawn_file_actions_adddup2(&actions, errPipe[1], 2)
        if let directory {
            posix_spawn_file_actions_addchdir_np(&actions, directory)
        }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
        posix_spawnattr_setpgroup(&attributes, 0)
        var all = sigset_t(); sigfillset(&all); posix_spawnattr_setsigdefault(&attributes, &all)
        var none = sigset_t(); sigemptyset(&none); posix_spawnattr_setsigmask(&attributes, &none)

        var env = environment
        env["AMBULANDO_AGENT_RUN"] = marker
        let argv = ([executable] + arguments).map { strdup($0) } + [nil]
        let envp = env.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }
        var pid: pid_t = 0
        let rc = posix_spawn(&pid, executable, &actions, &attributes, argv, envp)
        close(inPipe[0]); close(outPipe[1]); close(errPipe[1])
        guard rc == 0 else {
            close(inPipe[1]); close(outPipe[0]); close(errPipe[0])
            throw LocalAgentError.message("Cannot launch \(URL(fileURLWithPath: executable).lastPathComponent) (errno \(rc)).")
        }
        return ManagedProcess(pid: pid, marker: marker, input: inPipe[1], output: outPipe[0], errors: errPipe[0])
    }

    private init(pid: pid_t, marker: String, input: Int32, output: Int32, errors: Int32) {
        self.pid = pid
        self.marker = marker
        self.input = input
        self.family = FamilyTracker(root: pid, marker: marker)
        var cont: AsyncStream<String>.Continuation!
        self.lines = AsyncStream(bufferingPolicy: .unbounded) { cont = $0 }
        self.continuation = cont
        _ = fcntl(input, F_SETNOSIGPIPE, 1)

        Thread.detachNewThread { [self] in
            var result: Int32 = 0
            while waitpid(pid, &result, 0) < 0 && errno == EINTR {}
            lock.lock()
            exitStatus = result
            let pending = waiters
            waiters = []
            lock.unlock()
            let code = (result & 0x7f) == 0 ? (result >> 8) & 0xff : 128 + (result & 0x7f)
            pending.forEach { $0.resume(returning: code) }
        }

        family.start { [weak self] in self?.hasExited == false }

        Thread.detachNewThread { [self] in
            var buffer = LineBuffer()
            var chunk = [UInt8](repeating: 0, count: 65536)
            while true {
                var fd = pollfd(fd: output, events: Int16(POLLIN), revents: 0)
                let ready = poll(&fd, 1, 200)
                if ready > 0 {
                    let count = read(output, &chunk, chunk.count)
                    if count > 0 {
                        family.recordIfStale()
                        for line in buffer.append(Data(chunk.prefix(count))) {
                            continuation.yield(line)
                        }
                        continue
                    }
                    if count == 0 { break }
                    if errno != EINTR && errno != EAGAIN { break }
                } else if ready == 0, hasExited {
                    break
                }
            }
            close(output)
            continuation.finish()
        }

        Thread.detachNewThread { [self] in
            var tail = Data()
            var chunk = [UInt8](repeating: 0, count: 8192)
            while true {
                var fd = pollfd(fd: errors, events: Int16(POLLIN), revents: 0)
                let ready = poll(&fd, 1, 200)
                if ready > 0 {
                    let count = read(errors, &chunk, chunk.count)
                    if count > 0 {
                        tail.append(Data(chunk.prefix(count)))
                        if tail.count > 4096 { tail = Data(tail.suffix(4096)) }
                        let redacted = SecretRedactor.redact(String(decoding: tail, as: UTF8.self))
                        lock.lock(); _stderrTail = redacted; lock.unlock()
                        continue
                    }
                    if count == 0 { break }
                    if errno != EINTR && errno != EAGAIN { break }
                } else if ready == 0, hasExited {
                    break
                }
            }
            close(errors)
            lock.withLock { diagnosticsFinished = true }
        }
    }

    // waitpid may win the race with the last stderr read. A descendant can keep the pipe open.
    func finishDiagnostics() async {
        for _ in 0..<25 {
            if lock.withLock({ diagnosticsFinished }) || Task.isCancelled { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    public var hasExited: Bool {
        lock.lock(); defer { lock.unlock() }
        return exitStatus != nil
    }

    public var stderrDiagnostic: String {
        lock.lock(); defer { lock.unlock() }
        return _stderrTail
    }

    @discardableResult
    public func send(_ line: String, bounded: Bool = false) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard inputOpen else { return false }
        // A stalled ACP reader must not hold the process lock indefinitely during Stop.
        let deadline = ContinuousClock.now + .seconds(2)
        if bounded, fcntl(input, F_SETFL, O_NONBLOCK) < 0 { return false }
        let bytes = Array((line + "\n").utf8)
        var offset = 0
        while offset < bytes.count {
            let written = bytes.withUnsafeBytes { write(input, $0.baseAddress! + offset, bytes.count - offset) }
            if written < 0 {
                if bounded && errno == EAGAIN {
                    guard ContinuousClock.now < deadline else { return false }
                    var fd = pollfd(fd: input, events: Int16(POLLOUT), revents: 0)
                    _ = poll(&fd, 1, 50)
                    continue
                }
                if errno == EINTR || errno == EAGAIN { continue }
                return false
            }
            offset += written
        }
        return true
    }

    public func closeInput() {
        lock.lock()
        if inputOpen {
            inputOpen = false
            close(input)
        }
        lock.unlock()
    }

    public func wait() async -> Int32 {
        await withCheckedContinuation { continuation in
            lock.lock()
            if let status = exitStatus {
                lock.unlock()
                let code = (status & 0x7f) == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)
                continuation.resume(returning: code)
                return
            }
            waiters.append(continuation)
            lock.unlock()
        }
    }

    @discardableResult
    public func terminate(grace: TimeInterval = 2) async -> [pid_t] {
        closeInput()
        if !hasExited { family.record() }
        func signalFamily(_ sig: Int32) {
            kill(-pid, sig)
            for member in family.living() { kill(member, sig) }
        }
        signalFamily(SIGTERM)
        let deadline = Date().addingTimeInterval(grace)
        while Date() < deadline {
            if family.living().isEmpty { break }
            try? await Task.sleep(for: .milliseconds(50))
        }
        signalFamily(SIGKILL)
        let killEnd = Date().addingTimeInterval(2)
        while Date() < killEnd {
            if family.living().isEmpty { break }
            signalFamily(SIGKILL)
            try? await Task.sleep(for: .milliseconds(50))
        }
        family.stop()
        return family.living().sorted()
    }
}

/// Shared Seatbelt boundary for runner processes and their descendants.
public enum MinimalKernelPolicy {
    private static func quote(_ path: String) -> String { literal(canonicalFilesystemPath(path)) }

    private static func literal(_ path: String) -> String {
        "\"" + path
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    static func runnerProfile(
        internetAllowed: Bool, unrestricted: Bool = false, remote: Bool = false,
        readOnly: [String], readWrite: [String], runtime: [String],
        cli: BYOCLIKind? = nil, isolatedHome: String? = nil,
        protected: [String] = [], hostPrivateRoot: String, cliHome: String,
        realHome: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) throws -> String {
        let confined = remote || !unrestricted
        let state = isolatedHome.map { [$0] } ?? cli?.localStatePaths.map { realHome + "/" + $0 } ?? []
        let writable = readWrite + state + [canonicalFilesystemPath(cliHome)]
        let readable = readOnly + writable + runtime
        // Never expand a saved grant or CLI state path through a replacement symlink.
        let home = canonicalFilesystemPath(realHome)
        for path in confined ? readable : readOnly {
            guard path.hasPrefix("/"), canonicalFilesystemPath(path) == path,
                  path != "/", path != home, !home.hasPrefix(path + "/"),
                  path != home + "/.ambulando" else {
                throw LocalAgentError.message("Unsafe folder access. Check the agent’s grants and runtime paths.")
            }
        }
        return seatbeltProfile(internetAllowed: internetAllowed,
                               readRoots: confined ? readable : nil,
                               readOnlyFolders: readOnly + protected, hostPrivateRoot: hostPrivateRoot,
                               writeRoots: confined ? writable : nil, cliHome: cliHome, realHome: realHome)
    }

    public static func seatbeltProfile(
        internetAllowed: Bool,
        readRoots: [String]? = nil,
        readOnlyFolders: [String],
        hostPrivateRoot: String,
        writeRoots: [String]? = nil,
        cliHome: String? = nil,
        trustedClaude: Bool = false,
        realHome: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> String {
        var lines: [String] = [
            "(version 1)",
            "(allow default)",
        ]

        if let readRoots {
            lines.append("(deny file-read-data (subpath \(quote(realHome))))")
            for path in readRoots {
                lines.append("(allow file-read-data (subpath \(literal(path))))")
            }
        }

        // When replacing a CLI's own workspace sandbox, constrain writes here first.
        // The protected-path and read-only denials below always take precedence.
        if let writeRoots {
            lines.append("(deny file-write*)")
            for path in writeRoots {
                lines.append("(allow file-write* (subpath \(literal(path))))")
            }
            lines.append(##"(allow file-write* (literal "/dev/null") (literal "/dev/tty") (regex #"^/dev/fd/[0-9]+$"))"##)
        }

        // Jobs run as the same macOS user. Even jobs with broad temp access
        // must not read or overwrite another job's CLI database.
        lines.append(##"(deny file-read* file-write* (regex #"/ambulando-cli-[0-9A-Fa-f]+-[0-9A-Fa-f-]+(/|$)"))"##)
        if let cliHome {
            lines.append("(allow file-read* file-write* (subpath \(quote(cliHome))))")
        }

        // Protect macOS Keychains, Ambulando's human identity vault, and host private DB/secrets.
        let protectedPaths = [
            hostPrivateRoot,
            realHome + "/Library/Keychains",
            "/Library/Keychains",
            realHome + "/Library/Containers/studio.otherstuff.ambulando.mac/Data/Library/Application Support/AmbulandoNative/Identity",
            realHome + "/Library/Containers/studio.otherstuff.ambulando.mac.debug/Data/Library/Application Support/AmbulandoNative/Identity",
        ]
        for path in protectedPaths {
            lines.append("(deny file-read* file-write* (subpath \(quote(path))))")
        }
        // Only Apple's security tool in the trusted process tree needs this file.
        // Never follow a redirected login database into a different protected path.
        let database = canonicalFilesystemPath(realHome) + "/Library/Keychains/login.keychain-db"
        if trustedClaude && canonicalFilesystemPath(database) == database {
            lines.append(#"(allow file-read-data file-read-metadata (require-all (literal \#(literal(database))) (process-path "/usr/bin/security")))"#)
        } else {
            lines.append("(deny mach-lookup (global-name-regex #\".*[Ss]ecurity.*\") (global-name-regex #\".*[Kk]eychain.*\"))")
        }

        // Kernel-level read-only folder enforcement (protects against bash/subprocesses too).
        for folder in readOnlyFolders {
            lines.append("(deny file-write* (subpath \(quote(folder))))")
        }

        // Kernel-level internet-off enforcement: arbitrary Node/curl/python sockets to external IPs fail closed,
        // while loopback (127.0.0.1) stays open for the worker's host-mediated inference gateway.
        if !internetAllowed {
            lines.append("(deny network-outbound)")
            lines.append("(allow network-outbound (remote ip \"localhost:*\"))")
            lines.append("(allow network-outbound (remote unix-socket))")
        }

        return lines.joined(separator: "\n") + "\n"
    }
}
