import Foundation
import FandyCore

/// Reference-adapter transaction with injected I/O, timing and cancellation.
private enum ReferenceAdmissionError: Error { case protectedMode }
public enum ReferenceFanTransaction {
    public static let acquisitionBudget = 7.0
    public static func apply(_ targets: [FanTarget], interface: FanInterface, transport: any SMCStructTransport,
        clock: () -> Double, read: (String) throws -> DiscoveredSensor, fans: () throws -> [Fan],
        expectedFans: [Fan]? = nil, requiresForceTestOwnership: Bool = false, delayedHandover: Bool = false, check: () throws -> Void, cancelled: () throws -> Void = {}, pause: () -> Void) throws {
        guard !interface.locallyTested, interface.supportsTargets else { throw ControlError.hardwareUnqualified }
        let baseline = try fans(), deadline = clock() + acquisitionBudget
        guard deadline.isFinite, baseline.map(\.id).sorted() == interface.fanIDs,
              Set(targets.map(\.fanID)) == Set(interface.fanIDs), targets.count == baseline.count else { throw ControlError.invalidFan }
        if let expectedFans { try FanRestoration.validatePreflight(baseline, against: expectedFans) }
        for fan in baseline { try fan.validate() }
        for target in targets {
            guard let fan = baseline.first(where: { $0.id == target.fanID }), target.rpm.isFinite,
                  target.rpm > 0, target.rpm >= fan.minimumRPM, target.rpm <= fan.maximumRPM else { throw ControlError.invalidFan }
            try interface.validateTarget(read("F\(fan.id)Tg"), id: fan.id)
        }
        var handoverOwned = requiresForceTestOwnership
        func current() throws {
            try check()
            if handoverOwned {
                let flag = try read("Ftst"); try FanInterface.validateFlag(flag)
                guard flag.value == 1 else { throw ControlError.restorationUnverified }
            }
            guard clock().isFinite, clock() < deadline else { throw ControlError.staleSession }
        }
        try current()
        let entering = baseline.contains { $0.mode.isAutomatic }
        if interface.forceTestAvailable {
            let flag = try read("Ftst"); try FanInterface.validateFlag(flag)
            guard flag.value == (handoverOwned ? 1 : 0), !entering || !handoverOwned else { throw ControlError.restorationUnverified }
            // Direct mode is attempted first, as described by the pinned references.
            // Only the known protected-command rejection admits the reviewed Ftst path.
        }
        var targeted: Set<Int> = []
        func admitAndTarget(_ fan: Fan) throws {
            guard let target = targets.first(where: { $0.fanID == fan.id }) else { throw ControlError.invalidFan }
            let metadata = try read("F\(fan.id)Tg"); try interface.validateTarget(metadata, id: fan.id)
            try cancelled()
            guard clock().isFinite, clock() < deadline else { throw ControlError.staleSession }
            do { try interface.startManual(id: fan.id, metadata: read(interface.modeKeys[fan.id]!), transport: transport) }
            catch RecoveryWriteError.rejected(_, let result, _) where result == 0x82 && interface.forceTestAvailable { throw ReferenceAdmissionError.protectedMode }
            // Accepted commands may become visible asynchronously. Target this fan
            // as soon as its own manual admission is independently acknowledged.
            var observed = try read(interface.modeKeys[fan.id]!); try interface.validateMode(observed, id: fan.id)
            func validatePendingModes() throws {
                let pending = try fans()
                try pending.forEach { try $0.validate() }
                guard pending.map(\.id).sorted() == interface.fanIDs,
                      pending.allSatisfy({ item in
                          (item.mode == .automatic || item.mode == .manual) && baseline.contains {
                              $0.id == item.id && $0.minimumRPM == item.minimumRPM && $0.maximumRPM == item.maximumRPM
                          }
                      }) else { throw ControlError.restorationUnverified }
            }
            while observed.value == 0 {
                try current(); try validatePendingModes()
                pause()
                try current(); try validatePendingModes()
                observed = try read(interface.modeKeys[fan.id]!); try interface.validateMode(observed, id: fan.id)
            }
            guard observed.value == 1 else { throw ControlError.restorationUnverified }
            try cancelled()
            guard clock().isFinite, clock() < deadline else { throw ControlError.staleSession }
            var manual = fan; manual.mode = .manual; manual.targetRPM = metadata.value
            try interface.writeTarget(target, fan: manual, metadata: metadata, transport: transport)
            targeted.insert(fan.id)
        }
        var unlockNeeded = false
        for fan in baseline where fan.mode.isAutomatic {
            if fan.mode == .system { unlockNeeded = true; break }
            do { try admitAndTarget(fan) }
            catch ReferenceAdmissionError.protectedMode {
                unlockNeeded = true; break
            }
        }
        if unlockNeeded {
            // A partial direct admission is released before the global handover.
            for id in interface.fanIDs {
                let mode = try read(interface.modeKeys[id]!); try interface.validateMode(mode, id: id)
                if mode.value == 1 { try interface.restoreMode(id: id, metadata: mode, transport: transport) }
            }
            try current()
            try interface.writeForceTest(true, metadata: read("Ftst"), transport: transport)
            if delayedHandover {
                // Only wait for our just-issued request. Never retry a loss of established ownership.
                do {
                    while true {
                        try cancelled()
                        try current()
                        let flag = try read("Ftst")
                        try FanInterface.validateFlag(flag)
                        if flag.value == 1 { break }
                        let pending = try fans()
                        guard pending.count == baseline.count, pending.allSatisfy({ fan in
                            fan.mode.isAutomatic && baseline.contains { $0.id == fan.id &&
                                $0.minimumRPM == fan.minimumRPM && $0.maximumRPM == fan.maximumRPM }
                        }) else { throw ControlError.restorationUnverified }
                        pause()
                    }
                } catch {
                    // Cancel even when the pending enable still reads as zero.
                    try interface.writeForceTest(false, metadata: read("Ftst"), transport: transport)
                    let cleared = try read("Ftst")
                    try FanInterface.validateFlag(cleared)
                    guard cleared.value == 0 else { throw ControlError.restorationUnverified }
                    throw error
                }
            }
            handoverOwned = true
            try FanHandover.awaitAutomatic(ids: interface.fanIDs, deadline: deadline, clock: clock, cancelled: current,
                read: { id in
                    let mode = try read(interface.modeKeys[id]!); try interface.validateMode(mode, id: id)
                    guard let value = SMCDecoder.fanMode(type: mode.type, bytes: mode.bytes) else { throw HardwareError.invalidMetadata }
                    return value
                }, pause: pause)
            for id in interface.fanIDs {
                try cancelled()
                guard clock().isFinite, clock() < deadline else { throw ControlError.staleSession }
                guard let fan = baseline.first(where: { $0.id == id }) else { throw ControlError.invalidFan }
                while true {
                    do { try admitAndTarget(fan); break }
                    catch ReferenceAdmissionError.protectedMode where delayedHandover && targeted.isEmpty {
                        // Only the initial protected rejection is transient. Never re-enter after a target.
                        try current()
                        let observed = try fans()
                        try FanRestoration.validatePreflight(observed, against: baseline)
                        guard observed.allSatisfy({ $0.mode.isAutomatic }) else { throw ControlError.restorationUnverified }
                        pause()
                        try current()
                    }
                }
            }
        }
        try current()
        // Verify all manual modes and stable bounds after prompt per-fan targeting.
        let admitted = try fans()
        guard admitted.count == baseline.count, admitted.allSatisfy({ fan in
            fan.mode == .manual && baseline.contains { $0.id == fan.id && $0.minimumRPM == fan.minimumRPM && $0.maximumRPM == fan.maximumRPM }
        }) else { throw ControlError.restorationUnverified }
        for target in targets {
            try current()
            guard let fan = try fans().first(where: { $0.id == target.fanID }), fan.mode == .manual,
                  baseline.contains(where: { $0.id == fan.id && $0.minimumRPM == fan.minimumRPM && $0.maximumRPM == fan.maximumRPM }) else { throw ControlError.invalidFan }
            if !targeted.contains(fan.id) {
                guard let held = baseline.first(where: { $0.id == fan.id })?.targetRPM,
                      fan.targetRPM == held else { throw ControlError.restorationUnverified }
                try interface.writeTarget(target, fan: fan, metadata: read("F\(fan.id)Tg"), transport: transport)
            }
            try RecoveryTargetReadback.awaitTarget(target, baseline: fan, deadline: deadline, clock: clock,
                read: { try current(); guard let fresh = try fans().first(where: { $0.id == fan.id }) else { throw ControlError.invalidFan }; return fresh }, pause: pause)
        }
        try current()
    }
}
