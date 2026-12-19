import Foundation
import Testing
@testable import FandyCore

@Test func recoveryDamagedEntryDoesNotEraseValidProfilesAndSchedules() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = ProfileStore(url: dir.appendingPathComponent("profiles.json"))
    let custom = BuiltInProfiles.systemPlus.duplicated()
    var config = AutomationConfiguration()
    config.periods = [.init(profileID: custom.id, weekday: 2, startMinute: 40, endMinute: 70)]
    try store.save(BuiltInProfiles.all + [custom], previousSelection: nil, automation: config)
    var archive = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: store.url)) as? [String: Any])
    var entries = try #require(archive["profiles"] as? [Any])
    entries.insert(NSNull(), at: 2)
    archive["profiles"] = entries
    let bytes = try JSONSerialization.data(withJSONObject: archive)
    try bytes.write(to: store.url)
    let loaded = store.load()
    #expect(!loaded.issues.isEmpty)
    #expect(loaded.profiles.contains(custom))
    #expect(loaded.automation == config)
    #expect(try Data(contentsOf: store.url) == bytes)
}

@Test func recoveryPreservesTunedLegacyGamingProfile() throws {
    var original = BuiltInProfiles.gaming
    original.defaultRevision = 1
    original.curves = [FanCurve(.chip, [(55,0),(65,25),(72,45),(77,65),(81,85),(85,100)])]
    let stock = BuiltInProfiles.migrateStoredDefinition(original)
    #expect(stock.defaultRevision == BuiltInProfiles.gaming.defaultRevision)
    var tuned = original
    tuned.targetTemperature = .init(input: .chip, celsius: 71)
    #expect(BuiltInProfiles.migrateStoredDefinition(tuned) == tuned)
    var renamed = original
    renamed.name = "Editing"
    #expect(BuiltInProfiles.migrateStoredDefinition(renamed) == renamed)
}

@Test func recoveryNonDictionaryAutomationPreservesValidProfilesAndDisablesSchedules() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = ProfileStore(url: dir.appendingPathComponent("profiles.json"))
    let custom = BuiltInProfiles.systemPlus.duplicated()
    try store.save(BuiltInProfiles.all + [custom], previousSelection: nil)
    var archive = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: store.url)) as? [String: Any])
    for invalid in [NSNull(), "bad", 42, []] as [Any] {
        archive["automation"] = invalid
        let bytes = try JSONSerialization.data(withJSONObject: archive)
        try bytes.write(to: store.url)
        let result = store.load()
        #expect(!result.issues.isEmpty)
        #expect(result.profiles.contains(custom))
        #expect(result.automation == AutomationConfiguration())
        #expect(try Data(contentsOf: store.url) == bytes)
    }
}
