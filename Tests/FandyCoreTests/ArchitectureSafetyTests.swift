import Foundation
import Testing
@testable import FandyCore

@Test func idleReadFailureDoesNotAcquireExternalFanOwnership() {
    let spy = FanSpy()
    let coordinator = HelperCoordinator(io: spy, capabilities: qualifiedCapabilities(), read: {
        if spy.inventoryFailure { throw ControlError.invalidSnapshot }
        return spy.snapshot()
    }, clock: { spy.now })
    #expect(coordinator.startup())
    spy.calls = []; spy.fans[0].mode = .manual; spy.inventoryFailure = true
    #expect(!coordinator.status().automaticVerified)
    coordinator.watchdog(); coordinator.watchdog()
    #expect(spy.calls.isEmpty); #expect(spy.fans[0].mode == .manual)
    spy.inventoryFailure = false
    #expect(!coordinator.status().automaticVerified)
    coordinator.watchdog(); #expect(spy.calls.isEmpty)
    spy.fans[0].mode = .automatic
    #expect(coordinator.status().automaticVerified)
}

@Test func observationFailureRetainsRetriesForAnActualFailedRelease() {
    let spy = FanSpy(); spy.failAuto = 0
    let coordinator = HelperCoordinator(io: spy, capabilities: qualifiedCapabilities(), read: {
        throw ControlError.invalidSnapshot
    }, clock: { spy.now })
    #expect(!coordinator.startup()); _ = coordinator.status()
    spy.failAuto = nil; spy.calls = []; coordinator.watchdog()
    #expect(spy.calls == ["auto0", "auto1"])
    #expect(spy.fans.allSatisfy { $0.mode == .automatic })
}

private func delayedCoordinator(_ spy: FanSpy, stage: HardwareStage = .qualifiedControl,
                                delay: @escaping () -> Void) throws -> (HelperCoordinator, ControlLease, UUID) {
    let coordinator = HelperCoordinator(io: spy, capabilities: qualifiedCapabilities(stage: stage), read: {
        delay(); return spy.snapshot()
    }, clock: { spy.now })
    #expect(coordinator.startup()); for _ in 0..<5 { _ = coordinator.status() }
    let owner = UUID()
    let lease = try coordinator.begin(LeaseRequest(generation: 1, required: SensorRole.safety), owner: owner)
    let snapshot = try #require(coordinator.status().snapshot)
    try coordinator.apply(TargetRequest(leaseID: lease.id, generation: 1, snapshotID: snapshot.id,
        targets: [FanTarget(0, 4000), FanTarget(1, 4000)]), owner: owner)
    return (coordinator, lease, owner)
}

@Test func returningLateReadCannotWritePastHeartbeatOrQualificationDeadline() throws {
    for stage in [HardwareStage.qualifiedControl, .curveQualification] {
        let spy = FanSpy(); var delay = false
        let (coordinator, _, _) = try delayedCoordinator(spy, stage: stage) {
            if delay { spy.now += 11 }
        }
        spy.hot = true; spy.calls = []; delay = true
        coordinator.watchdog()
        #expect(spy.calls == ["auto0", "auto1"])
        #expect(spy.fans.allSatisfy { $0.mode == .automatic })
    }
}

@Test func returningLateNormalizationCannotApplyAnExpiredLease() throws {
    let spy = FanSpy()
    let (coordinator, lease, owner) = try delayedCoordinator(spy) {}
    let snapshot = try #require(coordinator.status().snapshot)
    spy.calls = []
    spy.normalize = { targets in spy.now += 11; return targets }
    #expect(throws: ControlError.staleSession) {
        try coordinator.apply(TargetRequest(leaseID: lease.id, generation: 1, snapshotID: snapshot.id,
            targets: [FanTarget(0,4100),FanTarget(1,4100)]), owner: owner)
    }
    #expect(spy.calls == ["auto0", "auto1"])
}

