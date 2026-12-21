import AppKit
import Testing
@testable import FandyApp

@MainActor private final class SidebarDrag: NSObject, NSDraggingInfo {
    var draggingDestinationWindow: NSWindow? { nil }
    let draggingSourceOperationMask = NSDragOperation.move
    var draggingLocation = NSPoint.zero
    let draggedImageLocation = NSPoint.zero
    nonisolated var draggedImage: NSImage? { nil }
    let draggingPasteboard = NSPasteboard.withUniqueName()
    var draggingSource: Any?
    let draggingSequenceNumber = 1
    func slideDraggedImage(to screenPoint: NSPoint) {}
    override nonisolated func namesOfPromisedFilesDropped(atDestination dropDestination: URL) -> [String]? { nil }
    var draggingFormation = NSDraggingFormation.default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any], using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func resetSpringLoading() {}
}

@MainActor @Test func sidebarAcceptsOnlyLocalCurrentDrops() async throws {
    _ = NSApplication.shared
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let model = AppModel(storeURL: dir.appendingPathComponent("profiles.json"), autoStart: false, simulation: true)
    model.create()
    await model.waitForCollection()
    let id = model.editorSelection
    let table = NSTableView()
    let sidebar = ProfileSidebar.Coordinator(model: model)
    sidebar.table = table
    table.dataSource = sidebar
    sidebar.update()
    let drag = SidebarDrag()
    defer { drag.draggingPasteboard.releaseGlobally() }
    let writer = try #require(sidebar.tableView(table, pasteboardWriterForRow: model.profiles.count - 1))
    #expect(drag.draggingPasteboard.writeObjects([writer]))
    drag.draggingSource = NSTableView()
    #expect(!sidebar.tableView(table, acceptDrop: drag, row: 1, dropOperation: .above))
    drag.draggingSource = table
    #expect(sidebar.tableView(table, validateDrop: drag, proposedRow: 1, proposedDropOperation: .above) == .move)
    #expect(sidebar.tableView(table, acceptDrop: drag, row: 1, dropOperation: .above))
    await model.waitForCollection()
    #expect(model.profiles[1].id == id)
    #expect(!sidebar.tableView(table, acceptDrop: drag, row: 0, dropOperation: .above))
}
