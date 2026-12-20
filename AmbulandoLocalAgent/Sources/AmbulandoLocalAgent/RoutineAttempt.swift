import Foundation
import Darwin

public enum RoutineActivity: String, Codable, Sendable {
    case preparing, promptSent, turnStarted, modelRequest, toolEvent
}

public struct RoutineSession: Codable, Sendable {
    public let step, agent, job: String
    public let activity: RoutineActivity
    public var providerSession: UUID?
}

public struct RoutineAttempt: Codable, Sendable {
    public let source: String
    public var occurrenceID: String?
    public var state: String
    public var error: String?
    public var preflightCode: String?
    public let startedAt: Date
    public var updatedAt: Date
    public var sessions: [RoutineSession]?
    public private(set) var localStatus: String?
    public private(set) var executing: Bool?

    fileprivate mutating func project(_ answers: RoutineAnswers, executionBusy: Bool) throws {
        executing = executionBusy && state == "running"
        if let occurrenceID, isLowercaseUUID(occurrenceID) { localStatus = try answers.status(occurrenceID)?.rawValue }
    }
}

public enum RoutineReplyLost: LocalizedError {
    case alreadyActive
    case pending(String)
    case completed(String)

    public var errorDescription: String? {
        switch self {
        case .alreadyActive: "A run is still active on this Mac. Open Recent Runs."
        case .pending(let source): "Host reply lost. Check Recent Runs before starting another run. Source \(source)"
        case .completed(let source): "Completed · \(source). Open Recent Runs for the result."
        }
    }
}

struct RoutineLaunchFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }

    static func describe(_ error: Error) -> String {
        if error is AgentKeyChannel.Failure {
            return "Cannot connect to the verified Agent Host. Unlock Ambulando, enable Agents and reopen the app after updates."
        }
        if let failure = error as? Self { return failure.message }
        if let step = error as? RoutineStepFailure { return String(SecretRedactor.redact(step.localizedDescription).prefix(1000)) }
        if let routine = error as? RoutineError { return routine.localizedDescription }
        if error as? ScheduleRecovery == .paused { return "Routine paused. Refresh and choose Enable Routine before testing. Installed schedules will resume." }
        if error is CancellationError { return "Run interrupted. Check Recent Runs before trying again." }
        return "Check the local agent host and network, then check Recent Runs before retrying."
    }
}

/// Public assistant output only, kept apart from the launch journal and
/// channel diagnostics. Read on demand from the executing Mac.
public struct SavedRoutineAnswer: Codable, Sendable, Identifiable {
    public var id: String { step }
    public let step: String
    public let partial: Bool
    public let text: String
    public let data: Data?
}

public enum RoutineSyncStatus: String, Sendable {
    case pendingSync, pendingDelivery, deliveryStopped, posted, privateResult, savedLocally
}

struct RoutineAnswers: Sendable {
    func recordMessage(_ id: String, occurrence: String) throws {
        try Data(id.utf8).write(to: folder(occurrence).appendingPathExtension("message"), options: .atomic)
    }

    func postedMessage(_ occurrence: String) throws -> String? {
        let id = try String(contentsOf: folder(occurrence).appendingPathExtension("message"), encoding: .utf8)
        return isLowercaseUUID(id) ? id : nil
    }

    func mark(_ occurrence: String, _ status: RoutineSyncStatus) throws {
        let url = try folder(occurrence).appendingPathExtension("status")
        try Data(status.rawValue.utf8).write(to: url, options: .atomic)
    }

    func status(_ occurrence: String) throws -> RoutineSyncStatus? {
        let url = try folder(occurrence).appendingPathExtension("status")
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try RoutineSyncStatus(rawValue: String(contentsOf: url, encoding: .utf8))
    }

    let directory: URL

    init(root: URL, scope: RoutineAuthority) throws {
        directory = try AttemptJournal(root: root, scope: scope).directory
    }

    init(directory: URL) { self.directory = directory }

    private func folder(_ occurrence: String) throws -> URL {
        guard isLowercaseUUID(occurrence) else { throw RoutineError.invalidMapping }
        return directory.appendingPathComponent("answers").appendingPathComponent(occurrence)
    }

    // Validate the whole answer set before unlinking any file. The sibling
    // status marker and the journal are durable evidence, even after cleanup.
    func removeAnswers(_ occurrence: String) throws {
        let dir = try folder(occurrence)
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        guard !files.isEmpty, try dir.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false
        else { throw RoutineError.invalidMapping }
        for file in files {
            guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true,
                  try SHA256Hex.of(Data(JSONDecoder().decode(SavedRoutineAnswer.self,
                      from: Data(contentsOf: file)).step.utf8)) == file.lastPathComponent
            else { throw RoutineError.invalidMapping }
        }
        for file in files { try FileManager.default.removeItem(at: file) }
    }

