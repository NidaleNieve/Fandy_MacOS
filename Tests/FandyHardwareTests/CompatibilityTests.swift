import Foundation
import Testing
import FandyCore
@testable import FandyHardware

/// Synthetic protocol fixtures populated from pinned reference facts. Not hardware
/// recordings or a claim that Fandy has physically tested another Mac.
private final class CompatibilitySMC: SMCStructTransport {
    let identity: DeviceIdentity
    var values: [String: DiscoveredSensor] = [:]
    var writes: [(String, Double)] = []
    var packets: [(String, UInt8)] = []
    var failKey: String?
    var failRead: String?
    var modeDelays: [String: Double] = [:]
    var pendingModes: [String: (Double, Double)] = [:]
    var blockDirect = false
    var flagDelay = 0.0
    var manualAcceptedAt = 0.0
    var pendingFlags: [(at: Double, value: Double)] = []
    var now = 10.0
    init(model: String = "Mac16,8", chip: String = "Apple M4 Pro", count: Int = 2, fixed: Bool = false, forceTest: Bool = true) {
        identity = DeviceIdentity(model: model, chip: chip, appleSilicon: true)
        put("FNum", Double(count), "ui8 ")
        for id in 0..<count {
            put("F\(id)\(identity.family == .m5 ? "md" : "Md")", 0, "ui8 ")
            for (suffix, value) in [("Mn", 1200.0 + Double(id) * 100), ("Mx", 6000.0 + Double(id) * 500), ("Ac", 2000.0), ("Tg", 2000.0)] {
                put("F\(id)\(suffix)", value, fixed ? "fpe2" : "flt ", attributes: 212)
            }
        }
        if forceTest { put("Ftst", 0, "ui8 ") }
        let keys = DeviceRegistry.candidates(for: identity)
        for key in keys.efficiency + keys.performance + keys.gpu + ["Ts0P","Ts1P","TaLP","TaTP","TaRF","TW0P"] { put(key, 40, "flt ") }
    }
    func put(_ key: String, _ value: Double, _ type: String, attributes: UInt8 = 208) {
        let bytes: [UInt8]
        switch type {
        case "ui8 ": bytes = [UInt8(value)]
        case "fpe2": let n = UInt16(value * 4); bytes = [UInt8(n >> 8), UInt8(truncatingIfNeeded: n)]
        case "sp78": let n = UInt16(value * 256); bytes = [UInt8(n >> 8), UInt8(truncatingIfNeeded: n)]
        default: let n = Float(value).bitPattern; bytes = (0..<4).map { UInt8(truncatingIfNeeded: n >> ($0 * 8)) }
        }
        values[key] = DiscoveredSensor(key: key, type: type, size: bytes.count, attributes: attributes, bytes: bytes,
            value: value, error: nil, sampledAt: now)
    }
    func read(_ key: String) throws -> DiscoveredSensor {
        if let pending = pendingModes[key], now >= pending.0 {
            put(key, pending.1, "ui8 "); pendingModes[key] = nil
        }
        if key == "Ftst", let next = pendingFlags.first, now >= next.at { pendingFlags.removeFirst(); setFlag(next.value) }
        if failRead == key { throw HardwareError.invalidMetadata }
        guard var value = values[key] else { throw HardwareError.smc(Int32(bitPattern: 0xFAD00084)) }
        value.sampledAt = now; return value
    }
    private func setFlag(_ value: Double) {
        put("Ftst", value, "ui8 ")
        if value == 1 { for id in 0..<Int(values["FNum"]!.value!) { put("F\(id)Md", 0, "ui8 ") } }
    }
    func fans() throws -> [Fan] {
        try (0..<Int(read("FNum").value!)).map { id in
            let mode = try read("F\(id)\(identity.family == .m5 ? "md" : "Md")")
            return Fan(id: id, min: try read("F\(id)Mn").value!, max: try read("F\(id)Mx").value!,
                actual: try read("F\(id)Ac").value!, target: try read("F\(id)Tg").value!, mode: FanMode(rawValue: Int(mode.value!))!)
        }
    }
    func transact(_ input: [UInt8]) throws -> SMCStructResponse {
        let key = String(bytes: input[0..<4].reversed(), encoding: .ascii)!
        packets.append((key, input[42]))
        let old = try read(key)
        var output = [UInt8](repeating: 0, count: 80)
        if input[42] == 9 {
            output[28] = UInt8(old.size); output.replaceSubrange(32..<36, with: old.type.utf8.reversed()); output[36] = old.attributes
        } else if input[42] == 5 {
            output.replaceSubrange(48..<(48 + old.size), with: old.bytes)
        } else if input[42] == 6 {
            if failKey == key || (key.hasSuffix("Md") && input[48] == 1 && now < manualAcceptedAt) { output[40] = 0x82 }
            else if blockDirect && key.hasSuffix("Md") && input[48] == 1 && values["Ftst"]?.value == 0 { output[40] = 0x82 }
            else {
                let value = SMCDecoder.decode(type: old.type, bytes: Array(input[48..<(48 + old.size)]))!
                put(key, value, old.type, attributes: old.attributes); writes.append((key, value))
                if (key.hasSuffix("Md") || key.hasSuffix("md")), let delay = modeDelays[key], delay > 0 {
                    put(key, old.value!, old.type, attributes: old.attributes)
                    pendingModes[key] = (now + delay, value)
                }
                if key == "Ftst" {
                    if flagDelay > 0 {
                        put(key, old.value!, old.type, attributes: old.attributes)
                        pendingFlags.append((now + flagDelay, value))
                    } else { setFlag(value) }
                }
            }
        } else { throw HardwareError.invalidMetadata }
        return SMCStructResponse(bytes: output, count: 80)
    }
    func interface() throws -> FanInterface { try FanInterface.discover(identity: identity, read: read) }
    func apply(check: () throws -> Void = {}, trace: (String) -> Void = { _ in }) throws {
        try ReferenceFanTransaction.apply([FanTarget(0, 2500), FanTarget(1, 2600)], interface: interface(), transport: self,
            clock: { self.now }, read: read, fans: fans, check: check, trace: trace, pause: { self.now += 0.05 })
    }
}

@Test func referenceSensorEvidenceDoesNotMisreportOwnerTestingOrPromoteTheAdapter() {
    let fixture = CompatibilitySMC(model: "Mac14,9", chip: "Apple M2 Pro")
    let device = DeviceRegistry.resolve(identity: fixture.identity, read: fixture.read)
    #expect(!device.capabilities.sensors.isEmpty)
    #expect(device.capabilities.sensors.allSatisfy { !$0.limitation.contains("not physically tested") })
    #expect(device.capabilities.compatibilityEvidence == .referenceSupported)
    #expect(DeviceRegistry.report(device: device).recipe != "m5-direct")
    #expect(fixture.writes.isEmpty)
}

@Test(arguments: [("MacBookPro18,3", "Apple M1 Pro"), ("Mac14,9", "Apple M2 Pro"),
    ("Mac15,6", "Apple M3 Pro"), ("Mac16,8", "Apple M4 Pro"), ("Mac17,8", "Apple M5 Pro")])
