import Foundation
import Testing
@testable import FandyCore

@Test func publicationCanReuseOnlyTheJustValidatedWatchdogSample() throws {
    let io = FanSpy(); var reads = 0
    let c = HelperCoordinator(io: io, capabilities: qualifiedCapabilities(), read: { reads += 1; return io.snapshot() }, clock: { io.now })
    #expect(c.restore())
    for _ in 0..<5 { _ = c.status() }
    let owner = UUID(), lease = try c.begin(LeaseRequest(generation: 1, required: SensorRole.safety), owner: owner)
    let issued = try #require(c.status().snapshot)
    try c.apply(TargetRequest(leaseID: lease.id, generation: 1, snapshotID: issued.id, targets: [FanTarget(0, 3000), FanTarget(1, 3000)]), owner: owner)
    io.now += 1; c.watchdog()
    let before = reads
    let sampled = try #require(c.status(reuseObservation: true).snapshot)
    #expect(reads == before)
    #expect(c.status(reuseObservation: true).snapshot?.id == sampled.id)
    io.now += 0.3
    _ = c.status(reuseObservation: true)
    #expect(reads == before + 1)
    io.fans[1].mode = .automatic
    _ = c.status() // Explicit fresh status never hides a later ownership change.
    #expect(io.fans.allSatisfy { $0.mode.isAutomatic })
}

@Test func publicationReuseCannotRenewHeartbeatOrAuthorizeOldTargetsAfterRestore() throws {
    let io = FanSpy(); let (c, lease, owner) = try leasedCoordinator(io)
    let old = try #require(c.status().snapshot)
    try c.apply(TargetRequest(leaseID: lease.id, generation: 1, snapshotID: old.id, targets: [FanTarget(0, 3000), FanTarget(1, 3000)]), owner: owner)
    io.now = 19.9; c.watchdog(); _ = c.status(reuseObservation: true)
    io.now = 20; c.watchdog()
    #expect(io.fans.allSatisfy { $0.mode.isAutomatic })
    #expect(c.status(reuseObservation: true).automaticVerified)
    #expect(throws: (any Error).self) {
        try c.apply(TargetRequest(leaseID: lease.id, generation: 1, snapshotID: old.id, targets: [FanTarget(0, 3000), FanTarget(1, 3000)]), owner: owner)
    }
}

@Test func helperTickCadenceSlowsOnlyWithoutAControlOrRecoveryObligation() {
    #expect(HelperPollingPolicy.interval(activeLease: false, recoveryActive: false, restorationPending: false) == 1)
    // A held lease wakes at its exact sample or expiry deadline, never later than the sample interval.
    #expect(HelperPollingPolicy.interval(activeLease: true, recoveryActive: false, restorationPending: false) == 0.5)
    for flags in [(false,true,false),(false,false,true),(true,true,true),(true,false,true),(true,true,false)] {
        #expect(HelperPollingPolicy.interval(activeLease: flags.0, recoveryActive: flags.1, restorationPending: flags.2) == 0.1)
    }
}

@Test func leaseWatchdogDeadlineIsTheNextSampleOrExpiryWhicheverIsSooner() throws {
    let io = FanSpy(); let (c, lease, owner) = try leasedCoordinator(io)
    #expect(c.watchdogDeadline == io.now) // First held sample is due immediately.
    let issued = try #require(c.status().snapshot)
    try c.apply(TargetRequest(leaseID: lease.id, generation: 1, snapshotID: issued.id, targets: [FanTarget(0, 3000), FanTarget(1, 3000)]), owner: owner)
    let renewed = io.now
    c.watchdog(); #expect(c.watchdogDeadline == io.now + 0.5)
    let due = io.now + 0.5
    io.now += 0.2; c.watchdog(); #expect(c.watchdogDeadline == due)
    io.now = due; c.watchdog(); #expect(c.watchdogDeadline == due + 0.5)
    // Without renewal, the expiry deadline wins once it is sooner than the next sample.
    io.now = renewed + 9.8; c.watchdog(); #expect(c.watchdogDeadline == renewed + 10)
    io.now = renewed + 10; c.watchdog()
    #expect(io.fans.allSatisfy { $0.mode.isAutomatic } && c.watchdogDeadline == nil)
}

@Test func deadlineWakesKeepHalfSecondSamplesWithAFifthOfTheWakeups() throws {
    let io = FanSpy(); let (c, lease, owner) = try leasedCoordinator(io)
    let issued = try #require(c.status().snapshot)
    try c.apply(TargetRequest(leaseID: lease.id, generation: 1, snapshotID: issued.id, targets: [FanTarget(0, 3000), FanTarget(1, 3000)]), owner: owner)
    // Renewals every 3.3 s; the helper wakes only at watchdog deadlines (0.5 s fallback).
    var sampleTimes: [Double] = [], wakes = 0, nextRenewal = io.now + 3.3
    let end = io.now + 60
    while io.now < end {
        let wake = min(c.watchdogDeadline ?? io.now + 0.5, io.now + 0.5)
        if nextRenewal <= wake {
            io.now = nextRenewal; nextRenewal += 3.3
            let reads = io.snapshotReads
            let shown = try #require(c.status(reuseObservation: true).snapshot)
            try c.apply(TargetRequest(leaseID: lease.id, generation: 1, snapshotID: shown.id, targets: [FanTarget(0, 3000), FanTarget(1, 3000)]), owner: owner)
            if io.snapshotReads > reads { sampleTimes.append(io.now) }
        } else {
            io.now = max(io.now, wake); wakes += 1
            let reads = io.snapshotReads; c.watchdog()
            if io.snapshotReads > reads { sampleTimes.append(io.now) }
        }
    }
    let gaps = zip(sampleTimes.dropFirst(), sampleTimes).map { $0 - $1 }
    #expect(gaps.allSatisfy { $0 <= 0.5 + 1e-9 } && sampleTimes.count >= 120)
    #expect(wakes <= 125) // A fixed 100 ms timer woke 600 times.
    #expect(io.fans.allSatisfy { $0.mode == .manual })
}

@Test func reusedPresentationNeverReplacesFreshCommandSensorValidation() throws {
    let io = FanSpy(); let (c, lease, owner) = try leasedCoordinator(io)
    let first = try #require(c.status().snapshot)
    try c.apply(TargetRequest(leaseID: lease.id, generation: 1, snapshotID: first.id, targets: [FanTarget(0,3000),FanTarget(1,3000)]), owner: owner)
    let shown = try #require(c.status(reuseObservation: true).snapshot)
    io.invalid = true
    #expect(throws: (any Error).self) {
        try c.apply(TargetRequest(leaseID: lease.id, generation: 1, snapshotID: shown.id, targets: [FanTarget(0,3100),FanTarget(1,3100)]), owner: owner)
    }
    #expect(io.fans.allSatisfy { $0.mode.isAutomatic })
}