    func hasSavedStep(_ occurrence: String) throws -> Bool {
        let url = try folder(occurrence)
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        return try FileManager.default.contentsOfDirectory(atPath: url.path).contains { $0.count == 64 }
    }

    func save(_ answer: SavedRoutineAnswer, occurrence: String) throws {
        let dir = try folder(occurrence)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let url = dir.appendingPathComponent(SHA256Hex.of(Data(answer.step.utf8)))
        try JSONEncoder().encode(answer).write(to: url, options: .atomic)
    }

    func load(_ occurrence: String) throws -> [SavedRoutineAnswer] {
        let dir = try folder(occurrence)
        guard FileManager.default.fileExists(atPath: dir.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            .map { try JSONDecoder().decode(SavedRoutineAnswer.self, from: Data(contentsOf: $0)) }
            .sorted { $0.step < $1.step }
    }
}

extension AgentRoutineSetup {
    public static func postedMessage(boundary: [String], occurrence: String) async throws -> String? {
        let journal = try AttemptJournal(root: AttemptJournal.root(), boundary: boundary)
        return try RoutineAnswers(directory: journal.directory).postedMessage(occurrence)
    }

    public static func syncStatus(boundary: [String], occurrence: String) async throws -> RoutineSyncStatus? {
        let journal = try AttemptJournal(root: AttemptJournal.root(), boundary: boundary)
        return try RoutineAnswers(directory: journal.directory).status(occurrence)
    }

    public static func savedAnswers(origin: String, service: String, workspace: String, app: String,
                                    owner: String, channel: String, routine: String, version: String,
                                    occurrence: String) async throws -> [SavedRoutineAnswer] {
        let boundary = [origin, service, workspace, app, owner, channel, routine, version]
        let journal = try AttemptJournal(root: AttemptJournal.root(), boundary: boundary)
        return try RoutineAnswers(directory: journal.directory).load(occurrence)
    }
}

// Cross-process journal. Never persist inputs, outputs or signing material here.
struct AttemptJournal: Sendable {
    let directory: URL

    static func root() throws -> URL {
        guard let home = getpwuid(getuid())?.pointee.pw_dir else { throw RoutineError.unsupportedAuthority }
        return URL(fileURLWithPath: String(cString: home))
            .appendingPathComponent("Library/Application Support/AmbulandoLocalAgent")
    }

    // Desktop preflight failures belong in the app container. Only the host
    // can create locks or update execution state in its private directory.
    static func desktopRoot() throws -> URL {
        try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                    appropriateFor: nil, create: true).appendingPathComponent("AmbulandoDesktop")
    }

    init(directory: URL) { self.directory = directory }

    func deleteCompletedAnswers(_ occurrence: String, isQueued: () throws -> Bool) throws {
        guard let launch = try acquire() else { throw RoutineReplyLost.alreadyActive }
        defer { close(launch) }
        guard let execution = try acquire(".execution") else { throw RoutineReplyLost.alreadyActive }
        defer { close(execution) }
        let answers = RoutineAnswers(directory: directory)
        let matches = try rows(recover: false, readOnly: false).filter { $0.occurrenceID == occurrence }
        guard try !isQueued(), matches.count == 1, matches.first?.state == "completed",
              let status = try answers.status(occurrence), [.posted, .privateResult].contains(status)
        else { throw RoutineError.writeUnconfirmed }
        try answers.removeAnswers(occurrence)
    }

    func reconcile(_ occurrence: String, status: RoutineSyncStatus) throws {
        guard let execution = try acquire(".execution") else { throw RoutineError.writeUnconfirmed }
        defer { close(execution) }
        for var row in try rows(recover: false, readOnly: false)
            where row.occurrenceID == occurrence && ["running", "pendingSync", "failed"].contains(row.state) {
            row.state = status == .savedLocally ? "savedLocally" : "completed"
            row.error = nil
            row.updatedAt = Date()
            try JSONEncoder().encode(row).write(to: file(row.source), options: .atomic)
        }
    }

    init(root: URL, boundary: [String]) throws {
        directory = root.appendingPathComponent("routine-attempts")
            .appendingPathComponent(SHA256Hex.of(try JSONEncoder().encode(boundary)))
    }

    init(root: URL, scope: RoutineAuthority) throws {
        try self.init(root: root, boundary: [scope.origin, scope.service, scope.workspace, scope.app,
                                            scope.owner, scope.channel, scope.routine, scope.edition])
    }

