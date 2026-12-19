import AppKit
import SwiftUI
import Sparkle
import FandyCore

/// Sparkle handles updates; Fandy verifies handback before replacing the helper.
@MainActor @Observable final class UpdateController: NSObject, SPUUpdaterDelegate, SPUStandardUserDriverDelegate {
    private weak var model: AppModel?
    private var updater: SPUUpdater!
    private var driver: AcceptedUpdateDriver!
    private var installDownloaded: (() -> Void)?
    private var reminderAt: Date?
    private(set) var installingNow = false
    private var appliedPolicy: UpdatePolicy?
    private let preparation: UpdatePreparation
    private(set) var installationPending = false
    private(set) var status = ""
    private(set) var canCheck = false
    init(preparation: UpdatePreparation, model: AppModel? = nil) {
        self.model = model
        self.preparation = preparation
        super.init()
    }
    convenience init(model: AppModel) {
        self.init(preparation: UpdatePreparation { [weak model] in
            guard let model else { throw ControlError.helperUnavailable }
            try await model.prepareForUpdate()
        }, model: model)
        driver = AcceptedUpdateDriver(hostBundle: .main, delegate: self)
        updater = SPUUpdater(hostBundle: .main, applicationBundle: .main, userDriver: driver, delegate: self)
        synchronize()
        do { try updater.start() }
        catch { status = "Updates unavailable. Please reinstall the latest release." }
        synchronize()
    }
    func synchronize() {
        guard let model else { return }
        let policy = UpdatePolicy(model.automation.preferences, suspended: model.powerLifecycle != .awake)
        if appliedPolicy != policy {
            updater.updateCheckInterval = policy.interval
            updater.automaticallyDownloadsUpdates = policy.automatic
            updater.automaticallyChecksForUpdates = policy.checksEnabled
            updater.sendsSystemProfile = false
            appliedPolicy = policy
        }
        canCheck = (updater.canCheckForUpdates || installationPending) && !model.preparingUpdate && !installingNow && model.powerLifecycle == .awake
        if policy.automatic, let reminderAt, Date() >= reminderAt, canCheck {
            self.reminderAt = Date().addingTimeInterval(UpdatePolicy.reminderInterval)
            presentPendingUpdate()
        }
    }
    func check() {
        guard canCheck, model?.preparingUpdate != true else { return }
        if installationPending { presentPendingUpdate() } else { updater.checkForUpdates() }
    }
    func prepareInstallation() async -> Bool {
        guard installationPending else { return false }
        status = "Preparing update…"
        do {
            try await preparation.prepare()
            guard installationPending else {
                resumeAfterCancellation()
                return false
            }
            status = "Ready to install"
            return true
        } catch {
            if installationPending { status = "Update paused. Restore System control and try again." }
            return false
        }
    }
    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem, immediateInstallationBlock: @escaping () -> Void) -> Bool {
        installationPending = true
        installDownloaded = immediateInstallationBlock
        reminderAt = Date().addingTimeInterval(UpdatePolicy.reminderInterval)
        status = "Update downloaded. Ready to install."
        return true // Retain the supported install callback; Settings owns the staged prompt/reminder.
    }
    func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem, untilInvokingBlock installHandler: @escaping () -> Void) -> Bool {
        postponeRelaunch(until: installHandler)
        return true
    }
    func postponeRelaunch(until installHandler: @escaping () -> Void) {
        installationPending = true
        // The postponed callback supersedes any staged download. Keep it
        // through a failed handback and consume it once on a successful retry.
        installDownloaded = { [weak self] in
            self?.installDownloaded = nil
            installHandler()
        }
        beginInstallation()
    }
    func updater(_ updater: SPUUpdater, userDidMake choice: SPUUserUpdateChoice, forUpdate item: SUAppcastItem, state: SPUUserUpdateState) {
        if choice == .install { driver.acceptedInstallation = true }
        if choice == .skip { clearPending(); status = "Update skipped" }
    }
    func updater(_ updater: SPUUpdater, didAbortWithError error: any Error) {
        clearPending()
        status = "Update check failed. Try again later."
    }
    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: (any Error)?) {
        if let error, (error as NSError).code != SUError.noUpdateError.rawValue {
            status = "Update check failed. Try again later."
        } else if !installationPending { status = "Up to date" }
        synchronize()
    }
    private func presentPendingUpdate() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "A Fandy update is ready to install"
        alert.informativeText = "Install the downloaded update and restart Fandy now?"
        alert.addButton(withTitle: "Install Update"); alert.addButton(withTitle: "Later")
        if alert.runModal() == .alertFirstButtonReturn { installNow() }
    }
    func installNow() {
        guard model?.preparingUpdate != true else { return }
        beginInstallation()
    }
    private func beginInstallation() {
        guard installDownloaded != nil, !installingNow else { return }
        installingNow = true
        Task {
            let ready = await prepareInstallation()
            installingNow = false
            if ready { installDownloaded?() }
        }
    }
    func clearPending() {
        installationPending = false; installDownloaded = nil; reminderAt = nil; driver?.acceptedInstallation = false
        status = ""
        resumeAfterCancellation()
    }
    private func resumeAfterCancellation() {
        // Let in-flight handback finish before restarting monitoring.
        guard preparation.ready else { return }
        preparation.invalidateReadiness()
        model?.resumeAfterCancelledUpdate()
    }
    nonisolated var supportsGentleScheduledUpdateReminders: Bool { true }
    nonisolated func standardUserDriverWillShowModalAlert() { Task { @MainActor in NSApp.activate(ignoringOtherApps: true) } }
}

struct UpdateSettings: View {
    @Bindable var model: AppModel
    var body: some View {
        Section("Updates") {
            LabeledContent("Version", value: FandyBuild.version).accessibilityIdentifier("settings.updateVersion")
            Toggle("Automatic updates", isOn: Binding(get: { model.automation.preferences.automaticUpdates }, set: { value in
                model.setPreferences { $0.automaticUpdates = value }; model.updates?.synchronize()
            }))
            Picker("Check frequency", selection: Binding(get: { model.automation.preferences.updateFrequency }, set: { value in
                model.setPreferences { $0.updateFrequency = value }; model.updates?.synchronize()
            })) { ForEach(UpdateFrequency.allCases) { Text($0.title).tag($0) } }
            .disabled(!model.automation.preferences.automaticUpdates)
            Button("Check for Updates…") { model.updates?.check() }
                .disabled(model.updates?.canCheck != true)
            if model.updates?.installationPending == true {
                Button("Install Update") { model.updates?.installNow() }.disabled(model.preparingUpdate)
            }
            if let status = model.updates?.status, !status.isEmpty { Text(status).font(.caption).foregroundStyle(.secondary) }
        }
    }
}
