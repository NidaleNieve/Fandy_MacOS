import Foundation
import Testing
import FandyCore
import Sparkle
@testable import FandyApp

private actor UpdateClient: PrivilegedFanClient {
    var releaseFails = false
    var readbackFails = false
    var calls: [String] = []
    var duringReadback: (@MainActor @Sendable () -> Void)?
    func onReadback(_ action: @escaping @MainActor @Sendable () -> Void) { duringReadback = action }
    var readbackTimesOut = false
    func timeOutReadback() { readbackTimesOut = true }
    var currentOwnership = true
    func invalidateOwnership() { currentOwnership = false }
    func configure(release: Bool, readback: Bool) { releaseFails = release; readbackFails = readback }
    func events() -> [String] { calls }
    func status() async throws -> HelperStatus {
        await duringReadback?()
        calls.append("readback")
        if readbackTimesOut { throw HelperFailure.timeout(operation: "status") }
        let data = Data("{\"fans\":[{\"fanID\":0,\"initialMode\":1,\"commandSucceeded\":true,\"immediateMode\":0,\"observedMode\":0}]}".utf8)
        return HelperStatus(automaticVerified: currentOwnership && !readbackFails, restoration: readbackFails ? nil : try Wire.decode(RestorationReport.self, from: data))
    }
    func restoreAutomatic() throws {
        calls.append("release")
        if releaseFails { throw ControlError.restorationUnverified }
    }
    func apply(_ targets: [FanTarget], generation: UInt64) { calls.append("apply") }
    func apply(_ targets: [FanTarget], generation: UInt64, required: Set<SensorRole>) { calls.append("apply") }
}
@MainActor @Test func updateRequiresActualReleaseAndVerifiedReadback() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let client = UpdateClient()
    let model = AppModel(storeURL: directory.appendingPathComponent("profiles.json"), autoStart: false,
        client: client, helperAvailable: { true }, clock: { 10 })
    try await model.prepareForUpdate()
    #expect(await client.events() == ["release", "readback"])
    #expect(model.preparingUpdate && model.machine.selected.id == "system")
    #expect(!model.canActivate(BuiltInProfiles.maximum))
    model.select("max"); await model.tick()
    #expect(await client.events() == ["release", "readback"])
    try await model.prepareForUpdate()
    #expect(await client.events() == ["release", "readback"])
    await model.prepareForTermination()
    #expect(model.canTerminate)
    #expect(await client.events() == ["release", "readback"])
}
@MainActor @Test func releaseFailureAndMissingAcknowledgementBlockReplacement() async throws {
    for (release, readback) in [(true, false), (false, true)] {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let client = UpdateClient(); await client.configure(release: release, readback: readback)
        let model = AppModel(storeURL: directory.appendingPathComponent("profiles.json"), autoStart: false,
            client: client, helperAvailable: { true }, clock: { 10 })
        do { try await model.prepareForUpdate(); Issue.record("Unsafe update allowed") } catch {}
        model.stop()
        #expect(!model.preparingUpdate && !model.canTerminate)
        await client.configure(release: false, readback: false)
        try await model.prepareForUpdate()
        #expect(model.preparingUpdate)
        model.stop()
    }
}
@MainActor @Test func disconnectedCustomControlCannotAuthorizeUpdate() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let model = AppModel(storeURL: directory.appendingPathComponent("profiles.json"), autoStart: false,
        client: UpdateClient(), helperAvailable: { false })
    _ = try model.machine.select(BuiltInProfiles.maximum)
    do { try await model.prepareForUpdate(); Issue.record("Lost helper authorized replacement") } catch {}
    model.stop()
    #expect(!model.preparingUpdate && !model.canTerminate)
}

@MainActor @Test func acceptedDownloadNeedsNoSecondInstallConfirmation() {
    let driver = AcceptedUpdateDriver(hostBundle: .main, delegate: nil)
    driver.acceptedInstallation = true
    var installed = false
    driver.showReady(toInstallAndRelaunch: { installed = $0 == .install })
    #expect(installed)
    driver.dismissUpdateInstallation()
    #expect(!driver.acceptedInstallation)
}

@MainActor @Test func repeatedDisconnectedUpdateAttemptsRequireVerifiedHandback() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let model = AppModel(storeURL: directory.appendingPathComponent("profiles.json"), autoStart: false,
        client: UpdateClient(), helperAvailable: { false })
    _ = try model.machine.select(BuiltInProfiles.maximum)
    for _ in 0..<2 {
        await #expect(throws: ControlError.restorationUnverified) { try await model.prepareForUpdate() }
        model.stop()
        #expect(!model.preparingUpdate && model.machine.state != .system)
    }
}

@MainActor @Test func updateRejectsAnOldReportWithoutCurrentAutomaticOwnership() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let client = UpdateClient()
    await client.invalidateOwnership()
    let model = AppModel(storeURL: directory.appendingPathComponent("profiles.json"), autoStart: false,
        client: client, helperAvailable: { true })
    await #expect(throws: ControlError.restorationUnverified) { try await model.prepareForUpdate() }
    model.stop()
    #expect(!model.preparingUpdate)
}

