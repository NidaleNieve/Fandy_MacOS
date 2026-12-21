import Foundation
import Observation
import FandyCore
import FandyHardware

struct MenuSensor: Identifiable, Sendable {
    let id: String
    let name: String
    let keys: [String]
    let role: SensorRole?
    let estimate: Bool
    static func hidChoices(_ names: [String]) -> [Self] {
        let groups = Dictionary(grouping: names, by: { $0 })
        return groups.compactMap { $0.value.count == 1 ? $0.key : nil }.sorted().map {
            Self(id: "hid:" + $0, name: $0 + " · HID", keys: ["HID:" + $0], role: nil, estimate: false)
        }
    }
    static func reported(_ choices: [Self], roles: Set<SensorRole>) -> [Self] {
        guard !roles.isEmpty else { return choices }
        return choices.filter { $0.role.map(roles.contains) ?? true }
    }
    static func unavailable(_ selected: [String], choices: [Self]) -> [String] {
        let known = Set(choices.map(\.id))
        return selected.filter { !known.contains($0) }
    }
    static func sections(_ choices: [Self], selected: [String], search: String) -> (visible: [Self], collapsed: [Self]) {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let pinned = Set(selected)
        var named: [Self] = [], raw: [Self] = [], collapsed: [Self] = []
        for item in choices where query.isEmpty || item.name.localizedCaseInsensitiveContains(query) {
            if !item.isRaw { named.append(item) }
            else if !query.isEmpty || pinned.contains(item.id) { raw.append(item) }
            else { collapsed.append(item) }
        }
        return (named + raw, collapsed)
    }
    var isRaw: Bool { id.hasPrefix("key:") || id.hasPrefix("hid:") }
}

actor DisplaySensorReader {
    private var reader: SMCReader?
    private let hidRead: @Sendable (Set<String>?) -> [HIDTemperature]
    /// `nil` reads every HID temperature service (discovery); a set reads only those services.
    init(hid: @escaping @Sendable (Set<String>?) -> [HIDTemperature] = { HIDTemperatureReader.read(names: $0) }) { hidRead = hid }
    func discover() throws -> (smc: [DiscoveredSensor], hid: [HIDTemperature]) {
        if reader == nil { reader = try SMCReader() }
        let smc = try reader!.enumerate(prefix: "T").filter { ["flt ", "sp78", "ioft"].contains($0.type) && $0.value.map { $0 > 0 && $0 < 150 } == true }
        return (smc, hidRead(nil))
    }
    func values(_ keys: [String]) -> [String: Double] {
        var result: [String: Double] = [:]
        let unique = Set(keys), hidKeys = unique.filter { $0.hasPrefix("HID:") }
        if !hidKeys.isEmpty {
            // Duplicate service names stay ambiguous and unavailable.
            let readings = Dictionary(grouping: hidRead(Set(hidKeys.map { String($0.dropFirst(4)) })), by: \.name)
            for key in hidKeys { if let only = readings[String(key.dropFirst(4))], only.count == 1 { result[key] = only[0].celsius } }
        }
        guard let reader else { return result }
        for key in unique.subtracting(hidKeys) {
            if let sample = try? reader.read(key), let value = sample.value, value > 0, value < 150 { result[key] = value }
        }
        return result
    }
}

