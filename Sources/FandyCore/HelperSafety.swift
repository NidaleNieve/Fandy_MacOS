import Foundation
public struct ControlLease: Codable, Sendable, Equatable {
    public var id: UUID
    public var owner: UUID
    public var generation: UInt64
    public var renewedAt: Double
    public var required: Set<SensorRole>
    public var expiresAt: Double? = nil
}
/// Lease decisions; the helper serializes them with hardware effects.
public struct HelperSafety: Sendable {
    public private(set) var lease: ControlLease?
    private enum AutomaticState: Sendable { case unverified, restoring, observed }
    private var automaticState: AutomaticState = .restoring
    public var systemVerified: Bool { automaticState == .observed }
    public var restoring: Bool { automaticState == .restoring }
    public private(set) var generation: UInt64 = 0
    private var previousOwner: UUID?
    public let timeout: Double
    public let chipPolicy: ChipControlPolicy
    public init(timeout: Double = 10, chipPolicy: ChipControlPolicy = .cpuGPU) { self.timeout = timeout; self.chipPolicy = chipPolicy }
    public mutating func restorationFinished(_ verified: Bool) { automaticState = verified ? .observed : .restoring; if verified { lease = nil } }
    /// Invalidate idle ownership without starting a write loop against another controller.
    public mutating func observeIdleOwnership(_ automatic: Bool) {
        guard lease == nil else { return }
        if !restoring { automaticState = automatic ? .observed : .unverified }
    }
    /// Failed observation preserves retries only for a release already in progress.
    public mutating func observationFailed() {
        if !restoring { automaticState = .unverified }
    }
    public mutating func revoke() { lease = nil; automaticState = .restoring }
    public mutating func begin(owner: UUID, generation requested: UInt64, required: Set<SensorRole>, snapshot: HardwareSnapshot, now: Double, qualification: Bool = false) throws -> ControlLease {
        guard systemVerified, !restoring, lease == nil, (owner != previousOwner || requested >= generation) else { throw ControlError.staleSession }
        try snapshot.validate(now: now, required: required)
        generation = requested; previousOwner = owner
        let fresh = ControlLease(id: UUID(), owner: owner, generation: requested, renewedAt: now, required: required, expiresAt: qualification ? now + 15 : nil)
        lease = fresh; automaticState = .unverified
        return fresh
    }
    public mutating func validateAndRenew(owner: UUID, leaseID: UUID, generation requested: UInt64, targets: [FanTarget], snapshot: HardwareSnapshot, now: Double) throws -> [FanTarget] {
        guard var current = lease, current.owner == owner, current.id == leaseID,
              requested == current.generation, requested == generation, !restoring,
              now.isFinite, now >= current.renewedAt, now - current.renewedAt < timeout,
              current.expiresAt.map({ $0.isFinite && now < $0 }) ?? true else { throw ControlError.staleSession }
        try snapshot.validate(now: now, required: current.required)
        guard targets.count == snapshot.fans.count, Set(targets.map(\.fanID)).count == targets.count,
              Set(targets.map(\.fanID)) == Set(snapshot.fans.map(\.id)) else { throw ControlError.invalidFan }
        var safe: [FanTarget] = []
        for target in targets {
            guard let fan = snapshot.fans.first(where: { $0.id == target.fanID }), target.rpm.isFinite,
                  target.rpm >= fan.minimumRPM, target.rpm <= fan.maximumRPM else { throw ControlError.invalidFan }
            if current.required.isEmpty {
                guard target.rpm == fan.maximumRPM else { throw ControlError.invalidFan }
            }
            safe.append(FanTarget(target.fanID, target.rpm))
        }
        current.renewedAt = now; lease = current
        return safe
    }
    /// When the held lease lapses: heartbeat timeout or a trial's fixed expiry, whichever is first.
    public var expiryDeadline: Double? { lease.map { min($0.renewedAt + timeout, $0.expiresAt ?? .infinity) } }
    public func expired(at now: Double) -> Bool {
        guard let lease, let deadline = expiryDeadline else { return false }
        return !now.isFinite || now < lease.renewedAt || now >= deadline || lease.expiresAt?.isFinite == false
    }
    /// Recheck after returning from any potentially blocking hardware adapter.
    public func requireLiveLease(at now: Double) throws {
        guard lease != nil, !restoring, !expired(at: now) else { throw ControlError.staleSession }
    }
    public mutating func disconnect(owner: UUID) -> Bool { guard lease?.owner == owner else { return false }; revoke(); return true }
}
public struct MessageRateLimiter: Sendable {
    private var tokens: Double = 10
    private var lastTime: Double?
    public init() {}
    public mutating func allow(at now: Double) -> Bool {
        guard now.isFinite, lastTime.map({ now >= $0 }) ?? true else { return false }
        if let lastTime { tokens = min(10, tokens + (now - lastTime) * 4) }
        lastTime = now
        guard tokens >= 1 else { return false }; tokens -= 1; return true
    }
}
public enum PeerRequirement {
    /// Build the peer requirement from the signed team and fixed identifier.
    public static func make(team: String, identifier: String) throws -> String {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789.-")
        let teamCharacters = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        guard team.unicodeScalars.count == 10, team.unicodeScalars.allSatisfy({ teamCharacters.contains($0) }), !identifier.isEmpty,
              identifier.count <= 128, identifier.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { throw ControlError.unauthorized }
        return "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\" and identifier \"\(identifier)\""
    }
}
public enum Wire {
    public static let version = 2
    public static let maxBytes = 16_384
    public static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        guard !data.isEmpty, data.count <= maxBytes else { throw ControlError.malformedMessage }
        do { return try autoreleasepool { try JSONDecoder().decode(type, from: data) } } catch { throw ControlError.malformedMessage }
    }
    /// Commands have a closed shape. Responses retain additive-field compatibility.
    public static func decodeCommand<T: HelperCommand>(_ type: T.Type, from data: Data) throws -> T {
        try autoreleasepool {
            guard !data.isEmpty, data.count <= maxBytes,
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (Set(object.keys) == T.fields || (T.self == LeaseRequest.self && (Set(object.keys) == T.fields.union(["intelConsent"]) || Set(object.keys) == T.fields.union(["intelProfileConsent"])))) else { throw ControlError.malformedMessage }
            return try decode(type, from: data)
        }
    }
    public static func encode<T: Encodable>(_ value: T) throws -> Data {
        try autoreleasepool {
            let data = try JSONEncoder().encode(value)
            guard data.count <= maxBytes else { throw ControlError.malformedMessage }
            return data
        }
    }
}
public protocol HelperCommand: Decodable { static var fields: Set<String> { get } }
public struct LeaseRequest: Codable, Sendable, HelperCommand {
    public var intelConsent: Bool?
    public var intelProfileConsent: Bool?
    public var permitsIntelTrial: Bool { intelConsent == true && intelProfileConsent == nil && required.isEmpty }
    public var permitsIntelProfiles: Bool { intelProfileConsent == true && intelConsent == nil }
    public static let fields: Set<String> = ["version", "generation", "required"]
    public var version: Int
    public var generation: UInt64
    public var required: Set<SensorRole>
    public init(generation: UInt64, required: Set<SensorRole>) {
        version = Wire.version; self.generation = generation; self.required = required
    }
}
public struct TargetRequest: Codable, Sendable, HelperCommand {
    public static let fields: Set<String> = ["version", "leaseID", "generation", "snapshotID", "targets"]
    public var version: Int; public var leaseID: UUID; public var generation: UInt64; public var snapshotID: UUID; public var targets: [FanTarget]
    public init(leaseID: UUID, generation: UInt64, snapshotID: UUID, targets: [FanTarget]) { version = Wire.version; self.leaseID = leaseID; self.generation = generation; self.snapshotID = snapshotID; self.targets = targets }
}
public struct HelperStatus: Codable, Sendable {
    public var diagnostic: HelperDiagnosticReport? = nil
    public var deviceReport: RuntimeDeviceReport? = nil
    public var transitions: [FanTransition]? = nil
    public var fanInterface: HelperFanInterface? = nil
    public var bootstrap: HelperBootstrapStatus? = nil
    public var chipGuard: ChipGuardReading? = nil
    public var helperBuild: String?
    public var version: Int = Wire.version
    public var automaticVerified: Bool
    public var manualQualified: Bool
    public var observationOnly: Bool
    public var snapshot: HardwareSnapshot?
    public var fault: String?
    public var capabilities: HardwareCapabilities?
    public var restoration: RestorationReport?
    public var startupRestoration: RestorationReport?
    public var recovery: RecoveryTrialStatus?
    public var recoveryBlocker: String?
    public init(automaticVerified: Bool, manualQualified: Bool = false, observationOnly: Bool = false, snapshot: HardwareSnapshot? = nil, fault: String? = nil, capabilities: HardwareCapabilities? = nil, restoration: RestorationReport? = nil, startupRestoration: RestorationReport? = nil, bootstrap: HelperBootstrapStatus? = nil) { self.bootstrap = bootstrap; self.startupRestoration = startupRestoration; self.capabilities = capabilities; self.restoration = restoration; self.automaticVerified = automaticVerified; self.manualQualified = manualQualified; self.observationOnly = observationOnly; self.snapshot = snapshot; self.fault = fault }
}
@objc public protocol FanHelperXPC {
    func status(withReply reply: @escaping (Data?, String?) -> Void)
    func beginLease(_ data: Data, withReply reply: @escaping (Data?, String?) -> Void)
    func applyTargets(_ data: Data, withReply reply: @escaping (Data?, String?) -> Void)
    func restoreAutomatic(withReply reply: @escaping (Bool, String?) -> Void)
    func qualifyRecovery(_ data: Data, withReply reply: @escaping (Data?, String?) -> Void)
}
public protocol PrivilegedFanClient: FanController {
    func status() async throws -> HelperStatus
    func apply(_ targets: [FanTarget], generation: UInt64, required: Set<SensorRole>) async throws
}

/// Idle monitoring matches the one-second UI cadence. Control deadlines and
/// failed-restoration retries retain the original 100 ms timer.
public enum HelperPollingPolicy {
    public static func publishesStatus(elapsed: Double, activeLease: Bool, newObservation: Bool,
                                      recoveryActive: Bool, restorationPending: Bool) -> Bool {
        guard elapsed.isFinite, elapsed >= 0 else { return true }
        if newObservation { return true }
        if activeLease && !recoveryActive { return false }
        return elapsed >= (recoveryActive || restorationPending ? 0.5 : 1)
    }
    /// Maximum time between helper wakes. A lease-only timer also wakes at its watchdog deadline.
    public static func interval(activeLease: Bool, recoveryActive: Bool, restorationPending: Bool) -> Double {
        recoveryActive || restorationPending ? 0.1 : activeLease ? 0.5 : 1
    }
    /// Lease deadline wakes may coalesce this late, matching the old 100 ms grid's bounds.
    public static let deadlineLeeway = 0.1
}
