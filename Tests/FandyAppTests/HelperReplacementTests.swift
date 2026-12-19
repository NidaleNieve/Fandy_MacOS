import Foundation
import ServiceManagement
import Testing
import FandyCore
@testable import FandyApp

@MainActor private final class ReplacementFixture {
    var status = SMAppService.Status.enabled
    var events: [String] = []
    var elapsed = Duration.zero
    var afterDelay = SMAppService.Status.notRegistered
    var recovered = false
    var installError: (any Error)?
    var restoreError: ControlError?
    var removalError: ControlError?
    func replace(allowUnavailable: Bool = false) async throws {
        try await HelperManager.replaceRegistration(allowUnavailable: allowUnavailable, bootstrapFailed: false,
            status: { self.status },
            restore: {
                self.events.append("handback")
                if let error = self.restoreError { throw error }
            }, unregister: {
                self.events.append("remove")
                if let error = self.removalError { throw error }
                self.status = .notRegistered
            }, disconnect: { self.events.append("disconnect") },
            install: {
                self.events.append("register")
                if self.recovered && self.elapsed >= .milliseconds(500) { self.status = .enabled }
                else if let error = self.installError { throw error }
            }, pause: {
                self.elapsed += $0
                if self.events.last == "register", self.status == .notRegistered { self.status = self.afterDelay }
            })
    }
}

@MainActor @Test func helperReplacementRecoversTransientGapWithoutSecondRemoval() async throws {
    for firstError in [nil, NSError(domain: SMAppServiceErrorDomain, code: Int(kSMErrorServiceUnavailable))] {
        let service = ReplacementFixture()
        service.recovered = true
        service.installError = firstError
        try await service.replace()
        #expect(service.events == ["handback", "remove", "disconnect", "register", "register"])
        #expect(service.status == .enabled)
        #expect(service.elapsed <= .seconds(3))
    }
}

@MainActor @Test func helperReplacementStopsWhenRegistrationAppearsOrPermissionChanges() async throws {
    for state in [SMAppService.Status.enabled, .requiresApproval, .notFound] {
        let service = ReplacementFixture()
        service.afterDelay = state
        if state == .notFound {
            await #expect(throws: ControlError.helperUnavailable) { try await service.replace() }
        } else { try await service.replace() }
        #expect(service.status == state)
        #expect(service.events == ["handback", "remove", "disconnect", "register"])
    }
}

@MainActor @Test func helperReplacementBoundsMissingRegistrationAndHonorsDenial() async {
    let service = ReplacementFixture()
    await #expect(throws: ControlError.helperUnavailable) { try await service.replace() }
    #expect(service.events == ["handback", "remove", "disconnect", "register", "register"])
    #expect(service.elapsed <= .seconds(3))
    let denied = ReplacementFixture()
    denied.installError = NSError(domain: SMAppServiceErrorDomain, code: Int(kSMErrorLaunchDeniedByUser))
    await #expect(throws: NSError.self) { try await denied.replace() }
    #expect(denied.events == ["handback", "remove", "disconnect", "register"])
}

@MainActor @Test func helperReplacementRequiresSuccessfulHandbackAndRemovalForRetry() async throws {
    let failed = ReplacementFixture()
    failed.restoreError = .restorationUnverified
    await #expect(throws: ControlError.restorationUnverified) { try await failed.replace(allowUnavailable: true) }
    #expect(failed.events == ["handback"])
    let retained = ReplacementFixture()
    retained.removalError = .helperUnavailable
    await #expect(throws: ControlError.helperUnavailable) { try await retained.replace() }
    #expect(retained.events == ["handback", "remove"])
    let unreachable = ReplacementFixture()
    unreachable.restoreError = .helperUnavailable
    try await unreachable.replace(allowUnavailable: true)
    #expect(unreachable.events == ["handback", "remove", "disconnect", "register"])
}

@MainActor @Test func helperReplacementPreservesRevocationDuringHandback() async {
    var status = SMAppService.Status.enabled
    await #expect(throws: ControlError.helperUnavailable) {
        try await HelperManager.replaceRegistration(allowUnavailable: false, bootstrapFailed: false,
            status: { status }, restore: { status = .requiresApproval },
            unregister: { Issue.record("Attempted to remove a revoked service") },
            disconnect: {}, install: { Issue.record("Attempted to register a revoked service") },
            pause: { _ in })
    }
}

@MainActor @Test func helperReplacementNeverInstallsAfterApprovalIsRequested() async throws {
    for initial in [SMAppService.Status.requiresApproval, .enabled] {
        var status = initial
        try await HelperManager.replaceRegistration(allowUnavailable: false, bootstrapFailed: false,
            status: { status }, restore: {}, unregister: { status = .requiresApproval },
            disconnect: {}, install: { Issue.record("Unexpected install after approval became required") },
            pause: { _ in })
    }
}

@MainActor @Test func helperReplacementRequiresStableRegistrationAfterRemoval() async throws {
    var status = SMAppService.Status.enabled
    var registrations = 0
    var releases = 0
    var removals = 0
    var elapsed = Duration.zero
    try await HelperManager.replaceRegistration(allowUnavailable: false, bootstrapFailed: false,
        status: { status }, restore: { releases += 1 },
        unregister: { removals += 1; status = .notRegistered },
        disconnect: {},
        install: { registrations += 1; status = .enabled },
        pause: { duration in
            elapsed += duration
            if registrations == 1 { status = .notRegistered }
        })
    #expect(registrations == 2 && releases == 1 && removals == 1)
    #expect(elapsed >= .seconds(1) && elapsed <= .seconds(3))
    #expect(status == .enabled)
}

@MainActor @Test func helperReplacementReconcilesAlreadyRegisteredWithPublishedState() async throws {
    let service = ReplacementFixture()
    service.recovered = true
    service.installError = NSError(domain: SMAppServiceErrorDomain, code: Int(kSMErrorAlreadyRegistered))
    try await service.replace()
    #expect(service.events == ["handback", "remove", "disconnect", "register", "register"])
    #expect(service.status == .enabled)
}

@MainActor @Test func helperReplacementDoesNotRetryWhenApprovalChangesAfterSuccess() async throws {
    var status = SMAppService.Status.enabled
    var registrations = 0
    try await HelperManager.replaceRegistration(allowUnavailable: false, bootstrapFailed: false,
        status: { status }, restore: {}, unregister: { status = .notRegistered },
        disconnect: {}, install: { registrations += 1; status = .enabled },
        pause: { _ in if registrations > 0 { status = .requiresApproval } })
    #expect(status == .requiresApproval && registrations == 1)
}

@MainActor @Test func helperReplacementConfirmsRemovalBeforeRegistering() async throws {
    var status = SMAppService.Status.enabled
    var registrations = 0
    try await HelperManager.replaceRegistration(allowUnavailable: false, bootstrapFailed: false,
        status: { status }, restore: {}, unregister: { status = .notRegistered },
        disconnect: {}, install: { registrations += 1 },
        pause: { _ in status = .requiresApproval })
    #expect(status == .requiresApproval && registrations == 0)
}
