import SwiftUI
import AppKit
import UniformTypeIdentifiers
import ServiceManagement
import FandyCore
import FandyHardware

enum ProfileEditorPresentation {
    static func additionalReason(_ reason: String?, status: String) -> String? {
        reason == status ? nil : reason
    }
    static let idleHelp = "Returns fan control to macOS when this profile requests no cooling; resumes when demand returns."
    static let idleTimingHelp = "Releases after 15 seconds of zero demand; resumes after at least 5% demand persists for three seconds. A positive minimum airflow prevents release. macOS may run or stop the fans independently."
    static func responseValue(_ profile: Profile) -> String { "\(Int((profile.fanResponse * 100).rounded()))%" }
    static func responseSummary(_ profile: Profile) -> String {
        String(format: "%.1f s smoothing · up to %.0f percentage points/s", profile.responseWindow, profile.upwardRate)
    }
    static func showsAirflowNote(input: CurveInput, simulation: Bool, topName: String) -> Bool {
        input == .airflow && !simulation && topName == "Top proximity"
    }
}

extension AppModel {
    /// Acknowledge an accepted selection immediately. Control and diagnostics
    /// still require the independent confirmation in isSelected.
    func profileButtonActive(_ id: String) -> Bool {
        guard machine.selected.id == id else { return false }
        switch machine.state {
        case .initializingCustom: return true
        case .restoringSystem: return machine.fault == nil && (simulation || helperHealth == .controlReady)
        case .system, .customActive, .fault: return isSelected(id)
        }
    }

    func resetFanResponse() {
        guard var profile = edited, !profile.protected else { return }
        profile.fanResponse = BuiltInProfiles.all.first { $0.id == profile.id }?.fanResponse ?? 1
        update(profile)
    }
}

struct ProfileEditor: View {
    @Bindable var model: AppModel
    var body: some View {
        VStack(spacing: 0) {
        ProfileSplitView {
            ProfileSidebarPanel(model: model, importFile: importFile, exportFile: { exportFile() }, exportProfile: exportFile)
        } detail: {
            ProfileWorkspace(model: model)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
        if model.needsHelperAttention { Divider(); HelperApprovalNotice(model: model).padding(10).frame(maxWidth: .infinity, alignment: .leading) }
        }
        .sheet(item: $model.scheduleReview) { _ in ScheduleConflictSheet(model: model) }
        .sheet(item: $model.renameRequest) { request in ProfileRenameSheet(model: model, request: request) }
        .disabled(model.savingCollection)
        .toolbar {
            ToolbarItem {
                Button { model.editorHistory.undo() } label: { Label("Undo", systemImage: "arrow.uturn.backward") }
                    .disabled(!model.canUndo || model.savingCollection).help("Undo profile changes").keyboardShortcut("z")
                    .contextMenu { Button("Redo") { model.editorHistory.redo() }.disabled(!model.canRedo || model.savingCollection).keyboardShortcut("z", modifiers: [.command, .shift]) }
            }
        }
    }
    private func importFile() {
        let panel = NSOpenPanel(); panel.allowedContentTypes = [.json]; panel.allowsMultipleSelection = false
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task {
                do { let data = try await Task.detached { try ProfileStore.readBounded(url) }.value; model.importProfiles(data) }
                catch { model.draftError = "Profile file could not be read." }
            }
        }
    }
    private func exportFile(_ id: String? = nil) {
        guard let profile = model.profiles.first(where: { $0.id == (id ?? model.editorSelection) }) else { return }
        let panel = ExportSavePanel.make(filename: profile.exportFilename)
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            let config = model.automation
            Task {
                do { try await Task.detached { try ScheduledProfileInterchange.encode(profile, automation: config).write(to: url, options: .atomic) }.value }
                catch { model.draftError = "Profile file could not be exported." }
            }
        }
    }
}

