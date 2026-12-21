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

@Test func customLeaseRequiresFiveDistinctHealthyAcquisitionsForItsOwnSensors() throws {
    for problem in ["gpu", "trackpad", "failed read", "duplicate", "ownership", "bounds", "gap", "stalled"] {
        let io = FanSpy(), repeated = UUID()
        var index = 0
        let helper = HelperCoordinator(io: io, capabilities: qualifiedCapabilities(), read: {
            var snapshot = io.snapshot()
            if problem == "duplicate" && index < 5 { snapshot.id = repeated }
            if problem == "stalled" && index < 5 {
                for i in snapshot.sensors.indices { snapshot.sensors[i].sequence = 1 }
            }
            if index == 2 {
                switch problem {
                case "gpu": snapshot.sensors.removeAll { $0.role == .gpuPeak }
                case "trackpad": snapshot.sensors.removeAll { $0.role == .trackpad }
                case "failed read": throw ControlError.invalidSnapshot
                case "ownership": snapshot.fans[1].mode = .manual
                case "bounds": snapshot.fans[1].maximumRPM += 300
                default: break
                }
            }
            return snapshot
        }, clock: { io.now })
        #expect(helper.startup())
        for step in 0..<4 {
            index = step
            _ = helper.status()
            io.now += 1
        }
        index = 4
        if problem == "gap" { io.now += 4 }
        let request = LeaseRequest(generation: 1, required: SensorRole.safety.union([.trackpad]))
        #expect(throws: (any Error).self, "\(problem)") { try helper.begin(request, owner: UUID()) }
        #expect(helper.leaseOwner == nil && io.validatedInventories.isEmpty, "\(problem)")
        if helper.leaseOwner == nil {
            for step in 5...9 {
                index = step
                io.now += 1
                _ = helper.status()
            }
            let owner = UUID()
            _ = try helper.begin(request, owner: owner)
            #expect(helper.leaseOwner == owner)
        }
    }
}

@Test func healthyHistoryOutlivesCommandReferencesAndIgnoresUnrelatedSensors() throws {
    let io = FanSpy()
    let helper = HelperCoordinator(io: io, capabilities: qualifiedCapabilities(), read: {
        var snapshot = io.snapshot()
        snapshot.sensors.removeAll { $0.role == .trackpad }
        return snapshot
    }, clock: { io.now })
    #expect(helper.startup())
    let first = try #require(helper.status().snapshot)
    for _ in 1...3 {
        io.now += 1.3
        _ = helper.status()
    }
    io.now += 1.3
    let owner = UUID()
    let lease = try helper.begin(LeaseRequest(generation: 1, required: SensorRole.safety), owner: owner)
    let stale = TargetRequest(leaseID: lease.id, generation: 1, snapshotID: first.id,
        targets: [FanTarget(0, 3000), FanTarget(1, 3000)])
    #expect(throws: ControlError.malformedMessage) { try helper.apply(stale, owner: owner) }
    #expect(io.validatedInventories.isEmpty && helper.lastRestoration?.verified == true)
}

@Test func maxStillNeedsOnlyOneFreshFanObservation() throws {
    let io = FanSpy()
    let helper = HelperCoordinator(io: io, capabilities: qualifiedCapabilities(), read: {
        var snapshot = io.snapshot()
        snapshot.sensors = []
        return snapshot
    }, clock: { io.now })
    #expect(helper.startup())
    let owner = UUID()
    _ = try helper.begin(LeaseRequest(generation: 1, required: []), owner: owner)
    #expect(io.snapshotReads == 1 && helper.leaseOwner == owner)
}

@Test func statusRevokesUnstartedLeaseAfterUnexpectedGlobalHandover() throws {
    let io = FanSpy()
    var handover = false
    let helper = HelperCoordinator(io: io, capabilities: qualifiedCapabilities(), read: {
        var snapshot = io.snapshot()
        snapshot.fanHandoverActive = handover
        return snapshot
    }, clock: { io.now })
    #expect(helper.startup())
    _ = try helper.begin(LeaseRequest(generation: 1, required: []), owner: UUID())
    handover = true
    let result = helper.status()
    #expect(result.fault != nil && helper.leaseOwner == nil)
    #expect(io.validatedInventories.isEmpty && helper.lastRestoration?.verified == true)
}

@Test func intelLeaseNeedsConsentAndRejectsCurveTargets() throws {
    var request = LeaseRequest(generation: 1, required: [])
    #expect(!request.permitsIntelTrial)
    request.intelConsent = true
    #expect(try Wire.decodeCommand(LeaseRequest.self, from: Wire.encode(request)).permitsIntelTrial)
    request.required = [.cpuPeak]
    #expect(!request.permitsIntelTrial)
}

