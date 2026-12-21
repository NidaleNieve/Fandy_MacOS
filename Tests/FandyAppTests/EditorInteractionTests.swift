import AppKit
import SwiftUI
import Testing
@testable import FandyApp
import FandyCore

@MainActor private func elements(_ node: Any, depth: Int = 0) -> [any NSAccessibilityProtocol] {
    guard depth < 24, let item = node as? any NSAccessibilityProtocol else { return [] }
    let children = item.accessibilityChildren() ?? []
    let nested: [Any] = children.isEmpty ? (node as? NSView)?.subviews ?? [] : children
    return [item] + nested.flatMap { elements($0, depth: depth + 1) }
}

@MainActor @Test func editorKeepsScheduleActionsTogether() async throws {
    _ = NSApplication.shared
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let model = AppModel(storeURL: directory.appendingPathComponent("profiles.json"), autoStart: false, simulation: true)
    model.editorSelection = "system-plus"
    await model.tick()
    let window = ProfilesWindow.make(content: ProfileEditor(model: model).background(Color(nsColor: .windowBackgroundColor)))
    defer { window.close() }
    let view = try #require(window.contentView)
    func inspect(_ phase: String) async throws -> [any NSAccessibilityProtocol] {
        view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        view.layoutSubtreeIfNeeded()
        let items = elements(view)
        if let folder = ProcessInfo.processInfo.environment["FANDY_EDITOR_CAPTURE"] {
            let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: rep)
            let base = URL(fileURLWithPath: folder).appendingPathComponent(phase)
            try rep.representation(using: .png, properties: [:])?.write(to: base.appendingPathExtension("png"))
        }
        return items
    }
    let curves = try await inspect("curves")
    #expect(curves.filter { $0.accessibilityRole() == .radioButton }.compactMap { $0.accessibilityLabel() } == ["Fan Curves", "Schedule", "When Activated"])
    model.editorPresentation.tab = .schedule
    _ = try await inspect("schedule")
    model.automation.periods = [
        .init(profileID: "system-plus", weekday: 1, startMinute: 510, endMinute: 990),
        .init(profileID: "system-plus", weekday: 4, startMinute: 1260, endMinute: 60)
    ]
    model.editorPresentation.tab = .schedule
    _ = try await inspect("week")
}

@Test func selectingFractionalCurvePointDoesNotRoundIt() {
    let profile = FanCurve(.chip, [(40, 0), (51.25, 12.5), (80, 100)])
    var draft = CurveDraft(profile)
    draft.select(profile.points[1].id)
    _ = draft.move(temperature: 51.25, percent: 12.5, in: draft.range)
    #expect(draft.curve == profile)
}

@MainActor @Test func individualFanResponseResetRestoresFactoryValueAndCanBeUndone() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let model = AppModel(storeURL: directory.appendingPathComponent("profiles.json"), autoStart: false, simulation: true)
    model.editorHistory.groupsByEvent = false
    for profile in BuiltInProfiles.all where profile.kind == .custom {
        model.editorSelection = profile.id
        var edited = profile
        edited.floor = 13
        edited.fanResponse = 0.75
        model.editorHistory.beginUndoGrouping(); model.update(edited); model.editorHistory.endUndoGrouping()
        model.editorHistory.beginUndoGrouping(); model.resetFanResponse(); model.editorHistory.endUndoGrouping()
        var expected = edited; expected.fanResponse = profile.fanResponse
        #expect(model.edited == expected)
        model.editorHistory.undo()
        #expect(model.edited == edited)
    }
}

@Test func draggingHasADeadZoneAndPreservesTheGrabOffset() throws {
    let curve = FanCurve(.chip, [(40, 0), (51.25, 12.5), (80, 100)])
    var draft = CurveDraft(curve)
    let origin = curve.points[1]
    draft.select(origin.id)
    let plot = CGSize(width: 650, height: 100)
    for size in [CGSize.zero, CGSize(width: 1, height: 1)] {
        #expect(draft.drag(from: origin, translation: size, plot: plot, in: 30...95) == nil)
        #expect(draft.curve == curve)
    }
    _ = draft.drag(from: origin, translation: .init(width: 0, height: -5), plot: plot, in: 30...95)
    #expect(draft.selectedPoint?.temperature == 51.25)
    #expect(draft.selectedPoint?.percent == 18)
    _ = draft.drag(from: origin, translation: .init(width: 10, height: 0), plot: plot, in: 30...95)
    #expect(draft.selectedPoint?.percent == 12.5)
    #expect(draft.selectedPoint?.temperature == 52.3)
}

