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
    // Lease admission needs five acquisitions, which can span more than the
    // three seconds in which a command may reference a particular snapshot.
    private var admissionHistory: [(reading: HardwareSnapshot, at: Double)] = []
    private var targets: [FanTarget] = []
    private var lastRequestedTargets: [FanTarget] = []
    private var intelTrial: Bool { capabilities.model == "MacBookPro16,2" }
    private var controlInputs: Set<SensorRole> {
        if intelTrial, let lease = safety.lease { return capabilities.chipPolicy.required.union(lease.required) }
        return safety.lease?.required ?? []
    }
    private var leaseFans: [Fan] = []
    private var qualificationFloors: [Int: Double] = [:]
    private var targetsStartedAt: Double?
    private var lastWatchdogObservationAt: Double?
    private var lastAcquisition: HardwareSnapshot?
    /// Last acquisition ID, used to avoid redundant status publication.
    public var observationID: UUID? { lastAcquisition?.id }
    public var requiresFrequentWatchdog: Bool { safety.lease != nil || safety.restoring }
    /// A handback is still being retried.
    public var restorationPending: Bool { safety.restoring }
    /// Held leases sample sensors and ownership every 0.5s; restoration retries run every 100ms.
    private let watchdogObservationInterval = 0.5
    /// Earliest time a held lease needs the watchdog: its next full sample or its expiry.
    /// Nil while idle, suspended or restoring; those cases use fixed timer cadences.
    public var watchdogDeadline: Double? {
        guard !powerSuspended, writesPermitted, !safety.restoring, safety.lease != nil else { return nil }
        let sample = lastWatchdogObservationAt.map { $0 + watchdogObservationInterval } ?? clock()
        return min(sample, safety.expiryDeadline ?? .infinity)
    }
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
        let result = restore(); startupRestoration = restoration; return result
    }
    @discardableResult public func restore() -> Bool {
        guard writesPermitted else {
            safety.revoke(); fault = ControlError.hardwareUnqualified.localizedDescription
            return false
        }
        event("Restoring automatic fan control"); safety.revoke(); targets = []; lastRequestedTargets = []; leaseFans = []; targetsStartedAt = nil; lastWatchdogObservationAt = nil; qualificationFloors = [:]; restoration = nil; lastAcquisition = nil
        do {
            restoration = try FanRestoration.report(using: io)
            if let report = restoration, let data = try? JSONEncoder().encode(report), let text = String(data: data, encoding: .utf8) { event("Restoration report: " + text) }
            guard restoration?.verified == true else { throw ControlError.restorationUnverified }
            if intelTrial { io.setIntelTrialAuthorized(false) }
            safety.restorationFinished(true); fault = nil; event("Automatic fan ownership verified"); return true
        }
        catch { safety.restorationFinished(false); fault = error.localizedDescription; event("Automatic restoration unverified: \(error.localizedDescription)"); return false }
    }
    public func powerTransition() { admissionHistory = []; samples = []; freshness = SensorFreshnessMonitor(); _ = restore() }
    public func systemWillSleep() {
        guard !powerSuspended else { return }
        powerSuspended = true; powerTransition()
    }
    public func systemDidWake() {
        guard powerSuspended else { return }
        admissionHistory = []; samples = []; freshness = SensorFreshnessMonitor()
        powerSuspended = false // Wake releases the barrier, never creates a lease.
    }
    private func acquire() throws -> HardwareSnapshot {
        guard !powerSuspended else { throw ControlError.helperUnavailable }
        do {
            let snapshot = try read()
            try recordHealthy(snapshot)
            lastAcquisition = snapshot
            return snapshot
        } catch { admissionHistory = []; samples = []; lastAcquisition = nil; throw error }
    }
    private func recordHealthy(_ snapshot: HardwareSnapshot) throws {
        samples.append(snapshot); samples = Array(samples.filter { clock() - $0.sampledAt <= 3 }.suffix(32))
        try snapshot.validate(now: clock(), required: controlInputs)
        if (intelTrial && safety.lease != nil) || (capabilities.stage == .curveQualification && safety.lease?.required.isEmpty == false) {
            guard try capabilities.chipPolicy.temperature(in: snapshot, now: clock()) < MeasurementSafety.ceilingC else { throw ControlError.thermalPressure }
        }
        if safety.lease != nil {
            guard snapshot.fans.count == leaseFans.count, snapshot.fans.allSatisfy({ fan in leaseFans.contains { $0.id == fan.id && $0.minimumRPM == fan.minimumRPM && $0.maximumRPM == fan.maximumRPM } }) else { throw ControlError.invalidFan }
        }
        try freshness.check(snapshot, required: controlInputs, now: clock())
        if safety.lease == nil && !snapshot.appleOwnershipObserved {
            admissionHistory = []
            return
        }
        if admissionHistory.count == 5 { admissionHistory.removeFirst() }
        admissionHistory.append((snapshot, clock()))
    }
    private func validateAdmission(required: Set<SensorRole>, fans: [Fan]) throws {
        guard !required.isEmpty else { return } // Max only needs the fresh acquisition.
        guard admissionHistory.count == 5,
              Set(admissionHistory.map { $0.reading.id }).count == 5 else { throw ControlError.invalidSnapshot }
        var progress = SensorFreshnessMonitor()
        var previous: Double?
        for (reading, at) in admissionHistory {
            if let previous, at < previous || at - previous > 3 { throw ControlError.invalidSnapshot }
            previous = at
            guard reading.fans.count == fans.count, reading.fans.allSatisfy({ old in
                fans.contains { $0.id == old.id && $0.minimumRPM == old.minimumRPM && $0.maximumRPM == old.maximumRPM }
            }) else { throw ControlError.invalidFan }
            // Check each requested input at its original observation time. Never
            // treat optional missing telemetry as a failure for an unrelated lease.
            try progress.check(reading, required: required, now: at)
        }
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
                if safety.lease != nil { try snapshot.validate(now: clock(), required: controlInputs) }
            } else if safety.lease == nil {
                snapshot = try read()
                observedSnapshot = snapshot
                try snapshot.validateFans(now: clock())
                do { try recordHealthy(snapshot); lastAcquisition = snapshot }
                catch { admissionHistory = []; samples = []; lastAcquisition = nil }
            } else { snapshot = try acquire() }
            if safety.lease != nil {
                try validateHeldOwnership(snapshot)
            } else {
                let automatic = !safety.restoring && snapshot.appleOwnershipObserved
                safety.observeIdleOwnership(automatic)
                fault = automatic ? nil : ControlError.restorationUnverified.localizedDescription
            }
            var status = HelperStatus(automaticVerified: safety.systemVerified, manualQualified: qualified, snapshot: snapshot, fault: fault, capabilities: capabilities, restoration: restoration, startupRestoration: startupRestoration)
            status.transitions = io.transitions; return status
        } catch {
            admissionHistory = []
            lastAcquisition = nil
            if safety.lease != nil { _ = restore() }
            else { safety.observationFailed() }
            // Preserve temperature monitoring while discarding invalid ownership evidence.
            observedSnapshot?.fans = []
            return HelperStatus(automaticVerified: safety.systemVerified, manualQualified: qualified, snapshot: observedSnapshot, fault: error.localizedDescription, capabilities: capabilities, restoration: restoration, startupRestoration: startupRestoration)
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
        if intelTrial {
            let trial = request.permitsIntelTrial && [.maximumControl, .qualifiedControl].contains(capabilities.stage)
            let profiles = request.permitsIntelProfiles && capabilities.stage == .qualifiedControl
            guard trial || profiles else { throw ControlError.hardwareUnqualified }
        } else if request.intelConsent != nil || request.intelProfileConsent != nil {
            throw ControlError.hardwareUnqualified
        }
        guard safety.lease == nil else { throw ControlError.staleSession }
        guard qualified, capabilities.permits(required: request.required) else { throw ControlError.hardwareUnqualified }
        try requireExclusive()
        guard request.version == Wire.version, request.required.count <= SensorRole.allCases.count else { throw ControlError.malformedMessage }
        let snapshot = try acquire()
        guard snapshot.appleOwnershipObserved else { throw ControlError.restorationUnverified }
        let inputs = intelTrial ? capabilities.chipPolicy.required.union(request.required) : request.required
        try validateAdmission(required: inputs, fans: snapshot.fans)
        if intelTrial {
            guard inputs.isSubset(of: capabilities.verifiedRoles),
                  try capabilities.chipPolicy.temperature(in: snapshot, now: clock()) < MeasurementSafety.ceilingC else {
                throw ControlError.hardwareUnqualified
            }
        }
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
        let lease = try safety.begin(owner: owner, generation: request.generation, required: request.required, snapshot: snapshot, now: clock(), qualification: qualifying || (intelTrial && request.permitsIntelTrial))
        if intelTrial { io.setIntelTrialAuthorized(true) }
        leaseFans = snapshot.fans
        return lease
    }
    public func apply(_ request: TargetRequest, owner: UUID) throws {
        do {
            try requireExclusive()
            guard qualified, request.version == Wire.version,
                  samples.contains(where: { $0.id == request.snapshotID && clock() - $0.sampledAt <= 3 }) else { throw ControlError.malformedMessage }
            guard safety.lease?.owner == owner else { throw ControlError.staleSession }
            let observationStarted = clock()
            let snapshot = try acquire()
            let alreadyHoldingTargets = !targets.isEmpty
            try validateHeldOwnership(snapshot)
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
            io.setControlRequirements(controlInputs)
            try FanRestoration.apply(validated, using: io, expectedFans: snapshot.fans)
            try safety.requireLiveLease(at: clock())
            let completed = try acquire() // Required sensors and bounds must still be healthy after I/O.
            try safety.requireLiveLease(at: clock())
            if targets.isEmpty { targetsStartedAt = clock() }
            targets = validated
            lastRequestedTargets = requested
            try validateHeldOwnership(completed)
            if alreadyHoldingTargets, capabilities.stage == .qualifiedControl,
               capabilities.compatibilityEvidence == .locallyTested {
                try validateFanRotation(completed)
                lastWatchdogObservationAt = max(lastWatchdogObservationAt ?? observationStarted, observationStarted)
            }
        } catch {
            if safety.lease?.owner == owner { _ = restore() }
            throw error
        }
    }
    private func ownsTarget(_ fan: Fan) -> Bool {
        guard fan.mode == .manual, let observed = fan.targetRPM,
              let requested = targets.first(where: { $0.fanID == fan.id }) else { return false }
        return abs(observed - requested.rpm) <= 0.5
    }
    private func validateHeldObservation(_ snapshot: HardwareSnapshot) throws {
        try validateHeldOwnership(snapshot)
        try validateFanRotation(snapshot)
    }
    private func validateHeldOwnership(_ snapshot: HardwareSnapshot) throws {
        try safety.requireLiveLease(at: clock())
        if targets.isEmpty {
            guard snapshot.appleOwnershipObserved else { throw ControlError.restorationUnverified }
            return
        }
        guard snapshot.fans.allSatisfy({ ownsTarget($0) }) else { throw ControlError.restorationUnverified }
    }
    private func validateFanRotation(_ snapshot: HardwareSnapshot) throws {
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
    public func disconnected(owner: UUID) { if safety.disconnect(owner: owner) { event("Controller disconnected"); _ = restore() } }
    public func reject(owner: UUID) { if safety.lease?.owner == owner { _ = restore() } }
    public func watchdog() {
        guard !powerSuspended else { return }
        guard writesPermitted else { return }
        if safety.expired(at: clock()) { event("Heartbeat expired"); _ = restore(); return }
        if safety.restoring { _ = restore(); return }
        guard safety.lease != nil else { return }
        do {
            let now = clock()
            if let last = lastWatchdogObservationAt {
                guard now >= last else { throw ControlError.invalidNumber }
                // Same comparison as watchdogDeadline, so a wake at the deadline always samples.
                if now < last + watchdogObservationInterval { return }
            }
            lastWatchdogObservationAt = now
            try requireExclusive()
            let snapshot = try acquire()
            try validateHeldObservation(snapshot)
            // acquire() checks full required sensor membership and thermal pressure.
            // The watchdog can revoke control, never raise a profile's fan demand.

        } catch { _ = restore() }
    }
}