@MainActor @Test func updateTimeoutCannotBeClearedByDisconnectingTheHelper() async throws {
    @MainActor final class Availability { var enabled = true }
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let client = UpdateClient(), availability = Availability()
    await client.timeOutReadback()
    let model = AppModel(storeURL: directory.appendingPathComponent("profiles.json"), autoStart: false,
        client: client, helperAvailable: { availability.enabled })
    await #expect(throws: HelperFailure.timeout(operation: "status")) { try await model.prepareForUpdate() }
    model.stop()
    availability.enabled = false
    await #expect(throws: ControlError.restorationUnverified) { try await model.prepareForUpdate() }
    model.stop()
    #expect(!model.preparingUpdate && model.machine.state != .system)
}

@MainActor @Test func staleUpdateReplyCannotAcknowledgeANewerRelease() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let client = UpdateClient()
    let model = AppModel(storeURL: directory.appendingPathComponent("profiles.json"), autoStart: false,
        client: client, helperAvailable: { true })
    await client.onReadback { [weak model] in _ = model?.machine.fail(ControlError.invalidFan) }
    await #expect(throws: ControlError.staleSession) { try await model.prepareForUpdate() }
    model.stop()
    #expect(!model.preparingUpdate && model.machine.state != .system)
}

@MainActor @Test func postponedRelaunchRetriesPreparationAndResumesOnce() async throws {
    var attempts = 0, resumed = 0
    let controller = UpdateController(preparation: UpdatePreparation {
        attempts += 1
        if attempts == 1 { throw ControlError.restorationUnverified }
    })
    controller.postponeRelaunch { resumed += 1 }
    for _ in 0..<200 where controller.installingNow { try await Task.sleep(for: .milliseconds(5)) }
    #expect(controller.installationPending && !controller.installingNow)
    #expect(attempts == 1 && resumed == 0)
    controller.installNow()
    controller.installNow()
    for _ in 0..<200 where controller.installingNow { try await Task.sleep(for: .milliseconds(5)) }
    #expect(attempts == 2 && resumed == 1)
    controller.installNow()
    #expect(!controller.installingNow)
}

@MainActor @Test func cancellingPendingRelaunchDuringPreparationPreventsCallback() async throws {
    var resumed = false
    let controller = UpdateController(preparation: UpdatePreparation { await Task.yield() })
    controller.postponeRelaunch { resumed = true }
    #expect(controller.installingNow)
    controller.clearPending()
    for _ in 0..<200 where controller.installingNow { try await Task.sleep(for: .milliseconds(5)) }
    #expect(!resumed && !controller.installationPending && !controller.installingNow)
    controller.installNow()
    #expect(!controller.installingNow)
}

@MainActor @Test func cancellationDuringVerifiedReleaseRestartsMonitoringAndInvalidatesReadiness() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let client = UpdateClient()
    let model = AppModel(storeURL: dir.appendingPathComponent("profiles.json"), autoStart: false,
                         client: client, helperAvailable: { true })
    defer { model.stop() }
    var resumed = false
    let preparation = UpdatePreparation { try await model.prepareForUpdate() }
    let controller = UpdateController(preparation: preparation, model: model)
    await client.onReadback { [weak controller] in controller?.clearPending() }
    controller.postponeRelaunch { resumed = true }
    for _ in 0..<200 where controller.installingNow { try await Task.sleep(for: .milliseconds(5)) }
    #expect(!resumed && !controller.installationPending)
    #expect(!model.preparingUpdate && !preparation.ready)
    #expect(model.canActivate(BuiltInProfiles.system))
    #expect(model.machine.selected.kind == .system)
    #expect(!controller.status.contains("Ready"))
    #expect(!(await client.events()).contains("apply"))
}

@MainActor @Test func abortAfterPreparationResumesPollingAndForcesFreshPreparation() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let model = AppModel(storeURL: dir.appendingPathComponent("profiles.json"), autoStart: false, simulation: true)
    defer { model.stop() }
    var attempts = 0
    let preparation = UpdatePreparation { attempts += 1; try await model.prepareForUpdate() }
    let controller = UpdateController(preparation: preparation, model: model)
    for attempt in 1...2 {
        var resumed = false
        controller.postponeRelaunch { resumed = true }
        for _ in 0..<200 where controller.installingNow { try await Task.sleep(for: .milliseconds(5)) }
        #expect(resumed && model.preparingUpdate && preparation.ready)
        controller.clearPending()
        #expect(!model.preparingUpdate && !preparation.ready)
        #expect(attempts == attempt)
        let previous = model.tickCount
        for _ in 0..<50 where model.tickCount == previous { try await Task.sleep(for: .milliseconds(5)) }
        #expect(model.tickCount > previous)
        #expect(model.machine.selected.kind == .system)
    }
}

@MainActor @Test func immediateCancellationLeavesMonitoringAlone() async throws {
    var attempts = 0
    let controller = UpdateController(preparation: UpdatePreparation { attempts += 1 })
    controller.postponeRelaunch { Issue.record("Cancelled relaunch resumed") }
    controller.clearPending()
    for _ in 0..<200 where controller.installingNow { try await Task.sleep(for: .milliseconds(5)) }
    #expect(attempts == 0)
    #expect(controller.status.isEmpty)
}
