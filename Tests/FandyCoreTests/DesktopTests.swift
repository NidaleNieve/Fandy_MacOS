import Foundation
import Testing
import FandyCore

@Test func desktopSnapshotExpiresAndRejectsInvalidInput() throws {
    let date = Date(timeIntervalSince1970: 1000)
    let s = DesktopReading(at: date, cpu: 52, gpu: nil, fans: [0, 2412], profile: "System")
    let data = try JSONEncoder().encode(s)
    #expect(DesktopReading.read(data, now: date)?.fans == [0, 2412])
    #expect(DesktopReading.read(data, now: date.addingTimeInterval(901)) == nil)
    #expect(DesktopReading.read(data, now: date.addingTimeInterval(-1)) == nil)
    #expect(DesktopReading.read(Data(), now: date) == nil)
    let bad = DesktopReading(at: date, cpu: 155, gpu: 50, fans: [-1], profile: "System")
    #expect(DesktopReading.read(try JSONEncoder().encode(bad), now: date) == nil)
}
@Test func m3LeaseOptInIsExplicitAndScoped() throws {
    let standard = LeaseRequest(generation: 1, required: [])
    #expect(try Wire.decodeCommand(LeaseRequest.self, from: Wire.encode(standard)).m3Handover != true)
    var enabled = standard
    enabled.m3Handover = true
    #expect(try Wire.decodeCommand(LeaseRequest.self, from: Wire.encode(enabled)).m3Handover == true)
    #expect(LeaseRequest.supportsHandover("Mac15,6"))
    #expect(!LeaseRequest.supportsHandover("Mac16,8"))
}

@Test func widgetTransitionsTrackDisplayedIntegersIndependently() {
    typealias Number = DesktopReading.DisplayNumber
    let cpu = Number.temperature(51.1, estimated: true)
    #expect(cpu.text == "≈51°")
    #expect(cpu == Number.temperature(51.4, estimated: true))
    #expect(cpu.value == 51)
    #expect(Number.temperature(51.5).value == 52)
    #expect(Number.temperature(nil).value == nil)
    #expect(Number.temperature(nil).text == "—")
    let previous = [Number(2180), Number(2210)]
    let current = [Number(2181), Number(2209)]
    #expect(zip(current, previous).map { ($0.value ?? 0) - ($1.value ?? 0) } == [1, -1])
    #expect(Number(0, suffix: " RPM").text == "0 RPM")
    #expect(Number(100, suffix: "%").text == "100%")
}