    func file(_ source: String) throws -> URL {
        guard isLowercaseUUID(source) else { throw RoutineError.invalidMapping }
        return directory.appendingPathComponent(source).appendingPathExtension("json")
    }

    func list(readOnly: Bool = false) throws -> [RoutineAttempt] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        // A process exit releases the launch lock. An abandoned local attempt must
        // never be relaunched automatically. Verified server history takes precedence.
        let lock = try acquire(readOnly: readOnly)
        defer { if let lock { close(lock) } }
        let execution = try lock == nil ? nil : acquire(".execution", readOnly: readOnly)
        defer { if let execution { close(execution) } }
        var result = try rows(recover: execution != nil, readOnly: readOnly)
        if readOnly {
            let fd = open(directory.appendingPathComponent(".execution").path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
            defer { if fd >= 0 { close(fd) } }
            let busy = fd >= 0 && flock(fd, LOCK_SH | LOCK_NB) != 0 && errno == EWOULDBLOCK
            for index in result.indices {
                try result[index].project(RoutineAnswers(directory: directory), executionBusy: busy && index == 0)
            }
        }
        return result
    }

    private func rows(recover: Bool, readOnly: Bool) throws -> [RoutineAttempt] {
        try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
            .map { url in
                var row = try JSONDecoder().decode(RoutineAttempt.self, from: Data(contentsOf: url))
                if recover && ["starting", "running"].contains(row.state) {
                    row.state = "failed"
                    row.error = "Launch interrupted. Check Recent Runs before trying again."
                    if !readOnly {
                        row.updatedAt = Date()
                        try JSONEncoder().encode(row).write(to: url, options: .atomic)
                    }
                }
                // Older hosts collapsed sync errors into "failed". A saved
                // step alone proves neither a complete run nor a failed one.
                if readOnly, let occurrence = row.occurrenceID, ["failed", "pendingSync"].contains(row.state) {
                    let answers = RoutineAnswers(directory: directory)
                    switch try answers.status(occurrence) {
                    case .pendingSync: row.state = "pendingSync"
                    case .savedLocally:
                        row.state = "savedLocally"
                        row.error = nil
                    case .pendingDelivery, .deliveryStopped, .posted, .privateResult:
                        row.state = "completed"
                        row.error = nil
                    case nil:
                        if try answers.hasSavedStep(occurrence) { row.state = "unconfirmed" }
                    }
                }
                return row
            }
            .sorted { $0.startedAt > $1.startedAt }
    }

    private func acquire(_ name: String = ".launch", readOnly: Bool = false) throws -> Int32? {
        if readOnly {
            let fd = open(directory.appendingPathComponent(name).path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
            guard fd >= 0 else { return nil }
            if flock(fd, LOCK_SH | LOCK_NB) == 0 { return fd }
            close(fd)
            return nil
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let fd = open(directory.appendingPathComponent(name).path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw RoutineError.writeUnconfirmed }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 { return fd }
        let busy = errno == EWOULDBLOCK
        close(fd)
        guard busy else { throw RoutineError.writeUnconfirmed }
        return nil
    }

    func begin(_ source: String, failure: String? = nil, preflightCode: String? = nil) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let now = Date()
        let row = RoutineAttempt(source: source, state: failure == nil ? "starting" : "failed",
                                 error: failure, preflightCode: preflightCode, startedAt: now, updatedAt: now)
        let temporary = directory.appendingPathComponent(UUID().uuidString)
        try JSONEncoder().encode(row).write(to: temporary, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: temporary) }
        do { try FileManager.default.linkItem(at: temporary, to: file(source)) }
        catch CocoaError.fileWriteFileExists {
            throw RoutineLaunchFailure(message: "This run was already requested. Open Recent Runs.")
        }
    }

    // Parallel steps can share one occurrence. Only the host writes active
    // rows, synchronously within the lifetime of the corresponding worker.
    private static let activityLock = NSLock()
    func activity(_ source: String, occurrence: String, session: RoutineSession, ended: Bool = false) throws {
        try Self.activityLock.withLock {
            let url = try file(source)
            var row = try JSONDecoder().decode(RoutineAttempt.self, from: Data(contentsOf: url))
            guard row.source == source, row.state == "running", row.occurrenceID == occurrence else { return }
            var sessions = (row.sessions ?? []).filter { $0.job != session.job }
            if !ended { sessions.append(session) }
            row.sessions = sessions
            row.updatedAt = Date()
            try JSONEncoder().encode(row).write(to: url, options: .atomic)
        }
    }