@Test func intelCoordinatorRequiresExplicitMaxAndExpiresEvenWithRenewals() throws {
    let spy = FanSpy()
    let caps = HardwareCapabilities(model: "MacBookPro16,2", stage: .maximumControl,
        sensors: qualifiedCapabilities().sensors, topology: .verified, automaticRestoration: .verified, manualTransaction: .verified)
    let c = HelperCoordinator(io: spy, capabilities: caps, read: { spy.snapshot() }, clock: { spy.now })
    #expect(c.startup())
    for _ in 0..<5 { _ = c.status() }
    let owner = UUID()
    var request = LeaseRequest(generation: 1, required: [])
    #expect(throws: ControlError.hardwareUnqualified) { try c.begin(request, owner: owner) }
    request.intelConsent = true
    let lease = try c.begin(request, owner: owner)
    #expect(lease.expiresAt == spy.now + 15)
    let sample = try #require(c.status().snapshot)
    let low = sample.fans.map { FanTarget($0.id, $0.minimumRPM) }
    #expect(throws: ControlError.invalidFan) {
        try c.apply(TargetRequest(leaseID: lease.id, generation: 1, snapshotID: sample.id, targets: low), owner: owner)
    }
    #expect(c.status().automaticVerified)
}

@Test func intelMaxReturnsToSystemOnSensorFaultOrAbsoluteDeadline() throws {
    for failure in [true, false] {
        let spy = FanSpy()
        let caps = HardwareCapabilities(model: "MacBookPro16,2", stage: .maximumControl,
            sensors: qualifiedCapabilities().sensors, topology: .verified, automaticRestoration: .verified, manualTransaction: .verified)
        let c = HelperCoordinator(io: spy, capabilities: caps, read: { spy.snapshot() }, clock: { spy.now })
        #expect(c.startup())
        for _ in 0..<5 { _ = c.status() }
        let owner = UUID()
        var request = LeaseRequest(generation: 1, required: [])
        request.intelConsent = true
        let lease = try c.begin(request, owner: owner)
        for second in 0..<10 {
            let snapshot = try #require(c.status().snapshot)
            let max = snapshot.fans.map { FanTarget($0.id, $0.maximumRPM) }
            try c.apply(TargetRequest(leaseID: lease.id, generation: 1, snapshotID: snapshot.id, targets: max), owner: owner)
            #expect(spy.fans.allSatisfy { $0.mode == .manual })
            spy.now += 1
            if failure && second == 1 { spy.invalid = true; break }
        }
        if !failure { spy.now = try #require(lease.expiresAt) }
        c.watchdog()
        #expect(c.leaseOwner == nil && spy.fans.allSatisfy { $0.mode.isAutomatic })
    }
}

@Test func intelProfileConsentIsSeparateAndKeepsAllInputsUnderWatchdog() throws {
    for fault in ["chassis", "heat", "timeout", "sleep", "disconnect"] {
        let spy = FanSpy()
        let caps = HardwareCapabilities(model: "MacBookPro16,2", stage: .qualifiedControl,
            sensors: qualifiedCapabilities().sensors, topology: .verified, automaticRestoration: .verified, manualTransaction: .verified)
        var missing = false
        let c = HelperCoordinator(io: spy, capabilities: caps, read: {
            var snapshot = spy.snapshot()
            if missing { snapshot.sensors.removeAll { $0.role == .trackpad } }
            return snapshot
        }, clock: { spy.now })
        #expect(c.startup())
        for _ in 0..<5 { _ = c.status() }
        let owner = UUID()
        var request = LeaseRequest(generation: 1, required: [.cpuPeak, .gpuPeak, .trackpad])
        #expect(throws: ControlError.hardwareUnqualified) { try c.begin(request, owner: owner) }
        request.intelConsent = true
        #expect(throws: ControlError.hardwareUnqualified) { try c.begin(request, owner: owner) }
        request.intelProfileConsent = true
        #expect(throws: ControlError.malformedMessage) { try Wire.decodeCommand(LeaseRequest.self, from: Wire.encode(request)) }
        #expect(throws: ControlError.hardwareUnqualified) { try c.begin(request, owner: owner) }
        request.intelConsent = nil
        let wire = try Wire.decodeCommand(LeaseRequest.self, from: Wire.encode(request))
        let lease = try c.begin(wire, owner: owner)
        for second in 0..<18 {
            let sample = try #require(c.status().snapshot)
            let targets = sample.fans.map { FanTarget($0.id, 3200 + Double(second * 25)) }
            try c.apply(TargetRequest(leaseID: lease.id, generation: 1, snapshotID: sample.id, targets: targets), owner: owner)
            #expect(spy.fans.allSatisfy { $0.mode == .manual && $0.targetRPM == targets[0].rpm })
            spy.now += 1
        }
        switch fault {
        case "chassis": missing = true
        case "heat": spy.hot = true
        case "sleep": c.systemWillSleep()
        case "disconnect": c.disconnected(owner: owner)
        default: spy.now += 10
        }
        c.watchdog()
        #expect(c.leaseOwner == nil && spy.fans.allSatisfy { $0.mode.isAutomatic })
    }
}
