import Foundation
public enum ControllerState: String, Codable, Sendable { case system, initializingCustom, customActive, restoringSystem, fault }
public enum ControlEffect: Sendable, Equatable {
    case none
    case restore(generation: UInt64)
    case apply(targets: [FanTarget], generation: UInt64, snapshotID: UUID, required: Set<SensorRole>)
}
public struct ControlMachine: Sendable {
    public private(set) var state: ControllerState = .system
    public private(set) var selected: Profile = BuiltInProfiles.system
    public private(set) var generation: UInt64 = 0
    public private(set) var fault: String?
    public private(set) var percent: Double = 0
    public private(set) var automaticAtIdle = false
    /// macOS controls the fans until the selected profile's sensors stay readable again.
    public private(set) var awaitingSensors = false
    /// Mac15,6 GPU sensors flicker for tens of seconds while macOS powers the GPU down.
    public static let sensorRecovery = 30.0
    private var sensorsReadableSince: Double?
    private var heldControl = false
    private var governor = DemandGovernor()
    private var ordinaryAverage = TimeWeightedDemand()
    private var seedFromObservation = true
    public private(set) var lastDemand: Demand?
    public private(set) var guardReading: ChipGuardReading?
    public private(set) var transitionReason = "System"
    private var healthyCount = 0
    private var lastHealthySample: UUID?
    private var zeroSince: Double?
    private var demandSince: Double?
    private var restorationIsFault = false
    public let chipPolicy: ChipControlPolicy
    public init(chipPolicy: ChipControlPolicy = .cpuGPU) { self.chipPolicy = chipPolicy }
    /// Presentation-only edits cannot restart a lease or change cooling policy.
    public mutating func updateSelectedName(from profile: Profile) throws {
        try profile.validate()
        var renamed = selected; renamed.name = profile.name; renamed.showInMenuBar = profile.showInMenuBar
        guard renamed == profile else { throw ControlError.invalidProfile("Only the selected profile presentation may change here.") }
        selected = profile
    }
    /// Fixed-speed edits retain the lease and governor; the next tick sends demand.
    public mutating func updateFixedSpeed(_ value: Double) throws {
        guard value.isFinite, (0...100).contains(value), selected.kind == .custom,
              selected.curves.isEmpty, selected.targetTemperature == nil, selected.chipSources.isEmpty,
              !selected.automaticAtIdle, selected.fanResponse == 1,
              state == .initializingCustom || state == .customActive else { throw ControlError.invalidProfile("No active fixed-speed selection.") }
        selected.floor = value
        percent = min(percent, value); governor.constrain(to: value)
    }
    public mutating func select(_ profile: Profile) throws -> ControlEffect {
        try profile.validate() // Invalid edits never replace the running configuration.
        guard generation < UInt64.max else { throw ControlError.staleSession }
        generation += 1
        let wasSameCustom = selected.id == profile.id && state == .customActive && !awaitingSensors
        awaitingSensors = false; sensorsReadableSince = nil
        if !wasSameCustom { heldControl = false }
        selected = profile; fault = nil; restorationIsFault = false
        zeroSince = nil; demandSince = nil; automaticAtIdle = false
        if profile.kind == .system { state = .restoringSystem; return .restore(generation: generation) }
        if !wasSameCustom { healthyCount = 0; lastHealthySample = nil; governor.reset(percent); ordinaryAverage.reset(); seedFromObservation = true; state = .initializingCustom }
        percent = min(percent, profile.maximumConfiguredDemand)
        governor.constrain(to: profile.maximumConfiguredDemand)
        transitionReason = "Profile selected"
        return .none
    }
    public mutating func fail(_ error: Error) -> ControlEffect {
        generation &+= 1
        fault = error.localizedDescription; selected = BuiltInProfiles.system; state = .restoringSystem
        awaitingSensors = false; sensorsReadableSince = nil; heldControl = false
        restorationIsFault = true; automaticAtIdle = false; healthyCount = 0; lastHealthySample = nil
        ordinaryAverage.reset(); seedFromObservation = true; guardReading = nil
        transitionReason = "Failure: " + error.localizedDescription
        return .restore(generation: generation)
    }
    /// An idle Mac can power the GPU down and lose its whole sensor group. Hand the fans to
    /// macOS but keep the selection. Returns nil when there is no active control to pause.
    public mutating func pauseForGPUPowerDown() -> ControlEffect? {
        guard selected.kind == .custom, heldControl, !awaitingSensors,
              state == .customActive || state == .initializingCustom, generation < UInt64.max else { return nil }
        generation += 1
        awaitingSensors = true; sensorsReadableSince = nil
        automaticAtIdle = false; zeroSince = nil; demandSince = nil; guardReading = nil
        ordinaryAverage.reset(); state = .restoringSystem
        transitionReason = "Waiting for GPU sensors"
        return .restore(generation: generation)
    }
    private mutating func awaitSensors(_ snapshot: HardwareSnapshot, now: Double) -> ControlEffect {
        do { try snapshot.validate(now: now, required: selected.requiredSensors(chipPolicy: chipPolicy)) }
        catch ControlError.sensorUnavailable { sensorsReadableSince = nil; return .none }
        catch { return fail(error) }
        let since = sensorsReadableSince ?? now
        sensorsReadableSince = since
        if now - since >= Self.sensorRecovery {
            awaitingSensors = false; sensorsReadableSince = nil
            healthyCount = 0; lastHealthySample = nil; state = .initializingCustom
            transitionReason = "GPU sensors readable"
        }
        return .none
    }
    /// A failed read triggers handback only for active control or a pending release.
    public mutating func observationFailed(_ error: Error, restoration: RestorationReport? = nil) -> ControlEffect {
        if selected.kind == .system && state == .system && restoration?.verified != false {
            return .none
        }
        return fail(error)
    }
    public mutating func sleep() -> ControlEffect { fail(ControlError.invalidProfile("Sleep/wake reset; select a profile to resume.")) }
    public mutating func step(_ snapshot: HardwareSnapshot, now: Double) -> ControlEffect {
        if state == .restoringSystem || state == .fault { return .restore(generation: generation) }
        guard selected.kind != .system else { return .none }
        if awaitingSensors { return awaitSensors(snapshot, now: now) }
        do {
            let demand = try ProfileEngine().evaluate(selected, snapshot: snapshot, now: now, chipPolicy: chipPolicy)
            lastDemand = demand
            let ordinary = selected.kind == .maximum ? 100 : try ordinaryAverage.update(demand.profilePercent, at: snapshot.sampledAt, window: selected.responseWindow)
            // Chip inputs remain mandatory, but custom demand is never increased by a hidden guard.
            guardReading = nil
            let ceiling = selected.maximumConfiguredDemand
            let effective = ordinary
            if snapshot.id != lastHealthySample { healthyCount += 1; lastHealthySample = snapshot.id }
            if state == .initializingCustom && healthyCount < (selected.kind == .maximum ? 1 : 5) { return .none }
            if state == .initializingCustom && selected.automaticAtIdle && effective == 0 {
                transitionReason = "Automatic at idle"
                automaticAtIdle = true; state = .restoringSystem; return .restore(generation: generation)
            }
            if automaticAtIdle {
                if effective >= 5 {
                    if demandSince == nil { demandSince = now }
                    if now - demandSince! < 3 { transitionReason = "Waiting for sustained demand"; return .none }
                    automaticAtIdle = false; demandSince = nil
                } else { demandSince = nil; return .none }
            }
            if selected.automaticAtIdle && effective == 0 {
                if zeroSince == nil { zeroSince = now }
                if now - zeroSince! >= 15 {
                    automaticAtIdle = true; state = .restoringSystem; return .restore(generation: generation)
                }
            } else { zeroSince = nil }
            if seedFromObservation {
                let observed = try snapshot.fans.map { try $0.percent(rpm: $0.actualRPM) }.max() ?? 0
                governor.reset(min(ceiling, observed)); seedFromObservation = false
            }
            governor.constrain(to: ceiling)
            let governed = try governor.update(ordinary, at: now, urgent: selected.kind == .maximum, upwardRate: selected.upwardRate)
            percent = min(ceiling, governed)
            transitionReason = demand.winningInput
            let targets = try snapshot.fans.map { FanTarget($0.id, try $0.rpm(percent: percent)) }
            return .apply(targets: targets, generation: generation, snapshotID: snapshot.id, required: selected.requiredSensors(chipPolicy: chipPolicy))
        } catch { return fail(error) }
    }
    public mutating func applied(generation reply: UInt64) {
        guard reply == generation, selected.kind != .system, !automaticAtIdle, !awaitingSensors, state != .fault, state != .restoringSystem else { return }
        state = .customActive; heldControl = true
    }
    public mutating func restored(generation reply: UInt64, verified: Bool) {
        guard reply == generation else { return }
        guard verified else { state = .fault; fault = ControlError.restorationUnverified.localizedDescription; return }
        governor.reset(); percent = 0; seedFromObservation = true
        if (automaticAtIdle || awaitingSensors) && selected.kind != .system { state = .customActive; heldControl = true }
        else { state = .system; if !restorationIsFault || fault == ControlError.restorationUnverified.localizedDescription { fault = nil } }
    }
}

/// Timestamp advancement detects stale acquisition; identical temperatures are not automatically failures.
public struct SensorFreshnessMonitor: Sendable {
    private var lastSequence: [SensorRole: UInt64] = [:]
    private var progressAt: [SensorRole: Double] = [:]
    public init() {}
    public mutating func check(_ snapshot: HardwareSnapshot, required: Set<SensorRole>, now: Double) throws {
        for role in required {
            _ = try snapshot.value(role, now: now)
            guard let reading = snapshot.sensors.first(where: { $0.role == role }) else { throw ControlError.sensorUnavailable(role) }
            if lastSequence[role] != reading.sequence { lastSequence[role] = reading.sequence; progressAt[role] = now }
            if progressAt[role] == nil { progressAt[role] = now }
            guard now - progressAt[role]! <= 3 else { throw ControlError.sensorUnavailable(role) }
        }
    }
}