private struct ProfileSidebarPanel: View {
    @Bindable var model: AppModel
    let importFile: () -> Void
    let exportFile: () -> Void
    let exportProfile: (String) -> Void
    var body: some View {
        VStack(spacing: 0) {
            Text("Profiles").font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16).padding(.vertical, 10)
            Divider()
            ProfileSidebar(model: model, profiles: model.visibleProfiles, selection: model.editorSelection, activeID: model.menuSelectionID, exportProfile: exportProfile)
            Divider()
            HStack(spacing: 6) {
                Button { model.create() } label: { Image(systemName: "plus").frame(width: 16, height: 16) }.help("Create profile").accessibilityLabel("Create profile")
                Spacer(minLength: 0)
                Menu {
                    if let profile = model.edited {
                        Button("Rename…", systemImage: "pencil") { model.requestRename(profile.id) }
                            .disabled(profile.protected).accessibilityIdentifier("profile.rename")
                        Button("Duplicate", systemImage: "square.on.square") { model.duplicate(profile.id) }
                        Divider()
                    }
                    if !model.hiddenProfiles.isEmpty {
                        Menu("Hidden Profiles") {
                            ForEach(model.hiddenProfiles) { profile in
                                Button(profile.name) { model.setBuiltInHidden(profile.id, hidden: false) }
                            }
                        }
                    }
                    Button("Import Profiles…", action: importFile)
                    Button("Export Selected Profile…", action: exportFile).disabled(model.edited == nil)
                    if let profile = model.edited {
                        Divider()
                        if profile.bundled {
                            if !profile.protected { Button("Reset to Default") { model.reset() } }
                            Button("Hide", systemImage: "eye.slash") { model.setBuiltInHidden(profile.id, hidden: true) }
                        } else {
                            Button("Remove", systemImage: "trash", role: .destructive) { model.delete(profile.id) }
                        }
                    }
                } label: { Image(systemName: "ellipsis.circle") }
                    .accessibilityLabel("Profile actions")
            }.buttonStyle(.bordered).controlSize(.small).padding(10)
        }.frame(maxWidth: .infinity, maxHeight: .infinity).background(Color(nsColor: .controlBackgroundColor)).disabled(model.savingCollection)
    }
}
private struct ProfileWorkspace: View {
    @Bindable var model: AppModel
    var body: some View {
        HStack(spacing: 0) {
            ProfileDetail(model: model).frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            ScrollView { SensorStatus(model: model).padding(14).frame(maxWidth: .infinity, alignment: .leading) }
                .scrollIndicators(.hidden)
                .frame(width: 205)
        }.frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity).disabled(model.savingCollection)
    }
}
private struct ProfileDetail: View {
    @Bindable var model: AppModel
    private var tab: EditorPresentationState.Tab { model.editorPresentation.tab }
    private var chipExpanded: Bool {
        get { model.editorPresentation.chipExpanded }
        nonmutating set { model.editorPresentation.chipExpanded = newValue }
    }
    private var chassisExpanded: Bool {
        get { model.editorPresentation.chassisExpanded }
        nonmutating set { model.editorPresentation.chassisExpanded = newValue }
    }
    var body: some View {
        if let profile = model.edited {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(profile.name).font(.title3.weight(.semibold)).lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Toggle("Show in menu bar", isOn: Binding(get: { profile.showInMenuBar }, set: { value in
                        var next = profile; next.showInMenuBar = value; model.update(next)
                    })).accessibilityIdentifier("profile.menu-visibility").controlSize(.small).fixedSize()
                    let active = model.profileButtonActive(profile.id)
                    Button { model.select(profile.id) } label: {
                        Text(active ? "Active" : "Use Profile").frame(minWidth: 70)
                    }
                    .disabled(active || !model.canActivate(profile))
                    .buttonStyle(.bordered)
                }
                ViewThatFits(in: .horizontal) {
                    Picker("Profile section", selection: Binding(get: { tab }, set: { model.editorPresentation.tab = $0 })) {
                        ForEach(EditorPresentationState.Tab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }.pickerStyle(.segmented).controlSize(.small).labelsHidden().fixedSize(horizontal: true, vertical: false)
                    Picker("Profile section", selection: Binding(get: { tab }, set: { model.editorPresentation.tab = $0 })) {
                        ForEach(EditorPresentationState.Tab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }.pickerStyle(.menu).labelsHidden()
                }
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        switch tab {
                        case .curves: fanControls(profile)
                        case .schedule: ScheduleEditor(model: model, profile: profile).id(profile.id)
                        case .activation: ActivationDefaultsEditor(model: model, profile: profile).id(profile.id)
                        }
                        if let reason = model.activationConditionNote(profile) { Text(reason).font(.caption).foregroundStyle(.secondary) }
                        if let error = model.draftError { Text(error).foregroundStyle(.red).font(.caption).accessibilityIdentifier("curve.validation-error") }
                        if let error = model.saveError {
                            HStack { Text(error).font(.caption).foregroundStyle(.orange); Button("Retry") { model.save() } }
                        }

                    }.frame(maxWidth: .infinity, alignment: .leading).padding(.bottom, 12)
                }.scrollIndicators(.hidden)
            }.padding(16)
                .onAppear { expandUsedSections(profile) }
                .onChange(of: profile.id) { _, _ in expandUsedSections(profile) }
                .onChange(of: profile.targetTemperature?.input) { _, input in
                    guard let input else { return }
                    if input == .chip { chipExpanded = true }
                    else { chassisExpanded = true; model.curveInput = input }
                }

        } else if !model.hiddenProfiles.isEmpty {
            Menu("Hidden Profiles") {
                ForEach(model.hiddenProfiles) { profile in
                    Button(profile.name) { model.setBuiltInHidden(profile.id, hidden: false) }
                }
            }.fixedSize().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else { ContentUnavailableView("Select a profile", systemImage: "fan") }
    }
    private func expandUsedSections(_ profile: Profile) {
        chipExpanded = profile.curves.contains { $0.input == .chip && $0.enabled } || profile.targetTemperature?.input == .chip
        chassisExpanded = profile.curves.contains { $0.input != .chip && $0.enabled } || profile.targetTemperature.map { $0.input != .chip } == true
        if let input = profile.targetTemperature?.input, input != .chip {
            model.curveInput = input
        } else if !profile.curves.contains(where: { $0.enabled && $0.input == model.curveInput && $0.input != .chip }),
                  let first = profile.curves.first(where: { $0.enabled && $0.input != .chip }) {
            model.curveInput = first.input
        }
    }
    @ViewBuilder private func fanControls(_ profile: Profile) -> some View {
        if profile.kind == .system { Text("Returns all fans to Apple automatic control.").foregroundStyle(.secondary) }
        else if profile.kind == .maximum { Text("Uses each fan’s reported maximum RPM.").foregroundStyle(.secondary) }
        else {
            DisclosureGroup("Chip", isExpanded: Binding(get: { chipExpanded }, set: { chipExpanded = $0 })) {
                CurveSection(profile: profile, input: .chip, model: model)
            }
            Divider()
            DisclosureGroup("Chassis", isExpanded: Binding(get: { chassisExpanded }, set: { chassisExpanded = $0 })) {
                Picker("Sensor", selection: $model.curveInput) {
                    Text("Trackpad").tag(CurveInput.trackpad)
                    Text("Actuator").tag(CurveInput.actuator)
                    Text("Airflow").tag(CurveInput.airflow)
                }.pickerStyle(.segmented).onAppear { if model.curveInput == .chip { model.curveInput = .trackpad } }
                CurveSection(profile: profile, input: model.curveInput == .chip ? .trackpad : model.curveInput, model: model)
                if ProfileEditorPresentation.showsAirflowNote(input: model.curveInput, simulation: model.simulation, topName: model.capabilities.sensorName(.airflowTop)) {
                    Text("Airflow uses the hottest of Left, Right and the Top proximity input.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Divider()
            HStack {
                Text("Minimum airflow")
                Slider(value: Binding(get: { profile.floor }, set: { var next = profile; next.floor = $0.rounded(); model.update(next) }), in: 0...100, onEditingChanged: { editing in if editing { model.beginEditGroup() } else { model.endEditGroup() } })
                Text("\(Int(profile.floor))%").monospacedDigit().frame(width: 40)
                Button("Reset", systemImage: "arrow.counterclockwise") {
                    var next = profile; next.floor = BuiltInProfiles.all.first { $0.id == profile.id }?.floor ?? 0; model.update(next)
                }.labelStyle(.iconOnly).accessibilityLabel("Reset minimum airflow").buttonStyle(.borderless)
            }
            Toggle("Use Apple auto at idle", isOn: Binding(get: { profile.automaticAtIdle }, set: { var next = profile; next.automaticAtIdle = $0; model.update(next) }))
                .help(ProfileEditorPresentation.idleTimingHelp)
            HStack {
                Text("Fan response")
                Text(ProfileEditorPresentation.responseValue(profile)).monospacedDigit().frame(width: 36, alignment: .trailing)
                Text("Quiet").font(.caption).foregroundStyle(.secondary)
                Slider(value: Binding(get: { profile.fanResponse }, set: { var next = profile; next.fanResponse = $0; model.update(next) }), in: 0...1,
                       onEditingChanged: { editing in if editing { model.beginEditGroup() } else { model.endEditGroup() } })
                    .accessibilityIdentifier("profile.fan-response")
                Text("Fast").font(.caption).foregroundStyle(.secondary)
                Button("Reset", systemImage: "arrow.counterclockwise") {
                    model.resetFanResponse()
                }.labelStyle(.iconOnly).accessibilityLabel("Reset fan response").buttonStyle(.borderless)
            }
            Text(ProfileEditorPresentation.responseSummary(profile)).font(.caption).monospacedDigit().foregroundStyle(.secondary)
            Divider()
            TemperatureTargetEditor(model: model, profile: profile)
        }

        if !model.simulation && profile.kind != .system {
            if let preview = model.preview {
                let demand = StatusPresentation.demand(preview, active: model.isSelected(profile.id))
                Text(profile.kind == .maximum ? demand : demand + "\n" + StatusPresentation.breakdown(preview, floor: profile.floor))
                    .font(.caption).foregroundStyle(.secondary).accessibilityIdentifier("profile.shadow-demand")
            }
            if let reason = ProfileEditorPresentation.additionalReason(model.eligibility(profile).reason, status: model.statusText) { Text(reason).font(.caption).foregroundStyle(.secondary) }
        }
    }
}
struct CurveSection: View {
    let profile: Profile
    let input: CurveInput
    @Bindable var model: AppModel
    @State private var resetRevision: UInt64 = 0
    var curve: FanCurve { profile.curves.first { $0.input == input } ?? FanCurve(input, input == .chip ? [(45,0),(85,100)] : input == .airflow ? [(33,0),(60,100)] : [(27,0),(42,100)], enabled: false) }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                if input == .chip {
                    ForEach(ChipSource.allCases, id: \.self) { source in
                        Toggle(source == .cpu ? "CPU" : "GPU", isOn: Binding(get: { (curve.enabled || profile.targetTemperature?.input == .chip) && profile.chipSources.contains(source) }, set: { selected in
                            var next = profile
                            next.setChipSource(source, selected: selected)
                            model.update(next)
                        })).accessibilityIdentifier("profile.chip." + source.rawValue)
                    }
                } else {
                    Toggle(input.label, isOn: Binding(get: { curve.enabled }, set: { var next = curve; next.enabled = $0; commit(next) }))
                }
                Spacer()
                Button("Reset Curve", systemImage: "arrow.counterclockwise") { resetCurve() }.buttonStyle(.borderless).controlSize(.small)
            }
            CurveEditor(curve: curve, presentation: model.editorPresentation, draftKey: profile.id + ":" + input.rawValue, request: CurveRequestPreview(floor: profile.floor, target: profile.targetTemperature), resetRevision: resetRevision, currentTemperature: model.curveTemperature(curve, profile: profile), onBegin: { model.beginEditGroup() }, onEnd: { model.endEditGroup() }, onChange: { commit($0) }).id(profile.id + input.rawValue).disabled(!curve.enabled)
        }
    }
    func resetCurve() {
        let original = BuiltInProfiles.all.first { $0.id == profile.id }
        var defaults = original?.curves.first { $0.input == input } ?? [BuiltInProfiles.chip, BuiltInProfiles.trackpad, BuiltInProfiles.actuator, BuiltInProfiles.airflow].first { $0.input == input }!
        defaults.enabled = curve.enabled; commit(defaults); resetRevision &+= 1
    }
    func commit(_ curve: FanCurve) {
        var next = profile
        if let index = next.curves.firstIndex(where: { $0.input == input }) { next.curves[index] = curve }
        else { next.curves.append(curve) }
        model.update(next)
    }
}
struct SensorStatus: View {
    @Bindable var model: AppModel
    private func label(_ role: SensorRole) -> String {
        if role == .cpuAverage { return "CPU" }
        if role == .gpuAverage { return "GPU" }
        if role == .socPeak { return "Chip peak" }
        return model.simulation ? role.name : model.capabilities.sensorName(role)
    }
    private var primary: [SensorRole] { [.cpuAverage,.gpuAverage] + (model.capabilities.chipPolicy == .conservativeEnvelope && !model.simulation ? [.socPeak] : []) + [.trackpad,.airflowLeft,.airflowTop,.airflowRight] }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Current").font(.headline)
            if model.menuSelectionID != nil { Text(model.machine.selected.name).font(.subheadline) }
            Text(model.statusText).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            FanSpeedReadout(model: model)
            Divider()
            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 5) {
                ForEach(primary) { role in GridRow { Text(label(role)); Text(model.temperatureText(role)).monospacedDigit().foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) } }
                if model.ownership != .unknown {
                    ForEach(model.snapshot?.fans ?? []) { fan in
                        GridRow {
                            Text("Fan \(fan.id + 1)")
                            Text(verbatim: "\(Int(fan.actualRPM.rounded())) RPM").monospacedDigit().foregroundStyle(.secondary)
                        }
                    }
                }
            }
            DisclosureGroup("Details") {
                Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 5) {
                    ForEach([SensorRole.actuator,.charger,.powerSupply,.wireless]) { role in GridRow { Text(role.name); Text(model.temperatureText(role)).monospacedDigit() } }
                }.padding(.top, 5)
            }
            if let error = model.hardwareError ?? model.machine.fault ?? model.issues.first, error != model.statusText {
                Text(error).font(.caption).foregroundStyle(.orange)
            }
        }
    }
}
struct SettingsView: View {
    @Bindable var model: AppModel
    @Environment(\.scenePhase) private var scenePhase
    @State private var loginStatus = SMAppService.mainApp.status
    @State private var confirmingReset = false
    @State private var helperStatus = HelperManager.service.status
    var body: some View {
        VStack(spacing: 0) {
        ScrollView { Form {
            ConfigurationSettings(model: model)
            Section("Backend") {
                Toggle("Simulation", isOn: Binding(get: { model.simulation }, set: { model.setSimulation($0) }))
                Text("Use simulated temperatures and fans for testing. Physical fan control is disabled.").font(.caption).foregroundStyle(.secondary)
                if model.simulation {
                    Picker("Scenario", selection: $model.scenario) { ForEach(MockScenario.allCases) { Text($0.rawValue).tag($0) } }
                    Button("Simulate Helper Restart") { model.simulateRestart() }
                    Button("Simulate Sleep / Wake") { model.powerTransition() }
                }
            }
            Section("Fan Helper") {
                Text(model.helperRegistrationText)
                if model.needsHelperAttention { HelperApprovalNotice(model: model) }
                Text(model.capabilities.stage == .qualifiedControl ? "Eligible profiles control real fans. System restores Apple automatic control." : model.capabilities.canRestore ? "System and Max are available. Temperature profiles await their required inputs and activation test." : "Custom profiles await hardware verification.").font(.caption).foregroundStyle(.secondary)
                DisclosureGroup("Hardware verification") {
                    LabeledContent("Compatibility", value: model.capabilities.compatibilityEvidence == .locallyTested ? "Locally tested" : model.capabilities.compatibilityEvidence == .referenceSupported ? "Reference supported" : "Monitoring only")
                    LabeledContent("Control inputs", value: "\(model.capabilities.verifiedRoles.intersection(model.capabilities.requiredControlRoles).count) / \(model.capabilities.requiredControlRoles.count) reviewed")
                    LabeledContent("Chip control", value: model.capabilities.chipPolicy == .conservativeEnvelope ? "Conservative envelope" : "CPU/GPU peaks")
                    LabeledContent("Automatic handback", value: model.capabilities.automaticRestoration == .verified ? "Locally verified" : model.capabilities.automaticRestoration.supported ? "Reference supported" : "Unavailable")
                    LabeledContent("Manual control and recovery", value: model.capabilities.manualTransaction == .verified ? "Locally verified" : model.capabilities.manualTransaction.supported ? "Reference supported" : "Unavailable")
                }.accessibilityIdentifier("settings.hardwareVerification")
                Text("Startup and wake begin in System. Only update checks use the network; no telemetry.").font(.caption).foregroundStyle(.secondary)
            }
            Section("Maintenance") {
                Button("Export Diagnostics…") { model.exportDiagnostics() }
                Button("Reset to Defaults…", role: .destructive) { confirmingReset = true }
                    .disabled(model.savingCollection)
                if let error = model.draftError { Text(error).font(.caption).foregroundStyle(.orange) }
            }
        }.formStyle(.grouped).padding() }
        HStack { Spacer(); Text(FandyBuild.version).font(.caption2).foregroundStyle(.tertiary).accessibilityIdentifier("settings.version") }.padding(.trailing, 16).padding(.bottom, 8)
        }.frame(width: 500, height: 640)
        .alert("Reset Fandy to Defaults?", isPresented: $confirmingReset) {
            Button("Cancel", role: .cancel) {}
            Button("Reset", role: .destructive) { model.resetToDefaults() }
        } message: { Text("Removes custom profiles, schedules, activation conditions and shortcuts, resets preferences, and returns fans to System.") }
        .onAppear { refreshRegistration() }
        .task { if !model.simulation { await model.sensorMenu.discover() } }
        .onChange(of: scenePhase) { _, phase in if phase == .active { refreshRegistration() } }
    }
    private func refreshRegistration() { model.refreshHelperSetup(); loginStatus = SMAppService.mainApp.status; helperStatus = HelperManager.service.status }


}
