import Foundation
public protocol FanHardwareIO: Sendable {
    var transitions: [FanTransition] { get }
    func enumerateFans() throws -> [Fan]
    func fanIDsForRestoration() throws -> [Int]
    func setAutomatic(fanID: Int) throws
    func readMode(fanID: Int) throws -> FanMode
    func verifiedAutomaticMode(fanID: Int) throws -> FanMode
    func restorationNeedsWrite(fanID: Int, mode: FanMode) -> Bool
    func applyValidatedTargets(_ targets: [FanTarget]) throws
    func applyValidatedTargets(_ targets: [FanTarget], fans: [Fan]) throws
    func verifyUnchangedTargets(_ targets: [FanTarget], fans: [Fan]) throws -> Bool
    func normalizedTargets(_ targets: [FanTarget]) throws -> [FanTarget]
    func normalizedTargets(_ targets: [FanTarget], fans: [Fan]) throws -> [FanTarget]
    func finishAutomaticRestoration() throws
    func acceptsAutomatic(_ mode: FanMode) -> Bool
    func setIntelTrialAuthorized(_ enabled: Bool)
    func setControlRequirements(_ required: Set<SensorRole>)
}
public extension FanHardwareIO {
    var transitions: [FanTransition] { [] }
    func applyValidatedTargets(_ targets: [FanTarget], fans: [Fan]) throws { try applyValidatedTargets(targets) }
    func verifyUnchangedTargets(_ targets: [FanTarget], fans: [Fan]) throws -> Bool { false }
    func normalizedTargets(_ targets: [FanTarget]) throws -> [FanTarget] { targets }
    func normalizedTargets(_ targets: [FanTarget], fans: [Fan]) throws -> [FanTarget] { try normalizedTargets(targets) }
    func fanIDsForRestoration() throws -> [Int] { try enumerateFans().map(\.id) }
    func finishAutomaticRestoration() throws {}
    func verifiedAutomaticMode(fanID: Int) throws -> FanMode { try readMode(fanID: fanID) }
    func restorationNeedsWrite(fanID: Int, mode: FanMode) -> Bool { true }
    func acceptsAutomatic(_ mode: FanMode) -> Bool { mode == .automatic }
    func setIntelTrialAuthorized(_ enabled: Bool) {}
    func setControlRequirements(_ required: Set<SensorRole>) {}
}
public enum FanRestoration {
    /// Attempt every independently known fan. No target clearing or alternate mode/key guesses.
    public static func report(using io: any FanHardwareIO) throws -> RestorationReport {
        let ids = try io.fanIDsForRestoration()
        guard !ids.isEmpty, ids.count <= 8, ids.allSatisfy({ (0..<8).contains($0) }), Set(ids).count == ids.count else { throw ControlError.invalidFan }
        var outcomes: [FanRestorationOutcome] = []
        for id in ids {
            var failure: String?
            var initial: FanMode?
            do { initial = try io.readMode(fanID: id) } catch { failure = error.localizedDescription }
            var commandSucceeded = false
            let alreadyAutomatic = initial.map { io.acceptsAutomatic($0) && !io.restorationNeedsWrite(fanID: id, mode: $0) } ?? false
            if alreadyAutomatic { commandSucceeded = false }
            else { do { try io.setAutomatic(fanID: id); commandSucceeded = true } catch { failure = failure ?? error.localizedDescription } }
            var mode: FanMode?
            do {
                mode = try io.readMode(fanID: id)
                // Firmware can retain manual mode until the global handover is released.
                // Only the final independent readback establishes ownership.
            } catch { failure = failure ?? error.localizedDescription }
            outcomes.append(FanRestorationOutcome(fanID: id, initialMode: initial, commandSucceeded: commandSucceeded,
                                                  immediateMode: mode, observedMode: mode, failure: failure, alreadyAutomatic: alreadyAutomatic))
        }
        // Global force/test handover is released only after every fan was attempted.
        // Failure on one fan cannot suppress the global release or another fan's attempt.
        var globalFailure: String?
        do { try io.finishAutomaticRestoration() } catch { globalFailure = error.localizedDescription }
        // A second readback catches ownership changes while restoring the other fan.
        for index in outcomes.indices {
            do {
                let mode = try io.verifiedAutomaticMode(fanID: outcomes[index].fanID)
                outcomes[index].observedMode = mode
                if !io.acceptsAutomatic(mode) { outcomes[index].failure = outcomes[index].failure ?? ControlError.restorationUnverified.localizedDescription }
            } catch { outcomes[index].failure = outcomes[index].failure ?? error.localizedDescription }
        }
        return RestorationReport(fans: outcomes, globalReleaseFailure: globalFailure)
    }
    public static func restore(using io: any FanHardwareIO) throws {
        guard try report(using: io).verified else { throw ControlError.restorationUnverified }
    }
    /// The adapter may observe a newer inventory than the lease holder. RPM can
    /// change during a ramp, but bounds, ownership and held targets must agree.
    public static func validatePreflight(_ fans: [Fan], against expected: [Fan]) throws {
        guard !fans.isEmpty, fans.count == expected.count,
              Set(fans.map(\.id)).count == fans.count else { throw ControlError.invalidFan }
        for fan in fans {
            try fan.validate()
            guard let prior = expected.first(where: { $0.id == fan.id }),
                  fan.minimumRPM == prior.minimumRPM, fan.maximumRPM == prior.maximumRPM else {
                throw ControlError.invalidFan
            }
            if prior.mode.isAutomatic {
                guard fan.mode.isAutomatic else { throw ControlError.restorationUnverified }
            } else {
                guard prior.mode == .manual, fan.mode == .manual,
                      let target = prior.targetRPM, fan.targetRPM == target else {
                    throw ControlError.restorationUnverified
                }
            }
        }
    }
    public static func apply(_ targets: [FanTarget], using io: any FanHardwareIO, expectedFans: [Fan]? = nil) throws {
        let fans = try io.enumerateFans()
        if let expectedFans { try validatePreflight(fans, against: expectedFans) }
        guard targets.count == fans.count, Set(targets.map(\.fanID)) == Set(fans.map(\.id)), Set(targets.map(\.fanID)).count == targets.count else { throw ControlError.invalidFan }
        // Validate the complete transaction before issuing any write.
        for target in targets {
            guard let fan = fans.first(where: { $0.id == target.fanID }), target.rpm.isFinite, target.rpm >= fan.minimumRPM, target.rpm <= fan.maximumRPM else { throw ControlError.invalidFan }
        }
        do {
            try io.applyValidatedTargets(targets, fans: fans)
        } catch {
            // A failed write can have applied. Never assume unchanged hardware.
            try? restore(using: io)
            throw error
        }
    }
}

public struct FanRestorationOutcome: Codable, Sendable, Equatable {
    public var fanID: Int
    public var initialMode: FanMode? = nil
    public var commandSucceeded: Bool? = nil
    public var immediateMode: FanMode? = nil
    public var observedMode: FanMode?
    public var failure: String?
    public var alreadyAutomatic: Bool? = nil
    public var verified: Bool { failure == nil && (commandSucceeded == true || alreadyAutomatic == true) && observedMode?.isAutomatic == true }
    public var releasedManual: Bool { verified && initialMode == .manual }
}
public struct RestorationReport: Codable, Sendable, Equatable {
    public var fans: [FanRestorationOutcome]
    public var globalReleaseFailure: String? = nil
    public var verified: Bool { globalReleaseFailure == nil && !fans.isEmpty && fans.allSatisfy(\.verified) }
}
