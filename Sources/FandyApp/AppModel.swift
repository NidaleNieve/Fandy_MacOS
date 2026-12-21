import SwiftUI
import AppKit
import FandyCore
import FandyHardware
import os
import ServiceManagement

struct IntelProfileSession {
    private(set) var testCompleted = false
    private(set) var enabled = false

    mutating func finishTest(active: Bool) { testCompleted = active }
    mutating func enable(automatic: Bool) -> Bool {
        guard testCompleted && automatic else { return false }
        enabled = true
        return true
    }
    mutating func reset() { self = Self() }
}

@MainActor @Observable final class AppModel {
    var updates: UpdateController?
    private(set) var preparingUpdate = false
    private var updatePrepared = false
    private var helperRefreshAttempted = false
    private var helperReconnectAttempted = false
    private var refreshingHelper = false
    var profiles: [Profile]
    var automation: AutomationConfiguration
    var manualIntent: ActivationIntent?
    var temporaryFanSpeedProfile: Profile?
    var activationDeadline: Double?
    var watchedProcessName: String?
    var awaitingApplicationID: String?
    var watchedApplications: [ProfileApplication] = []
    var watchedApplicationsHaveRun = false
    var previousDefaultProfileID = "system"
    private var defaultSelectionRevision: UInt64 = 0
    var defaultResumeBlocked = false
    var helperSetupStatus: SMAppService.Status = .notRegistered
    private(set) var helperSetupInitializing = false
    var helperTransitions: [FanTransition] = []
    var helperInterface: HelperFanInterface?
    var helperRestoration: RestorationReport?
    var helperBootstrap: HelperBootstrapStatus?
    var helperConnectionFailureCode: String?
    var helperSetupError: String?
    var helperInstallationIssue: String?
    let helperRegistrationStatus: @MainActor () -> SMAppService.Status
    var scheduledPeriodID: UUID?
    var blockedScheduleID: UUID?
    var scheduleReview: ScheduleReview?
    var sensorMenu = SensorMenuModel()
    var shortcutErrors: [String: String] = [:]
    let wallClock: @Sendable () -> Date
    private(set) var runningApplicationIDs: Set<String> = []
    var observedApplicationInstances: Set<String>?
    var pendingApplicationLaunches: Set<String> = []
    private var applicationCatalogRefreshedAt = -Double.infinity
    private(set) var runningApplications: [RunningProcess] = []
    let applicationCatalog: (@MainActor () -> [RunningProcess])?
    var isQuitting: Bool { quitting }
    func clockNow() -> Double { clock() }
    let editorPresentation = EditorPresentationState()
    var editorSelection = "system-plus"
    var machine = ControlMachine()
    var snapshot: HardwareSnapshot?
    var issues: [String]
    var scenario: MockScenario = .comfortableSchool
    private(set) var simulation = false
    private var requestedSimulation: Bool
    private(set) var helperHealth: HelperHealth = .unavailable
    private var controlBlocker: FanControlBlocker?
    var observedControlBlocker: FanControlBlocker? { helperHealth == .monitoring && !simulation ? controlBlocker : nil }
    private(set) var capabilities: HardwareCapabilities
    let deviceIdentity: DeviceIdentity
    private let usesRuntimeCapabilities: Bool
    @ObservationIgnored private var capabilityCache: RuntimeCapabilityCache
    var helperFailure: HelperFailure?
    var helperDiagnostic: HelperDiagnosticReport?
    var observedHelperBuild: String?
    var installationObservation: InstallationObservation?
    var helperInstallationSupported: Bool { capabilities.canRestore || DeviceRegistry.canInstallHelper(identity: deviceIdentity) }
    var busy = false
    var renameRequest: ProfileRenameRequest?
    var draftError: String?
    var curveInput: CurveInput = .chip
    var hardwareError: String?
    var tickCount = 0
    private(set) var powerTransitionCount: UInt64 = 0
    private let mock = MockBackend()
    private let client: any PrivilegedFanClient
    private let helperAvailabilityProbe: (@MainActor () -> Bool)?
    private func helperAvailable() -> Bool { helperAvailabilityProbe?() ?? (helperSetupStatus == .enabled) }
    private let clock: @Sendable () -> Double
    private var lifecycleToken = UUID()
    private var hardware: (any TemperatureSensorProvider)?
    private let injectedProvider: (any TemperatureSensorProvider)?
    private var loop: Task<Void, Never>?
    private var pendingSave: Task<Void, Never>?
    private let store: ProfileStore
    private let persistence: ProfilePersistence
    private var saveRevision: UInt64 = 0
    private var collectionTask: Task<Void, Never>?
    private(set) var savingCollection = false
    private(set) var unsavedChanges = false
    private(set) var saveError: String?
    let editorHistory = UndoManager()
    private var groupedOriginal: Profile?
    private var failedConfiguration: (profiles: [Profile], automation: AutomationConfiguration, selection: String, restore: Bool)?
    private var failedCollection: (profiles: [Profile], selection: String)?
    private var historyRevision: UInt64 = 0
    var canUndo: Bool { _ = historyRevision; return editorHistory.canUndo }
    var canRedo: Bool { _ = historyRevision; return editorHistory.canRedo }
    private let diagnostics: RotatingDiagnostics?
    private let logger = Logger(subsystem: FandyIdentity.logSubsystem, category: "controller")
    private var sleepObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private(set) var powerLifecycle: PowerLifecycle = .awake
    private var sleepResumeProfileID: String?
    private var sleepWasScheduled = false
    private var sleepHadManualIntent = false
    private var sleepResumeBlocked = false
    private var sleepPollingWasRunning = false
    private let powerCenter: NotificationCenter
    private var freshness = SensorFreshnessMonitor()
    private var quitting = false
    private var terminationReady = false
    var canTerminate: Bool { terminationReady }
    func stop() {
        loop?.cancel(); loop = nil
        if let sleepObserver { powerCenter.removeObserver(sleepObserver) }
        if let wakeObserver { powerCenter.removeObserver(wakeObserver) }
        sleepObserver = nil; wakeObserver = nil
    }
    init(storeURL: URL? = nil, autoStart: Bool = true, simulation: Bool = false, startInSystem: Bool = false,
         provider: (any TemperatureSensorProvider)? = nil, client: (any PrivilegedFanClient)? = nil,
         capabilities: HardwareCapabilities? = nil, helperAvailable: (@MainActor () -> Bool)? = nil,
         helperRegistrationStatus: (@MainActor () -> SMAppService.Status)? = nil,
         deviceIdentity: DeviceIdentity = .current,
         powerCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
         wallClock: @escaping @Sendable () -> Date = { Date() },
         applicationCatalog: (@MainActor () -> [RunningProcess])? = nil,
         clock: @escaping @Sendable () -> Double = { ProcessInfo.processInfo.systemUptime }) {
        self.simulation = simulation; self.requestedSimulation = simulation; self.injectedProvider = provider; self.hardware = provider
        self.client = client ?? FanXPCClient(); self.helperAvailabilityProbe = helperAvailable
        if let helperRegistrationStatus { self.helperRegistrationStatus = helperRegistrationStatus }
        else if let helperAvailable { self.helperRegistrationStatus = { helperAvailable() ? .enabled : .notRegistered } }
        else { self.helperRegistrationStatus = { HelperManager.service.status } }
        self.deviceIdentity = deviceIdentity; self.usesRuntimeCapabilities = capabilities == nil
        self.capabilityCache = RuntimeCapabilityCache(identity: deviceIdentity)
        let initialCapabilities = capabilities ?? DeviceRegistry.declaredCapabilities(identity: deviceIdentity)
        self.capabilities = initialCapabilities
        self.machine = ControlMachine(chipPolicy: simulation ? .cpuGPU : initialCapabilities.chipPolicy)
        self.clock = clock; self.wallClock = wallClock; self.applicationCatalog = applicationCatalog; self.powerCenter = powerCenter
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        store = ProfileStore(url: storeURL ?? root.appendingPathComponent("Fandy/profiles.json"))
        persistence = ProfilePersistence(store: store)
        diagnostics = try? RotatingDiagnostics(directory: (storeURL?.deletingLastPathComponent() ?? root.appendingPathComponent("Fandy")).appendingPathComponent("logs"))
        let loaded = store.load(); profiles = loaded.profiles; issues = loaded.issues; automation = loaded.automation
        defaultResumeBlocked = !issues.isEmpty
        // A one-launch System override leaves the saved default and automation intact.
        if startInSystem { manualIntent = ActivationIntent(profileID: BuiltInProfiles.system.id) }
        helperSetupStatus = autoreleasepool { self.helperRegistrationStatus() }
        helperSetupInitializing = autoStart && !simulation
        // Start in System before resolving saved preferences.
        if autoStart { Task { [weak self] in self?.start() } }
    }
    func canMove(_ direction: Int) -> Bool {
        guard let index = profiles.firstIndex(where: { $0.id == editorSelection }), !profiles[index].bundled else { return false }
        let next = index + direction
        return profiles.indices.contains(next) && !profiles[next].bundled
    }
    func eligibility(_ profile: Profile) -> ProfileEligibility {
        ProfileEligibility.evaluate(profile, capabilities: capabilities, helper: helperHealth, snapshot: snapshot,
            now: clock(), helperBlocker: observedControlBlocker?.message)
    }
    private(set) var intelSession = IntelProfileSession()
    var canEnableIntelProfiles: Bool {
        !simulation && deviceIdentity.family == .intel && deviceIdentity.supportedNotebook &&
        !intelTesting && intelSession.testCompleted && capabilities.stage == .qualifiedControl &&
        machine.state == .system && helperHealth == .controlReady && snapshot?.appleOwnershipObserved == true
    }

