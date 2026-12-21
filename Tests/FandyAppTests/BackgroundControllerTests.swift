import Foundation
import AppKit
import ServiceManagement
import Testing
import FandyCore
@testable import FandyApp

private struct BackgroundReading: TemperatureSensorProvider {
    func snapshot() async throws -> HardwareSnapshot {
        HardwareSnapshot(at: 10, sensors: [], fans: [.init(id: 0, min: 1000, max: 6000, actual: 0)])
    }
}
@MainActor private final class BackgroundClient: PrivilegedFanClient {
    var calls = 0
    func status() async throws -> HelperStatus {
        calls += 1
        return HelperStatus(automaticVerified: true, snapshot: try await BackgroundReading().snapshot())
    }
    func restoreAutomatic() async throws {}
    func apply(_ targets: [FanTarget], generation: UInt64) async throws { Issue.record("Monitoring must not write targets") }
    func apply(_ targets: [FanTarget], generation: UInt64, required: Set<SensorRole>) async throws { Issue.record("Monitoring must not write targets") }
}
@MainActor @Test func backgroundPollingUsesItsFreshRegistrationObservationWithoutAnotherNativeQuery() async {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    var registration = SMAppService.Status.enabled, queries = 0
    let client = BackgroundClient()
    let model = AppModel(storeURL: dir.appendingPathComponent("profiles.json"), autoStart: false,
        provider: BackgroundReading(), client: client, capabilities: .init(model: "Test"),
        helperRegistrationStatus: { queries += 1; return registration }, clock: { 10 })
    await model.tick()
    #expect(client.calls == 1 && queries == 2)
    registration = .notRegistered
    await model.tick()
    #expect(client.calls == 1 && queries == 3 && model.helperSetupStatus == .notRegistered)
    model.stop()
}

@Test func steadyAndChangingBackgroundDiagnosticsAreFixedAndRejectCallerControlParameters() throws {
    for name in ["--performance-steady-background", "--performance-changing-background"] {
        #expect(try HelperDiagnosticAction.parse(["Fandy", name]) != nil)
        #expect(throws: ControlError.malformedMessage) { try HelperDiagnosticAction.parse(["Fandy", name, "--rpm", "5000"]) }
    }
}

@MainActor @Test func backgroundRegistrationPollingReleasesNativeTemporariesWithoutWaitingForUIEvents() {
    struct WeakObject { weak var value: NSObject? }
    var transient: [WeakObject] = []
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let model = AppModel(storeURL: dir.appendingPathComponent("profiles.json"), autoStart: false,
        helperRegistrationStatus: {
            let object = NSObject(); transient.append(.init(value: object))
            _ = Unmanaged.passRetained(object).autorelease()
            return .enabled
        })
    transient.removeAll()
    for _ in 0..<200 { model.refreshHelperSetup() }
    #expect(transient.count == 200 && transient.allSatisfy { $0.value == nil })
    model.stop()
}

@MainActor @Test func backgroundWindowTeardownDoesNotLeaveNativeTemporariesUntilAnotherUIEvent() {
    final class Reference { weak var value: NSObject? }
    final class Content: NSViewController, ReleasableHostingContent {
        let reference: Reference
        init(_ reference: Reference) { self.reference = reference; super.init(nibName: nil, bundle: nil); view = NSView() }
        @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
        func discardContent() {
            let object = NSObject(); reference.value = object
            _ = Unmanaged.passRetained(object).autorelease()
        }
    }
    let reference = Reference()
    let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled, .closable], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    let lifecycle = WindowContentLifecycle(window: window) { Content(reference) }
    lifecycle.prepare(); window.close()
    #expect(reference.value == nil && window.contentViewController == nil)
}

@Test func backgroundWorkloadsDistinguishSteadyTargetsFromContinuousSmallChanges() {
    #expect((0..<60).allSatisfy { BackgroundControlDiagnostics.percent(changing: false, tick: $0) == 3 })
    #expect((0..<6).map { BackgroundControlDiagnostics.percent(changing: true, tick: $0) } == [3,4,3,4,3,4])
}