@MainActor @Test func scheduleLabelsRespectClockPreferenceAndEndOfDay() {
    #expect(ScheduleEditor.displayTime(0, use24HourTime: false) == "12:00 AM")
    #expect(ScheduleEditor.displayTime(720, use24HourTime: false) == "12:00 PM")
    #expect(ScheduleEditor.displayTime(990, use24HourTime: false) == "4:30 PM")
    #expect(ScheduleEditor.displayTime(1440, use24HourTime: false) == "12:00 AM")
    #expect(ScheduleEditor.displayTime(1440, use24HourTime: true) == "24:00")
}

@Test func sensorSectionsKeepPinnedRawReadingsVisibleAndSearchAllChoices() {
    let cpu = MenuSensor(id: "role:cpuPeak", name: "CPU peak", keys: [], role: .cpuPeak, estimate: true)
    let raw = MenuSensor(id: "key:Te05", name: "Te05", keys: ["Te05"], role: nil, estimate: false)
    let hid = MenuSensor(id: "hid:Case", name: "Case", keys: ["HID:Case"], role: nil, estimate: false)
    let choices = [raw, cpu, hid]
    let initial = MenuSensor.sections(choices, selected: [hid.id], search: "")
    #expect(initial.visible.map(\.id) == [cpu.id, hid.id])
    #expect(initial.collapsed.map(\.id) == [raw.id])
    let search = MenuSensor.sections(choices, selected: [hid.id], search: "te05")
    #expect(search.visible.map(\.id) == [raw.id])
    #expect(search.collapsed.isEmpty)
}

@MainActor @Test func temperatureChoicesFitSettingsAndKeepExistingSelection() async throws {
    _ = NSApplication.shared
    let choices = [
        MenuSensor(id: "role:cpuPeak", name: "CPU peak", keys: [], role: .cpuPeak, estimate: true),
        MenuSensor(id: "role:gpuPeak", name: "GPU peak", keys: [], role: .gpuPeak, estimate: true),
        MenuSensor(id: "role:trackpad", name: "Trackpad", keys: [], role: .trackpad, estimate: false)
    ] + ["Te05", "Te0H", "Te0P", "Te0S", "Tp0b"].map {
        MenuSensor(id: "key:" + $0, name: $0 + " · raw temperature", keys: [$0], role: nil, estimate: false)
    }
    var selected = ["role:cpuPeak", "key:Te0H"]
    let content = TemperatureChoices(choices: choices, selected: .init(get: { selected }, set: { selected = $0 }))
        .padding(16).frame(width: 480).background(Color(nsColor: .windowBackgroundColor))
    let view = NSHostingView(rootView: content)
    let window = NSWindow(contentRect: CGRect(origin: .zero, size: view.fittingSize), styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false; window.contentView = view
    defer { window.close() }
    view.layoutSubtreeIfNeeded()
    try await Task.sleep(for: .milliseconds(80))
    #expect(view.fittingSize.width == 480 && view.fittingSize.height < 320)
    #expect(selected == ["role:cpuPeak", "key:Te0H"])
    if let folder = ProcessInfo.processInfo.environment["FANDY_EDITOR_CAPTURE"] {
        let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: folder).appendingPathComponent("sensors.png"))
    }
}

@Test func draggingBackToOriginRestoresTheExactOriginalNode() {
    let curve = FanCurve(.chip, [(40, 0), (51.25, 12.5), (80, 100)])
    var draft = CurveDraft(curve)
    let origin = curve.points[1]
    draft.select(origin.id)
    let plot = CGSize(width: 650, height: 100)
    _ = draft.drag(from: origin, translation: .init(width: 30, height: -15), plot: plot, in: 30...95)
    #expect(draft.curve != curve)
    #expect(draft.drag(from: origin, translation: .zero, plot: plot, in: 30...95) == curve)
    #expect(draft.curve == curve)
}

@Test func ambiguousTemperatureServicesAreNotSelectable() {
    let choices = MenuSensor.hidChoices(["case", "top", "case"])
    let top = MenuSensor(id: "hid:top", name: "Top", keys: ["HID:top"], role: nil, estimate: false)
    for query in ["", "case"] {
        let groups = MenuSensor.sections(choices, selected: [], search: query)
        #expect((groups.visible + groups.collapsed).map(\.id) == (query.isEmpty ? [top.id] : []))
    }
}