@Test func latePostWriteAcquisitionCannotAcknowledgeExpiredControl() throws {
    let spy = FanSpy(); var delayAfterWrite = false
    let (coordinator, lease, owner) = try delayedCoordinator(spy) {
        if delayAfterWrite && spy.calls.contains("target1") { spy.now += 11 }
    }
    let snapshot = try #require(coordinator.status().snapshot)
    spy.calls = []; delayAfterWrite = true
    #expect(throws: ControlError.staleSession) {
        try coordinator.apply(TargetRequest(leaseID: lease.id, generation: 1, snapshotID: snapshot.id,
            targets: [FanTarget(0, 4100), FanTarget(1, 4100)]), owner: owner)
    }
    #expect(spy.calls.suffix(2) == ["auto0", "auto1"])
    #expect(spy.fans.allSatisfy { $0.mode == .automatic })
}

@Test func batchAdapterTargetsEachFanBeforeNextAdmission() throws {
    let spy = FanSpy(); spy.fans = spy.fans.map { var fan = $0; fan.mode = .automatic; return fan }
    try FanRestoration.apply([FanTarget(0, 4000), FanTarget(1, 4000)], using: spy)
    #expect(spy.calls == ["manual0", "target0", "manual1", "target1"])
}

@Test func secondModeFailureRestoresBothAfterFirstTarget() {
    let spy = FanSpy(); spy.fans = spy.fans.map { var fan = $0; fan.mode = .automatic; return fan }; spy.failManual = 1
    #expect(throws: (any Error).self) {
        try FanRestoration.apply([FanTarget(0, 4000), FanTarget(1, 4000)], using: spy)
    }
    #expect(spy.calls == ["manual0", "target0", "manual1", "auto0", "auto1"])
    #expect(spy.fans.allSatisfy { $0.mode == .automatic })
}

@Test func qualificationHardDeadlineWinsWhileHeartbeatIsStillFresh() throws {
    let spy = FanSpy(); var late = false
    let (coordinator, lease, owner) = try delayedCoordinator(spy, stage: .curveQualification) {
        if late { spy.now += 7 }
    }
    spy.now = 19
    let snapshot = try #require(coordinator.status().snapshot)
    try coordinator.apply(TargetRequest(leaseID: lease.id, generation: 1, snapshotID: snapshot.id,
        targets: [FanTarget(0, 4100), FanTarget(1, 4100)]), owner: owner)
    spy.calls = []; late = true
    coordinator.watchdog() // Read returns at 26, past deadline 25, heartbeat only 7s old.
    #expect(spy.calls == ["auto0", "auto1"])
}

@Test func returningLateStatusRestoresWithoutReportingAnOwnedSnapshot() throws {
    let spy = FanSpy(); var late = false
    let (coordinator, _, _) = try delayedCoordinator(spy) { if late { spy.now += 11 } }
    spy.calls = []; late = true
    let status = coordinator.status()
    #expect(status.snapshot == nil); #expect(status.automaticVerified)
    #expect(spy.calls == ["auto0", "auto1"])
}

@Test func idleControllerFailureDistinguishesObservationFromFailedRelease() throws {
    var machine = ControlMachine()
    #expect(machine.observationFailed(ControlError.invalidSnapshot) == .none)
    #expect(machine.state == .system)
    let report = try Wire.decode(RestorationReport.self, from: Data("{\"fans\":[]}".utf8))
    #expect(!report.verified)
    #expect(machine.observationFailed(ControlError.invalidSnapshot, restoration: report) == .restore(generation: 1))
    #expect(machine.state == .restoringSystem)
}

@Test func sensorPollingBudgetNeverDelaysHeartbeatExpiryOrExplicitRelease() throws {
    let spy = FanSpy(); var reads = 0
    let (coordinator, _, _) = try delayedCoordinator(spy) { reads += 1 }
    let initial = reads
    coordinator.watchdog(); #expect(reads == initial + 1)
    spy.now += 0.1; coordinator.watchdog(); #expect(reads == initial + 1)
    spy.now = 10.5; spy.hot = true; coordinator.watchdog()
    #expect(reads == initial + 2); #expect(spy.fans.map(\.targetRPM) == [4000, 4000])
    spy.now = 19.9; coordinator.watchdog()
    let lastRead = reads; spy.calls = []
    spy.now = 20; coordinator.watchdog()
    #expect(reads == lastRead); #expect(spy.calls == ["auto0", "auto1"])
    #expect(spy.fans.allSatisfy { $0.mode == .automatic })
}