func referenceFamiliesSelectTheirOwnCompleteGroups(_ item: (String, String)) throws {
    let fixture = CompatibilitySMC(model: item.0, chip: item.1, forceTest: !item.1.contains("M5"))
    let device = DeviceRegistry.resolve(identity: fixture.identity, read: fixture.read)
    #expect(device.capabilities.compatibilityEvidence == .referenceSupported)
    #expect(device.capabilities.permits(BuiltInProfiles.systemPlus))
    #expect(device.capabilities.permits(BuiltInProfiles.gaming))
    #expect(device.capabilities.permits(BuiltInProfiles.coolChassis))
    #expect(device.capabilities.chipPolicy == .cpuGPU)
    #expect(device.mappings.first { $0.role == .cpuPeak }?.reduction == .maximum)
    #expect(device.capabilities.sensors.allSatisfy { $0.state != .verified })
    #expect(!device.acquisitionKeys.contains("Tg3x")) // M5 local-only manifest never leaks to another model.
}
@Test func chipIdentityAndNotebookRosterAreIndependent() {
    #expect(!DeviceIdentity(model: "Mac16,8", chip: "Apple M3 Pro", appleSilicon: true).supportedNotebook)
    #expect(!DeviceIdentity(model: "Mac16,8", chip: "Apple M4 Pro", appleSilicon: false).supportedNotebook)
    #expect(!DeviceIdentity(model: "MacBookPro16,1", chip: "Intel Core i9", appleSilicon: false).supportedNotebook)
    #expect(!DeviceIdentity(model: "Mac16,10", chip: "Apple M4", appleSilicon: true).supportedNotebook)
    #expect(!DeviceIdentity(model: "Mac17,9", chip: "Apple M50 Pro", appleSilicon: true).supportedNotebook)
}
@Test(arguments: ["Mac15,6", "Mac15,7"])
func m3ProUsesMeasuredChipSensorFamilies(_ model: String) throws {
    let fixture = CompatibilitySMC(model: model, chip: "Apple M3 Pro")
    fixture.values = fixture.values.filter { !$0.key.hasPrefix("T") }
    // Synthetic temperatures using key names observed in iSMC's M3 Pro captures.
    for key in ["Te05", "Te0P", "Te0S", "Tg05", "Ts0P", "Ts1P", "TaLP", "TaTP", "TaRF"] {
        fixture.put(key, 40, "flt ")
    }
    fixture.put("Tp0b", 68, "flt ")
    fixture.put("Tp1J", 72, "flt ")
    fixture.put("Tg0v", 61, "flt ")
    for key in ["Tf04", "Tf14", "Tf24"] { fixture.put(key, 95, "flt ") }

    let device = DeviceRegistry.resolve(identity: fixture.identity, read: fixture.read)
    let capabilities = try DeviceRegistry.validate(report: DeviceRegistry.report(device: device),
        capabilities: device.capabilities, identity: fixture.identity)
    #expect(capabilities.permits(BuiltInProfiles.gaming))
    #expect(capabilities.permits(BuiltInProfiles.coolChassis))
    #expect(!device.acquisitionKeys.contains { $0.hasPrefix("Tf") })
    for (role, expected) in [(SensorRole.cpuPeak, 72.0), (.gpuPeak, 61.0)] {
        let mapping = try #require(device.mappings.first { $0.role == role })
        let reading = mapping.reading(sequence: 1, qualified: capabilities.verifiedRoles.contains(role),
            now: fixture.now, read: fixture.read)
        #expect(try reading.value(now: fixture.now) == expected)
    }

    fixture.failRead = "Tp1J"
    let invalid = DeviceRegistry.resolve(identity: fixture.identity, read: fixture.read)
    #expect(!invalid.capabilities.permits(BuiltInProfiles.gaming))
    #expect(invalid.capabilities.permits(BuiltInProfiles.maximum))
    #expect(fixture.writes.isEmpty)
}
@Test func variantAbsentKeysAreResolvedOnceButAcquisitionNeverDropsMembers() throws {
    let fixture = CompatibilitySMC(); let absent = DeviceRegistry.candidates(for: fixture.identity).performance.last!
    fixture.values.removeValue(forKey: absent)
    let device = DeviceRegistry.resolve(identity: fixture.identity, read: fixture.read)
    #expect(device.capabilities.permits(BuiltInProfiles.systemPlus))
    #expect(!device.acquisitionKeys.contains(absent))
    let peak = try #require(device.mappings.first { $0.role == .cpuPeak })
    fixture.failRead = peak.keys.first
    let reading = peak.reading(sequence: 2, qualified: true, now: 10, read: fixture.read)
    #expect(reading.health == .missing); #expect(reading.celsius == nil)
}
@Test func initialCorruptOrFailedCandidateCannotSilentlyQualifyPartialChipCoverage() {
    let fixture = CompatibilitySMC(); fixture.failRead = DeviceRegistry.candidates(for: fixture.identity).performance.last!
    let device = DeviceRegistry.resolve(identity: fixture.identity, read: fixture.read)
    #expect(!device.capabilities.permits(BuiltInProfiles.systemPlus))
    #expect(device.capabilities.canRestore); #expect(device.capabilities.permits(BuiltInProfiles.maximum))
}
@Test func missingCPUClusterAndComfortRoleOnlyBlockDependentPolicies() {
    let fixture = CompatibilitySMC()
    for key in DeviceRegistry.candidates(for: fixture.identity).efficiency { fixture.values.removeValue(forKey: key) }
    #expect(!DeviceRegistry.resolve(identity: fixture.identity, read: fixture.read).capabilities.permits(BuiltInProfiles.gaming))
    let healthy = CompatibilitySMC(); healthy.values.removeValue(forKey: "Ts1P")
    let cap = DeviceRegistry.resolve(identity: healthy.identity, read: healthy.read).capabilities
    #expect(cap.permits(BuiltInProfiles.gaming)); #expect(!cap.permits(BuiltInProfiles.coolChassis))
    #expect(cap.reasonUnavailable(BuiltInProfiles.coolChassis).contains("Trackpad Actuator"))
}
@Test func M4BaseAndProMaxGPUAnchorsAreDifferent() {
    let base = DeviceRegistry.candidates(for: DeviceIdentity(model: "Mac16,1", chip: "Apple M4", appleSilicon: true))
    let pro = DeviceRegistry.candidates(for: DeviceIdentity(model: "Mac16,8", chip: "Apple M4 Pro", appleSilicon: true))
    #expect(base.gpu.contains("Tg0G")); #expect(!base.gpu.contains("Tg1U"))
    #expect(pro.gpu.contains("Tg1U")); #expect(!pro.gpu.contains("Tg0G"))
}
@Test func referenceFanTopologyIsDynamicAndUnsupportedMetadataFailsClosed() throws {
    let single = CompatibilitySMC(model: "MacBookPro17,1", chip: "Apple M1", count: 1, forceTest: false)
    #expect(try single.interface().fanIDs == [0])
    let fixed = CompatibilitySMC(fixed: true)
    #expect(try fixed.interface().targetFormats[1] == .fixed)
    let ambiguous = CompatibilitySMC(); ambiguous.put("F0md", 1, "ui8 ")
    #expect(throws: (any Error).self) { try ambiguous.interface() }
    let corrupt = CompatibilitySMC(); corrupt.values["Ftst"]!.attributes = 0
    #expect(throws: (any Error).self) { try corrupt.interface() }
    let wrongMode = CompatibilitySMC(); wrongMode.put("F0Md", 9, "ui8 ")
    #expect(throws: (any Error).self) { try wrongMode.interface() }
}
@Test func referenceDirectTransactionTargetsEachFanBeforeNextAdmission() throws {
    let fixture = CompatibilitySMC(); try fixture.apply()
    #expect(fixture.writes.map(\.0) == ["F0Md","F0Tg","F1Md","F1Tg"])
    #expect(fixture.writes.map(\.1) == [1,2500,1,2600])
}
@Test func protectedM4HandoverIsBoundedAndUsesOnlyReviewedKeys() throws {
    let fixture = CompatibilitySMC(); fixture.blockDirect = true; try fixture.apply()
    #expect(fixture.writes.map(\.0) == ["Ftst","F0Md","F0Tg","F1Md","F1Tg"])
    #expect(fixture.values["Ftst"]?.value == 1)
    #expect(fixture.now < 17)
}
@Test func referenceFixedPointTargetsAndTwoDifferentBoundsAreValidated() throws {
    let fixture = CompatibilitySMC(fixed: true); try fixture.apply()
    #expect(fixture.values["F0Tg"]?.value == 2500); #expect(fixture.values["F1Tg"]?.value == 2600)
    let descriptor = try fixture.interface()
    let fan = try fixture.fans()[0]
    #expect(throws: (any Error).self) { try descriptor.writeTarget(FanTarget(0, 6500), fan: fan, metadata: fixture.read("F0Tg"), transport: fixture) }
    #expect(throws: (any Error).self) { try descriptor.writeTarget(FanTarget(Int.max, .nan), fan: fan, metadata: fixture.read("F0Tg"), transport: fixture) }
}
@Test func handoverDeadlineCancellationAndUnexpectedOwnershipAreRejected() {
    var now = 10.0
    #expect(throws: ControlError.staleSession) {
        try FanHandover.awaitAutomatic(ids: [0,1], deadline: 10.2, clock: { now }, cancelled: {}, read: { _ in .system }, pause: { now += 0.1 })
    }
    #expect(throws: ControlError.staleSession) {
        try FanHandover.awaitAutomatic(ids: [0], deadline: 12, clock: { 10 }, cancelled: { throw ControlError.staleSession }, read: { _ in .automatic }, pause: {})
    }
    #expect(throws: ControlError.restorationUnverified) {
        try FanHandover.awaitAutomatic(ids: [0], deadline: 12, clock: { 10 }, cancelled: {}, read: { _ in .manual }, pause: {})
    }
}
@Test func cancelledAdmissionAndPartialTargetFailureCannotFinishTransaction() {
    let fixture = CompatibilitySMC(); let fence = HardwareOperationFence(); let token = fence.token(); fence.cancel()
    #expect(throws: ControlError.staleSession) { try fixture.apply(check: { try fence.require(token) }) }
    #expect(fixture.writes.isEmpty)
    let failure = CompatibilitySMC(); failure.failKey = "F1Tg"
    #expect(throws: (any Error).self) { try failure.apply() }
    #expect(failure.writes.last?.0 == "F1Md")
}
@Test func referenceRestorationDoesNotWriteTargetsAndClearsGlobalFlag() throws {
    let fixture = CompatibilitySMC(); fixture.put("Ftst", 1, "ui8 "); fixture.put("F0Md", 1, "ui8 "); fixture.put("F1Md", 1, "ui8 ")
    let descriptor = try fixture.interface()
    for id in descriptor.fanIDs { try descriptor.restoreMode(id: id, metadata: fixture.read(descriptor.modeKeys[id]!), transport: fixture) }
    try descriptor.writeForceTest(false, metadata: fixture.read("Ftst"), transport: fixture)
    #expect(fixture.writes.map(\.0) == ["F0Md","F1Md","Ftst"])
    #expect(fixture.values["Ftst"]?.value == 0)
}
@Test func compatibilityEvidenceDecodesOldCapabilitiesAndNeverCrossesModelAuthority() throws {
    let old = Data(#"{"model":"Mac17,9","stage":"observation","sensors":[],"topology":"pending","automaticRestoration":"pending","manualTransaction":"pending"}"#.utf8)
    #expect(try JSONDecoder().decode(HardwareCapabilities.self, from: old).compatibilityEvidence == .unsupported)
    let fixture = CompatibilitySMC(); let cap = DeviceRegistry.resolve(identity: fixture.identity, read: fixture.read).capabilities
    #expect(!cap.forMachine("MacBookPro16,1").canControl)
    #expect(try Wire.encode(HelperStatus(automaticVerified: true, capabilities: cap)).count < Wire.maxBytes)
}

@Test func protectedSystemRestorationSkipsRejectedModeWriteButRequiresGlobalRelease() throws {
    let fixture = CompatibilitySMC(); fixture.put("F0Md", 3, "ui8 "); fixture.put("F1Md", 3, "ui8 ")
    let descriptor = try fixture.interface()
    for id in descriptor.fanIDs { try descriptor.restoreMode(id: id, metadata: fixture.read(descriptor.modeKeys[id]!), transport: fixture) }
    try descriptor.writeForceTest(false, metadata: fixture.read("Ftst"), transport: fixture)
    #expect(fixture.writes.map(\.0) == ["Ftst"])
}
@Test func lostForceTestOwnershipCannotBeReassertedOrLowerTargets() throws {
    let fixture = CompatibilitySMC(); fixture.blockDirect = true
    var lost = false
    #expect(throws: ControlError.restorationUnverified) {
        try fixture.apply(check: {
            if fixture.values["Ftst"]?.value == 1 && !lost { lost = true; fixture.put("Ftst", 0, "ui8 ") }
        })
    }
    #expect(lost); #expect(!fixture.writes.contains { $0.0.hasSuffix("Tg") })
    #expect(fixture.writes.filter { $0.0 == "Ftst" }.count == 1)
}
@Test func localM5RecipeDoesNotGainLegacyOrUnknownTargetAuthority() throws {
    let fixture = CompatibilitySMC(model: "Mac17,9", chip: "Apple M5 Pro", forceTest: false)
    let local = DeviceRegistry.resolve(identity: fixture.identity, read: fixture.read)
    #expect(local.capabilities.compatibilityEvidence == .locallyTested)
    #expect(local.mappings.map(\.keys) == SensorRegistry.mappings.map(\.keys))
    fixture.values["F0Tg"]!.attributes = 0
    let restorationOnly = DeviceRegistry.resolve(identity: fixture.identity, read: fixture.read)
    #expect(restorationOnly.capabilities.canRestore); #expect(!restorationOnly.capabilities.canControl)
    fixture.put("Ftst", 0, "ui8 ")
    #expect(!DeviceRegistry.resolve(identity: fixture.identity, read: fixture.read).capabilities.canRestore)
}
private final class ReferenceRestorationIO: FanHardwareIO, @unchecked Sendable {
    let fixture: CompatibilitySMC
    let descriptor: FanInterface
    var attempts: [Int] = []
    init(_ fixture: CompatibilitySMC) throws { self.fixture = fixture; descriptor = try fixture.interface() }
    func enumerateFans() throws -> [Fan] { try fixture.fans() }
    func fanIDsForRestoration() throws -> [Int] { descriptor.fanIDs }
    func readMode(fanID: Int) throws -> FanMode { FanMode(rawValue: Int(try fixture.read(descriptor.modeKeys[fanID]!).value!))! }
    func acceptsAutomatic(_ mode: FanMode) -> Bool { mode.isAutomatic }
    func restorationNeedsWrite(fanID: Int, mode: FanMode) -> Bool { !mode.isAutomatic }
    func setAutomatic(fanID: Int) throws {
        attempts.append(fanID)
        try descriptor.restoreMode(id: fanID, metadata: fixture.read(descriptor.modeKeys[fanID]!), transport: fixture)
        try FanHandover.awaitRelease(deadline: fixture.now + 1, clock: { self.fixture.now },
            read: { try self.readMode(fanID: fanID) }, pause: { self.fixture.now += 0.05 })
    }
    func finishAutomaticRestoration() throws {
        let flag = try fixture.read("Ftst"); try FanInterface.validateFlag(flag)
        if flag.value != 0 { try descriptor.writeForceTest(false, metadata: flag, transport: fixture) }
        guard try fixture.read("Ftst").value == 0 else { throw ControlError.restorationUnverified }
    }
    func applyValidatedTargets(_ targets: [FanTarget]) throws { throw ControlError.hardwareUnqualified }
}
@Test func startupReleaseAndPartialFailureAlwaysAttemptEveryFanAndGlobalFlag() throws {
    let fixture = CompatibilitySMC(); fixture.put("Ftst", 1, "ui8 ")
    fixture.put("F0Md", 1, "ui8 "); fixture.put("F1Md", 1, "ui8 ")
    let io = try ReferenceRestorationIO(fixture)
    fixture.failKey = "F0Md"
    let partial = try FanRestoration.report(using: io)
    #expect(io.attempts == [0,1]); #expect(!partial.verified)
    #expect(partial.fans[1].releasedManual); #expect(fixture.values["Ftst"]?.value == 0)
    fixture.failKey = nil
    #expect(try FanRestoration.report(using: io).verified)
    fixture.put("Ftst", 1, "ui8 "); fixture.failKey = "Ftst"
    let globalFailure = try FanRestoration.report(using: io)
    #expect(!globalFailure.verified); #expect(globalFailure.globalReleaseFailure != nil)
    #expect(globalFailure.fans.allSatisfy { $0.verified })
}

