import Foundation
import Testing
import FandyCore
import FandyHardware
@testable import FandyApp

/// Copy an executable under a unique name that the OS will actually run.
/// Recent macOS releases kill relocated Apple platform binaries, so the copy is ad-hoc re-signed.
func runnableCopy(of source: URL = URL(fileURLWithPath: "/bin/sleep"), named name: String, in directory: URL) throws -> URL {
    let destination = directory.appendingPathComponent(name)
    try FileManager.default.copyItem(at: source, to: destination)
    let signing = Process()
    signing.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
    signing.arguments = ["--force", "--sign", "-", destination.path]
    signing.standardOutput = FileHandle.nullDevice; signing.standardError = FileHandle.nullDevice
    try signing.run(); signing.waitUntilExit()
    guard signing.terminationStatus == 0 else { throw CocoaError(.executableNotLoadable) }
    return destination
}

@MainActor @Test func helperProcessCatalogReportsExactExecutableNames() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let name = "fandy catalog é " + UUID().uuidString
    let process = Process()
    process.executableURL = try runnableCopy(named: name, in: directory); process.arguments = ["60"]
    try process.run()
    defer { if process.isRunning { process.terminate() }; process.waitUntilExit() }
    let listed = try #require(ProcessCatalog.list(includeHelpers: true, includeIcons: false).first { $0.pid == process.processIdentifier })
    #expect(listed.name == name && listed.bundleID == nil)
    #expect(ProcessCatalog.isRunning(pid: listed.pid, launched: listed.launched))
}

/// Menu HID readings query only the services the menu displays.
@Test func displaySensorReaderQueriesOnlySelectedHIDServices() async {
    final class Calls: @unchecked Sendable { let lock = NSLock(); var names: [Set<String>?] = [] }
    let calls = Calls()
    let reader = DisplaySensorReader(hid: { names in
        calls.lock.lock(); calls.names.append(names); calls.lock.unlock()
        return [HIDTemperature(name: "PMU tdie1", celsius: 41), HIDTemperature(name: "PMU tdie2", celsius: 52)]
            .filter { names?.contains($0.name) ?? true }
    })
    let values = await reader.values(["HID:PMU tdie1"])
    #expect(values == ["HID:PMU tdie1": 41])
    #expect(calls.names == [["PMU tdie1"]])
    _ = await reader.values(["Tp00"])
    #expect(calls.names.count == 1) // No HID selection, no HID query.
}

/// Availability refreshes skip the locale-aware sort only menus and editors display.
@MainActor @Test func unsortedProcessCatalogListsTheSameLiveProcesses() throws {
    let process = Process(); process.executableURL = URL(fileURLWithPath: "/bin/sleep"); process.arguments = ["60"]
    try process.run()
    defer { if process.isRunning { process.terminate() }; process.waitUntilExit() }
    let sorted = ProcessCatalog.list(includeHelpers: true, includeIcons: false)
    let unsorted = ProcessCatalog.list(includeHelpers: true, includeIcons: false, sorted: false)
    #expect(unsorted.contains { $0.pid == process.processIdentifier && $0.name == "sleep" })
    // Processes may start or exit between the two scans; long-lived ones appear in both.
    let common = Set(sorted.map(\.id)).intersection(unsorted.map(\.id))
    #expect(common.count > sorted.count / 2)
    #expect(sorted.map(\.name) == sorted.map(\.name).sorted { $0.localizedStandardCompare($1) == .orderedAscending })
}