    func update(_ source: String, _ state: String, occurrence: String? = nil, error: Error? = nil) throws {
        let url = try file(source)
        var row = try JSONDecoder().decode(RoutineAttempt.self, from: Data(contentsOf: url))
        guard row.source == source, ["starting", "running"].contains(row.state) else { return }
        row.state = state
        row.updatedAt = Date()
        row.occurrenceID = occurrence ?? row.occurrenceID
        row.error = error.map(RoutineLaunchFailure.describe)
        try JSONEncoder().encode(row).write(to: url, options: .atomic)
    }

    // The authenticated host owns this lock independently of the desktop.
    // Persist the outcome before sending a reply that may never arrive.
    func runOnHost(_ source: String, operation: @Sendable () async throws -> Data) async throws -> Data {
        guard let execution = try acquire(".execution") else {
            throw RoutineLaunchFailure(message: "Another run is active. Open Recent Runs.")
        }
        defer { close(execution) }
        let row = try JSONDecoder().decode(RoutineAttempt.self, from: Data(contentsOf: file(source)))
        guard row.source == source, row.state == "starting", row.occurrenceID == nil else {
            throw RoutineLaunchFailure(message: "This request is no longer pending. Open Recent Runs.")
        }
        let result: Data
        do { result = try await operation() }
        catch {
            try update(source, "failed", error: error)
            throw error
        }
        try update(source, "completed")
        return result
    }

    func perform(_ source: String, retryPending: Bool = false, operation: @Sendable () async throws -> Data) async throws -> Data {
        guard let lock = try acquire() else {
            throw RoutineLaunchFailure(message: "A run is already starting or running. Open Recent Runs.")
        }
        defer { close(lock) }
        guard let execution = try acquire(".execution") else { throw RoutineReplyLost.alreadyActive }
        // Persist abandoned attempts while both locks are ours. Otherwise a
        // new run masks the previous crash for the duration of its launch.
        do {
            defer { close(execution) }
            _ = try rows(recover: true, readOnly: false)
            if retryPending, let bytes = try? Data(contentsOf: file(source)),
               var row = try? JSONDecoder().decode(RoutineAttempt.self, from: bytes),
               row.source == source, row.state == "failed", row.occurrenceID == nil || row.occurrenceID == source {
                // The host rechecks the unconsumed admission before signing a unique start.
                row.state = "starting"
                row.error = nil
                row.occurrenceID = nil
                try JSONEncoder().encode(row).write(to: file(source), options: .atomic)
            } else {
                try begin(source)
            }
        }
        do {
            let value = try await operation()
            try update(source, "completed")
            return value
        } catch {
            // Serialize loss of the client connection with host acceptance.
            // A late request cannot enter runOnHost after we close its attempt.
            guard let execution = try acquire(".execution") else { throw RoutineReplyLost.pending(source) }
            defer { close(execution) }
            let row = try JSONDecoder().decode(RoutineAttempt.self, from: Data(contentsOf: file(source)))
            if row.state == "completed" { throw RoutineReplyLost.completed(source) }
            if row.state == "failed", let reason = row.error { throw RoutineLaunchFailure(message: reason) }
            try update(source, "failed", error: error)
            throw RoutineLaunchFailure(message: RoutineLaunchFailure.describe(error))
        }
    }
}

extension AgentRoutineSetup {
    public static func recordFailure(origin: String, service: String, workspace: String, app: String,
                                     owner: String, channel: String, routine: String, version: String,
                                     source: String, message: String, preflightCode: String? = nil) async throws {
        let journal = try AttemptJournal(root: AttemptJournal.desktopRoot(), boundary: [origin, service, workspace, app,
                                                                               owner, channel, routine, version])
        do { try journal.begin(source, failure: String(SecretRedactor.redact(message).prefix(1000)), preflightCode: preflightCode) }
        catch is RoutineLaunchFailure { return } // Existing attempts own their terminal status.
    }

    public static func attempts(origin: String, service: String, workspace: String, app: String,
                                owner: String, channel: String, routine: String, version: String) async throws -> [RoutineAttempt] {
        let boundary = [origin, service, workspace, app, owner, channel, routine, version]
        let local = try AttemptJournal(root: AttemptJournal.desktopRoot(), boundary: boundary).list()
        let host = try AttemptJournal(root: AttemptJournal.root(), boundary: boundary).list(readOnly: true)
        let accepted = Set(host.map(\.source))
        return (host + local.filter { !accepted.contains($0.source) }).sorted { $0.startedAt > $1.startedAt }
    }
}