@Test func modeAliasTransportFailureCannotMasqueradeAsNotFound() throws {
    let fixture = CompatibilitySMC(); fixture.failRead = "F0md"
    #expect(throws: (any Error).self) { try fixture.interface() }
    #expect(!DeviceRegistry.resolve(identity: fixture.identity, read: fixture.read).capabilities.canControl)
}
@Test func corruptBaselinePreventsAnyReferenceManualAdmission() throws {
    let fixture = CompatibilitySMC(), descriptor = try fixture.interface()
    #expect(throws: (any Error).self) {
        try ReferenceFanTransaction.apply([FanTarget(0,2500),FanTarget(1,2600)], interface: descriptor, transport: fixture,
            clock: { 10 }, read: fixture.read, fans: {
                var fans = try fixture.fans(); fans[0].actualRPM = .nan; return fans
            }, check: {}, pause: {})
    }
    #expect(fixture.writes.isEmpty)
}

@Test func connectionCancellationCannotRevokeAnotherOwnersTransaction() throws {
    let fence = HardwareOperationFence(), a = UUID(), b = UUID()
    #expect(fence.connect(owner: a)); #expect(fence.connect(owner: b))
    let aToken = try fence.token(owner: a), bToken = try fence.token(owner: b)
    let fixture = CompatibilitySMC()
    fence.cancel(owner: b)
    #expect(throws: ControlError.staleSession) { try fence.require(bToken) }
    try fixture.apply(check: { try fence.require(aToken) })
    #expect(!fixture.writes.isEmpty)
    // Disconnect must revoke queued and watchdog work with the same owner token.
    let beforeDisconnect = try fence.token(owner: b)
    fence.disconnected(owner: b)
    #expect(throws: ControlError.staleSession) { try fence.require(beforeDisconnect) }
    try fence.require(aToken)
    fence.cancel(owner: a)
    #expect(throws: ControlError.staleSession) { try fence.require(aToken) }
}