@Test func settingsListsOnlyReportedRolesAfterDiscoveryWithoutForgettingUnavailableSelections() {
    let cpu = MenuSensor(id: "role:cpuPeak", name: "CPU peak", keys: [], role: .cpuPeak, estimate: true)
    let region = MenuSensor(id: "role:cpuRegion", name: "CPU region", keys: [], role: .cpuRegion, estimate: true)
    let choices = [cpu, region]
    let initial = MenuSensor.reported(choices, roles: [])
    #expect(initial.map(\.id) == [cpu.id, region.id])
    let available = MenuSensor.reported(choices, roles: [.cpuPeak])
    #expect(available.map(\.id) == [cpu.id])
    #expect(MenuSensor.unavailable([region.id, cpu.id], choices: available) == [region.id])
}

@Test func profileBlockersAppearOnceWithoutHidingDistinctErrors() {
    let blocked = "Manual control observed"
    #expect(ProfileEditorPresentation.additionalReason(blocked, status: blocked) == nil)
    #expect(ProfileEditorPresentation.additionalReason(blocked, status: "System") == blocked)
    #expect(ProfileEditorPresentation.additionalReason(nil, status: blocked) == nil)
}

@MainActor @Test func scheduleEditsRoundTripBothClocksIncludingNoonAndMidnight() throws {
    for use24 in [true, false] {
        for minute in [0, 1, 510, 720, 725, 990, 1439] {
            let text = ScheduleEditor.displayTime(minute, use24HourTime: use24)
            #expect(try ScheduleEditor.parseEntry(text, use24HourTime: use24) == minute)
        }
        let end = ScheduleEditor.displayTime(1440, use24HourTime: use24)
        #expect(try ScheduleEditor.parseEntry(end, use24HourTime: use24, endOfDay: true) == 1440)
    }
    #expect(try ScheduleEditor.parseEntry("4:30 pm", use24HourTime: false) == 990)
    #expect(try ScheduleEditor.parseEntry("16:30", use24HourTime: false) == 990)
    for invalid in ["13:00 pm", "00:30 AM", "8:90 AM", "24:00", "3:4 PM"] {
        #expect(throws: ScheduleError.self) { try ScheduleEditor.parseEntry(invalid, use24HourTime: false) }
    }
}

@MainActor @Test func simulatedFanReadoutUsesTheSimulationClock() async {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let model = AppModel(storeURL: dir.appendingPathComponent("profiles.json"), autoStart: false,
                         simulation: true, clock: { 123456 })
    await model.tick()
    #expect(model.ownership == .appleObserved)
    model.select("gaming")
    for _ in 0..<8 { await model.tick() }
    #expect(model.ownership == .manualObserved)
}

@MainActor @Test func overnightEditorExposesOneCompleteEditableRangeEvenAcrossSunday() {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let model = AppModel(storeURL: dir.appendingPathComponent("profiles.json"), autoStart: false, simulation: true)
    let overnight = WeeklyPeriod(profileID: "system-plus", weekday: 7, startMinute: 1260, endMinute: 60)
    var disabled = overnight
    disabled.id = UUID(); disabled.enabled = false; disabled.weekday = 4
    model.automation.periods = [overnight, disabled,
        .init(profileID: "gaming", weekday: 7, startMinute: 60, endMinute: 90)]
    let editor = ScheduleEditor(model: model, profile: BuiltInProfiles.systemPlus)
    let editable = (1...7).flatMap { editor.dayRows($0) }
    #expect(editable == [disabled, overnight])
    #expect(editable.allSatisfy { $0.startMinute == 1260 && $0.endMinute == 60 })
    #expect(ScheduleOverviewRow.rows(day: 1, periods: model.automation.periods).first?.continued == true)
}

