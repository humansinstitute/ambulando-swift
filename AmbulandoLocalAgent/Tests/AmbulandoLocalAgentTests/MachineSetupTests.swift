import Foundation
import Security
import Testing
@testable import AmbulandoLocalAgent

@Test func machinePrerequisites() {
    // Build 308 on the laptop had neither a team nor profiles or groups.
    #expect(RoutineSetup.prerequisites(team: nil, profiles: false, service: true, matchingSigner: true, group: false) == .signing)
    let team = "TEAM123456"
    #expect(RoutineSetup.prerequisites(team: team, profiles: true, service: true, matchingSigner: false, group: true) == .signing)
    #expect(RoutineSetup.prerequisites(team: team, profiles: false, service: true, matchingSigner: true, group: false) == .profile)
    #expect(RoutineSetup.prerequisites(team: team, profiles: true, service: false, matchingSigner: true, group: false) == .service)
    #expect(RoutineSetup.prerequisites(team: team, profiles: true, service: true, matchingSigner: true, group: false) == .entitlement)
    #expect(RoutineSetup.prerequisites(team: team, profiles: true, service: true, matchingSigner: true, group: true) == nil)
    #expect(MachineIssue.security(errSecInteractionNotAllowed) == .locked)
    #expect(MachineIssue.security(errSecMissingEntitlement) == .entitlement)
}

@Test func machineSetupReconciles() throws {
    let path = NSTemporaryDirectory() + UUID().uuidString
    defer { try? FileManager.default.removeItem(atPath: path) }
    var creations = 0
    func create(_ reserve: () throws -> Void) throws -> Data {
        try reserve()
        creations += 1
        return Data([1])
    }
    #expect(throws: MachineIssue.locked) {
        try InstallationSetup.ensure(at: path, lookup: { throw MachineIssue.locked }, create: create)
    }
    #expect(creations == 0)
    #expect(throws: MachineIssue.custody) {
        try InstallationSetup.ensure(at: path, lookup: { nil }, create: create)
    }
    #expect(throws: MachineIssue.ambiguous) {
        try InstallationSetup.ensure(at: path, lookup: { nil }, create: create)
    }
    let recovered = try InstallationSetup.ensure(at: path, lookup: { Data([1]) }, create: create)
    #expect(recovered == Data([1]))
    #expect(creations == 1)
}

@Test func machineSetupConcurrent() {
    let path = NSTemporaryDirectory() + UUID().uuidString
    let key = URL(fileURLWithPath: path + ".test")
    defer {
        try? FileManager.default.removeItem(atPath: path)
        try? FileManager.default.removeItem(at: key)
    }
    DispatchQueue.concurrentPerform(iterations: 16) { _ in
        let point = try? InstallationSetup.ensure(at: path, lookup: { try? Data(contentsOf: key) }, create: { reserve in
            try reserve()
            try Data([2]).write(to: key, options: .withoutOverwriting)
            return Data([2])
        })
        #expect(point == Data([2]))
    }
}

@Test func machineCreationInterrupted() throws {
    let path = NSTemporaryDirectory() + UUID().uuidString
    defer { try? FileManager.default.removeItem(atPath: path) }
    for issue in [MachineIssue.locked, .custody] {
        #expect(throws: issue) {
            try InstallationSetup.ensure(at: path, lookup: { nil }) { reserve in
                try reserve()
                throw issue
            }
        }
    }
    #expect(throws: MachineIssue.ambiguous) {
        try InstallationSetup.ensure(at: path, lookup: { nil }) { _ in
            Issue.record("Repeated an uncertain permanent creation")
            return Data()
        }
    }
    let point = try InstallationSetup.ensure(at: path, lookup: { Data([3]) }) { _ in Data() }
    #expect(point == Data([3]))
}