@Test func globalCancellationRevokesEveryOwnerAndUnscopedWork() throws {
    let fence = HardwareOperationFence(), owners = [UUID(), UUID()]
    let global = fence.token()
    for owner in owners { #expect(fence.connect(owner: owner)) }
    let tokens = try owners.map { try fence.token(owner: $0) }
    fence.cancel()
    for token in tokens + [global] { #expect(throws: ControlError.staleSession) { try fence.require(token) } }
    for owner in owners { try fence.require(fence.token(owner: owner)) }
}

@Test func cancellationConnectionsAreBoundedAndOldTokensNeverRevive() throws {
    let fence = HardwareOperationFence(), owners = (0..<8).map { _ in UUID() }
    for owner in owners { #expect(fence.connect(owner: owner)) }
    #expect(!fence.connect(owner: UUID())); #expect(!fence.connect(owner: owners[0]))
    let old = try fence.token(owner: owners[0])
    fence.disconnected(owner: owners[0])
    #expect(throws: ControlError.staleSession) { try fence.token(owner: owners[0]) }
    fence.cancel(owner: UUID()) // Unknown peers cannot consume slots.
    #expect(fence.connect(owner: owners[0]))
    #expect(throws: ControlError.staleSession) { try fence.require(old) }
    try fence.require(fence.token(owner: owners[0]))
}

@Test func concurrentOwnerCancellationLeavesOtherOwnerValid() throws {
    let fence = HardwareOperationFence(), a = UUID(), b = UUID()
    #expect(fence.connect(owner: a)); #expect(fence.connect(owner: b))
    let token = try fence.token(owner: a)
    DispatchQueue.concurrentPerform(iterations: 64) { _ in
        fence.cancel(owner: b)
        if let other = try? fence.token(owner: b) { try? fence.require(other) }
        #expect(throws: Never.self) { try fence.require(token) }
    }
    try fence.require(token)
}

@Test(arguments: [false, true])
func scopedCancellationDuringProtectedHandoverRespectsTransactionOwner(cancelOwner: Bool) throws {
    let fixture = CompatibilitySMC(); fixture.blockDirect = true
    let fence = HardwareOperationFence(), owner = UUID(), other = UUID()
    #expect(fence.connect(owner: owner)); #expect(fence.connect(owner: other))
    let token = try fence.token(owner: owner)
    var observedHandover = false
    func check() throws {
        if fixture.values["Ftst"]?.value == 1 {
            observedHandover = true
            fence.cancel(owner: cancelOwner ? owner : other)
        }
        try fence.require(token)
    }
    if cancelOwner {
        #expect(throws: ControlError.staleSession) { try fixture.apply(check: check) }
        #expect(fixture.writes.allSatisfy { !$0.0.hasSuffix("Tg") })
    } else {
        try fixture.apply(check: check)
        #expect(fixture.writes.suffix(2).map(\.0) == ["F1Md", "F1Tg"])
    }
    #expect(observedHandover)
}

@Test func directAdmissionTargetsEachFanBeforeNextModeAndPreflightsAllMetadata() throws {
    let fixture = CompatibilitySMC(model: "Mac17,9", chip: "Apple M5 Pro", forceTest: false)
    fixture.put("F0Tg", 6000, "flt ", attributes: 212); fixture.put("F1Tg", 6500, "flt ", attributes: 212)
    var events: [FanTransition] = []
    try DirectFanTransaction.apply([FanTarget(0,2500),FanTarget(1,2600)], transport: fixture,
        read: fixture.read, fans: fixture.fans, clock: { fixture.now }, check: {}, event: { events.append($0) })
    #expect(fixture.writes.map(\.0) == ["F0md","F0Tg","F1md","F1Tg"])
    #expect(events.map(\.stage) == [.modeWritten,.targetWritten,.modeWritten,.targetWritten,.acknowledged,.acknowledged])
    #expect(events[0].previousTarget == 6000 && events[2].previousTarget == 6500)
    let corrupt = CompatibilitySMC(model: "Mac17,9", chip: "Apple M5 Pro", forceTest: false)
    corrupt.values["F1Tg"]!.attributes = 0
    #expect(throws: (any Error).self) {
        try DirectFanTransaction.apply([FanTarget(0,2500),FanTarget(1,2600)], transport: corrupt,
            read: corrupt.read, fans: corrupt.fans, clock: { 10 }, check: {})
    }
    #expect(corrupt.writes.isEmpty)
}

@Test func referenceAlreadyAutomaticDoesNotWriteProtectedModesOrClaimManualRelease() throws {
    let fixture = CompatibilitySMC(model: "Mac14,9", chip: "Apple M2 Pro")
    let descriptor = try fixture.interface()
    for id in descriptor.fanIDs { try descriptor.restoreMode(id: id, metadata: fixture.read(descriptor.modeKeys[id]!), transport: fixture) }
    #expect(fixture.writes.isEmpty)
}

@Test func alreadyAutomaticReferenceRestorationVerifiesWithoutProtectedWrite() throws {
    let fixture = CompatibilitySMC(model: "Mac14,9", chip: "Apple M2 Pro")
    let io = try ReferenceRestorationIO(fixture)
    let report = try FanRestoration.report(using: io)
    #expect(report.verified && report.fans.allSatisfy { $0.alreadyAutomatic == true && !$0.releasedManual && $0.commandSucceeded == false })
    #expect(io.attempts.isEmpty && !fixture.writes.contains { $0.0.hasSuffix("Md") })
    fixture.failKey = "Ftst"
    #expect(try FanRestoration.report(using: io).verified) // A cleared flag needs no write.
    fixture.put("Ftst", 1, "ui8 ")
    #expect(!(try FanRestoration.report(using: io)).verified)
}
@Test func referenceMixedOwnershipUpdatesEveryTargetAndTargetRejectionDoesNotUnlock() throws {
    let fixture = CompatibilitySMC(); fixture.put("F0Md", 1, "ui8 ")
    try fixture.apply()
    #expect(fixture.values["F0Tg"]?.value == 2500 && fixture.values["F1Tg"]?.value == 2600)
    let rejected = CompatibilitySMC(); rejected.failKey = "F0Tg"
    #expect(throws: (any Error).self) { try rejected.apply() }
    #expect(!rejected.writes.contains { $0.0 == "Ftst" })
}
@Test func referenceNarrowAdmissionHonorsCancellationBeforeTarget() throws {
    let fixture = CompatibilitySMC(), descriptor = try fixture.interface()
    #expect(throws: ControlError.staleSession) {
        try ReferenceFanTransaction.apply([FanTarget(0,2500),FanTarget(1,2600)], interface: descriptor, transport: fixture,
            clock: { fixture.now }, read: fixture.read, fans: fixture.fans, check: {},
            cancelled: { if fixture.values["F0Md"]?.value == 1 { throw ControlError.staleSession } }, pause: {})
    }
    #expect(fixture.writes.map(\.0) == ["F0Md"])
    #expect(try FanRestoration.report(using: ReferenceRestorationIO(fixture)).verified)
    #expect(try fixture.fans().allSatisfy { $0.mode.isAutomatic })
}
private final class DirectRestorationIO: FanHardwareIO, @unchecked Sendable {
    let fixture: CompatibilitySMC
    init(_ fixture: CompatibilitySMC) { self.fixture = fixture }
    func enumerateFans() throws -> [Fan] { try fixture.fans() }
    func readMode(fanID: Int) throws -> FanMode { try fixture.fans().first { $0.id == fanID }!.mode }
    func setAutomatic(fanID: Int) throws {
        try SMCAutomaticModeWriter.restore(fanID: fanID, metadata: fixture.read("F\(fanID)md"), transport: fixture)
    }
    func applyValidatedTargets(_ targets: [FanTarget]) throws {
        try DirectFanTransaction.apply(targets, transport: fixture, read: fixture.read, fans: fixture.fans, clock: { self.fixture.now }, check: {})
    }
}
@Test func directPartialTargetFailureRestoresEveryAdmittedFan() throws {
    let fixture = CompatibilitySMC(model: "Mac17,9", chip: "Apple M5 Pro", forceTest: false)
    fixture.failKey = "F1Tg"
    #expect(throws: (any Error).self) { try FanRestoration.apply([FanTarget(0,2500),FanTarget(1,2600)], using: DirectRestorationIO(fixture)) }
    #expect(fixture.writes.suffix(2).map(\.0) == ["F0md", "F1md"])
    #expect(try fixture.fans().allSatisfy { $0.mode == .automatic })
}

@Test func directAdmissionDefersFullEnumerationUntilEveryFanIsTargeted() throws {
    let fixture = CompatibilitySMC(model: "Mac17,9", chip: "Apple M5 Pro", forceTest: false)
    var readsDuringMixedModes = 0
    try DirectFanTransaction.apply([FanTarget(0,2500),FanTarget(1,2600)], transport: fixture,
        read: fixture.read, fans: {
            let fans = try fixture.fans()
            if Set(fans.map(\.mode)).count > 1 { readsDuringMixedModes += 1 }
            return fans
        }, clock: { fixture.now }, check: {})
    #expect(readsDuringMixedModes == 0)
    #expect(fixture.writes.map(\.0) == ["F0md","F0Tg","F1md","F1Tg"])
}

@Test(arguments: [("MacBookPro18,3", "Apple M1 Pro"), ("Mac14,9", "Apple M2 Pro"),
    ("Mac15,6", "Apple M3 Pro"), ("Mac16,8", "Apple M4 Pro"), ("Mac17,8", "Apple M5 Pro")])
func delayedReferenceAdmissionTargetsEachFanOnce(_ item: (String, String)) throws {
    let fixture = CompatibilitySMC(model: item.0, chip: item.1, forceTest: false)
    // The reference M5 spelling is lowercase; model aliases share the same behavior.
    let keys = try fixture.interface().modeKeys
    for key in keys.values { fixture.modeDelays[key] = 0.2 }
    try fixture.apply()
    #expect(fixture.now >= 10.4)
    #expect(fixture.writes.map(\.0) == [keys[0]!, "F0Tg", keys[1]!, "F1Tg"])
}
@Test func missingManualAcknowledgementNeverTargetsAndUsesOriginalDeadline() throws {
    let fixture = CompatibilitySMC(model: "Mac14,9", chip: "Apple M2 Pro", forceTest: false)
    fixture.modeDelays["F0Md"] = 20
    #expect(throws: ControlError.staleSession) { try fixture.apply() }
    #expect(fixture.writes.map(\.0) == ["F0Md"])
    #expect(fixture.now >= 17 && fixture.now < 17.1)
}
@Test func unequalAcknowledgementsStillTargetFirstFanBeforeAdmittingSecond() throws {
    let fixture = CompatibilitySMC(model: "Mac14,9", chip: "Apple M2 Pro", forceTest: false)
    fixture.modeDelays = ["F0Md": 0.1, "F1Md": 0.4]
    try fixture.apply()
    #expect(fixture.writes.map(\.0) == ["F0Md", "F0Tg", "F1Md", "F1Tg"])
    #expect(fixture.now >= 10.5 && fixture.now < 10.7)
}
@Test func delayedAdmissionCancellationSensorLossAndBoundsChangePreventTargets() throws {
    for failure in 0...2 {
        let fixture = CompatibilitySMC(model: "Mac14,9", chip: "Apple M2 Pro", forceTest: false)
        fixture.modeDelays["F0Md"] = 0.3
        #expect(throws: (any Error).self) {
            try fixture.apply(check: {
                if fixture.now >= 10.1 {
                    if failure == 0 { throw ControlError.staleSession }
                    if failure == 1 { throw ControlError.invalidSnapshot }
                    fixture.put("F0Mx", 5900, "flt ", attributes: 212)
                }
            })
        }
        #expect(!fixture.writes.contains { $0.0.hasSuffix("Tg") })
        #expect(fixture.now >= 10.1)
    }
}