@Test func firstAcquisitionIsCreditedOnceWithinItsLimit() throws {
    let spy = FanSpy(), owner = UUID()
    for index in spy.fans.indices { spy.fans[index].mode = .automatic }
    func leased(expiresAt: Bool = false) throws -> HelperSafety {
        var safety = HelperSafety(); safety.restorationFinished(true)
        _ = try safety.begin(owner: owner, generation: 1, required: [], snapshot: spy.snapshot(), now: spy.now, qualification: expiresAt)
        return safety
    }
    var credited = try leased()
    try credited.creditAcquisition(from: spy.now, to: spy.now + 20)
    try credited.requireLiveLease(at: spy.now + 29)
    #expect(credited.expired(at: spy.now + 30)) // Normal ten-second expiry resumes.
    var tooLong = try leased()
    #expect(throws: ControlError.staleSession) { try tooLong.creditAcquisition(from: spy.now, to: spy.now + 21.1) }
    var alreadyExpired = try leased()
    #expect(throws: ControlError.staleSession) { try alreadyExpired.creditAcquisition(from: spy.now + 10, to: spy.now + 11) }
    var trial = try leased(expiresAt: true)
    #expect(throws: ControlError.staleSession) { try trial.creditAcquisition(from: spy.now, to: spy.now + 20) }
    var released = try leased(); _ = released.disconnect(owner: owner)
    #expect(throws: ControlError.staleSession) { try released.creditAcquisition(from: spy.now, to: spy.now + 1) }
}

@Test func firmwareReclaimIsReacquiredOnceWithoutLosingTheLease() throws {
    for mixed in [false, true] {
        let spy = FanSpy(), owner = UUID()
        var handover = false
        let coordinator = HelperCoordinator(io: spy, capabilities: qualifiedCapabilities(), read: {
            var value = spy.snapshot(); value.fanHandoverActive = handover; return value
        }, clock: { spy.now })
        #expect(coordinator.startup())
        let lease = try coordinator.begin(LeaseRequest(generation: 1, required: []), owner: owner)
        let maximum = spy.fans.map { FanTarget($0.id, $0.maximumRPM) }
        func apply() throws {
            let snapshot = try #require(coordinator.status().snapshot)
            try coordinator.apply(TargetRequest(leaseID: lease.id, generation: 1, snapshotID: snapshot.id, targets: maximum), owner: owner)
        }
        func reclaim() {
            spy.fans[0].mode = .system; spy.fans[0].targetRPM = 0
            if !mixed { spy.fans[1].mode = .system; spy.fans[1].targetRPM = 0 }
        }
        try apply(); #expect(spy.fans.allSatisfy { $0.mode == .manual })
        spy.now += 1; reclaim(); coordinator.watchdog()
        #expect(coordinator.leaseOwner == owner)
        #expect(spy.fans.allSatisfy { $0.mode.isAutomatic })
        spy.now += 1; try apply()
        #expect(spy.fans.allSatisfy { $0.mode == .manual && $0.targetRPM == $0.maximumRPM })
        // A fan leaving manual mode during a held handover is not a firmware reclaim.
        if mixed { handover = true; spy.now += 40; _ = coordinator.status() }
        spy.now += 1; reclaim(); coordinator.watchdog()
        #expect(coordinator.leaseOwner == nil && spy.fans.allSatisfy { $0.mode.isAutomatic })
    }
}

@Test func reclaimLimitStartsOverWithEachLease() throws {
    let spy = FanSpy(), owner = UUID()
    let coordinator = HelperCoordinator(io: spy, capabilities: qualifiedCapabilities(), read: {
        var value = spy.snapshot(); value.fanHandoverActive = false; return value
    }, clock: { spy.now })
    #expect(coordinator.startup())
    let maximum = spy.fans.map { FanTarget($0.id, $0.maximumRPM) }
    for generation in UInt64(1)...2 {
        let lease = try coordinator.begin(LeaseRequest(generation: generation, required: []), owner: owner)
        let snapshot = try #require(coordinator.status().snapshot)
        try coordinator.apply(TargetRequest(leaseID: lease.id, generation: generation, snapshotID: snapshot.id, targets: maximum), owner: owner)
        spy.now += 1
        for index in spy.fans.indices { spy.fans[index].mode = .system; spy.fans[index].targetRPM = 0 }
        coordinator.watchdog()
        #expect(coordinator.leaseOwner == owner)
        #expect(coordinator.restore() && coordinator.leaseOwner == nil)
        spy.now += 1
    }
}

