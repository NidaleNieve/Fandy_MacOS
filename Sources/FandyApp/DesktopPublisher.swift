import Foundation
import FandyCore
import WidgetKit
import AppKit
import os

// macOS can retain configurations and service reloads for deleted widgets.
// Check the actual desktop host as well. Never request screen recording.
enum WidgetVisibility {
    struct Tile: Sendable {
        let family: WidgetFamily
        let visible: Bool
        let name: String?
    }

    static func family(width: Double, height: Double) -> WidgetFamily? {
        guard (120...240).contains(height) else { return nil }
        if abs(width - height) < 2 { return .systemSmall }
        if (1.85...2.25).contains(width / height) { return .systemMedium }
        return nil
    }

    static func active(_ families: [WidgetFamily], _ tiles: [Tile]) -> Bool {
        Dictionary(grouping: families, by: { $0 }).contains { family, registered in
            let matching = tiles.filter { $0.family == family }
            if matching.contains(where: { $0.visible && $0.name == "Fandy" }) { return true }
            // With redacted titles, assign every possible hidden instance to Fandy
            // first. Adding another widget of the same size can still prove demand.
            let hidden = matching.filter { !$0.visible && ($0.name == nil || $0.name == "Fandy") }.count
            let remaining = registered.count - hidden
            return remaining > 0 && matching.filter { $0.visible && $0.name == nil }.count >= remaining
        }
    }

    static func desktopTiles() -> [Tile] {
        let hosts = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.notificationcenterui")
            .map(\.processIdentifier)
        guard !hosts.isEmpty,
              let windows = CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [[String: Any]]
        else { return [] }
        return windows.compactMap { window in
            guard let pid = window[kCGWindowOwnerPID as String] as? Int32, hosts.contains(pid),
                  let layer = window[kCGWindowLayer as String] as? Int, layer < 0,
                  let bounds = window[kCGWindowBounds as String] as? [String: Double],
                  let width = bounds["Width"], let height = bounds["Height"],
                  let family = family(width: width, height: height) else { return nil }
            let title = window[kCGWindowName as String] as? String
            return Tile(family: family, visible: window[kCGWindowIsOnscreen as String] as? Bool == true,
                        name: title?.isEmpty == false ? title : nil)
        }
    }

    static func configured() async throws -> Bool {
        let families = try await WidgetCenter.shared.currentConfigurations()
            .filter { $0.kind == "FandyStatus" }.map(\.family)
        guard !families.isEmpty else { return false }
        let tiles = await Task.detached(priority: .utility) { desktopTiles() }.value
        let visible = active(families, tiles)
        if !visible {
            let log = Logger(subsystem: "is.dsr.fandy", category: "WidgetVisibility")
            log.notice("Idle. Configurations: \(families.count, privacy: .public), hidden tiles: \(tiles.filter { !$0.visible }.count, privacy: .public)")
        }
        return visible
    }
}

@MainActor final class DesktopPublisher {
    private let configured: () async throws -> Bool
    private let deliver: (DesktopReading, Schedule.Action) async throws -> Void
    private var schedule = Schedule()
    private var previous: Frame?
    private var lastAttempt = -Double.infinity
    private var present = false
    private var paused = false
    private var revision = 0
    private var busy = false
    private let galleryDelays: [Duration]
    private var galleryCheck: Task<Void, Never>?
    private var pendingPlacement: Task<Void, Never>?
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    var enabled: Bool { present && !paused }

    // Only rounded values reach the widget. Ignore new timestamps and sub-degree jitter.
    private struct Frame: Equatable {
        let temperatures: [Double?]
        let estimates: [Bool?]
        let speeds: [Int]
        let percentages: [Int]?
        init(_ s: DesktopReading) {
            temperatures = [s.cpu, s.gpu, s.cpuAverage, s.gpuAverage, s.trackpad, s.airflowLeft,
                            s.airflowRight, s.chipPeak].map { $0?.rounded() }
            estimates = [s.estimatedCPU, s.estimatedGPU, s.estimatedCPUAverage, s.estimatedGPUAverage]
            speeds = s.fans
            percentages = s.fanPercent
        }
    }

