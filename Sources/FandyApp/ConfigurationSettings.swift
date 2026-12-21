import SwiftUI
import AppKit
import UniformTypeIdentifiers
import ServiceManagement
import FandyCore

struct ConfigurationSettings: View {
    @Bindable var model: AppModel
    @State private var confirmIntel = false
    @State private var confirmProfiles = false
    @State private var incoming: Data?
    @State private var importSummary = ""
    @State private var confirming = false
    @State private var loginStatus = SMAppService.mainApp.status
    var body: some View {
        Section("Preferences") {
            Toggle("Launch at login", isOn: Binding(get: { model.automation.preferences.launchAtLogin }, set: { enabled in
                model.setPreferences { $0.launchAtLogin = enabled }; model.configureLogin(); loginStatus = SMAppService.mainApp.status
            }))
            if loginStatus == .requiresApproval { Button("Open Login Items…") { SMAppService.openSystemSettingsLoginItems() } }
            Toggle("Use 24-hour time", isOn: Binding(get: { model.automation.preferences.use24HourTime }, set: { enabled in model.setPreferences { $0.use24HourTime = enabled } }))
        }
        if model.deviceIdentity.family == .intel && model.deviceIdentity.supportedNotebook && !model.simulation {
            Section("Experimental") {
                Toggle("Intel Max test", isOn: Binding(get: { model.intelTesting }, set: { enable in
                    if enable { confirmIntel = true } else { model.setIntelTesting(false) }
                }))
                .disabled(model.intelSession.enabled || (!model.intelTesting && (model.machine.state != .system || model.helperHealth != .controlReady)))
                .alert("Test Intel fan control?", isPresented: $confirmIntel) {
                    Button("Cancel", role: .cancel) {}
                    Button("Run Test", role: .destructive) { model.setIntelTesting(true) }
                } message: {
                    Text("Fan control is unverified on this Mac and may affect cooling. Both fans will request Max for up to 10 seconds, then return to System. Stay at your Mac.")
                }
                Toggle("Intel fan profiles", isOn: Binding(get: { model.intelSession.enabled }, set: { enable in
                    if enable { confirmProfiles = true } else { model.setIntelProfiles(false) }
                }))
                .disabled(!model.intelSession.enabled && !model.canEnableIntelProfiles)
                .alert("Enable Intel fan profiles?", isPresented: $confirmProfiles) {
                    Button("Cancel", role: .cancel) {}
                    Button("Enable Profiles", role: .destructive) { model.setIntelProfiles(true) }
                } message: {
                    Text("Only continue if both fans responded to Max and returned to System. Intel curves are unverified and may affect cooling. Schedules can activate profiles. Stay at your Mac.")
                }
            }
        }
        Section("Menu Bar Menu") {
            Toggle("Show activate for/until", isOn: Binding(get: { model.automation.preferences.showActivationTiming }, set: { value in model.setPreferences { $0.showActivationTiming = value } }))
            Toggle("Show custom fan speed", isOn: Binding(get: { model.automation.preferences.showCustomFanSpeed }, set: { value in model.setPreferences { $0.showCustomFanSpeed = value } }))
            Toggle("Show fan speed bar", isOn: Binding(get: { model.automation.preferences.showFanSpeedBar }, set: { value in model.setPreferences { $0.showFanSpeedBar = value } }))
            Toggle("Show fan percentage and RPM", isOn: Binding(get: { model.automation.preferences.showFanSpeedNumbers }, set: { value in model.setPreferences { $0.showFanSpeedNumbers = value } }))
            TemperatureChoices(choices: MenuSensor.reported(model.sensorMenu.choices, roles: Set(model.capabilities.sensors.map(\.role))), selected: Binding(
                get: { model.automation.preferences.menuSensors },
                set: { selection in model.setPreferences { $0.menuSensors = selection } }))
            if model.sensorMenu.discovering { ProgressView("Finding temperature sensors…") }
            if let error = model.sensorMenu.discoveryError { Text(error).font(.caption); Button("Retry Discovery") { Task { await model.sensorMenu.discover() } } }
        }
        ShortcutSettings(model: model)
        UpdateSettings(model: model)
        Section("Configuration Files") {
            HStack { Button("Export All Settings…") { exportFile() }; Button("Import All Settings…") { importFile() } }
            Text("Includes profiles, schedules, pauses and preferences. Import replaces the entire configuration and returns fans to System. Timers, watched processes and hardware authority are excluded.").font(.caption).foregroundStyle(.secondary)
        }
        .alert("Replace All Settings?", isPresented: $confirming) {
            Button("Cancel", role: .cancel) { incoming = nil }
            Button("Replace", role: .destructive) { if let incoming { model.importConfiguration(incoming) }; incoming = nil }
        } message: { Text(importSummary) }
        .task { loginStatus = SMAppService.mainApp.status; if !model.simulation { await model.sensorMenu.discover() } }
    }
    private func exportFile() {
        let panel = ExportSavePanel.make(filename: "Fandy Configuration.json")
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                let data = try model.exportConfiguration()
                Task {
                    do { try await Task.detached { try data.write(to: url, options: .atomic) }.value }
                    catch { model.draftError = "Configuration export failed." }
                }
            } catch { model.draftError = error.localizedDescription }
        }
    }
    private func importFile() {
        let panel = NSOpenPanel(); panel.allowedContentTypes = [.json]; panel.allowsMultipleSelection = false
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task {
                do {
                    let data = try await Task.detached { try ProfileStore.readBounded(url) }.value
                    let config = try ConfigurationInterchange.decode(data)
                    incoming = data
                    importSummary = "Replace your current configuration with \(config.profiles.count) profiles, \(config.automation.periods.count) schedule ranges and \(config.automation.pauses.count) pauses?"
                    confirming = true
                } catch { model.draftError = "Import rejected: \(error.localizedDescription)" }
            }
        }
    }
}

struct TemperatureChoices: View {
    let choices: [MenuSensor]
    @Binding var selected: [String]
    @State private var search = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Temperatures").font(.subheadline)
            NativeSearchField(placeholder: "Search sensors", text: $search).frame(height: 24)
            ScrollView {
                LazyVStack(alignment: .leading) {
                    let groups = MenuSensor.sections(choices, selected: selected, search: search)
                    ForEach(groups.visible) { choice in row(choice) }
                    ForEach(MenuSensor.unavailable(selected, choices: choices), id: \.self) { id in
                        HStack { Text("\(id) · unavailable on this Mac").font(.caption); Button("Remove") { selected.removeAll { $0 == id } } }
                    }
                    if !groups.collapsed.isEmpty {
                        Divider().padding(.vertical, 4)
                        DisclosureGroup("Raw temperature sensors") {
                            ForEach(groups.collapsed) { choice in row(choice) }
                        }
                    }
                }.padding(.vertical, 4)
            }.frame(height: 160)
        }
    }
    private func row(_ choice: MenuSensor) -> some View {
        let name = choice.name + (choice.estimate && !choice.name.contains("estimate") ? " · estimate" : "")
        return Toggle(name, isOn: Binding(get: { selected.contains(choice.id) }, set: { enabled in
            if enabled && selected.count < 16 && !selected.contains(choice.id) { selected.append(choice.id) }
            else if !enabled { selected.removeAll { $0 == choice.id } }
        })).disabled(!selected.contains(choice.id) && selected.count >= 16)
    }
}
