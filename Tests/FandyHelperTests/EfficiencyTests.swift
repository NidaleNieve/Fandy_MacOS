import Foundation
import Testing
import FandyCore
import FandyHardware
@testable import FandyHelper

@Test func controllerStatusReusesOnlyAdvisoryResultsWhileAdmissionAlwaysChecksFresh() throws {
    var now = 10.0, scans = 0, conflict = false
    let probe = ControllerPresenceObservation(clock: { now }, inspect: { scans += 1; if conflict { throw ControlError.restorationUnverified } })
    try probe.requireExclusive()
    #expect(probe.statusBlocker() == nil && scans == 1)
    conflict = true
    #expect(throws: ControlError.restorationUnverified) { try probe.requireExclusive() }
    #expect(probe.statusBlocker() != nil && scans == 2)
    now += 0.6
    #expect(probe.statusBlocker() != nil && scans == 3)
    now = 1 // Backward clocks do not prolong a cached clean observation.
    _ = probe.statusBlocker(); #expect(scans == 4)
}

/// Fanless or fan-less-reporting Macs collect diagnostic fan metadata once per backend, not per publication.
@Test func fanlessObservationHelperDoesNotRereadFanMetadataOnEveryPublication() async throws {
    final class Fanless: SMCStructTransport, @unchecked Sendable {
        var countReads = 0
        func transact(_ input: [UInt8]) throws -> SMCStructResponse {
            let key = String(bytes: input[0..<4].reversed(), encoding: .ascii)!
            var output = [UInt8](repeating: 0, count: 80)
            switch (key, input[42]) {
            case ("FNum", 9): output[28] = 1; output.replaceSubrange(32..<36, with: "ui8 ".utf8.reversed())
            case ("FNum", 5): countReads += 1 // zero fans
            default: output[40] = 0x84
            }
            return .init(bytes: output, count: 80)
        }
    }
    let transport = Fanless()
    let identity = DeviceIdentity(model: "Mac14,2", chip: "Apple M2", appleSilicon: true)
    let service = HelperService(hardwareFactory: { _ in try AppleFanHardware(reader: SMCReader(transport: transport), identity: identity) })
    let reads: [Int] = await withCheckedContinuation { done in
        service.queue.async {
            service.startBackend()
            var counts: [Int] = []
            for _ in 0..<4 { let before = transport.countReads; service.publishStatus(); counts.append(transport.countReads - before) }
            done.resume(returning: counts)
        }
    }
    #expect(service.coordinator != nil)
    // Each publication acquires one fresh snapshot (one FNum value read); metadata adds nothing after the first.
    #expect(reads.dropFirst().allSatisfy { $0 == 1 }, "FNum value reads per publication: \(reads)")
}