    // Cumulative checks at 1, 2, 3, 5, 8, 12, 18, 27, 40 and 60 seconds.
    init(galleryDelays: [Duration] = [1, 1, 1, 2, 3, 4, 6, 9, 13, 20].map { .seconds($0) },
         configured: @escaping () async throws -> Bool = {
        try await WidgetVisibility.configured()
    }, deliver: @escaping (DesktopReading, Schedule.Action) async throws -> Void = { sample, action in
        try await Task.detached(priority: .utility) {
            guard let url = DesktopReading.location else { throw CocoaError(.fileNoSuchFile) }
            try JSONEncoder().encode(sample).write(to: url, options: .atomic)
            if action == .reload { WidgetCenter.shared.reloadTimelines(ofKind: "FandyStatus") }
        }.value
    }) {
        self.galleryDelays = galleryDelays
        self.configured = configured
        self.deliver = deliver
    }

    private var locked = false
    private var displayAsleep = false
    private var sessionInactive = false

    func start() {
        guard observers.isEmpty else { return }
        func observe(_ center: NotificationCenter, _ name: Notification.Name,
                     _ handler: @escaping @MainActor @Sendable (DesktopPublisher) -> Void) {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in if let self { handler(self) } }
            }
            observers.append((center, token))
        }
        let workspace = NSWorkspace.shared.notificationCenter
        let distributed = DistributedNotificationCenter.default()
        observe(distributed, DesktopReading.galleryRequested) { $0.galleryRequested() }
        observe(distributed, DesktopReading.timelineRequested) { $0.timelineRequested() }
        observe(distributed, .init("com.apple.screenIsLocked")) { $0.locked = true; $0.updatePause() }
        observe(distributed, .init("com.apple.screenIsUnlocked")) { $0.locked = false; $0.updatePause() }
        observe(workspace, NSWorkspace.screensDidSleepNotification) { $0.displayAsleep = true; $0.updatePause() }
        observe(workspace, NSWorkspace.screensDidWakeNotification) { $0.displayAsleep = false; $0.updatePause() }
        observe(workspace, NSWorkspace.sessionDidResignActiveNotification) { $0.sessionInactive = true; $0.updatePause() }
        observe(workspace, NSWorkspace.sessionDidBecomeActiveNotification) { $0.sessionInactive = false; $0.updatePause() }
        discoverIfNeeded()
    }

    // Preview requests aren't proof of installation. Merge both sizes and wait
    // for a real visible placement. No repeating timer survives the gallery burst.
    func galleryRequested() {
        guard !observers.isEmpty, !present, !paused, galleryCheck == nil else { return }
        galleryCheck = Task { [weak self, galleryDelays] in
            for delay in galleryDelays {
                do { try await Task.sleep(for: delay) } catch { return }
                guard let self, !Task.isCancelled, !self.present, !self.paused else { return }
                await self.checkPresence()
            }
            if !Task.isCancelled { self?.galleryCheck = nil }
        }
    }

    private func endGalleryCheck() {
        galleryCheck?.cancel()
        galleryCheck = nil
    }

    // WidgetKit may request both sizes before the new window is onscreen.
    func timelineRequested() {
        guard !observers.isEmpty, !present, pendingPlacement == nil else { return }
        pendingPlacement = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            guard !Task.isCancelled, let self else { return }
            self.pendingPlacement = nil
            self.discoverIfNeeded()
        }
    }

    func stop() {
        endGalleryCheck()
        pendingPlacement?.cancel()
        pendingPlacement = nil
        for (center, token) in observers { center.removeObserver(token) }
        observers.removeAll()
        revision += 1
        present = false
        previous = nil
    }

    private func updatePause() { setPaused(locked || displayAsleep || sessionInactive) }

    func setPaused(_ value: Bool) {
        guard value != paused else { return }
        if value { endGalleryCheck() }
        paused = value
        revision += 1
        previous = nil
    }

    private func discoverIfNeeded() {
        guard !present, !busy, !observers.isEmpty else { return }
        Task { [weak self] in
            guard let self, !self.observers.isEmpty else { return }
            await self.checkPresence()
        }
    }

    func checkPresence() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        let token = revision
        let installed = try? await configured()
        guard revision == token else { return }
        present = installed == true
        if present { endGalleryCheck() } else { previous = nil }
    }

    struct Schedule {
        enum Action { case skip, write, reload }
        private var lastWrite = -Double.infinity
        private var lastReload = -Double.infinity
        private var previous: String?

        mutating func record(_ name: String, at now: Double, changed: Bool = false) -> Action {
            let reload = changed || name != previous || now - lastReload >= 900
            guard reload || now - lastWrite >= 60 else { return .skip }
            previous = name
            lastWrite = now
            if reload { lastReload = now }
            return reload ? .reload : .write
        }
    }

    func publish(_ snapshot: HardwareSnapshot, profile: Profile?, now: Double) {
        guard enabled, !busy, now - lastAttempt >= 1 else { return }
        Task { [weak self] in await self?.sendIfNeeded(snapshot, profile: profile, now: now) }
    }

    func sendIfNeeded(_ snapshot: HardwareSnapshot, profile: Profile?, now: Double) async {
        guard enabled, !busy, now - lastAttempt >= 1, (0...3).contains(now - snapshot.sampledAt) else { return }
        lastAttempt = now
        let sample = Self.sample(snapshot, profile: profile, now: now)
        let frame = Frame(sample)
        var next = schedule
        let action = next.record(sample.profile, at: now, changed: frame != previous)
        guard action != .skip else { return }
        // Confirm membership before any write. An empty result switches to passive discovery.
        busy = true
        defer { busy = false }
        let token = revision
        do {
            let installed = try await configured()
            guard token == revision, enabled else { return }
            guard installed else { present = false; previous = nil; return }
            try await deliver(sample, action)
            guard token == revision else { return }
            schedule = next
            previous = frame
        } catch {
            // An unsuccessful publication must not commit its schedule or suppress the next sample.
        }
    }

    static func sample(_ snapshot: HardwareSnapshot, profile: Profile?, now: Double) -> DesktopReading {
        func display(_ role: SensorRole) -> (Double?, Bool) {
            let group = snapshot.sensors.filter { $0.role == role }
            guard group.count == 1, let reading = group.first,
                  reading.health == .valid || reading.health == .unverified,
                  (0...3).contains(now - reading.sampledAt),
                  let value = reading.celsius, value > 0, value < 150 else { return (nil, false) }
            return (value, reading.health == .unverified)
        }
        func verified(_ role: SensorRole) -> Double? {
            try? snapshot.value(role, now: now)
        }
        let cpu = display(.cpuPeak), gpu = display(.gpuPeak)
        let avgCPU = display(.cpuAverage), avgGPU = display(.gpuAverage)
        let fans = snapshot.fans.filter { (try? $0.validate()) != nil }.sorted { $0.id < $1.id }
        return DesktopReading(at: Date().addingTimeInterval(snapshot.sampledAt - now),
            cpu: cpu.0, gpu: gpu.0, fans: fans.map { Int($0.actualRPM.rounded()) },
            profile: profile?.name ?? "Fandy", estimatedCPU: cpu.1, estimatedGPU: gpu.1,
            cpuAverage: avgCPU.0, gpuAverage: avgGPU.0,
            estimatedCPUAverage: avgCPU.1, estimatedGPUAverage: avgGPU.1,
            fanPercent: fans.map { Int(StatusPresentation.observedFanPercent([$0]).rounded()) },
            trackpad: verified(.trackpad), airflowLeft: verified(.airflowLeft),
            airflowRight: verified(.airflowRight), chipPeak: verified(.socPeak))
    }
}