private func gpuLost(_ snapshot: HardwareSnapshot) -> HardwareSnapshot {
    var value = snapshot; value.gpuPoweredDown = true
    value.sensors = value.sensors.map { SensorRole.gpu.contains($0.role) ? SensorReading($0.role, nil, at: $0.sampledAt, sequence: $0.sequence, health: .missing) : $0 }
    return value
}
@Test func gpuSensorLossKeepsTheSelectionAndResumesAfterSustainedReadings() throws {
    var machine = ControlMachine(); _ = try machine.select(BuiltInProfiles.gaming)
    func activate(from start: Int) {
        for t in start..<(start + 5) {
            if case .apply(_, let generation, _, _) = machine.step(fixture(at: Double(t)), now: Double(t)) { machine.applied(generation: generation) }
        }
    }
    #expect(machine.pauseForGPUPowerDown() == nil) // Nothing to pause before control starts.
    activate(from: 1); #expect(machine.state == .customActive && !machine.awaitingSensors)
    #expect(machine.pauseForGPUPowerDown() == .restore(generation: machine.generation))
    machine.restored(generation: machine.generation, verified: true)
    #expect(machine.awaitingSensors && machine.selected.id == BuiltInProfiles.gaming.id && machine.fault == nil)
    // A flicker restarts the wait.
    for t in 7...20 { #expect(machine.step(fixture(at: Double(t)), now: Double(t)) == .none) }
    #expect(machine.step(gpuLost(fixture(at: 21)), now: 21) == .none)
    for t in 22...51 { #expect(machine.step(fixture(at: Double(t)), now: Double(t)) == .none && machine.awaitingSensors) }
    #expect(machine.step(fixture(at: 52), now: 52) == .none); #expect(!machine.awaitingSensors)
    activate(from: 53); #expect(machine.state == .customActive)
    // An unverified handback is still a fault, and choosing System ends the wait.
    var unverified = machine; _ = unverified.pauseForGPUPowerDown()
    unverified.restored(generation: unverified.generation, verified: false); #expect(unverified.state == .fault)
    _ = machine.pauseForGPUPowerDown(); _ = try machine.select(BuiltInProfiles.system)
    #expect(!machine.awaitingSensors)
}
@Test func helperReportsTheGPUPowerDownThatEndedALeaseUntilRelease() throws {
    for throughWatchdog in [true, false] {
        let spy = FanSpy(), owner = UUID(); var lost = false
        let coordinator = HelperCoordinator(io: spy, capabilities: qualifiedCapabilities(), read: {
            lost ? gpuLost(spy.snapshot()) : spy.snapshot()
        }, clock: { spy.now })
        #expect(coordinator.startup())
        for _ in 0..<5 { spy.now += 0.5; _ = coordinator.status() }
        let lease = try coordinator.begin(LeaseRequest(generation: 1, required: SensorRole.safety), owner: owner)
        let snapshot = try #require(coordinator.status().snapshot)
        let request = TargetRequest(leaseID: lease.id, generation: 1, snapshotID: snapshot.id, targets: spy.fans.map { FanTarget($0.id, $0.maximumRPM) })
        try coordinator.apply(request, owner: owner)
        #expect(coordinator.status().gpuPowerLoss == false)
        spy.now += 1; lost = true
        if throughWatchdog { coordinator.watchdog() } else { _ = coordinator.status() }
        #expect(coordinator.leaseOwner == nil && spy.fans.allSatisfy { $0.mode.isAutomatic })
        lost = false
        #expect(throws: (any Error).self) { try coordinator.apply(request, owner: owner) }
        #expect(coordinator.status().gpuPowerLoss == true)
        #expect(coordinator.restore() && coordinator.status().gpuPowerLoss == false)
    }
}