@Test func M2ReleaseWaitsForAutomaticAcknowledgementWithoutRewriting() throws {
    var now = 10.0
    try FanHandover.awaitRelease(deadline: 11, clock: { now }, read: { now < 10.2 ? .manual : .automatic }, pause: { now += 0.05 })
    #expect(now >= 10.2 && now < 11)
    try FanHandover.awaitRelease(deadline: 11, clock: { now }, read: { .system }, pause: { Issue.record("Already released mode must not wait") })
}
@Test func stalledOrUnknownReleaseCannotReportSuccess() {
    var now = 10.0
    #expect(throws: ControlError.staleSession) {
        try FanHandover.awaitRelease(deadline: 10.2, clock: { now }, read: { .manual }, pause: { now += 0.05 })
    }
    #expect(throws: ControlError.restorationUnverified) {
        try FanHandover.awaitRelease(deadline: 11, clock: { now }, read: { .unknown }, pause: {})
    }
    #expect(throws: ControlError.staleSession) {
        try FanHandover.awaitRelease(deadline: 11, clock: { now }, read: { now = 11.1; return .automatic }, pause: {})
    }
}
@Test func delayedRestorationStillAttemptsBothFansAndClearsHandover() throws {
    let fixture = CompatibilitySMC(model: "Mac14,9", chip: "Apple M2 Pro")
    fixture.put("F0Md", 1, "ui8 "); fixture.put("F1Md", 1, "ui8 "); fixture.put("Ftst", 1, "ui8 ")
    fixture.modeDelays = ["F0Md": 0.2, "F1Md": 0.3]
    let report = try FanRestoration.report(using: ReferenceRestorationIO(fixture))
    #expect(report.verified && report.fans.allSatisfy(\.releasedManual))
    #expect(fixture.writes.map(\.0) == ["F0Md", "F1Md", "Ftst"])
    #expect(fixture.now >= 10.5 && fixture.now < 11)
}
@Test func releaseTimeoutCannotSuppressOtherFanOrGlobalRelease() throws {
    let fixture = CompatibilitySMC(model: "Mac14,9", chip: "Apple M2 Pro")
    fixture.put("F0Md", 1, "ui8 "); fixture.put("F1Md", 1, "ui8 "); fixture.put("Ftst", 1, "ui8 ")
    fixture.modeDelays = ["F0Md": 20, "F1Md": 0.2]
    let io = try ReferenceRestorationIO(fixture), report = try FanRestoration.report(using: io)
    #expect(!report.verified && report.fans[1].releasedManual)
    #expect(io.attempts == [0, 1] && fixture.values["Ftst"]?.value == 0)
}

// Original PR regressions, adapted to the newer per-fan transaction order.
@Test func delayedM2ManualAcknowledgementPrecedesEveryTarget() throws {
    let fixture = CompatibilitySMC(model: "Mac14,9", chip: "Apple M2 Pro", forceTest: false)
    fixture.modeDelays = ["F0Md": 0.2, "F1Md": 0.2]
    try fixture.apply()
    #expect(fixture.now >= 10.4)
    #expect(fixture.writes.map(\.0) == ["F0Md", "F0Tg", "F1Md", "F1Tg"])
}
@Test func missingM2ManualAcknowledgementTimesOutWithoutTargets() throws {
    let fixture = CompatibilitySMC(model: "Mac14,9", chip: "Apple M2 Pro", forceTest: false)
    fixture.modeDelays["F0Md"] = 20
    #expect(throws: ControlError.staleSession) { try fixture.apply() }
    #expect(fixture.writes.map(\.0) == ["F0Md"])
}

@Test func boundsChangeAtAcknowledgementCannotReceiveAStaleTarget() throws {
    let fixture = CompatibilitySMC(model: "Mac14,9", chip: "Apple M2 Pro", forceTest: false)
    fixture.modeDelays["F0Md"] = 0.2
    #expect(throws: (any Error).self) {
        try fixture.apply(check: {
            if fixture.now >= 10.2 { fixture.put("F0Mx", 5900, "flt ", attributes: 212) }
        })
    }
    #expect(!fixture.writes.contains { $0.0.hasSuffix("Tg") })
}

@Test(arguments: DeviceRegistry.notebookFamilies.keys.sorted())
func everyNotebookUsesProductionPacketDiscovery(_ model: String) throws {
    let family = DeviceRegistry.notebookFamilies[model]!
    let base = ["MacBookPro17,1","Mac14,7","Mac15,3","Mac16,1","Mac17,2"].contains(model)
    let maxModels: Set<String> = ["MacBookPro18,2", "MacBookPro18,4", "Mac14,5", "Mac14,6",
        "Mac15,8", "Mac15,9", "Mac15,10", "Mac15,11", "Mac16,5", "Mac16,6", "Mac17,6", "Mac17,7"]
    let chip = "Apple M\(family.rawValue)" + (base ? "" : maxModels.contains(model) ? " Max" : " Pro")
    let fixture = CompatibilitySMC(model: model, chip: chip, count: base ? 1 : 2, fixed: family == .m1, forceTest: family != .m5)
    if model == SensorRegistry.model { for key in SensorRegistry.chipEnvelopeKeys { fixture.put(key, 40, "flt ") } }
    else {
        // Synthetic permission-bit variants, explicitly not captured attributes.
        for id in 0..<(base ? 1 : 2) {
            let key = "F\(id)" + (family == .m5 ? "md" : "Md")
            fixture.values[key]?.attributes = 0xC0 | UInt8(family.rawValue)
            fixture.values["F\(id)Tg"]?.attributes = 0xC0 | UInt8(family.rawValue + id)
        }
    }
    let reader = SMCReader(transport: fixture, clock: { fixture.now })
    let fanOnly = DeviceRegistry.resolveFans(identity: fixture.identity, read: reader.read)
    #expect(fanOnly.mappings.isEmpty && fanOnly.capabilities.canRestore)
    let resolved = DeviceRegistry.resolveSensors(device: fanOnly, read: reader.read)
    #expect(resolved.capabilities.canControl)
    #expect(try reader.fans().count == (base ? 1 : 2))
    let sampler = try HardwareSnapshotReader(device: resolved, reader: reader, clock: { fixture.now })
    let snapshot = try sampler.snapshot()
    #expect(!snapshot.sensors.isEmpty && snapshot.fans.count == (base ? 1 : 2))
    try snapshot.validate(now: fixture.now, required: resolved.capabilities.chipPolicy.required)
    let report = DeviceRegistry.report(device: resolved)
    let validated = try DeviceRegistry.validate(report: report, capabilities: resolved.capabilities, identity: fixture.identity)
    #expect(validated.canControl)
}
@Test func canonicalAliasesNeedAgreementAndDiscoveryFailuresStayObservable() throws {
    let fixture = CompatibilitySMC(model: "Mac14,9", chip: "Apple M2 Pro")
    fixture.put("F0md", 0, "ui8 ")
    #expect(try fixture.interface().modeKeys[0] == "F0md")
    fixture.put("F0md", 1, "ui8 ")
    #expect(throws: HardwareError.self) { try fixture.interface() }
    fixture.values.removeValue(forKey: "F0md"); fixture.failRead = "F0Md"
    let device = DeviceRegistry.resolveFans(identity: fixture.identity, read: fixture.read)
    #expect(device.fanInterface == nil && device.failure?.operation == "fan_discovery")
    #expect(!device.capabilities.canControl)
}
@Test func runtimeReportCannotExpandCompiledHardwareAuthority() throws {
    let fixture = CompatibilitySMC(model: "Mac14,9", chip: "Apple M2 Pro")
    let device = DeviceRegistry.resolve(identity: fixture.identity, read: fixture.read)
    let wrong = RuntimeDeviceReport(model: "Mac17,9", chip: "Apple M5 Pro", catalog: DeviceRegistry.statsRevision, recipe: "direct")
    #expect(throws: (any Error).self) { try DeviceRegistry.validate(report: wrong, capabilities: device.capabilities, identity: fixture.identity) }
    var evidence = device.capabilities.sensors
    evidence.append(.init(role: .socPeak, keys: ["FAKE"], state: .verified, source: "caller", limitation: ""))
    let forged = HardwareCapabilities(model: fixture.identity.model, stage: .qualifiedControl, sensors: evidence, topology: .verified, automaticRestoration: .verified, manualTransaction: .verified)
    #expect(throws: (any Error).self) { try DeviceRegistry.validate(report: DeviceRegistry.report(device: device), capabilities: forged, identity: fixture.identity) }
}

