import AppKit
import Testing
import FandyCore
@testable import FandyApp

@MainActor @Test func nativeProfileDragsUseStableIDsForEveryRow() throws {
    _ = NSApplication.shared
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let model = AppModel(storeURL: dir.appendingPathComponent("profiles.json"), autoStart: false, simulation: true)
    let table = NSTableView()
    let sidebar = ProfileSidebar.Coordinator(model: model)
    sidebar.table = table
    sidebar.update()
    let source: any NSTableViewDataSource = sidebar
    for (row, profile) in model.profiles.enumerated() {
        let item = try #require(source.tableView?(table, pasteboardWriterForRow: row) as? NSPasteboardItem)
        #expect(item.string(forType: .init("is.dsr.fandy.profile-id")) == profile.id)
        #expect(item.string(forType: .string) == nil)
    }
    #expect(source.tableView?(table, pasteboardWriterForRow: -1) == nil)
}

@MainActor @Test func hideBuiltInsPreservesIdentityAutomationOrderAndControl() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("profiles.json")
    let model = AppModel(storeURL: url, autoStart: false, simulation: true)
    model.create(); await model.waitForCollection()
    let custom = model.editorSelection
    model.select("gaming")
    for _ in 0..<6 { await model.tick() }
    let generation = model.machine.generation
    model.automation.periods = [.init(profileID: "gaming", weekday: 2, startMinute: 90, endMinute: 150)]
    model.editorSelection = "gaming"
    model.resetEditorHistory()
    model.editorHistory.groupsByEvent = false
    model.editorHistory.beginUndoGrouping()
    model.setBuiltInHidden("gaming", hidden: true)
    model.editorHistory.endUndoGrouping()
    #expect(!model.visibleProfiles.contains { $0.id == "gaming" } && model.editorSelection != "gaming")
    #expect(model.machine.selected.id == "gaming" && model.machine.generation == generation)
    model.editorHistory.undo()
    #expect(model.visibleProfiles == model.profiles && model.editorSelection == "gaming")
    model.editorHistory.redo()
    #expect(model.hiddenProfiles.map(\.id) == ["gaming"])
    model.editorHistory.groupsByEvent = true
    model.setBuiltInHidden(custom, hidden: true)
    #expect(model.visibleProfiles.contains { $0.id == custom })
    let menu = NSMenu()
    StatusMenu(model: model, install: false).rebuild(menu)
    #expect(!menu.items.contains { $0.title == "Gaming" })
    #expect(!model.moveProfile("gaming", toGap: 0))
    #expect(model.moveProfile(custom, toGap: 2))
    await model.waitForCollection()
    let restored = AppModel(storeURL: url, autoStart: false, simulation: true)
    #expect(restored.hiddenProfiles.map(\.id) == ["gaming"])
    #expect(restored.automation.periods == model.automation.periods)
    restored.setBuiltInHidden("gaming", hidden: false)
    #expect(restored.visibleProfiles[4].id == "gaming")
    #expect(restored.visibleProfiles[2].id == custom)
    #expect(restored.profiles.count == 7)
}

@MainActor @Test func allBuiltinsCanBeHiddenAndRestored() {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let model = AppModel(storeURL: dir.appendingPathComponent("profiles.json"), autoStart: false, simulation: true)
    let originals = model.profiles
    for profile in originals { model.setBuiltInHidden(profile.id, hidden: true) }
    #expect(model.visibleProfiles.isEmpty && model.edited == nil)
    #expect(model.machine.selected.id == "system")
    #expect(model.hiddenProfiles == originals)
    model.setBuiltInHidden("system-plus", hidden: false)
    #expect(model.edited?.id == "system-plus")
    #expect(model.profiles == originals)
}
