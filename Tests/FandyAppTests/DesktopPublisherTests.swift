import Foundation
import Testing
import FandyCore
@testable import FandyApp

@Test @MainActor func widgetEstimatesStayDisplayOnlyAndExpire() throws {
    var s = HardwareSnapshot(at: 10, sensors: [
        SensorReading(.cpuPeak, 52, at: 10, health: .unverified),
        SensorReading(.gpuPeak, 41, at: 10)], fans: [])
    let sample = DesktopPublisher.sample(s, profile: BuiltInProfiles.system, now: 11)
    #expect(sample.cpu == 52 && sample.estimatedCPU == true)
    #expect(sample.gpu == 41 && sample.estimatedGPU == false)
    #expect(throws: ControlError.sensorUnavailable(.cpuPeak)) { try s.value(.cpuPeak, now: 11) }
    #expect(DesktopPublisher.sample(s, profile: nil, now: 14).cpu == nil)
    s.sensors[0].health = .corrupt
    #expect(DesktopPublisher.sample(s, profile: nil, now: 11).cpu == nil)
    s.sensors[0].health = .unverified
    s.sensors.append(s.sensors[0])
    #expect(DesktopPublisher.sample(s, profile: nil, now: 11).cpu == nil)
}