@Test func localRuntimeReportCannotNarrowTheCompleteChipEnvelope() throws {
    let fixture = CompatibilitySMC(model: SensorRegistry.model, chip: "Apple M5 Pro", forceTest: false)
    let resolved = DeviceRegistry.resolve(identity: fixture.identity, read: fixture.read)
    let original = resolved.capabilities
    let sensors = original.sensors.map { evidence in
        SensorEvidence(role: evidence.role, keys: evidence.role == .socPeak ? [SensorRegistry.chipEnvelopeKeys[0]] : evidence.keys,
            state: evidence.state, source: evidence.source, limitation: evidence.limitation, displayName: evidence.displayName)
    }
    let narrowed = HardwareCapabilities(model: original.model, stage: original.stage, sensors: sensors,
        topology: original.topology, automaticRestoration: original.automaticRestoration, manualTransaction: original.manualTransaction,
        chipControl: original.chipControl, evidence: original.evidence)
    #expect(throws: ControlError.hardwareUnqualified) {
        try DeviceRegistry.validate(report: DeviceRegistry.report(device: resolved), capabilities: narrowed, identity: fixture.identity)
    }
}

@Test func unreadableTargetRetainsRestorationButReportsWhyControlIsBlocked() {
    let fixture = CompatibilitySMC(); fixture.failRead = "F0Tg"
    let device = DeviceRegistry.resolveFans(identity: fixture.identity, read: fixture.read)
    #expect(device.capabilities.canRestore)
    #expect(!device.capabilities.canControl)
    #expect(device.failure?.key == "F0Tg")
}

@Test func predecessorCleanupRequiresFreshCompleteAutomaticOwnershipWithoutWrites() throws {
    for (model, chip, forceTest) in [("Mac14,9", "Apple M2 Pro", true), ("Mac17,9", "Apple M5 Pro", false)] {
        let io = CompatibilitySMC(model: model, chip: chip, forceTest: forceTest)
        let reader = SMCReader(transport: io, clock: { io.now })
        try AutomaticOwnershipObservation.verify(identity: io.identity, read: reader.read, clock: { io.now })
        #expect(io.writes.isEmpty)
        if forceTest {
            io.put("F0Md", 3, "ui8 ")
            try AutomaticOwnershipObservation.verify(identity: io.identity, read: reader.read, clock: { io.now })
            io.put("Ftst", 1, "ui8 ")
            #expect(throws: (any Error).self) {
                try AutomaticOwnershipObservation.verify(identity: io.identity, read: reader.read, clock: { io.now })
            }
            io.put("Ftst", 0, "ui8 ")
        }
        io.put(forceTest ? "F1Md" : "F1md", 1, "ui8 ")
        #expect(throws: (any Error).self) {
            try AutomaticOwnershipObservation.verify(identity: io.identity, read: reader.read, clock: { io.now })
        }
        #expect(io.writes.isEmpty)
    }
}
@Test func predecessorCleanupRejectsStaleMissingContradictoryOrChangingObservations() {
    for scenario in ["stale", "missing", "alias", "topology", "flag"] {
        let io = CompatibilitySMC(model: "Mac14,9", chip: "Apple M2 Pro")
        if scenario == "alias" { io.put("F0md", 1, "ui8 ") }
        if scenario == "missing" { io.failRead = "F1Md" }
        if scenario == "flag" { io.put("Ftst", 0, "ui16") }
        var countReads = 0
        #expect(throws: (any Error).self) {
            try AutomaticOwnershipObservation.verify(identity: io.identity, read: { key in
                if key == "FNum" {
                    countReads += 1
                    if scenario == "topology", countReads > 1 { io.put("FNum", 1, "ui8 ") }
                }
                var value = try io.read(key)
                if scenario == "stale" { value.sampledAt = 1 }
                return value
            }, clock: { io.now })
        }
        #expect(io.writes.isEmpty)
    }
}

@Test func unchangedDirectTargetsDoNotRewriteFansButStillRejectMetadataChanges() throws {
    let io = CompatibilitySMC(model: "Mac17,9", chip: "Apple M5 Pro", forceTest: false)
    for (id, rpm) in [(0,2500.0),(1,2600.0)] { io.put("F\(id)md", 1, "ui8 "); io.put("F\(id)Tg", rpm, "flt ", attributes: 212) }
    let targets = [FanTarget(0,2500),FanTarget(1,2600)]
    try DirectFanTransaction.apply(targets, transport: io, read: io.read, fans: io.fans, clock: { io.now }, check: {})
    #expect(io.writes.isEmpty)
    io.put("F1Tg",2600,"flt ",attributes:128)
    #expect(throws: (any Error).self) {
        try DirectFanTransaction.apply(targets, transport: io, read: io.read, fans: io.fans, clock: { io.now }, check: {})
    }
    #expect(io.writes.isEmpty)
}

@Test func directAcknowledgementReadsBothFansInOneFreshInventory() throws {
    let io = CompatibilitySMC(model: "Mac17,9", chip: "Apple M5 Pro", forceTest: false)
    var inventories = 0
    try DirectFanTransaction.apply([FanTarget(0,2500),FanTarget(1,2600)], transport: io,
        read: io.read, fans: { inventories += 1; return try io.fans() }, clock: { io.now }, check: {})
    #expect(inventories == 2) // Preflight, then fresh acknowledgement of the whole batch.
    #expect(try io.fans().map(\.targetRPM) == [2500,2600])
}

