import Foundation
import WidgetKit
import Testing
import FandyCore
@testable import FandyApp

@MainActor private final class FeedFixture {
    var installed = false
    var checks = 0
    var deliveries: [DesktopPublisher.Schedule.Action] = []
    lazy var feed = DesktopPublisher(configured: { [weak self] in
        await MainActor.run {
            self?.checks += 1
            return self?.installed == true
        }
    }, deliver: { [weak self] _, action in
        await MainActor.run { self?.deliveries.append(action) }
    })

    func tick(_ time: Double, temperature: Double = 51, rpm: Double = 2000) async {
        let s = HardwareSnapshot(at: time, sensors: [SensorReading(.cpuPeak, temperature, at: time)],
            fans: [Fan(id: 0, min: 1000, max: 5000, actual: rpm)])
        await feed.sendIfNeeded(s, profile: BuiltInProfiles.coolChassis, now: time)
    }
}

@MainActor @Test func noWidgetMeansNoRecurringChecksOrWritesEvenAcrossThousandsOfTicks() async {
    let f = FeedFixture()
    await f.feed.checkPresence()
    for i in 1...3600 { await f.tick(Double(i)) }
    #expect(f.checks == 1 && f.deliveries.isEmpty)
    f.installed = true
    await f.feed.checkPresence()
    await f.tick(3601)
    #expect(f.deliveries == [.reload])
    f.installed = false
    await f.tick(3602, rpm: 4900)
    let atRemoval = f.checks
    for i in 3603...7200 { await f.tick(Double(i), rpm: 5000) }
    #expect(f.checks == atRemoval && f.deliveries == [.reload])
    #expect(!f.feed.enabled)
}

@MainActor @Test func installedWidgetUsesOnlyChangedDisplayValuesOncePerSecond() async {
    let f = FeedFixture()
    f.installed = true
    await f.feed.checkPresence()
    await f.tick(0)
    await f.tick(0.5, rpm: 2300)
    await f.tick(1, rpm: 2300)
    await f.tick(2, temperature: 51.2, rpm: 2300)
    await f.tick(3, temperature: 52, rpm: 2300)
    #expect(f.deliveries == [.reload, .reload, .reload])
    f.feed.setPaused(true)
    let count = f.checks
    await f.tick(5, rpm: 5000)
    #expect(f.checks == count && f.deliveries.count == 3)
    f.feed.setPaused(false)
    await f.tick(6, rpm: 5000)
    #expect(f.deliveries.last == .reload && f.deliveries.count == 4)
}


@Test func hiddenFandyWindowsNeverCountAsDemandEvenAlongsideUnrelatedMediumWidget() {
    typealias Tile = WidgetVisibility.Tile
    let families: [WidgetFamily] = [.systemSmall, .systemMedium]
    let small = Tile(family: .systemSmall, visible: false, name: "Fandy")
    let medium = Tile(family: .systemMedium, visible: false, name: "Fandy")
    let other = Tile(family: .systemMedium, visible: true, name: "Other")
    #expect(!WidgetVisibility.active(families, [small, medium, other]))
    #expect(!WidgetVisibility.active(families, []))
    #expect(!WidgetVisibility.active(families, [other]))
    let added = Tile(family: .systemSmall, visible: true, name: "Fandy")
    #expect(WidgetVisibility.active(families, [small, medium, other, added]))
    #expect(!WidgetVisibility.active([], [added]))
}

@Test func redactedTitlesRequireUnambiguousVisibleFamily() {
    typealias Tile = WidgetVisibility.Tile
    let small = Tile(family: .systemSmall, visible: false, name: nil)
    let medium = Tile(family: .systemMedium, visible: false, name: nil)
    let other = Tile(family: .systemMedium, visible: true, name: nil)
    #expect(!WidgetVisibility.active([.systemSmall, .systemMedium], [small, medium, other]))
    #expect(WidgetVisibility.active([.systemSmall, .systemMedium], [small, other]))
    #expect(!WidgetVisibility.active([.systemSmall], [other]))
    #expect(WidgetVisibility.family(width: 180, height: 180) == .systemSmall)
    #expect(WidgetVisibility.family(width: 360, height: 180) == .systemMedium)
    #expect(WidgetVisibility.family(width: 360, height: 360) == nil)
    #expect(WidgetVisibility.family(width: 720, height: 360) == nil)
}

@MainActor @Test func widgetRequestsWaitForWindowPlacementAndCoalesce() async throws {
    let f = FeedFixture()
    f.feed.start()
    defer { f.feed.stop() }
    for _ in 0..<50 where f.checks == 0 { try await Task.sleep(for: .milliseconds(20)) }
    #expect(f.checks == 1)
    for _ in 0..<6 { f.feed.timelineRequested() }
    try await Task.sleep(for: .milliseconds(150))
    f.installed = true
    try await Task.sleep(for: .milliseconds(1300))
    #expect(f.checks == 2 && f.feed.enabled)
    f.feed.stop()
    f.feed.timelineRequested()
    try await Task.sleep(for: .milliseconds(1200))
    #expect(f.checks == 2 && !f.feed.enabled)
}