    func setIntelProfiles(_ enabled: Bool) {
        guard let native = client as? FanXPCClient else { return }
        if enabled {
            let ready = canEnableIntelProfiles
            guard ready, intelSession.enable(automatic: ready) else { return }
            native.intelProfilesEnabled = true
        } else {
            native.intelProfilesEnabled = false
            intelSession.reset()
            if machine.selected.kind != .system { select("system") }
        }
    }

    private(set) var intelTesting = false
    private var trialTimeout: Task<Void, Never>?
    func setIntelTesting(_ enabled: Bool) {
        guard !simulation, deviceIdentity.family == .intel, deviceIdentity.supportedNotebook,
              let native = client as? FanXPCClient else { return }
        if enabled {
            guard machine.state == .system, !intelTesting, !intelSession.enabled, capabilities.canControl,
                  helperHealth == .controlReady else { return }
            intelSession.reset()
            intelTesting = true
            native.intelTrialArmed = true
            select("max", manual: false)
            guard machine.selected.kind == .maximum else {
                intelTesting = false; native.intelTrialArmed = false; return
            }
            trialTimeout = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
                guard let self, self.intelTesting else { return }
                self.intelSession.finishTest(active: self.machine.state == .customActive && self.machine.selected.kind == .maximum)
                self.setIntelTesting(false)
            }
        } else {
            trialTimeout?.cancel(); trialTimeout = nil
            native.intelTrialArmed = false
            intelTesting = false
            if machine.selected.kind != .system { select("system") }
        }
    }
    func canActivate(_ profile: Profile) -> Bool {
        if !simulation && !deviceIdentity.appleSilicon && profile.kind != .system {
            guard intelSession.enabled || (intelTesting && profile.kind == .maximum) else { return false }
        }
        if preparingUpdate || refreshingHelper || (powerLifecycle != .awake && profile.kind != .system) { return false }
        if profile.kind != .system && (helperSetupInitializing || needsHelperSetup || (!simulation && helperInstallationIssue != nil)) { return false }
        if simulation || profile.kind == .system { return true }
        if capabilities.permits(profile), !helperAvailable(), let snapshot,
           (try? snapshot.validate(now: clock(), required: profile.requiredSensors(chipPolicy: capabilities.chipPolicy))) != nil { return true }
        return eligibility(profile).allowed
    }
    func observePower() {
        guard !quitting else { return }
        if sleepObserver == nil {
            sleepObserver = powerCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in Task { @MainActor in await self?.systemWillSleep() } }
        }
        if wakeObserver == nil {
            wakeObserver = powerCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in Task { @MainActor in await self?.systemDidWake() } }
        }
    }
    func start() {
        guard loop == nil, !quitting, powerLifecycle == .awake else { return }
        refreshHelperSetup(); observePower(); configureLogin()
        helperSetupInitializing = !simulation
        loop = Task { [weak self] in
            if let self {
                defer { self.refreshHelperSetup(); self.helperSetupInitializing = false }
                if !self.simulation, let native = self.client as? FanXPCClient,
                   Bundle.main.bundleIdentifier == FandyIdentity.appIdentifier {
                    do { try await HelperManager.migrateLegacyService(client: native) }
                    catch {
                        if let installation = error as? HelperInstallationError { self.recordHelperInstallationFailure(installation) }
                        else { self.helperSetupError = "Fan helper migration failed."; self.helperConnectionFailureCode = "migration_failed" }
                    }
                    guard !Task.isCancelled, !self.quitting else { return }
                    self.prepareHelperSetup()
                }
                // Handback is verified before startup UI interprets registration.
                if !self.simulation, self.capabilities.canRestore, self.helperAvailable() {
                    if let effect = try? self.machine.select(BuiltInProfiles.system) { await self.execute(effect) }
                }
            }
            await self?.pollUntilCancelled()
        }
    }
    private func pollUntilCancelled() async {
        var nextMenuRefresh = ContinuousClock.now
        while !Task.isCancelled && !quitting {
            let started = ContinuousClock.now
            let previous = machine.percent
            // Menu choices can trigger separate SMC and HID reads. Keep those at 1 Hz.
            let refreshMenu = started >= nextMenuRefresh
            if refreshMenu { nextMenuRefresh = started.advanced(by: .seconds(1)) }
            await tick(refreshMenu: refreshMenu)
            let delay: Duration
            if needsFasterPolling(previous: previous) {
                // Include status and target latency, but never burst to catch up after a slow transaction.
                delay = max(.milliseconds(250), .milliseconds(500) - started.duration(to: .now))
            } else {
                delay = .seconds(1)
            }
            do { try await Task.sleep(for: delay) } catch { break }
        }
    }
    private func needsFasterPolling(previous: Double) -> Bool {
        guard !simulation, helperHealth == .controlReady, machine.selected.kind == .custom,
              !machine.automaticAtIdle else { return false }
        if machine.state == .initializingCustom { return true }
        guard machine.state == .customActive, let demand = machine.lastDemand else { return false }
        // Catch the start of a smoothed rise, then follow actual changes through the ramp.
        return demand.profilePercent > machine.percent + 1 || abs(previous - machine.percent) >= 0.5
    }
    /// Temporary speed uses the normal controller but is never saved as a profile.
    var isCustomFanSpeedActive: Bool {
        temporaryFanSpeedProfile?.id == machine.selected.id && machine.state != .fault
    }
    var canActivateCustomFanSpeed: Bool {
        !isQuitting && !preparingUpdate && !savingCollection && !needsHelperSetup &&
            canActivate(Profile(name: "Custom Fan Speed", curves: [], floor: 30, chipSources: [], fanResponse: 1))
    }
    func activationProfile(_ id: String) -> Profile? {
        if let temporaryFanSpeedProfile, temporaryFanSpeedProfile.id == id { return temporaryFanSpeedProfile }
        return profiles.first { $0.id == id }
    }
    private var persistedSelectionID: String {
        profiles.contains { $0.id == machine.selected.id } ? machine.selected.id : automation.preferences.defaultProfileID
    }
    @discardableResult func activateCustomFanSpeed(percent: Double, seconds: Double?) -> Bool {
        guard percent.isFinite, (0...100).contains(percent),
              seconds.map({ $0.isFinite && $0 > 0 && $0 <= 31 * 86400 }) ?? true else {
            draftError = "Enter a speed from 0–100% and a duration up to 31 days."; return false
        }
        guard canActivateCustomFanSpeed else {
            draftError = "Fan control is unavailable. Check helper status and required readings."; return false
        }
        let profile = Profile(name: "Custom Fan Speed", curves: [], floor: percent, chipSources: [], fanResponse: 1)
        do {
            let effect = try machine.select(profile)
            lifecycleToken = UUID()
            clearActivation(); blockedScheduleID = nil
            temporaryFanSpeedProfile = profile
            manualIntent = ActivationIntent(profileID: profile.id, limit: seconds.map { .deadline(wallClock().addingTimeInterval($0)) } ?? .forever)
            activationDeadline = seconds.map { clockNow() + $0 }
            setPreferences {
                $0.customFanSpeedIndefinite = seconds == nil
                if let seconds { $0.customFanSpeedDurationMinutes = Int(ceil(seconds / 60)) }
            }
            draftError = nil
            logger.notice("Temporary fan speed activated")
            Task { await execute(effect) }
            return true
        } catch { draftError = error.localizedDescription; return false }
    }
    /// Slider edits preserve expiry. Only a completed duration edit restarts it.
    @discardableResult func updateCustomFanSpeed(percent: Double, initialSeconds: Double? = nil) -> Bool {
        guard percent.isFinite, (0...100).contains(percent) else { draftError = "Enter a speed from 0–100%."; return false }
        guard isCustomFanSpeedActive else {
            let duration = initialSeconds ?? (automation.preferences.customFanSpeedIndefinite ? nil : Double(automation.preferences.customFanSpeedDurationMinutes) * 60)
            return activateCustomFanSpeed(percent: percent, seconds: duration)
        }
        guard canActivateCustomFanSpeed else { draftError = "Fan control is unavailable. Check helper status and required readings."; return false }
        do {
            try machine.updateFixedSpeed(percent)
            temporaryFanSpeedProfile = machine.selected; draftError = nil
            return true
        } catch { draftError = error.localizedDescription; return false }
    }
    /// Save the duration choice; retime an active temporary selection.
    @discardableResult func setCustomFanSpeedDuration(minutes: Int) -> Bool {
        guard (1...44_640).contains(minutes) else { draftError = "Enter a positive duration up to 31 days."; return false }
        return setCustomFanSpeedLimit(seconds: Double(minutes) * 60)
    }
    /// Nil means until changed; helper leases still require heartbeats.
    @discardableResult func setCustomFanSpeedLimit(seconds: Double?) -> Bool {
        guard seconds.map({ $0.isFinite && $0 > 0 && $0 <= 31 * 86400 }) ?? true else {
            draftError = "Enter a positive duration up to 31 days."; return false
        }
        guard !savingCollection, !isQuitting, !preparingUpdate else { return false }
        if isCustomFanSpeedActive {
            guard canSetActivationLimit, canActivate(machine.selected) else { draftError = "Fan control is unavailable."; return false }
            if let seconds { activateFor(seconds: seconds) }
            else if manualIntent?.limit != .forever || !watchedApplications.isEmpty || awaitingApplicationID != nil { activateForever() }
        }
        setPreferences {
            $0.customFanSpeedIndefinite = seconds == nil
            if let seconds { $0.customFanSpeedDurationMinutes = Int(ceil(seconds / 60)) }
        }
        return draftError == nil && automation.preferences.customFanSpeedIndefinite == (seconds == nil)
    }
    func select(_ id: String, manual: Bool = true) {
        if !simulation { refreshHelperSetup() }
        guard let profile = activationProfile(id) else { return }
        if intelTesting && profile.kind == .system {
            (client as? FanXPCClient)?.intelTrialArmed = false
            trialTimeout?.cancel(); trialTimeout = nil; intelTesting = false
        }
        if !simulation && profile.kind != .system && needsHelperSetup { return }
        if !canActivate(profile) { hardwareError = eligibility(profile).reason; return }
        if manual && profile == machine.selected && (machine.state == .customActive || machine.state == .initializingCustom) { applyActivationDefault(profile); return }
        if manual, automation.activationDefaults[profile.id]?.kind == .application { refreshApplicationAvailability(force: true) }
        lifecycleToken = UUID(); requestedSimulation = simulation
        do {
            if !simulation && profile.kind != .system && !helperAvailable() {
                try HelperManager.install()
                guard HelperManager.installed else {
                    hardwareError = "Enable Fandy in Login Items & Extensions, then select the profile."
                    return
                }
            }
            let effect = try machine.select(profile)
            if manual {
                if profile.kind == .system && powerLifecycle != .awake {
                    sleepResumeProfileID = profile.id
                    sleepWasScheduled = false
                    sleepHadManualIntent = false
                }
                applyActivationDefault(profile)
            }
            logger.notice("Profile changed to \(profile.name, privacy: .public)")
            Task { await execute(effect) }
        } catch { draftError = error.localizedDescription }
    }
    func refreshApplicationAvailability(force: Bool = false, configuration: AutomationConfiguration? = nil) {
        let rules = configuration ?? automation
        guard force || (rules.activationDefaults.values.contains { $0.kind == .application || $0.launchWhenOpened } && clock() - applicationCatalogRefreshedAt >= 1) else { return }
        let needsProcesses = rules.activationDefaults.values.contains { $0.applications.contains { $0.kind == .process } } || watchedApplications.contains { $0.kind == .process }
        let running = autoreleasepool {
            // The native scan already checked each start time; only injected catalogs need it again.
            applicationCatalog.map { $0().filter { ProcessCatalog.isRunning(pid: $0.pid, launched: $0.launched) } }
                ?? ProcessCatalog.list(includeHelpers: needsProcesses, includeIcons: false, sorted: false)
        }
        let instances = Set(running.map { "\($0.pid):\($0.launched.timeIntervalSince1970)" })
        if let previous = observedApplicationInstances {
            for process in running where !previous.contains(process.id) { pendingApplicationLaunches.formUnion(process.activationIdentifiers) }
        }
        observedApplicationInstances = instances
        runningApplications = running
        runningApplicationIDs = running.reduce(into: Set<String>()) { $0.formUnion($1.activationIdentifiers) }
        if !watchedApplications.isEmpty, !runningApplicationIDs.isDisjoint(with: Set(watchedApplications.map(\.matchingIdentifier))) {
            watchedApplicationsHaveRun = true; awaitingApplicationID = nil
        }
        applicationCatalogRefreshedAt = clock()
    }
    func tick(refreshMenu: Bool = true) async {
        guard !busy, !quitting, !preparingUpdate, !refreshingHelper, powerLifecycle == .awake || powerLifecycle == .resuming else { return }
        refreshHelperSetup(); refreshApplicationAvailability(); if powerLifecycle == .awake { expireActivation(); expireScheduledOccurrence() }; let token = lifecycleToken; busy = true; defer { busy = false }
        var restorationReport: RestorationReport?
        var monitoringReading: HardwareSnapshot?
        do {
            if simulation {
                await mock.setScenario(scenario)
                let reading = try await mock.snapshot()
                guard token == lifecycleToken, !quitting else { return }; if powerLifecycle == .awake { expireActivation(); expireScheduledOccurrence() }
                guard token == lifecycleToken else { return }; snapshot = reading
                if let snapshot {
                    if machine.selected.kind != .system { try freshness.check(snapshot, required: machine.selected.requiredSensors(chipPolicy: machine.chipPolicy), now: snapshot.sampledAt) }
                    await stepController(snapshot, now: snapshot.sampledAt)
                }
            } else {
                let reading: HardwareSnapshot
                var observedBlocker: String?
                if helperAvailable() {
                    let status = try await connectedHelperStatus(token: token)
                    guard token == lifecycleToken, !quitting, !preparingUpdate else { return }
                    if client is FanXPCClient, Bundle.main.bundleIdentifier == FandyIdentity.appIdentifier,
                       status.helperBuild != FandyBuild.identifier {
                        guard !helperRefreshAttempted else { throw ControlError.invalidProfile("Fan helper update could not complete. Retry the helper or export diagnostics.") }
                        helperRefreshAttempted = true; refreshingHelper = true; helperHealth = .unavailable
                        defer { refreshingHelper = false }
                        guard let native = client as? FanXPCClient else { throw ControlError.helperUnavailable }
                        try await HelperManager.replace(client: native)
                        guard token == lifecycleToken, !quitting, !preparingUpdate else { return }
                        helperHealth = .unavailable
                        hardwareError = "Updating fan helper…"
                        return
                    }
                    guard token == lifecycleToken, !quitting else { return }
                    helperTransitions = status.transitions ?? []
                    helperInterface = status.fanInterface; helperRestoration = status.restoration
                    helperBootstrap = status.bootstrap
                    helperDiagnostic = status.diagnostic; helperFailure = status.diagnostic?.failure
                    observedHelperBuild = status.helperBuild
                    if usesRuntimeCapabilities, let report = status.deviceReport, let cap = status.capabilities {
                        capabilities = try capabilityCache.resolve(report: report, capabilities: cap)
                    }
                    helperConnectionFailureCode = helperFailure?.kind.rawValue
                    if status.bootstrap?.stage == .failed { if let helperFailure { throw helperFailure }; throw ControlError.helperUnavailable }
                    if status.bootstrap?.stage == .initializing || status.bootstrap?.stage == .restoring {
                        helperHealth = .unavailable; hardwareError = "Starting fan helper…"; return
                    }
                    restorationReport = status.restoration
                    monitoringReading = status.snapshot
                    monitoringReading?.fans = []
                    // Keep failed restoration visible even if telemetry looks automatic.
                    // Observing external manual control while idle must not start a release loop.
                    if capabilities.canRestore && status.restoration?.verified == false {
                        throw ControlError.restorationUnverified
                    }
                    if status.fault == ControlError.thermalPressure.localizedDescription { throw ControlError.thermalPressure }
                    guard let received = status.snapshot else { throw ControlError.helperUnavailable }
                    reading = received
                    observedBlocker = status.recoveryBlocker
                    controlBlocker = FanControlBlocker.evaluate(status: status, reading: reading,
                        canControl: capabilities.canControl, idle: machine.selected.kind == .system)
                    helperHealth = controlBlocker == nil ? .controlReady : .monitoring
                } else {
                    if hardware == nil { hardware = try await Task.detached { try AppleSiliconSensorProvider() }.value }
                    guard let provider = hardware else { throw ControlError.invalidSnapshot }
                    reading = try await provider.snapshot()
                    guard token == lifecycleToken, !quitting else { return }
                    helperHealth = .unavailable
                }
                if powerLifecycle == .awake { expireActivation(); expireScheduledOccurrence() }
                guard token == lifecycleToken else { return }
                if !reading.fans.isEmpty || machine.selected.kind != .system { try reading.validateFans(now: clock()) }
                snapshot = reading
                if capabilities.canRestore && !reading.fans.isEmpty {
                    if machine.selected.kind != .system {
                        if let blocker = observedControlBlocker { throw blocker }
                        guard capabilities.canControl, helperHealth == .controlReady else { throw ControlError.helperUnavailable }
                        try freshness.check(reading, required: machine.selected.requiredSensors(chipPolicy: machine.chipPolicy), now: clock())
                    }
                    await stepController(reading, now: clock())
                }
                hardwareError = observedBlocker ?? (reading.fans.isEmpty ? "Fan interface unavailable; temperature monitoring remains available." : nil)
            }
            tickCount += 1
            if powerLifecycle == .awake { evaluateApplicationLaunches(); evaluateSchedule() }
            if refreshMenu { sensorMenu.scheduleRefresh(selected: automation.preferences.menuSensors, simulation: simulation, snapshot: snapshot) }
            if let snapshot, machine.selected.kind != .system || tickCount % 5 == 0 { diagnostics?.enqueue(profile:machine.selected.name,snapshot:snapshot,control:ControlDiagnostic(machine: machine, snapshot: snapshot), profileID: machine.selected.id) }
        } catch {
            guard token == lifecycleToken, !quitting else { return }
            automationFailed()
            sensorMenu.scheduleRefresh(selected: automation.preferences.menuSensors, simulation: simulation, snapshot: nil)
            if simulation { await execute(machine.fail(error)) }
            else {
                if let failure = error as? HelperFailure { helperFailure = failure; helperConnectionFailureCode = failure.kind.rawValue }
                if let control = error as? ControlError { helperConnectionFailureCode = control == .unauthorized ? "authentication" : control == .helperUnavailable ? "connection_or_backend" : nil }
                hardwareError = helperFailure?.localizedDescription ?? (helperBootstrap?.stage == .failed ? "Fan helper could not start" : error.localizedDescription)
                snapshot = monitoringReading; helperHealth = .fault
                if capabilities.canRestore && helperAvailable() {
                    await execute(machine.observationFailed(error, restoration: restorationReport))
                }
            }
        }
    }
    /// App replacement can leave an enabled service pointing at the old bundle.
    /// Rebind once after confirmed service absence; the new helper restores on startup.
    private func connectedHelperStatus(token: UUID) async throws -> HelperStatus {
        do { return try await client.status() }
        catch let failure as HelperFailure where failure.kind == .serviceUnavailable {
            guard let native = client as? FanXPCClient, Bundle.main.bundleIdentifier == FandyIdentity.appIdentifier,
                  HelperManager.service.status == .enabled, !helperReconnectAttempted,
                  token == lifecycleToken, !quitting, !preparingUpdate else { throw failure }
            // Confirm absence twice; timeout, authentication and startup delays do not permit rebind.
            for delay in [100, 300] {
                try await Task.sleep(for: .milliseconds(delay))
                do { return try await native.status() }
                catch let next as HelperFailure where next.kind == .serviceUnavailable { }
            }
            guard token == lifecycleToken, !quitting, !preparingUpdate else { throw ControlError.staleSession }
            helperReconnectAttempted = true; refreshingHelper = true; helperHealth = .unavailable
            defer { refreshingHelper = false }
            automationFailed()
            await execute(machine.fail(failure))
            try await HelperManager.replace(client: native, allowUnavailable: true)
            throw failure // The next tick independently acknowledges startup restoration.
        }
    }
    func retryApprovedHelper() async {
        guard !quitting, !refreshingHelper, !preparingUpdate, let native = client as? FanXPCClient else { return }
        refreshHelperSetup()
        if shouldPresentHelperApproval { openHelperSetup(); return }
        refreshingHelper = true; helperSetupInitializing = true
        defer { refreshingHelper = false; helperSetupInitializing = false; refreshHelperSetup() }
        lifecycleToken = UUID(); automationFailed()
        do {
            try HelperManager.validateCurrentInstallation()
            try await HelperManager.replace(client: native, allowUnavailable: true,
                bootstrapFailed: helperBootstrap?.stage == .failed && helperBootstrap?.failureCode != "restoration_unverified")
            helperReconnectAttempted = true; helperRefreshAttempted = true
            helperBootstrap = nil; helperSetupError = nil; helperHealth = .unavailable
            hardwareError = "Starting fan helper…"
            _ = try machine.select(BuiltInProfiles.system)
        } catch {
            if let installation = error as? HelperInstallationError { recordHelperInstallationFailure(installation) }
            else { helperSetupError = error.localizedDescription; helperConnectionFailureCode = "retry_failed" }
        }
    }
    private func stepController(_ reading: HardwareSnapshot, now: Double) async {
        let wasCustom = machine.selected.kind != .system
        let effect = machine.step(reading, now: now)
        if wasCustom && machine.selected.kind == .system && machine.fault != nil { automationFailed() }
        await execute(effect)
    }
    private func execute(_ effect: ControlEffect) async {
        if case .apply = effect, preparingUpdate || refreshingHelper || powerLifecycle != .awake { return }
        if case .apply = effect { expireActivation(); expireScheduledOccurrence() }
        let token = lifecycleToken
        switch effect {
        case .restore(let generation), .apply(_, let generation, _, _): guard generation == machine.generation else { return }
        case .none: return
        }
        if !simulation {
            switch effect {
            case .restore(let generation):
                if helperAvailable() && capabilities.canRestore {
                    do { try await client.restoreAutomatic(); guard token == lifecycleToken else { return }; machine.restored(generation:generation,verified:true); hardwareError = nil }
                    catch { guard token == lifecycleToken else { return }; machine.restored(generation:generation,verified:false); hardwareError=error.localizedDescription }
                } else {
                    // Observation-only mode must leave other controllers alone.
                    // Fresh fan readings are required to confirm automatic ownership.
                    do {
                        if hardware == nil { hardware = try await Task.detached { try AppleSiliconSensorProvider() }.value }
                        guard let reading = try await hardware?.snapshot() else { throw ControlError.invalidSnapshot }
                        guard token == lifecycleToken else { return }
                        try reading.validateFans(now: clock())
                        snapshot = reading
                        machine.restored(generation: generation, verified: reading.appleOwnershipObserved)
                        if machine.state == .system { hardwareError = nil }
                    } catch { guard token == lifecycleToken else { return }; machine.restored(generation: generation, verified: false); hardwareError = error.localizedDescription }
                }
            case .apply(let targets,let generation,_,let required):
                guard generation == machine.generation else { return }
                do { try await client.apply(targets,generation:generation,required:required); guard token == lifecycleToken else { return }; machine.applied(generation:generation) }
                catch { guard token == lifecycleToken else { return }; automationFailed(); await execute(machine.fail(error));hardwareError=error.localizedDescription }
            case .none: break
            }
            return
        }
        switch effect {
        case .none: return
        case .restore(let generation):
            do { try await mock.restoreAutomatic(); guard token == lifecycleToken else { return }; machine.restored(generation: generation, verified: true) }
            catch { guard token == lifecycleToken else { return }; machine.restored(generation: generation, verified: false); logger.error("Restoration unverified") }
        case .apply(let targets, let generation, _, _):
            guard generation == machine.generation else { return }
            do { try await mock.apply(targets, generation: generation); guard token == lifecycleToken else { return }; machine.applied(generation: generation) }
            catch { guard token == lifecycleToken else { return }; await execute(machine.fail(error)) }
        }
    }
    func registerConfigurationUndo(profiles previousProfiles: [Profile]? = nil, automation previousAutomation: AutomationConfiguration? = nil, selection previousSelection: String? = nil) {
        let previousProfiles = previousProfiles ?? profiles, previousAutomation = previousAutomation ?? automation, previousSelection = previousSelection ?? editorSelection
        editorHistory.registerUndo(withTarget: self) { target in
            MainActor.assumeIsolated { target.restoreEditorConfiguration(previousProfiles, automation: previousAutomation, selection: previousSelection) }
        }
        editorHistory.setActionName("Edit Profiles"); historyRevision &+= 1
    }
    private func restoreEditorConfiguration(_ next: [Profile], automation config: AutomationConfiguration, selection: String) {
        guard !savingCollection, !quitting else { return }
        var config = config
        // Undo profile edits and automation rules; retain current global settings.
        config.preferences = automation.preferences
        if !next.contains(where: { $0.id == config.preferences.defaultProfileID }) { config.preferences.defaultProfileID = "system" }
        config.preferences.shortcuts = config.preferences.shortcuts.filter { binding in binding.key == "menu" || next.contains { $0.id == binding.key } }
        do {
            try PortableConfiguration(profiles: next, automation: config).validate()
            failedCollection = nil; failedConfiguration = nil
            registerConfigurationUndo()
            let activeID = machine.selected.id
            reconcileApplicationRules(config); profiles = next; automation = config; editorSelection = selection; scheduleReview = nil
            if let replacement = next.first(where: { $0.id == activeID }) {
                if replacement != machine.selected {
                    lifecycleToken = UUID(); let effect = try machine.select(replacement); Task { await execute(effect) }
                }
            } else if !isCustomFanSpeedActive { clearActivation(); select("system") }
            draftError = nil; scheduleSave()
        } catch { draftError = error.localizedDescription }
    }
    func beginEditGroup() {
        guard groupedOriginal == nil, let edited, !edited.protected else { return }
        groupedOriginal = edited; editorHistory.beginUndoGrouping()
    }
    func endEditGroup() {
        guard let original = groupedOriginal else { return }
        if let current = profiles.first(where: { $0.id == original.id }), original != current { registerUndo(original) }
        groupedOriginal = nil; editorHistory.endUndoGrouping(); historyRevision &+= 1
    }
    func resetEditorHistory() {
        if groupedOriginal != nil { groupedOriginal = nil; editorHistory.endUndoGrouping() }
        editorHistory.removeAllActions(); historyRevision &+= 1
    }
    private func registerUndo(_ previous: Profile) {
        editorHistory.registerUndo(withTarget: self) { target in
            MainActor.assumeIsolated { target.update(previous) }
        }
        editorHistory.setActionName("Edit Profile"); historyRevision &+= 1
    }
    func update(_ profile: Profile) {
        guard !savingCollection, !quitting else { return }
        do {
            try profile.validate()
            guard let index = profiles.firstIndex(where: { $0.id == profile.id }) else { return }
            guard profiles[index] != profile else { return }
            failedCollection = nil; failedConfiguration = nil
            if groupedOriginal == nil { registerUndo(profiles[index]) }
            if machine.selected.id == profile.id {
                var renamed = machine.selected; renamed.name = profile.name; renamed.showInMenuBar = profile.showInMenuBar
                if renamed == profile { try machine.updateSelectedName(from: profile) }
                else { lifecycleToken = UUID(); let effect = try machine.select(profile); Task { await execute(effect) } }
            }
            profiles[index] = profile; draftError = nil; scheduleSave()
        } catch { draftError = error.localizedDescription }
    }
    private func commitCollection(_ next: [Profile], selection: String) {
        guard !savingCollection, !quitting else { return }
        failedConfiguration = nil
        savingCollection = true; pendingSave?.cancel(); saveRevision &+= 1
        let revision = saveRevision, active = persistedSelectionID, admittedToken = lifecycleToken, admittedDefaultRevision = defaultSelectionRevision
        collectionTask = Task {
            var resave = false
            defer { savingCollection = false; collectionTask = nil; if resave { scheduleSave() } }
            do {
                var nextAutomation = automation
                let ids = Set(next.map(\.id))
                nextAutomation.periods.removeAll { !ids.contains($0.profileID) }
                nextAutomation.pauses.removeAll { $0.profileID.map { !ids.contains($0) } ?? false }
                nextAutomation.activationDefaults = nextAutomation.activationDefaults.filter { ids.contains($0.key) }
                if !ids.contains(nextAutomation.preferences.defaultProfileID) { nextAutomation.preferences.defaultProfileID = "system" }
                nextAutomation.preferences.shortcuts = nextAutomation.preferences.shortcuts.filter { $0.key == "menu" || ids.contains($0.key) }
                try await persistence.save(next, selection: active, revision: revision, automation: nextAutomation)
                if lifecycleToken != admittedToken || defaultSelectionRevision != admittedDefaultRevision {
                    let latestDefault = automation.preferences.defaultProfileID
                    nextAutomation.preferences.defaultProfileID = ids.contains(latestDefault) ? latestDefault : "system"
                    resave = true
                }
                registerConfigurationUndo(); automation = nextAutomation
                profiles = next; editorSelection = selection
                unsavedChanges = false; saveError = nil; failedCollection = nil
                if !isCustomFanSpeedActive && !next.contains(where: { $0.id == machine.selected.id }) && !quitting { select("system") }
            } catch { failedCollection = (next, selection); saveError = "Profile changes could not be saved." }
        }
    }
    func create() {
        var profile = BuiltInProfiles.systemPlus.duplicated(); profile.name = "Custom Profile"
        commitCollection(profiles + [profile], selection: profile.id)
    }
    func duplicate(_ id: String? = nil) {
        guard let profile = profiles.first(where: { $0.id == (id ?? editorSelection) }) else { return }; let copy = profile.duplicated()
        var config = automation; config.activationDefaults[copy.id] = config.activationDefaults[profile.id]
        commitConfiguration(profiles: profiles + [copy], automation: config, selection: copy.id)
    }
    func delete(_ id: String? = nil) {
        guard let profile = profiles.first(where: { $0.id == (id ?? editorSelection) }), !profile.bundled else { return }
        commitCollection(profiles.filter { $0.id != profile.id }, selection: editorSelection == profile.id ? "system-plus" : editorSelection)
    }
    func reset() {
        guard let original = BuiltInProfiles.all.first(where: { $0.id == editorSelection }), !original.protected else { return }; update(original)
    }
    func move(_ direction: Int) {
        guard canMove(direction), let index = profiles.firstIndex(where: { $0.id == editorSelection }) else { return }
        var next = profiles; next.swapAt(index, index + direction)
        commitCollection(next, selection: editorSelection)
    }
    func importProfiles(_ data: Data) {
        do {
            let imported = try ScheduledProfileInterchange.decode(data, existingCount: profiles.count)
            reviewPeriods(imported.periods, pauses: imported.pauses, profiles: imported.profiles, replacing: imported.replacements, defaults: imported.activationDefaults)
        } catch { draftError = "Import rejected: \(error.localizedDescription)" }
    }
    func commitConfiguration(profiles next: [Profile], automation nextAutomation: AutomationConfiguration, selection: String, restore: Bool = false) {
        guard !savingCollection, !quitting else { return }
        do { try PortableConfiguration(profiles: next, automation: nextAutomation).validate() }
        catch { draftError = error.localizedDescription; return }
        failedCollection = nil; failedConfiguration = nil
        savingCollection = true; pendingSave?.cancel(); saveRevision &+= 1
        let revision = saveRevision, admittedToken = lifecycleToken, admittedDefaultRevision = defaultSelectionRevision
        collectionTask = Task {
            var resave = false
            defer { savingCollection = false; collectionTask = nil; if resave { scheduleSave() } }
            do {
                try await persistence.save(next, selection: "system", revision: revision, automation: nextAutomation)
                var publishedAutomation = nextAutomation
                if lifecycleToken != admittedToken || defaultSelectionRevision != admittedDefaultRevision {
                    let latestDefault = automation.preferences.defaultProfileID
                    publishedAutomation.preferences.defaultProfileID = next.contains { $0.id == latestDefault } ? latestDefault : "system"
                    resave = true
                }
                if restore && lifecycleToken == admittedToken { clearActivation(); blockedScheduleID = nil; select("system", manual: false) }
                else if !isCustomFanSpeedActive && !next.contains(where: { $0.id == machine.selected.id }) {
                    clearActivation(); select("system")
                }
                else if let replacement = next.first(where: { $0.id == machine.selected.id }), replacement != machine.selected {
                    // Replacing a definition must preserve its active duration or process watch.
                    lifecycleToken = UUID()
                    do { let effect = try machine.select(replacement); Task { await execute(effect) } }
                    catch { automationFailed(); await execute(machine.fail(error)) }
                }
                reconcileApplicationRules(publishedAutomation); registerConfigurationUndo(); profiles = next; automation = publishedAutomation; editorSelection = selection
                unsavedChanges = false; saveError = nil; configureLogin()
            } catch {
                var retryAutomation = nextAutomation
                if defaultSelectionRevision != admittedDefaultRevision {
                    let latestDefault = automation.preferences.defaultProfileID
                    retryAutomation.preferences.defaultProfileID = next.contains { $0.id == latestDefault } ? latestDefault : "system"
                }
                failedConfiguration = (next, retryAutomation, selection, restore)
                saveError = "Configuration was not changed: storage failed. Retry when storage is available."
            }
        }
    }
    func setSimulation(_ enabled: Bool) {
        guard enabled != requestedSimulation, !quitting else { return }
        if intelTesting { setIntelTesting(false) }
        if intelSession.testCompleted { setIntelProfiles(false) }
        clearActivation(); blockedScheduleID = nil
        requestedSimulation = enabled; lifecycleToken = UUID(); let token = lifecycleToken
        Task {
            guard token == lifecycleToken, enabled != simulation else { return }
            defer { if token == lifecycleToken { requestedSimulation = simulation } }
            if !simulation && capabilities.canRestore {
                await execute(machine.fail(ControlError.invalidProfile("Backend changed; System selected.")))
                guard token == lifecycleToken, machine.state == .system else { return }
            } else if simulation {
                await execute(machine.fail(ControlError.invalidProfile("Backend changed; System selected.")))
                guard token == lifecycleToken else { return }
            }
            machine = ControlMachine(chipPolicy: enabled ? .cpuGPU : capabilities.chipPolicy)
            simulation = enabled; snapshot = nil; hardware = injectedProvider
            freshness = SensorFreshnessMonitor(); hardwareError = nil; helperHealth = .unavailable
            await tick()
        }
    }
    func systemWillSleep() async {
        guard powerLifecycle == .awake || powerLifecycle == .resuming else { return }
        if intelTesting { setIntelTesting(false) }
        if intelSession.testCompleted { setIntelProfiles(false) }
        if powerLifecycle == .awake { sleepResumeProfileID = machine.selected.id; sleepWasScheduled = scheduledPeriodID != nil; sleepHadManualIntent = manualIntent != nil; sleepResumeBlocked = machine.fault != nil || (defaultResumeBlocked && machine.selected.kind == .system) }
        powerLifecycle = .suspending; powerTransitionCount &+= 1
        diagnostics?.flush()
        sleepPollingWasRunning = sleepPollingWasRunning || loop != nil
        loop?.cancel(); loop = nil
        lifecycleToken = UUID(); let token = lifecycleToken
        observedApplicationInstances = nil; pendingApplicationLaunches.removeAll()
        defaultResumeBlocked = true
        let automaticWasObserved = snapshot?.appleOwnershipObserved == true
        snapshot = nil; hardware = injectedProvider; freshness = SensorFreshnessMonitor()
        updates?.synchronize()
        if let effect = try? machine.select(BuiltInProfiles.system) {
            if !simulation && !capabilities.canRestore { machine.restored(generation: machine.generation, verified: automaticWasObserved) }
            else { await execute(effect) }
        }
        guard token == lifecycleToken else { return }
        powerLifecycle = .suspended
    }
    func systemDidWake() async {
        guard powerLifecycle == .suspended || powerLifecycle == .suspending else { return }
        powerLifecycle = .resuming; lifecycleToken = UUID(); let token = lifecycleToken
        let transition = powerTransitionCount
        defer {
            // A newer selection revokes this wake's work, but cannot leave polling suspended.
            // A further sleep owns its own transition and must stay suspended.
            if transition == powerTransitionCount {
                powerLifecycle = .awake
                sleepResumeProfileID = nil; sleepWasScheduled = false; sleepHadManualIntent = false; sleepResumeBlocked = false
                updates?.synchronize()
                if sleepPollingWasRunning && !quitting && loop == nil { loop = Task { [weak self] in await self?.pollUntilCancelled() } }
                sleepPollingWasRunning = false
            }
        }
        snapshot = nil; hardware = injectedProvider; freshness = SensorFreshnessMonitor()
        observedApplicationInstances = nil; pendingApplicationLaunches.removeAll()
        if let effect = try? machine.select(BuiltInProfiles.system) { await execute(effect) }
        guard token == lifecycleToken else { return }
        // Bound the wait for a pre-sleep read to unwind; its reply cannot establish wake readiness.
        let readinessDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while busy && ContinuousClock.now < readinessDeadline {
            try? await Task.sleep(for: .milliseconds(10))
            guard token == lifecycleToken, !quitting else { return }
        }
        await tick()
        guard token == lifecycleToken else { return }
        refreshApplicationAvailability(force: true)
        if case .deadline(let date) = manualIntent?.limit { activationDeadline = clockNow() + max(0, date.timeIntervalSince(wallClock())) }
        expireActivation()
        let occurrence = ScheduleEngine.active(in: automation, at: wallClock())
        let activeSchedule = occurrence?.id == blockedScheduleID ? nil : occurrence
        let fallback = sleepWasScheduled || (sleepHadManualIntent && manualIntent == nil) ? resumableDefaultID : sleepResumeProfileID
        let desired = sleepResumeBlocked ? "system" : (manualIntent?.profileID ?? activeSchedule?.profileID ?? fallback ?? "system")
        let profile = activationProfile(desired) ?? BuiltInProfiles.system
        let now = simulation ? snapshot?.sampledAt ?? clock() : clock()
        let readingsValid = snapshot.map { (try? $0.validate(now: now, required: profile.kind == .system ? [] : profile.requiredSensors(chipPolicy: machine.chipPolicy))) != nil } ?? false
        let ready = machine.state == .system && readingsValid && (simulation || (ownership == .appleObserved && (profile.kind == .system || helperHealth == .controlReady)))
        powerLifecycle = .awake
        if ready {
            defaultResumeBlocked = sleepResumeBlocked
            if manualIntent == nil { scheduledPeriodID = activeSchedule?.id }
            select(profile.id, manual: false)
        } else {
            clearActivation(); defaultResumeBlocked = true
            hardwareError = hardwareError ?? "Could not resume cooling after wake; macOS control retained."
        }
    }
    // Reset hook for diagnostics; native notifications use the async sleep/wake methods.
    func powerTransition() {
        if intelTesting { setIntelTesting(false) }
        if intelSession.testCompleted { setIntelProfiles(false) }
        observedApplicationInstances = nil; pendingApplicationLaunches.removeAll()
        defaultResumeBlocked = true
        clearActivation(); blockedScheduleID = nil
        powerTransitionCount &+= 1
        requestedSimulation = simulation
        lifecycleToken = UUID(); let token = lifecycleToken
        snapshot = nil; hardware = injectedProvider; freshness = SensorFreshnessMonitor(); helperHealth = .unavailable
        if simulation || capabilities.canRestore {
            let effect = machine.sleep()
            Task { guard token == lifecycleToken else { return }; await execute(effect) }
        } else { machine = ControlMachine(chipPolicy: simulation ? .cpuGPU : capabilities.chipPolicy); hardwareError = nil }
    }
    func simulateRestart() { Task { await mock.helperRestart(); await execute(machine.fail(ControlError.helperUnavailable)) } }
    func quit() {
        guard !quitting else { return }
        Task {
            if updates?.installationPending == true {
                guard await updates?.prepareInstallation() == true else { return }
            }
            guard !quitting else { return }
            beginTermination(); await finishTermination(); NSApp.terminate(nil)
        }
    }
    func prepareForTermination() async {
        guard !quitting else { return }
        beginTermination(); await finishTermination()
    }
    private func beginTermination() {
        clearActivation(); lifecycleToken = UUID(); quitting = true; stop(); pendingSave?.cancel()
    }
    func waitForCollection() async { await collectionTask?.value }
    private func finishTermination() async {
        if !updatePrepared && (simulation || capabilities.canRestore) { await execute(machine.fail(ControlError.invalidProfile("App quit"))) }
        await waitForCollection()
        await saveLatest()
        diagnostics?.flush()
        // The watchdog handles any control lease left after a failed quit-time release.
        terminationReady = true
    }
    /// Sparkle may replace the embedded service only after acknowledged handback.
    func prepareForUpdate() async throws {
        refreshHelperSetup()
        guard powerLifecycle == .awake else { throw ControlError.helperUnavailable }
        if updatePrepared { return }
        preparingUpdate = true; lifecycleToken = UUID(); stop()
        defaultResumeBlocked = true; clearActivation()
        do {
            if !simulation, helperAvailable() {
                // Record the outstanding release independently of how XPC fails.
                _ = try machine.select(BuiltInProfiles.system)
                let releaseGeneration = machine.generation
                try await client.restoreAutomatic()
                let status = try await client.status()
                guard machine.generation == releaseGeneration, machine.state == .restoringSystem else {
                    throw ControlError.staleSession
                }
                guard status.automaticVerified, status.restoration?.verified == true else {
                    throw ControlError.restorationUnverified
                }
                machine.restored(generation: releaseGeneration, verified: true)
            } else if !simulation, machine.state != .system {
                throw ControlError.restorationUnverified
            }
            await waitForCollection(); pendingSave?.cancel(); await saveLatest(); diagnostics?.flush()
            guard saveError == nil else { throw ControlError.invalidProfile("Save changes before updating.") }
            if client is FanXPCClient, Bundle.main.bundleIdentifier == FandyIdentity.appIdentifier,
               HelperManager.service.status != .notRegistered && HelperManager.service.status != .notFound {
                try await HelperManager.unregisterService()
                (client as? FanXPCClient)?.disconnectForRecoveryTest()
            }
            machine = ControlMachine(chipPolicy: machine.chipPolicy)
            helperHealth = .unavailable; updatePrepared = true
        } catch {
            preparingUpdate = false; hardwareError = "Update paused: fan handback or helper removal could not be verified."
            // A retry must not mistake a failed release for a verified System state.
            if machine.state != .system { _ = machine.fail(error) }
            start()
            throw error
        }
    }
    func resumeAfterCancelledUpdate() {
        guard updatePrepared, !quitting else { return }
        updatePrepared = false
        preparingUpdate = false
        start()
    }

    func discardFailedConfiguration() { failedConfiguration = nil }
    private func scheduleSave() {
        unsavedChanges = true; pendingSave?.cancel()
        pendingSave = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            await self?.saveLatest()
        }
    }
    func saveDefaultPreference() {
        defaultSelectionRevision &+= 1
        if var failed = failedConfiguration {
            let selected = automation.preferences.defaultProfileID
            failed.automation.preferences.defaultProfileID = failed.profiles.contains { $0.id == selected } ? selected : "system"
            failedConfiguration = failed
        }
        save()
    }
    func save() {
        if let failed = failedConfiguration { commitConfiguration(profiles: failed.profiles, automation: failed.automation, selection: failed.selection, restore: failed.restore) }
        else if let failed = failedCollection { commitCollection(failed.profiles, selection: failed.selection) }
        else { Task { await saveLatest() } }
    }
    private func saveLatest() async {
        guard !savingCollection else { return }
        saveRevision &+= 1
        let revision = saveRevision, current = profiles, selection = persistedSelectionID, config = automation
        do {
            try await persistence.save(current, selection: selection, revision: revision, automation: config)
            guard revision == saveRevision, current == profiles, config == automation else { return }
            unsavedChanges = false; saveError = nil
        } catch {
            guard revision == saveRevision else { return }
            unsavedChanges = true; saveError = "Changes not saved. Retry when storage is available."
        }
    }
}