@Test func directBatchAcknowledgementWaitsForUnequalTargetsAndRejectsChangedBounds() throws {
    for corruptBounds in [false, true] {
        let io = CompatibilitySMC(model: "Mac17,9", chip: "Apple M5 Pro", forceTest: false)
        var inventories = 0
        let operation = {
            try DirectFanTransaction.apply([FanTarget(0,2500),FanTarget(1,2600)], transport: io,
                read: io.read, fans: {
                    inventories += 1; io.now += 0.05
                    var fans = try io.fans()
                    if inventories == 2 { fans[1].targetRPM = 2000 }
                    if inventories >= 3 && corruptBounds { fans[0].maximumRPM -= 100 }
                    return fans
                }, clock: { io.now }, check: {})
        }
        if corruptBounds { #expect(throws: (any Error).self) { try operation() } }
        else { try operation(); #expect(inventories == 3) }
    }
}

@Test func productionFanInventoryReadsEachModeOnceWithoutCachingItsValueOrMetadata() throws {
    let io = CompatibilitySMC(model: "Mac17,9", chip: "Apple M5 Pro", forceTest: false)
    let reader = SMCReader(transport: io)
    #expect(try reader.fans().allSatisfy { $0.mode == .automatic })
    #expect(io.packets.filter { $0.0.hasSuffix("md") && $0.1 == 5 }.count == 2)
    io.put("F0md", 1, "ui8 ")
    #expect(try reader.fans().first?.mode == .manual)
    io.put("F1md", 1, "flt ")
    do { _ = try reader.fans(); Issue.record("Corrupt mode metadata must fail") }
    catch HardwareError.invalidMetadata { }
}

@Test func capabilityValidationReusesOnlyAnIdenticalSuccessfulReportAndInvalidatesFailures() throws {
    let io = CompatibilitySMC()
    let device = DeviceRegistry.resolve(identity: io.identity, read: io.read)
    let report = DeviceRegistry.report(device: device)
    var validations = 0
    var cache = RuntimeCapabilityCache(identity: io.identity) { report, capabilities, identity in
        validations += 1
        return try DeviceRegistry.validate(report: report, capabilities: capabilities, identity: identity)
    }
    for _ in 0..<60 { #expect(try cache.resolve(report: report, capabilities: device.capabilities) == device.capabilities) }
    #expect(validations == 1)
    let wrong = RuntimeDeviceReport(model: report.model, chip: report.chip, catalog: "untrusted", recipe: report.recipe)
    #expect(throws: ControlError.hardwareUnqualified) { try cache.resolve(report: wrong, capabilities: device.capabilities) }
    #expect(validations == 2)
    _ = try cache.resolve(report: report, capabilities: device.capabilities)
    #expect(validations == 3)
    let corrupt = HardwareCapabilities(model: io.identity.model, stage: .observation,
        sensors: [SensorEvidence(role: .cpuPeak, keys: ["BAD!"], source: "test", limitation: "")])
    #expect(throws: ControlError.hardwareUnqualified) { try cache.resolve(report: report, capabilities: corrupt) }
    #expect(validations == 4)
}

@Test func directTransactionReusesOnlyItsSynchronousPreflightAndStillReadsBackBothFans() throws {
    let io = CompatibilitySMC(model: "Mac17,9", chip: "Apple M5 Pro", forceTest: false)
    let preflight = try io.fans(); var reads = 0
    try DirectFanTransaction.apply([FanTarget(0,2500),FanTarget(1,2600)], transport: io,
        read: io.read, fans: { reads += 1; return try io.fans() }, clock: { io.now }, check: {}, preflightFans: preflight)
    #expect(reads == 1)
    #expect(try io.fans().allSatisfy { $0.mode == .manual })
}

@Test func unchangedManualTargetsStillReadMetadataAndOwnershipWithoutRepeatingAdmissionChecks() throws {
    let io = CompatibilitySMC(model: "Mac17,9", chip: "Apple M5 Pro", forceTest: false)
    for (id, rpm) in [(0,2500.0),(1,2600.0)] { io.put("F\(id)md", 1, "ui8 "); io.put("F\(id)Tg", rpm, "flt ", attributes: 212) }
    var checks = 0, inventories = 0
    try DirectFanTransaction.apply([FanTarget(0,2500),FanTarget(1,2600)], transport: io,
        read: io.read, fans: { inventories += 1; return try io.fans() }, clock: { io.now }, check: { checks += 1 })
    #expect(checks == 2 && inventories == 2 && io.writes.isEmpty)
    io.values["F1Tg"]!.attributes = 0
    #expect(throws: (any Error).self) {
        try DirectFanTransaction.apply([FanTarget(0,2500),FanTarget(1,2600)], transport: io,
            read: io.read, fans: io.fans, clock: { io.now }, check: {})
    }
    #expect(io.writes.isEmpty)
}

@Test func unchangedTargetVerificationRejectsOwnershipChangesAndCancellation() throws {
    for cancel in [false, true] {
        let io = CompatibilitySMC(model: "Mac17,9", chip: "Apple M5 Pro", forceTest: false)
        for (id, rpm) in [(0,2500.0),(1,2600.0)] { io.put("F\(id)md", 1, "ui8 "); io.put("F\(id)Tg", rpm, "flt ", attributes: 212) }
        var checks = 0
        #expect(throws: (any Error).self) {
            try DirectFanTransaction.apply([FanTarget(0,2500),FanTarget(1,2600)], transport: io,
                read: io.read, fans: io.fans, clock: { io.now }, check: {
                    checks += 1
                    if checks == 1 { if cancel { throw ControlError.staleSession }; io.put("F1md", 0, "ui8 ") }
                })
        }
        #expect(io.writes.isEmpty)
    }
}

@Test func backgroundAcquisitionReleasesNativeTemporariesAndRetainsOwnedReadings() throws {
    struct WeakObject { weak var value: NSObject? }
    var transient: [WeakObject] = []
    let io = CompatibilitySMC(), reader = SMCReader(transport: io, clock: { io.now })
    let device = DeviceRegistry.resolve(identity: io.identity, read: reader.read)
    let sampler = try HardwareSnapshotReader(device: device, reader: reader, clock: {
        let object = NSObject(); transient.append(.init(value: object))
        _ = Unmanaged.passRetained(object).autorelease()
        return io.now
    })
    var last: HardwareSnapshot?
    for _ in 0..<60 { last = try sampler.snapshot(); io.now += 1 }
    #expect(!transient.isEmpty && transient.allSatisfy { $0.value == nil })
    #expect(last?.sensors.isEmpty == false && last?.fans.count == 2)
}

@Test func unchangedAcknowledgementVerificationNeverWritesAndRejectsUnknownWriteMetadata() throws {
    let io = CompatibilitySMC(model: "Mac17,9", chip: "Apple M5 Pro", forceTest: false)
    for (id, rpm) in [(0,2500.0),(1,2600.0)] { io.put("F\(id)md", 1, "ui8 "); io.put("F\(id)Tg", rpm, "flt ", attributes: 212) }
    let fans = try io.fans(), targets = [FanTarget(0,2500),FanTarget(1,2600)]
    #expect(try DirectFanTransaction.verifyAcknowledged(targets, baseline: fans, read: io.read, fans: io.fans, check: {}))
    #expect(io.writes.isEmpty)
    io.values["F1Tg"]!.attributes = 0
    #expect(throws: (any Error).self) { try DirectFanTransaction.verifyAcknowledged(targets, baseline: fans, read: io.read, fans: io.fans, check: {}) }
    #expect(io.writes.isEmpty)
}

@Test func unchangedAcknowledgementVerificationRejectsChangedLimitsAndTargetReadback() throws {
    for bounds in [false, true] {
        let io = CompatibilitySMC(model: "Mac17,9", chip: "Apple M5 Pro", forceTest: false)
        for (id, rpm) in [(0,2500.0),(1,2600.0)] { io.put("F\(id)md", 1, "ui8 "); io.put("F\(id)Tg", rpm, "flt ", attributes: 212) }
        let baseline = try io.fans()
        if bounds { io.put("F1Mx", 7000, "flt ", attributes: 212) }
        else { io.put("F1Tg", 3000, "flt ", attributes: 212) }
        #expect(throws: (any Error).self) {
            try DirectFanTransaction.verifyAcknowledged([FanTarget(0,2500),FanTarget(1,2600)], baseline: baseline, read: io.read, fans: io.fans, check: {})
        }
        #expect(io.writes.isEmpty)
    }
}

@Test func changingManualTargetsChecksEachWriteWithoutAdjacentDuplicateScans() throws {
    final class Trace: @unchecked Sendable { var steps: [String] = [] }
    struct Transport: SMCStructTransport {
        let io: CompatibilitySMC
        let trace: Trace
        func transact(_ input: [UInt8]) throws -> SMCStructResponse {
            trace.steps.append(input[42] == 6 ? "write" : "metadata")
            return try io.transact(input)
        }
    }
    let io = CompatibilitySMC(model: "Mac17,9", chip: "Apple M5 Pro", forceTest: false), trace = Trace()
    for id in 0..<2 { io.put("F\(id)md", 1, "ui8 "); io.put("F\(id)Tg", 2400, "flt ", attributes: 212) }
    try DirectFanTransaction.apply([FanTarget(0,2500),FanTarget(1,2600)], transport: Transport(io: io, trace: trace),
        read: { trace.steps.append("read"); return try io.read($0) },
        fans: { trace.steps.append("inventory"); return try io.fans() }, clock: { io.now },
        check: { trace.steps.append("check") })
    #expect(!zip(trace.steps, trace.steps.dropFirst()).contains { $0 == "check" && $1 == "check" })
    for index in trace.steps.indices where trace.steps[index] == "write" {
        #expect(index > 1 && trace.steps[index - 1] == "metadata" && trace.steps[index - 2] == "check")
    }
    #expect(io.writes.count == 2)
}

@Test func protectedHandoverTraceIdentifiesTheLastCompletedStep() throws {
    func steps(_ configure: (CompatibilitySMC) -> Void) throws -> (trace: [String], writes: [String], failed: Bool) {
        let fixture = CompatibilitySMC(model: "Mac15,6", chip: "Apple M3 Pro")
        fixture.put("F0Md", 3, "ui8 "); fixture.put("F1Md", 3, "ui8 ")
        configure(fixture)
        var trace: [String] = [], failed = false
        do { try fixture.apply(trace: { trace.append($0) }) } catch { failed = true }
        return (trace, fixture.writes.map(\.0), failed)
    }
    let complete = try steps { _ in }
    #expect(!complete.failed)
    #expect(complete.writes == ["Ftst", "F0Md", "F0Tg", "F1Md", "F1Tg"])
    #expect(complete.trace.first?.contains("handover requested") == true)
    #expect(complete.trace.last?.contains("targets acknowledged modes=1,1 Ftst=1") == true)
    let rejected = try steps { $0.failKey = "F1Md" }
    #expect(rejected.failed)
    #expect(rejected.trace.last?.contains("fan 1 manual mode rejected modes=1,0 Ftst=1") == true)
}