@MainActor @Test func staleConfiguredWidgetsGoIdleUntilAnActualVisibleTileReturns() async throws {
    typealias Tile = WidgetVisibility.Tile
    let hidden = Tile(family: .systemSmall, visible: false, name: nil)
    let visible = Tile(family: .systemSmall, visible: true, name: nil)
    let other = Tile(family: .systemMedium, visible: true, name: nil)
    let f = FeedFixture()
    // WidgetKit returns the same configured family through every transition.
    f.installed = WidgetVisibility.active([.systemSmall], [visible, other])
    f.feed.start()
    defer { f.feed.stop() }
    for _ in 0..<50 where !f.feed.enabled { try await Task.sleep(for: .milliseconds(20)) }
    await f.tick(1)
    #expect(f.deliveries == [.reload])
    f.installed = WidgetVisibility.active([.systemSmall], [hidden, other])
    await f.tick(2, rpm: 3000)
    let checks = f.checks
    for i in 3...3602 { await f.tick(Double(i), rpm: 4000) }
    #expect(f.checks == checks && !f.feed.enabled && f.deliveries.count == 1)
    f.feed.stop()
    f.feed.start()
    for _ in 0..<50 where f.checks == checks { try await Task.sleep(for: .milliseconds(20)) }
    await f.tick(3603)
    #expect(!f.feed.enabled && f.deliveries.count == 1)
    f.installed = WidgetVisibility.active([.systemSmall], [visible, other])
    f.feed.timelineRequested()
    for _ in 0..<100 where !f.feed.enabled { try await Task.sleep(for: .milliseconds(20)) }
    await f.tick(3604)
    #expect(f.deliveries == [.reload, .reload])
}

@Test func readdedSmallWidgetSurvivesOneHiddenPredecessorUntilRemoved() {
    typealias Tile = WidgetVisibility.Tile
    let staleSmall = Tile(family: .systemSmall, visible: false, name: nil)
    let staleMedium = Tile(family: .systemMedium, visible: false, name: nil)
    let unrelated = Tile(family: .systemMedium, visible: true, name: nil)
    let newSmall = Tile(family: .systemSmall, visible: true, name: nil)
    let families: [WidgetFamily] = [.systemSmall, .systemMedium, .systemSmall]
    #expect(WidgetVisibility.active(families, [staleSmall, staleMedium, unrelated, newSmall]))
    #expect(!WidgetVisibility.active(families, [staleSmall, staleMedium, unrelated, staleSmall]))
    #expect(!WidgetVisibility.active(families, [staleSmall, staleMedium, unrelated, staleSmall, newSmall]))
}

@MainActor @Test func cachedGalleryPlacementStartsWithoutTimelineAndStopsOnRemoval() async throws {
    let f = FeedFixture()
    f.feed.start()
    defer { f.feed.stop() }
    for _ in 0..<50 where f.checks == 0 { try await Task.sleep(for: .milliseconds(20)) }
    #expect(f.checks == 1)
    for _ in 0..<4 { f.feed.galleryRequested() }
    try await Task.sleep(for: .milliseconds(1400))
    #expect(!f.feed.enabled && f.deliveries.isEmpty)
    f.installed = true
    for _ in 0..<160 where !f.feed.enabled { try await Task.sleep(for: .milliseconds(25)) }
    await f.tick(1)
    #expect(f.feed.enabled && f.deliveries == [.reload])
    f.installed = false
    await f.tick(2, rpm: 3000)
    let atRemoval = f.checks
    try await Task.sleep(for: .milliseconds(2200))
    #expect(!f.feed.enabled && f.checks == atRemoval)
}

@MainActor @Test func browsingGalleryAloneHasBoundedChecksAndNeverPublishes() async throws {
    var checks = 0
    let feed = DesktopPublisher(galleryDelays: [.milliseconds(50), .milliseconds(50)], configured: {
        await MainActor.run { checks += 1 }
        return false
    }, deliver: { _, _ in Issue.record("Preview triggered publication") })
    feed.start()
    defer { feed.stop() }
    for _ in 0..<50 where checks == 0 { try await Task.sleep(for: .milliseconds(20)) }
    for _ in 0..<8 { feed.galleryRequested() }
    try await Task.sleep(for: .milliseconds(500))
    #expect(checks == 3 && !feed.enabled)
    feed.galleryRequested()
    feed.stop()
    try await Task.sleep(for: .milliseconds(150))
    #expect(checks == 3)
}
