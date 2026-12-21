import Foundation
import Testing
import FandyCore
import FandyHardware
@testable import FandyApp

@MainActor @Test func intelProfileOptInRequiresSuccessfulTrialAndClearsOnSleep() {
    var consent = IntelProfileSession()
    let startup = consent.enable(automatic: true)
    #expect(!startup)
    consent.finishTest(active: false)
    let failed = consent.enable(automatic: true)
    #expect(!failed)
    consent.finishTest(active: true)
    let manual = consent.enable(automatic: false)
    #expect(!manual)
    let allowed = consent.enable(automatic: true)
    #expect(allowed)
    #expect(consent.enabled)
    consent.reset()
    let resumed = consent.enable(automatic: true)
    #expect(!consent.enabled && !resumed)
}

@MainActor @Test func intelProfilesCannotBeEnabledOnLaunchBySavedSettings() {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let model = AppModel(storeURL: dir.appendingPathComponent("fixture.json"), autoStart: false,
        deviceIdentity: DeviceIdentity(model: "MacBookPro16,2", chip: "Intel(R) Core(TM) i7-1068NG7 CPU @ 2.30GHz", appleSilicon: false))
    model.setIntelProfiles(true)
    #expect(!model.intelSession.enabled)
    #expect(!model.canActivate(BuiltInProfiles.coolChassis))
}