/// Mac15,6 on macOS 27.3 accepts the Ftst write but keeps reading 0 for a while.
@Test func delayedHandoverFlagIsAwaitedInsteadOfReportedAsLostOwnership() throws {
    let fixture = CompatibilitySMC(model: "Mac15,6", chip: "Apple M3 Pro")
    fixture.put("F0Md", 3, "ui8 "); fixture.put("F1Md", 3, "ui8 "); fixture.flagDelay = 3
    try fixture.apply()
    #expect(fixture.writes.map(\.0) == ["Ftst", "F0Md", "F0Tg", "F1Md", "F1Tg"])
    #expect(fixture.values["F0Tg"]?.value == 2500 && fixture.values["F1Tg"]?.value == 2600)
}
@Test func missingHandoverFlagTimesOutWithoutManualWrites() throws {
    let fixture = CompatibilitySMC(model: "Mac15,6", chip: "Apple M3 Pro")
    fixture.put("F0Md", 3, "ui8 "); fixture.put("F1Md", 3, "ui8 "); fixture.flagDelay = 60
    #expect(throws: ControlError.staleSession) { try fixture.apply() }
    #expect(fixture.writes.map(\.0) == ["Ftst"])
}
@Test func releaseClearsAHandoverRequestThatHasNotSurfacedYet() throws {
    let fixture = CompatibilitySMC(model: "Mac15,6", chip: "Apple M3 Pro")
    let descriptor = try fixture.interface(); fixture.flagDelay = 0.3
    try descriptor.writeForceTest(true, metadata: fixture.read("Ftst"), transport: fixture)
    func release(pending: Bool) throws {
        try FanHandover.releaseFlag(requestPending: pending, clock: { fixture.now },
            read: { try fixture.read("Ftst").value == 1 },
            clear: { try descriptor.writeForceTest(false, metadata: fixture.read("Ftst"), transport: fixture) },
            pause: { fixture.now += 0.05 })
    }
    try release(pending: true)
    fixture.now += 5
    #expect(try fixture.read("Ftst").value == 0 && fixture.pendingFlags.isEmpty)
    #expect(fixture.writes.filter { $0.0 == "Ftst" }.map(\.1) == [1, 0])
    try release(pending: false)
    #expect(fixture.writes.count == 2)
    fixture.put("Ftst", 1, "ui8 "); fixture.flagDelay = 60
    #expect(throws: ControlError.restorationUnverified) { try release(pending: false) }
}

@Test func manualModeRejectedAfterHandoverIsRetriedUntilAccepted() throws {
    let fixture = CompatibilitySMC(model: "Mac15,6", chip: "Apple M3 Pro")
    fixture.put("F0Md", 3, "ui8 "); fixture.put("F1Md", 3, "ui8 ")
    fixture.flagDelay = 0.2; fixture.manualAcceptedAt = fixture.now + 12
    try fixture.apply()
    #expect(fixture.now >= 22 && fixture.now < 22.2)
    #expect(fixture.writes.map(\.0) == ["Ftst", "F0Md", "F0Tg", "F1Md", "F1Tg"])
}
@Test func manualModeRetryStopsAtTheDeadlineAndWhenTheHandoverIsLost() throws {
    func fixture() -> CompatibilitySMC {
        let value = CompatibilitySMC(model: "Mac15,6", chip: "Apple M3 Pro")
        value.put("F0Md", 3, "ui8 "); value.put("F1Md", 3, "ui8 "); value.manualAcceptedAt = 100
        return value
    }
    let refused = fixture()
    #expect(throws: (any Error).self) { try refused.apply() }
    #expect(refused.now >= 30 && refused.now < 30.1)
    #expect(refused.writes.map(\.0) == ["Ftst"])
    let lost = fixture()
    #expect(throws: ControlError.restorationUnverified) {
        try lost.apply(check: { if lost.now >= 11 { lost.put("Ftst", 0, "ui8 ") } })
    }
    #expect(lost.now < 11.2 && lost.writes.map(\.0) == ["Ftst"])
}

@Test func briefMinorityDropoutHoldsTheLastUsableValueWithinTheAgeLimit() throws {
    let fixture = CompatibilitySMC(model: "Mac15,6", chip: "Apple M3 Pro")
    fixture.put("Tg0D", 70, "flt ")
    let reader = SMCReader(transport: fixture, clock: { fixture.now })
    let device = DeviceRegistry.resolve(identity: fixture.identity, read: reader.read)
    let sampler = try HardwareSnapshotReader(device: device, reader: reader, clock: { fixture.now })
    func peak() throws -> Double { try sampler.snapshot().value(.gpuPeak, now: fixture.now) }
    #expect(try peak() == 70)
    fixture.put("Tg0D", -3.15, "flt ")
    fixture.now += 1; #expect(try peak() == 70)
    fixture.now += 1; #expect(try peak() == 70)
    fixture.now += 1 // Last usable value is now three seconds old.
    let lost = try sampler.snapshot()
    #expect(throws: ControlError.sensorUnavailable(.gpuPeak)) { try lost.value(.gpuPeak, now: fixture.now) }
    #expect(throws: Never.self) { try lost.value(.cpuPeak, now: fixture.now) }
    fixture.put("Tg0D", 72, "flt "); #expect(try peak() == 72)
}
@Test func majorityAndSingleMemberDropoutsAreNeverHeld() throws {
    let fixture = CompatibilitySMC(model: "Mac15,6", chip: "Apple M3 Pro")
    let reader = SMCReader(transport: fixture, clock: { fixture.now })
    let device = DeviceRegistry.resolve(identity: fixture.identity, read: reader.read)
    let sampler = try HardwareSnapshotReader(device: device, reader: reader, clock: { fixture.now })
    _ = try sampler.snapshot()
    for key in ["Tg05", "Tg0D", "Tg0L", "Tg01", "Tg0V", "Ts0P"] { fixture.put(key, -3.15, "flt ") }
    fixture.now += 0.5
    let snapshot = try sampler.snapshot()
    #expect(throws: ControlError.sensorUnavailable(.gpuPeak)) { try snapshot.value(.gpuPeak, now: fixture.now) }
    #expect(throws: ControlError.sensorUnavailable(.trackpad)) { try snapshot.value(.trackpad, now: fixture.now) }
}

@Test func losingAWholeGroupIsNotHeldThroughALargerGroupThatContainsIt() throws {
    let fixture = CompatibilitySMC(model: "Mac17,9", chip: "Apple M5 Pro")
    for key in SensorRegistry.chipEnvelopeKeys { fixture.put(key, 60, "flt ") }
    let reader = SMCReader(transport: fixture, clock: { fixture.now })
    let device = DeviceRegistry.resolve(identity: fixture.identity, read: reader.read)
    let sampler = try HardwareSnapshotReader(device: device, reader: reader, clock: { fixture.now })
    let roles: [SensorRole] = [.gpuRegion, .socPeak]
    func valid(losing keys: [String]) throws -> [Bool] {
        for key in SensorRegistry.chipEnvelopeKeys { fixture.put(key, 60, "flt ") }
        fixture.now += 5; _ = try sampler.snapshot()
        for key in keys { fixture.put(key, -3.15, "flt ") }
        fixture.now += 0.5
        let snapshot = try sampler.snapshot()
        return roles.map { role in (try? snapshot.value(role, now: fixture.now)) == 60 }
    }
    #expect(try valid(losing: []) == [true, true])
    #expect(try valid(losing: ["Tg08"]) == [true, true])
    #expect(try valid(losing: SensorRegistry.gpuRegionCandidates) == [false, false])
    #expect(try valid(losing: SensorRegistry.publishedGPUKeys.filter(SensorRegistry.chipEnvelopeKeys.contains)) == [false, false])
}

@Test func onlyAnUnpoweredGPUGroupCountsAsPowerDown() throws {
    let fixture = CompatibilitySMC(model: "Mac15,6", chip: "Apple M3 Pro")
    let reader = SMCReader(transport: fixture, clock: { fixture.now })
    let device = DeviceRegistry.resolve(identity: fixture.identity, read: reader.read)
    let keys = try #require(device.mappings.first { $0.role == .gpuPeak }).keys
    let sampler = try HardwareSnapshotReader(device: device, reader: reader, clock: { fixture.now })
    func poweredDown(_ values: [Double]) throws -> Bool? {
        for (key, value) in zip(keys, values) { fixture.put(key, value, "flt ") }
        fixture.now += 5
        return try sampler.snapshot().gpuPoweredDown
    }
    let unpowered = keys.indices.map { $0 == 0 ? 0 : $0 == 1 ? -0.7 : -3.15 }
    #expect(try poweredDown(keys.map { _ in 45 }) == false)
    #expect(try poweredDown(unpowered) == true)
    #expect(try poweredDown([-3.15] + keys.dropFirst().map { _ in 45 }) == false)
    #expect(try poweredDown([200] + unpowered.dropFirst()) == false)
    #expect(try poweredDown([-40] + unpowered.dropFirst()) == false)
}