@MainActor @Observable final class SensorMenuModel {
    private let reader = DisplaySensorReader()
    private let identity: DeviceIdentity
    private(set) var choices: [MenuSensor]
    init(identity: DeviceIdentity = .current) {
        self.identity = identity
        choices = SensorRole.allCases.map {
            MenuSensor(id: "role:\($0.rawValue)", name: $0 == .airflowTop ? "Top proximity" : $0.name,
                keys: [], role: $0, estimate: [.cpuAverage, .gpuAverage, .cpuPeak, .gpuPeak].contains($0))
        }
    }
    private(set) var displayed: [String: String] = [:]
    private var refreshTask: Task<Void, Never>?
    private var publishedAt = Date.distantPast
    private var discovered = false
    private(set) var discovering = false
    var discoveryError: String?
    func discover() async {
        guard !discovered, !discovering else { return }; discovering = true; defer { discovering = false }
        do {
            let catalog = try await reader.discover(); let sensors = catalog.smc
            choices += sensors.map { MenuSensor(id: "key:\($0.key)", name: "\($0.key) · raw temperature", keys: [$0.key], role: nil, estimate: false) }
            choices += MenuSensor.hidChoices(catalog.hid.map(\.name))
            // Display-region IDs do not identify physical core numbers.
            if identity.model == SensorRegistry.model {
                let keys = Set(sensors.map(\.key))
                for (id, name, members) in [("cpu-region", "CPU region average · estimate", SensorRegistry.cpuRegionCandidates),
                                            ("gpu-region", "GPU region average · estimate", SensorRegistry.gpuRegionCandidates),
                                            ("tp-region", "Tp region average · estimate", SensorRegistry.cpuRegionCandidates.filter { $0.hasPrefix("Tp") }),
                                            ("tm-region", "Tm region average · estimate", SensorRegistry.cpuRegionCandidates.filter { $0.hasPrefix("Tm") })] where Set(members).isSubset(of: keys) {
                    choices.append(MenuSensor(id: "group:" + id, name: name, keys: members, role: nil, estimate: true))
                }
            } else if identity.supportedNotebook {
                let groups = DeviceRegistry.candidates(for: identity)
                let available = Set(sensors.map(\.key))
                for (id, name, candidates) in [("efficiency", identity.family == .m5 ? "Super-core region average · estimate" : "Efficiency-core region average · estimate", groups.efficiency),
                    ("performance", identity.family == .intel ? "CPU core average · estimate" : "Performance-core region average · estimate", groups.performance)] {
                    let members = candidates.filter { available.contains($0) }
                    if !members.isEmpty { choices.append(MenuSensor(id: "group:" + id, name: name, keys: members, role: nil, estimate: true)) }
                }
            }
            discovered = true; discoveryError = nil
        } catch { discoveryError = "Read-only sensor discovery unavailable. Try again." }
    }
    func scheduleRefresh(selected: [String], simulation: Bool, snapshot: HardwareSnapshot?) {
        guard refreshTask == nil else { return }
        refreshTask = Task { [weak self] in
            await self?.refresh(selected: selected, simulation: simulation, snapshot: snapshot)
            self?.refreshTask = nil
        }
    }
    func refresh(selected: [String], simulation: Bool, snapshot: HardwareSnapshot?) async {
        guard !selected.isEmpty else { displayed = [:]; return }
        if !simulation && !discovered && discoveryError == nil && selected.contains(where: { !$0.hasPrefix("role:") }) { await discover() }
        let chosen = choices.filter { selected.contains($0.id) }
        let raw = simulation ? [:] : await reader.values(chosen.flatMap(\.keys))
        let now = simulation ? snapshot?.sampledAt ?? 0 : ProcessInfo.processInfo.systemUptime
        var next: [String: String] = [:]
        for choice in chosen {
            if let role = choice.role {
                let text = StatusPresentation.temperature(snapshot?.sensors.first { $0.role == role }, now: now, estimate: choice.estimate)
                next[choice.id] = text
            } else {
                let members = choice.keys.compactMap { raw[$0] }
                next[choice.id] = members.count == choice.keys.count && !members.isEmpty
                    ? String(format: "%.0f°C%@", members.reduce(0,+) / Double(members.count), choice.estimate ? " ≈" : "") : "Unavailable"
            }
        }
        for id in selected where next[id] == nil { next[id] = "Unavailable on this Mac" }
        displayed = next; publishedAt = Date()
    }
    func title(for id: String) -> String { choices.first { $0.id == id }?.name ?? id }
    func valueText(for id: String) -> String { Date().timeIntervalSince(publishedAt) <= 3 ? (displayed[id] ?? "Unavailable") : "Unavailable" }
}

@MainActor enum SensorMenuDiagnostics {
    static func run() async -> Int32 {
        do {
            let display = SensorMenuModel()
            let started = ProcessInfo.processInfo.systemUptime
            await display.discover()
            guard display.discoveryError == nil else { throw ControlError.invalidSnapshot }
            let client = FanXPCClient(); let status = try await client.status()
            guard let snapshot = status.snapshot else { throw ControlError.invalidSnapshot }
            let choices = display.choices.filter { $0.role == .cpuAverage || $0.id == "group:cpu-region" || $0.id == "group:gpu-region" }
            guard !choices.isEmpty else { throw ControlError.invalidSnapshot }
            await display.refresh(selected: choices.map(\.id), simulation: false, snapshot: snapshot)
            let okay = choices.allSatisfy { display.displayed[$0.id]?.contains("Unavailable") == false }
            let report: [String: Any] = ["sensorMenuCheck": okay ? "passed" : "failed", "choices": display.choices.count,
                "rawSMC": display.choices.filter { $0.id.hasPrefix("key:") }.count,
                "HID": display.choices.filter { $0.id.hasPrefix("hid:") }.count,
                "displayGroups": display.choices.filter { $0.id.hasPrefix("group:") }.count,
                "discoveryAndCheckSeconds": ProcessInfo.processInfo.systemUptime - started,
                "fanModes": snapshot.fans.map { $0.mode.rawValue }]
            var data = try JSONSerialization.data(withJSONObject: report, options: .sortedKeys); data.append(10); FileHandle.standardOutput.write(data)
            return okay ? 0 : 1
        } catch { print("{\"sensorMenuCheck\":\"failed\"}"); return 1 }
    }
}
