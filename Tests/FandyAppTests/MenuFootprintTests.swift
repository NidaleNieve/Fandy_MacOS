import AppKit
import Testing
import FandyCore
@testable import FandyApp

@MainActor @Test func menuWithEditedProfileFitsInTwoHundredTenPoints() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let model = AppModel(storeURL: dir.appendingPathComponent("profiles.json"), autoStart: false, simulation: true)
    var edited = BuiltInProfiles.coolChassis
    edited.fanResponse = 0.25
    model.update(edited)
    model.select("cool-chassis")
    for _ in 0..<7 { await model.tick() }
    let menu = NSMenu(), presenter = StatusMenu(model: model, install: false)
    presenter.rebuild(menu)
    #expect(menu.size.width <= 210)
    #expect(menu.items.contains { $0.title == "Cool Chassis" && $0.view == nil })
    let snapshot = try #require(model.snapshot)
    #expect(DesktopPublisher.sample(snapshot, profile: edited, now: snapshot.sampledAt).profile == "Cool Chassis")
    model.stop()
}