@MainActor private final class RampClient: PrivilegedFanClient {
    var polls: [Double] = []
    var menuReading: () -> String? = { nil }
    var observedReadings: Set<String> = []
    var commands: [(poll: Int, percent: Double)] = []
    private var previous: HardwareSnapshot?
    private var requesting = false
    func status() async throws -> HelperStatus {
        #expect(!requesting)
        requesting = true
        defer { requesting = false }
        polls.append(ProcessInfo.processInfo.systemUptime)
        if let reading = menuReading() { observedReadings.insert(reading) }
        try await Task.sleep(for: .milliseconds(120))
        let now = ProcessInfo.processInfo.systemUptime
        // Return one cached snapshot during admission, as the idle helper can.
        if polls.count != 4 {
            previous = HardwareSnapshot(at: now, sensors: SensorRole.allCases.map {
                SensorReading($0, $0 == .cpuAverage ? Double(50 + polls.count) : 85, at: now, sequence: UInt64(polls.count))
            }, fans: [Fan(id: 0, min: 1000, max: 6000, actual: 1000,
                target: commands.last.map { 1000 + 50 * $0.percent }, mode: commands.isEmpty ? .automatic : .manual)])
        }
        return HelperStatus(automaticVerified: commands.isEmpty, manualQualified: true, snapshot: previous)
    }
    func restoreAutomatic() async throws {}
    func apply(_ targets: [FanTarget], generation: UInt64) async throws {
        Issue.record("Expected the required-sensor path")
    }
    func apply(_ targets: [FanTarget], generation: UInt64, required: Set<SensorRole>) async throws {
        #expect(!requesting && required == SensorRole.safety)
        let target = try #require(targets.first)
        commands.append((polls.count, (target.rpm - 1000) / 50))
    }
}

@MainActor @Test func backgroundProfileSwitchAndRampBoundStepsDespiteStatusLatency() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let client = RampClient()
    let caps = HardwareCapabilities(model: "Test", stage: .qualifiedControl, sensors: SensorRole.safety.map {
        SensorEvidence(role: $0, keys: ["TEST"], state: .verified, source: "Injected", limitation: "")
    }, topology: .verified, automaticRestoration: .verified, manualTransaction: .verified)
    let model = AppModel(storeURL: dir.appendingPathComponent("profiles.json"), autoStart: false,
        client: client, capabilities: caps, helperAvailable: { true })
    model.automation.preferences.menuSensors = ["role:cpuAverage"]
    client.menuReading = { [weak model] in model?.sensorMenu.displayed["role:cpuAverage"] }
    var profile = Profile(name: "Test", curves: [], floor: 60, fanResponse: 0.25)
    model.profiles.append(profile)
    model.automation.preferences.defaultProfileID = profile.id
    model.start()
    defer { model.stop() }
    let deadline = ContinuousClock.now.advanced(by: .seconds(14))
    while client.commands.count < 4 && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(50))
    }
    try #require(client.commands.count >= 4)
    let commands = client.commands
    // One System poll, then five distinct observations and one duplicate.
    #expect(commands[0].poll == 7)
    #expect(client.polls[6] - client.polls[0] < 4.5)
    for (earlier, later) in zip(client.polls, client.polls.dropFirst()) {
        #expect(later - earlier >= 0.45)
    }
    let rise = commands[3].percent - commands[0].percent
    // At 25%, three half-second steps should cover six percentage points.
    #expect(rise >= 5.5 && rise < 7.3)
    #expect(model.machine.state == .customActive)
    // Additional polls should not double display-only sensor work.
    #expect((3...6).contains(client.observedReadings.count))

    // Pin the target below the current output. Once settled the loop should slow down.
    profile.floor = 5
    model.update(profile)
    while client.commands.count < 6 && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(50))
    }
    try #require(client.commands.count >= 6)
    #expect(client.commands.suffix(2).allSatisfy { abs($0.percent - 5) < 0.001 })
    let steady = client.polls.suffix(2)
    #expect(steady.last! - steady.first! >= 1)
}
