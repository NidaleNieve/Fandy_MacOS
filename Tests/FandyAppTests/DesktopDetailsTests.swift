import Foundation
import Testing
import FandyCore
@testable import FandyApp

@MainActor @Test func widgetPublishesSelectedProfileWithoutBlankingDuringSwitch() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let model = AppModel(storeURL: dir.appendingPathComponent("profiles.json"), autoStart: false, simulation: true)
    model.select("cool-chassis")
    #expect(model.widgetProfile?.name == "Cool Chassis")
    var schedule = DesktopPublisher.Schedule()
    #expect(schedule.record("System", at: 0) == .reload)
    #expect(schedule.record("Cool Chassis", at: 1) == .reload)
    #expect(schedule.record("Cool Chassis", at: 2) == .skip)
    #expect(schedule.record("Cool Chassis", at: 61) == .write)
    #expect(schedule.record("Cool Chassis", at: 901) == .reload)
    #expect(schedule.record("System", at: 902) == .reload)
    model.stop()
}

@MainActor @Test func widgetIncludesSeparateAveragesAndSpeedForEachFan() throws {
    let s = HardwareSnapshot(at: 1, sensors: [
        SensorReading(.cpuPeak, 62, at: 1), SensorReading(.cpuAverage, 51, at: 1),
        SensorReading(.gpuAverage, 43, at: 1, health: .unverified)],
        fans: [Fan(id: 0, min: 1000, max: 5000, actual: 2000),
               Fan(id: 1, min: 1000, max: 6000, actual: 3500)])
    let value = DesktopPublisher.sample(s, profile: BuiltInProfiles.coolChassis, now: 1)
    let decoded = try #require(DesktopReading.read(JSONEncoder().encode(value), now: value.at))
    #expect(decoded.cpu == 62 && decoded.cpuAverage == 51)
    #expect(decoded.gpu == nil && decoded.gpuAverage == 43)
    #expect(decoded.fanPercent == [25, 50])
}

@MainActor @Test func mediumWidgetIncludesOnlyFreshVerifiedExtraReadings() throws {
    let input = HardwareSnapshot(at: 20, sensors: [
        SensorReading(.trackpad, 31, at: 20),
        SensorReading(.airflowLeft, 33, at: 20),
        SensorReading(.airflowRight, 36, at: 20),
        SensorReading(.socPeak, 50, at: 20)
    ], fans: [])
    let value = DesktopPublisher.sample(input, profile: .none, now: 20)
    let reading = try #require(DesktopReading.read(JSONEncoder().encode(value), now: value.at))
    #expect(reading.trackpad == 31 && reading.airflowLeft == 33 && reading.airflowRight == 36 && reading.chipPeak == 50)
    var failed = input
    failed.sensors[0].health = .unverified
    failed.sensors[1].sampledAt = 16
    failed.sensors[2].health = .missing
    failed.sensors[3].celsius = 155
    let empty = DesktopPublisher.sample(failed, profile: .none, now: 20)
    #expect(empty.trackpad == nil && empty.airflowLeft == nil && empty.airflowRight == nil && empty.chipPeak == nil)
}
