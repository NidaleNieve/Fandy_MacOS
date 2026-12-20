import Foundation

/// Own leases and hardware effects on the helper's serial queue; I/O is injected.
public final class HelperCoordinator: @unchecked Sendable {
    private let io: any FanHardwareIO
    private let read: () throws -> HardwareSnapshot
    private let clock: () -> Double
    private let qualified: Bool
    private let writesPermitted: Bool
    private let event: (String) -> Void
    private let requireExclusive: () throws -> Void
    private var safety = HelperSafety()
    private var freshness = SensorFreshnessMonitor()
    private var samples: [HardwareSnapshot] = []
    private var healthy = 0
    private var targets: [FanTarget] = []
    private var lastRequestedTargets: [FanTarget] = []
    private var leaseFans: [Fan] = []
    private var qualificationFloors: [Int: Double] = [:]
    private var targetsStartedAt: Double?
    private var lastWatchdogObservationAt: Double?
    private var lastAcquisition: HardwareSnapshot?
    /// Last acquisition ID, used to avoid redundant status publication.
    public var observationID: UUID? { lastAcquisition?.id }
    public var requiresFrequentWatchdog: Bool { safety.lease != nil || safety.restoring }
    /// Active expiry/release decisions run every 100ms; watchdog SMC acquisition is bounded to 2Hz.
    private let watchdogObservationInterval = 0.5
    private var reclaimedAt: Double?
    private var gpuPowerLoss = false
    /// A second firmware reclaim of one lease within this interval ends control instead of contesting it.
    static let reclaimInterval = 30.0
    public private(set) var powerSuspended = false
    private var fault: String?
    private var restoration: RestorationReport?
    private var startupRestoration: RestorationReport?
    public var lastRestoration: RestorationReport? { restoration }
    /// Read only on the serial hardware queue when tagging watchdog work.
    public var leaseOwner: UUID? { safety.lease?.owner }
    private let capabilities: HardwareCapabilities
    public init(io: any FanHardwareIO, capabilities: HardwareCapabilities, read: @escaping () throws -> HardwareSnapshot,
                clock: @escaping () -> Double, event: @escaping (String) -> Void = { _ in }, requireExclusive: @escaping () throws -> Void = {}, startupRestoration: RestorationReport? = nil) {
        self.requireExclusive = requireExclusive; self.capabilities = capabilities; self.io = io; self.qualified = capabilities.canControl
        self.writesPermitted = capabilities.canRestore; self.read = read; self.clock = clock; self.event = event
        self.safety = HelperSafety(chipPolicy: capabilities.chipPolicy)
        if let startupRestoration, startupRestoration.verified, writesPermitted {
            self.restoration = startupRestoration; self.startupRestoration = startupRestoration
            self.safety.restorationFinished(true)
        }
    }
    @discardableResult public func startup() -> Bool {
        let result = release(); startupRestoration = restoration; return result
    }
    @discardableResult public func restore() -> Bool { gpuPowerLoss = false; return release() }
    private func release() -> Bool {
        guard writesPermitted else {
            safety.revoke(); fault = ControlError.hardwareUnqualified.localizedDescription
            return false
        }
        event("Restoring automatic fan control"); safety.revoke(); targets = []; lastRequestedTargets = []; leaseFans = []; targetsStartedAt = nil; lastWatchdogObservationAt = nil; qualificationFloors = [:]; restoration = nil; lastAcquisition = nil
        do {
            restoration = try FanRestoration.report(using: io)
            if let report = restoration, let data = try? JSONEncoder().encode(report), let text = String(data: data, encoding: .utf8) { event("Restoration report: " + text) }
            guard restoration?.verified == true else { throw ControlError.restorationUnverified }
            safety.restorationFinished(true); fault = nil; event("Automatic fan ownership verified"); return true
        }
        catch { safety.restorationFinished(false); fault = error.localizedDescription; event("Automatic restoration unverified: \(error.localizedDescription)"); return false }
    }
    public func powerTransition() { healthy = 0; samples = []; freshness = SensorFreshnessMonitor(); _ = release() }
    public func systemWillSleep() {
        guard !powerSuspended else { return }
        powerSuspended = true; powerTransition()
    }
    public func systemDidWake() {
        guard powerSuspended else { return }
        healthy = 0; samples = []; freshness = SensorFreshnessMonitor()
        powerSuspended = false // Wake releases the barrier, never creates a lease.
    }
    private func acquire() throws -> HardwareSnapshot {
        guard !powerSuspended else { throw ControlError.helperUnavailable }
        do {
        let snapshot = try read()
        do { try recordHealthy(snapshot) } catch { notePowerLoss(error, snapshot); throw error }
        lastAcquisition = snapshot
        return snapshot
        } catch { healthy = 0; samples = []; lastAcquisition = nil; throw error }
    }
    private func notePowerLoss(_ error: Error, _ snapshot: @autoclosure () -> HardwareSnapshot?) {
        guard case ControlError.sensorUnavailable(let role) = error, SensorRole.gpu.contains(role),
              snapshot()?.gpuPoweredDown == true else { return }
        gpuPowerLoss = true
    }
    private func recordHealthy(_ snapshot: HardwareSnapshot) throws {
        samples.append(snapshot); samples = Array(samples.filter { clock() - $0.sampledAt <= 3 }.suffix(32))
        try snapshot.validate(now: clock(), required: safety.lease?.required ?? [])
        if capabilities.stage == .curveQualification, safety.lease?.required.isEmpty == false {
            guard try capabilities.chipPolicy.temperature(in: snapshot, now: clock()) < MeasurementSafety.ceilingC else { throw ControlError.thermalPressure }
        }
        if safety.lease != nil {
            guard snapshot.fans.count == leaseFans.count, snapshot.fans.allSatisfy({ fan in leaseFans.contains { $0.id == fan.id && $0.minimumRPM == fan.minimumRPM && $0.maximumRPM == fan.maximumRPM } }) else { throw ControlError.invalidFan }
        }
        try freshness.check(snapshot, required: safety.lease?.required ?? [], now: clock())
        healthy = min(5, healthy + 1)
    }
    public func status(reuseObservation: Bool = false) -> HelperStatus {
        if powerSuspended { return HelperStatus(automaticVerified: restoration?.verified == true, fault: fault, capabilities: capabilities, restoration: restoration) }
        if !writesPermitted { return observationStatus() }
        // Status never renews a lease. It also detects a conflicting controller changing ownership.
        var observedSnapshot: HardwareSnapshot?
        do {
            let snapshot: HardwareSnapshot
            if reuseObservation, let recent = lastAcquisition,
               clock() >= recent.sampledAt, clock() - recent.sampledAt <= 0.25 {
                snapshot = recent
                try snapshot.validateFans(now: clock())
                if safety.lease != nil { try snapshot.validate(now: clock(), required: safety.lease?.required ?? []) }
            } else if safety.lease == nil {
                snapshot = try read()
                observedSnapshot = snapshot
                try snapshot.validateFans(now: clock())
                do { try recordHealthy(snapshot); lastAcquisition = snapshot }
                catch { healthy = 0; samples = []; lastAcquisition = nil }
            } else { snapshot = try acquire() }
            if safety.lease != nil {
                try safety.requireLiveLease(at: clock())
                if try !yieldReclaimedFans(snapshot) {
                    guard snapshot.fans.allSatisfy({ fan in targets.isEmpty ? fan.mode.isAutomatic : ownsTarget(fan) }) else { throw ControlError.restorationUnverified }
                }
            }
            if safety.lease == nil {
                let automatic = !safety.restoring && snapshot.appleOwnershipObserved
                safety.observeIdleOwnership(automatic)
                fault = automatic ? nil : ControlError.restorationUnverified.localizedDescription
            }
            var status = HelperStatus(automaticVerified: safety.systemVerified, manualQualified: qualified, snapshot: snapshot, fault: fault, capabilities: capabilities, restoration: restoration, startupRestoration: startupRestoration)
            status.transitions = io.transitions; status.gpuPowerLoss = gpuPowerLoss; return status
        } catch {
            lastAcquisition = nil
            if safety.lease != nil { event("Held observation failed: \(String(reflecting: error))"); _ = release() }
            else { safety.observationFailed() }
            // Preserve temperature monitoring while discarding invalid ownership evidence.
            observedSnapshot?.fans = []
            var status = HelperStatus(automaticVerified: safety.systemVerified, manualQualified: qualified, snapshot: observedSnapshot, fault: error.localizedDescription, capabilities: capabilities, restoration: restoration, startupRestoration: startupRestoration)
            status.gpuPowerLoss = gpuPowerLoss; return status
        }
    }
    private func observationStatus() -> HelperStatus {
        do {
            let snapshot = try read()
            if snapshot.fans.isEmpty {
                return HelperStatus(automaticVerified: false, observationOnly: true, snapshot: snapshot,
                    fault: "Fan interface unavailable; temperature monitoring remains available.", capabilities: capabilities)
            }
            try snapshot.validateFans(now: clock())
            let automatic = snapshot.appleOwnershipObserved
            return HelperStatus(automaticVerified: automatic, observationOnly: true, snapshot: snapshot,
                                fault: automatic ? nil : "External manual fan control observed; observation helper cannot change it.", capabilities: capabilities)
        } catch {
            return HelperStatus(automaticVerified: false, observationOnly: true, fault: error.localizedDescription, capabilities: capabilities)
        }
    }
    public func begin(_ request: LeaseRequest, owner: UUID) throws -> ControlLease {
        guard !powerSuspended else { throw ControlError.helperUnavailable }
        guard qualified, capabilities.permits(required: request.required) else { throw ControlError.hardwareUnqualified }
        try requireExclusive()
        guard request.version == Wire.version, request.required.count <= SensorRole.allCases.count else { throw ControlError.malformedMessage }
        let snapshot = try acquire()
        guard healthy >= (request.required.isEmpty ? 1 : 5) else { throw ControlError.invalidSnapshot }
        guard snapshot.appleOwnershipObserved else { throw ControlError.restorationUnverified }
        targets = []; lastRequestedTargets = []
        let qualifying = capabilities.stage == .curveQualification && !request.required.isEmpty
        if qualifying {
            guard try capabilities.chipPolicy.temperature(in: snapshot, now: clock()) < MeasurementSafety.ceilingC else { throw ControlError.thermalPressure }
        }
        qualificationFloors = [:]
        if qualifying {
            for fan in snapshot.fans {
                let minimum = max(fan.minimumRPM, fan.actualRPM) + 200
                guard minimum <= fan.maximumRPM else { throw ControlError.invalidFan }
                qualificationFloors[fan.id] = minimum
            }
        }
        let lease = try safety.begin(owner: owner, generation: request.generation, required: request.required, snapshot: snapshot, now: clock(), qualification: qualifying)
        leaseFans = snapshot.fans; gpuPowerLoss = false; reclaimedAt = nil
        return lease
    }
    public func apply(_ request: TargetRequest, owner: UUID) throws {
        do {
            try requireExclusive()
            guard qualified, request.version == Wire.version,
                  samples.contains(where: { $0.id == request.snapshotID && clock() - $0.sampledAt <= 3 }) else { throw ControlError.malformedMessage }
            let observationStarted = clock()
            let snapshot = try acquire()
            _ = try yieldReclaimedFans(snapshot)
            let alreadyHoldingTargets = !targets.isEmpty
            if !targets.isEmpty {
                guard snapshot.fans.allSatisfy({ ownsTarget($0) }) else { throw ControlError.restorationUnverified }
            }
            if !qualificationFloors.isEmpty {
                guard request.targets.allSatisfy({ target in
                    qualificationFloors[target.fanID].map { target.rpm >= $0 } ?? false
                }) else { throw ControlError.invalidFan }
            }
            let requested = try safety.validateAndRenew(owner: owner, leaseID: request.leaseID, generation: request.generation, targets: request.targets, snapshot: snapshot, now: clock())
            let validated = try normalized(requested, fans: snapshot.fans)
            // Renew unchanged targets only on the M5 direct path after fresh sensor,
            // ownership and metadata checks. Other adapters still run their transaction.
            if capabilities.stage == .qualifiedControl, capabilities.compatibilityEvidence == .locallyTested,
               !targets.isEmpty, requested == lastRequestedTargets, validated == targets,
               try io.verifyUnchangedTargets(targets, fans: snapshot.fans) {
                try validateHeldObservation(snapshot)
                lastWatchdogObservationAt = max(lastWatchdogObservationAt ?? observationStarted, observationStarted)
                return
            }
            // Reserve the physical batch's two-second budget inside the nonrenewable trial.
            if let deadline = safety.lease?.expiresAt {
                guard deadline - clock() >= 2 else { throw ControlError.staleSession }
            }
            try safety.requireLiveLease(at: clock())
            io.setControlRequirements(safety.lease?.required ?? [])
            let acquisitionStarted = clock()
            try FanRestoration.apply(validated, using: io)
            if targets.isEmpty { try safety.creditAcquisition(from: acquisitionStarted, to: clock()) }
            try safety.requireLiveLease(at: clock())
            let completed = try acquire() // Required sensors and bounds must still be healthy after I/O.
            try safety.requireLiveLease(at: clock())
            if targets.isEmpty { targetsStartedAt = clock() }
            targets = validated
            lastRequestedTargets = requested
            if alreadyHoldingTargets, capabilities.stage == .qualifiedControl,
               capabilities.compatibilityEvidence == .locallyTested {
                try validateHeldObservation(completed)
                lastWatchdogObservationAt = max(lastWatchdogObservationAt ?? observationStarted, observationStarted)
            }
        } catch {
            event("Target request failed: \(String(reflecting: error))"); notePowerLoss(error, try? read())
            if safety.lease?.owner == owner { _ = release() }
            throw error
        }
    }
    /// Without the global handover, firmware can return directly controlled fans to its
    /// protected System mode, for example after the display sleeps. Release every fan but keep
    /// the lease: a target request reacquires them through the handover, either the one in
    /// progress or the controller's next one.
    private func yieldReclaimedFans(_ snapshot: HardwareSnapshot) throws -> Bool {
        guard safety.lease != nil, !targets.isEmpty, snapshot.fanHandoverActive == false,
              snapshot.fans.contains(where: { $0.mode == .system }),
              snapshot.fans.allSatisfy({ $0.mode == .system || ownsTarget($0) }) else { return false }
        let now = clock()
        if let last = reclaimedAt, now - last < Self.reclaimInterval { throw ControlError.restorationUnverified }
        guard try FanRestoration.report(using: io).verified else { throw ControlError.restorationUnverified }
        reclaimedAt = now
        targets = []; lastRequestedTargets = []; targetsStartedAt = nil
        event("macOS reclaimed the fans; released them for the next acquisition")
        return true
    }
    private func ownsTarget(_ fan: Fan) -> Bool {
        guard fan.mode == .manual, let observed = fan.targetRPM,
              let requested = targets.first(where: { $0.fanID == fan.id }) else { return false }
        return abs(observed - requested.rpm) <= 0.5
    }
    private func validateHeldObservation(_ snapshot: HardwareSnapshot) throws {
        try safety.requireLiveLease(at: clock())
        if try yieldReclaimedFans(snapshot) { return }
        if targets.isEmpty {
            guard snapshot.appleOwnershipObserved else { throw ControlError.restorationUnverified }
            return
        }
        guard snapshot.fans.allSatisfy({ ownsTarget($0) }) else { throw ControlError.restorationUnverified }
        if let started = targetsStartedAt, clock() - started >= 10 {
            guard snapshot.fans.allSatisfy({ $0.actualRPM > 0 && $0.actualRPM >= $0.minimumRPM * 0.9 }) else { throw ControlError.invalidFan }
        }
    }
    private func normalized(_ requested: [FanTarget], fans: [Fan]) throws -> [FanTarget] {
        let result = try io.normalizedTargets(requested, fans: fans)
        guard result.count == requested.count, Set(result.map(\.fanID)) == Set(requested.map(\.fanID)),
              Set(result.map(\.fanID)).count == result.count else { throw ControlError.invalidFan }
        for target in result {
            guard let source = requested.first(where: { $0.fanID == target.fanID }),
                  let fan = fans.first(where: { $0.id == target.fanID }),
                  target.rpm.isFinite, target.rpm >= source.rpm, target.rpm >= fan.minimumRPM,
                  target.rpm <= fan.maximumRPM else { throw ControlError.invalidFan }
        }
        return result
    }
    public func disconnected(owner: UUID) { if safety.disconnect(owner: owner) { event("Controller disconnected"); _ = release() } }
    public func reject(owner: UUID) { if safety.lease?.owner == owner { _ = release() } }
    public func watchdog() {
        guard !powerSuspended else { return }
        guard writesPermitted else { return }
        if safety.expired(at: clock()) { event("Heartbeat expired"); _ = release(); return }
        if safety.restoring { _ = release(); return }
        guard safety.lease != nil else { return }
        do {
            let now = clock()
            if let last = lastWatchdogObservationAt {
                guard now >= last else { throw ControlError.invalidNumber }
                if now - last < watchdogObservationInterval { return }
            }
            lastWatchdogObservationAt = now
            try requireExclusive()
            let snapshot = try acquire()
            try validateHeldObservation(snapshot)
            // acquire() checks full required sensor membership and thermal pressure.
            // The watchdog can revoke control, never raise a profile's fan demand.

        } catch { event("Held observation failed: \(String(reflecting: error))"); _ = release() }
    }
}
