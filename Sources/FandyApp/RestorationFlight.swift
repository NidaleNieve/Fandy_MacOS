import Foundation
import FandyCore

enum LeaseAdmission {
    static func automaticAlreadyVerified(_ status: HelperStatus, now: Double) -> Bool {
        guard status.version == Wire.version, status.automaticVerified, status.manualQualified,
              !status.observationOnly, status.fault == nil, status.recoveryBlocker == nil,
              status.restoration?.verified != false, let snapshot = status.snapshot,
              (try? snapshot.validateFans(now: now)) != nil else { return false }
        return snapshot.appleOwnershipObserved
    }
}

/// Reuse only recent client observations; the helper still reads hardware before writes.
enum TargetObservation {
    static func snapshot(_ status: HelperStatus?, now: Double, required: Set<SensorRole>, maxAge: Double = 0.25) -> HardwareSnapshot? {
        guard let status, status.version == Wire.version, status.manualQualified, !status.observationOnly,
              status.fault == nil, status.recoveryBlocker == nil, let snapshot = status.snapshot,
              now.isFinite, snapshot.sampledAt.isFinite, now >= snapshot.sampledAt,
              now - snapshot.sampledAt <= maxAge,
              (try? snapshot.validate(now: now, required: required)) != nil else { return nil }
        return snapshot
    }
}

enum LeaseContinuation {
    static func permits(_ lease: ControlLease, status: HelperStatus, required: Set<SensorRole>, now: Double) -> Bool {
        heldSnapshot(lease, status: status, required: required, now: now) != nil
    }
    /// A recent, healthy observation of a renewable lease whose fans all remain manually held.
    static func heldSnapshot(_ lease: ControlLease, status: HelperStatus, required: Set<SensorRole>, now: Double, maxAge: Double = 0.25) -> HardwareSnapshot? {
        guard lease.expiresAt == nil, lease.required == required, !status.automaticVerified,
              let snapshot = TargetObservation.snapshot(status, now: now, required: required, maxAge: maxAge),
              snapshot.fans.allSatisfy({ $0.mode == .manual }) else { return nil }
        return snapshot
    }
}

/// Targets the helper last accepted for one lease and UI generation.
struct AcceptedTargets: Equatable {
    var leaseID: UUID
    var leaseGeneration: UInt64
    var generation: UInt64
    var targets: [FanTarget]
    var required: Set<SensorRole>
    var at: Double
}

/// Unchanged targets need no new helper transaction every tick: the helper's own watchdog keeps
/// sampling sensors and ownership, and a renewal every few seconds keeps the ten-second lease alive.
/// Any change, missing evidence or helper doubt sends the request immediately.
enum TargetRenewal {
    static let interval = 3.0
    static func canDefer(_ targets: [FanTarget], generation: UInt64, required: Set<SensorRole>, lease: ControlLease,
                         accepted: AcceptedTargets?, status: HelperStatus?, now: Double) -> Bool {
        guard let accepted, accepted.leaseID == lease.id, accepted.leaseGeneration == lease.generation,
              accepted.generation == generation, accepted.targets == targets, accepted.required == required,
              now.isFinite, now >= accepted.at, now - accepted.at < interval,
              let status, status.diagnostic?.stalled != true,
              let snapshot = LeaseContinuation.heldSnapshot(lease, status: status, required: required, now: now, maxAge: 1),
              snapshot.fans.count == targets.count else { return false }
        // The helper rounds accepted targets up by less than one RPM.
        return targets.allSatisfy { target in
            snapshot.fans.contains { $0.id == target.fanID &&
                $0.targetRPM.map { $0 >= target.rpm - 0.5 && $0 <= target.rpm + 1.5 } == true }
        }
    }
}

/// Overlapping lifecycle requests share one release RPC. No success is cached after completion.
@MainActor final class RestorationFlight {
    private var pending: (id: UUID, task: Task<Void, any Error>)?
    func run(_ restore: @escaping @MainActor () async throws -> Void) async throws {
        let flight: (id: UUID, task: Task<Void, any Error>)
        if let pending { flight = pending }
        else {
            flight = (UUID(), Task { try await restore() })
            pending = flight
        }
        defer { if pending?.id == flight.id { pending = nil } }
        try await flight.task.value
    }
}