@MainActor @Test func profileButtonTracksAcceptedSelectionsBeforeHardwareConfirmation() async {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let model = AppModel(storeURL: dir.appendingPathComponent("profiles.json"), autoStart: false, simulation: true)
    await model.tick()
    model.editorSelection = "gaming"
    #expect(!model.profileButtonActive("gaming"))
    model.select("gaming")
    #expect(model.profileButtonActive("gaming"))
    #expect(!model.isSelected("gaming") && model.machine.state == .initializingCustom)
    model.select("cool-chassis")
    #expect(!model.profileButtonActive("gaming") && model.profileButtonActive("cool-chassis"))
    for _ in 0..<4 {
        await model.tick()
        #expect(model.profileButtonActive("cool-chassis"))
        #expect(!model.isSelected("cool-chassis"))
    }
    for _ in 0..<3 { await model.tick() }
    #expect(model.isSelected("cool-chassis") && model.profileButtonActive("cool-chassis"))
    model.select("max")
    #expect(model.profileButtonActive("max") && !model.isSelected("max"))
    model.select("system")
    #expect(model.profileButtonActive("system") && !model.isSelected("system"))
    #expect(!model.profileButtonActive("max"))
}

@MainActor @Test func failedStartupClearsImmediateProfileFeedback() async {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let model = AppModel(storeURL: dir.appendingPathComponent("profiles.json"), autoStart: false, simulation: true)
    model.select("gaming")
    #expect(model.profileButtonActive("gaming"))
    model.scenario = .sensorFailure
    await model.tick()
    #expect(!model.profileButtonActive("gaming"))
    #expect(model.machine.fault != nil)
}

@MainActor @Test func switchingProfilesShowsTheEnabledChassisCurveWithoutChangingTuning() async throws {
    _ = NSApplication.shared
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let model = AppModel(storeURL: dir.appendingPathComponent("profiles.json"), autoStart: false, simulation: true)
    var other = BuiltInProfiles.coolChassis
    other.curves = [BuiltInProfiles.airflow]
    model.update(other)
    model.curveInput = .trackpad
    let window = ProfilesWindow.make(content: ProfileEditor(model: model))
    defer { window.close() }
    let view = try #require(window.contentView)
    view.layoutSubtreeIfNeeded()
    try await Task.sleep(for: .milliseconds(100))
    model.editorSelection = other.id
    view.layoutSubtreeIfNeeded()
    try await Task.sleep(for: .milliseconds(120))
    #expect(model.curveInput == .airflow)
    #expect(model.edited == other)
    model.curveInput = .actuator
    view.layoutSubtreeIfNeeded()
    try await Task.sleep(for: .milliseconds(80))
    #expect(model.curveInput == .actuator)
    #expect(model.machine.selected.kind == .system)
}

private struct ExpandedSensorStyle: DisclosureGroupStyle {
    func makeBody(configuration: Configuration) -> some View {
        DisclosureGroup(isExpanded: .constant(true)) {
            configuration.content
        } label: {
            configuration.label
        }.disclosureGroupStyle(.automatic)
    }
}

@MainActor @Test func expandedRawSensorsAlignWithDisclosureLabel() async throws {
    _ = NSApplication.shared
    let choices = ["TA0L", "TB0T", "TB1T", "TCHP", "TCMb"].map {
        MenuSensor(id: "key:" + $0, name: $0 + " · raw temperature", keys: [$0], role: nil, estimate: false)
    }
    let content = TemperatureChoices(choices: choices, selected: .constant([]))
        .disclosureGroupStyle(ExpandedSensorStyle())
        .padding(16).frame(width: 440).background(Color(nsColor: .windowBackgroundColor))
    let view = NSHostingView(rootView: content)
    let window = NSWindow(contentRect: CGRect(origin: .zero, size: view.fittingSize), styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = view

    defer { window.close() }
    view.layoutSubtreeIfNeeded()
    try await Task.sleep(for: .milliseconds(100))

    view.layoutSubtreeIfNeeded()
    let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
    view.cacheDisplay(in: view.bounds, to: rep)
    if let folder = ProcessInfo.processInfo.environment["FANDY_EDITOR_CAPTURE"] {
        try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: folder).appendingPathComponent("raw.png"))
    }
    // Below the disclosure label, the checkbox column should start within one indent.
    let scale = CGFloat(rep.pixelsWide) / view.bounds.width
    let xRange = Int(16 * scale)..<Int(44 * scale)
    let yRange = Int(114 * scale)..<Int(222 * scale)
    let background = try #require(rep.colorAt(x: Int(12 * scale), y: yRange.lowerBound))
    let occupied = yRange.filter { y in xRange.contains { x in rep.colorAt(x: x, y: y) != background } }
    #expect(occupied.count > Int(40 * scale))
    // Keep the space directly below the disclosure arrow clear.
    let arrowX = Int(20 * scale)
    #expect(yRange.allSatisfy { rep.colorAt(x: arrowX, y: $0) == background })
}
