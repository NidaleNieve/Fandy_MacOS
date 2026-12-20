import Foundation
import Security
import ServiceManagement
import FandyCore
import FandyHardware

@MainActor enum HelperManager {
    private static let lifecycle = HelperLifecycleCoordinator()
    static let service: SMAppService = .daemon(plistName: FandyIdentity.launchDaemonPlist)
    static var installed:Bool { service.status == .enabled }
    private static var legacyServices: [SMAppService] {
        [FandyIdentity.legacyLaunchDaemonPlist, FandyIdentity.previousLaunchDaemonPlist]
            .map { .daemon(plistName: $0) }
    }
    private static var hasLegacyRegistration: Bool {
        legacyServices.contains { $0.status != .notRegistered && $0.status != .notFound }
    }
    /// Old development registrations can retain signing category 3 after a Developer ID upgrade.
    /// Remove both predecessor services before registering the fixed-path daemon.
    static func migrateLegacyService(client: FanXPCClient) async throws {
        try await lifecycle.run { try await migrateLegacyNative(client: client) }
    }
    private static func migrateLegacyNative(client: FanXPCClient) async throws {
        try validateCurrentInstallation()
        let registered = hasLegacyRegistration
        for legacy in legacyServices {
            try await migrateLegacyRegistration(status: legacy.status,
                restore: { try await client.restoreAutomatic() },
                unregister: { try await unregister(service: legacy) },
                verifyAutomatic: {
                    await Task.detached {
                        do {
                            let reader = try SMCReader()
                            try AutomaticOwnershipObservation.verify(identity: .current, read: reader.read,
                                clock: { ProcessInfo.processInfo.systemUptime })
                            return true
                        } catch { return false }
                    }.value
                })
        }
        if registered { client.disconnectForRecoveryTest() }
    }
    /// A replacement service restores automatic mode at startup. Authentication failures require
    /// independent automatic-mode evidence; timeout or failed handback blocks replacement.
    static func migrateLegacyRegistration(status: SMAppService.Status,
        restore: () async throws -> Void, unregister: () async throws -> Void,
        verifyAutomatic: () async throws -> Bool = { false }) async throws {
        switch status {
        case .enabled:
            do { try await restore() }
            catch let failure as HelperFailure where failure.kind == .serviceUnavailable { }
            catch let failure as HelperFailure where failure.kind == .authentication {
                // A replaced executable invalidates the old peer; verify ownership independently.
                guard (try? await verifyAutomatic()) == true else { throw failure }
            }
            catch ControlError.helperUnavailable { }
            try await unregister()
        case .requiresApproval: try await unregister()
        case .notRegistered, .notFound: return
        @unknown default: throw ControlError.helperUnavailable
        }
    }
    static func install() throws { try lifecycle.perform { try installNative() } }
    private static func installNative() throws {
        guard !hasLegacyRegistration else { throw ControlError.helperUnavailable }
        guard DeviceRegistry.canInstallHelper(identity: .current) else { throw ControlError.hardwareUnqualified }
        try validateCurrentInstallation()
        switch service.status {
        case .notRegistered, .notFound: try service.register()
        case .enabled, .requiresApproval: break
        @unknown default: throw ControlError.helperUnavailable
        }
    }
    static func installObservation() throws {
        // Observation registration is restricted to builds without write capabilities.
        guard !DeviceRegistry.current.capabilities.canRestore, !DeviceRegistry.current.capabilities.canControl else { throw ControlError.unauthorized }
        try validateCurrentInstallation()
        guard !hasLegacyRegistration else { throw ControlError.helperUnavailable }
        switch service.status {
        case .notRegistered, .notFound: try service.register()
        case .enabled, .requiresApproval: break
        @unknown default: throw ControlError.helperUnavailable
        }
    }
    static func uninstallObservation(client: FanXPCClient) async throws {
        guard !DeviceRegistry.current.capabilities.canRestore, !DeviceRegistry.current.capabilities.canControl else { throw ControlError.unauthorized }
        if service.status == .enabled {
            let status = try await client.status()
            guard status.observationOnly, !status.manualQualified else { throw ControlError.unauthorized }
        }
        if service.status != .notRegistered { try await unregisterService() }
    }
    static func uninstall(client:FanXPCClient) async throws {
        try await lifecycle.run {
            try await remove(status: service.status, restore: { try await client.restoreAutomatic() },
                unregister: { try await unregister(service: service) })
        }
    }
    /// Approval and availability are separate; a live registration requires handback.
    static func remove(status: SMAppService.Status, restore: () async throws -> Void,
        unregister: () async throws -> Void) async throws {
        switch status {
        case .enabled: try await restore(); try await unregister()
        case .requiresApproval: try await unregister()
        case .notRegistered, .notFound: return
        @unknown default: throw ControlError.helperUnavailable
        }
    }
    static func unregisterService() async throws { try await lifecycle.run { try await unregister(service: service) } }
    /// A failed handback normally blocks replacement. Continue only when the caller allows an
    /// unreachable helper, or when the helper never started and so holds no fans.
    static func canReplace(afterHandbackFailure error: Error, allowUnavailable: Bool, bootstrapFailed: Bool) -> Bool {
        if bootstrapFailed { return true }
        guard allowUnavailable else { return false }
        return error as? ControlError == .helperUnavailable || (error as? HelperFailure)?.kind == .serviceUnavailable
    }
    /// One serialized replacement, with handback before removal of a reachable controller.
    static func replace(client: FanXPCClient, allowUnavailable: Bool = false, bootstrapFailed: Bool = false) async throws {
        try await lifecycle.run {
            try validateCurrentInstallation()
            if service.status == .enabled {
                do { try await client.restoreAutomatic() }
                catch { guard canReplace(afterHandbackFailure: error, allowUnavailable: allowUnavailable, bootstrapFailed: bootstrapFailed) else { throw error } }
                try await unregister(service: service)
            }
            client.disconnectForRecoveryTest()
            try installNative()
        }
    }
    private static func unregister(service: SMAppService) async throws {
        // Bridge the documented completion API on the main actor. macOS 15's SDK
        // does not mark SMAppService Sendable, so its actor-owned wrapper must not
        // be passed to the imported nonisolated async overload.
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            service.unregister { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume(returning: ()) }
            }
        }
        // Wait for the status transition; completion can arrive before it is published.
        for _ in 0..<50 {
            if service.status == .notRegistered || service.status == .notFound { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw ControlError.helperUnavailable
    }
    static func validateCurrentInstallation() throws {
        let url = Bundle.main.bundleURL.resolvingSymlinksInPath()
        // Validate both bundle seals and the fixed path before changing registration.
        var code: SecStaticCode?, information: CFDictionary?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess else { throw HelperInstallationError.invalidSignature }
        let info = information as? [String: Any]
        let certificates = info?[kSecCodeInfoCertificates as String] as? [SecCertificate] ?? []
        let developerID = certificates.first.flatMap { SecCertificateCopySubjectSummary($0) as String? }?.hasPrefix("Developer ID Application:") == true
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate)
        let helperURL = url.appendingPathComponent("Contents/Library/HelperTools/FandyFanHelper")
        var helperCode: SecStaticCode?, helperInformation: CFDictionary?
        let created = SecStaticCodeCreateWithPath(helperURL as CFURL, [], &helperCode)
        var helperStatus = created
        if let helperCode {
            helperStatus = SecStaticCodeCheckValidity(helperCode, flags, nil)
            _ = SecCodeCopySigningInformation(helperCode, SecCSFlags(rawValue: kSecCSSigningInformation), &helperInformation)
        }
        let helperInfo = helperInformation as? [String: Any]
        let helperCertificates = helperInfo?[kSecCodeInfoCertificates as String] as? [SecCertificate] ?? []
        let helperDeveloperID = helperCertificates.first.flatMap { SecCertificateCopySubjectSummary($0) as String? }?.hasPrefix("Developer ID Application:") == true
        let classesMatch = !certificates.isEmpty && !helperCertificates.isEmpty && developerID == helperDeveloperID
        let team = info?[kSecCodeInfoTeamIdentifier as String] as? String
        let helperTeam = helperInfo?[kSecCodeInfoTeamIdentifier as String] as? String
        let match = team != nil && team == helperTeam && info?[kSecCodeInfoIdentifier as String] as? String == FandyIdentity.appIdentifier && helperInfo?[kSecCodeInfoIdentifier as String] as? String == FandyIdentity.helperIdentifier
        try HelperInstallationPolicy.validate(signatureStatus: SecStaticCodeCheckValidity(code, flags, nil),
                                             developerID: developerID, bundleURL: url, helperSignatureStatus: helperStatus, identitiesMatch: match, signingClassesMatch: classesMatch)
    }
}


/// Resource-signature failures are installation problems, not missing background approval.
enum HelperInstallationError: Error, LocalizedError, Equatable {
    case invalidSignature, wrongLocation
    var errorDescription: String? {
        switch self {
        case .invalidSignature:
            "This copy of Fandy has an invalid app signature. Reinstall Fandy in Applications and open that copy."
        case .wrongLocation:
            "Move Fandy to Applications, then reopen it to enable fan control."
        }
    }
}
enum HelperInstallationPolicy {
    static func validate(signatureStatus: OSStatus, developerID: Bool, bundleURL: URL, helperSignatureStatus: OSStatus = errSecSuccess, identitiesMatch: Bool = true, signingClassesMatch: Bool = true) throws {
        guard signatureStatus == errSecSuccess, helperSignatureStatus == errSecSuccess, identitiesMatch, signingClassesMatch else { throw HelperInstallationError.invalidSignature }
        if bundleURL.resolvingSymlinksInPath().path != FandyIdentity.installedAppPath {
            throw HelperInstallationError.wrongLocation
        }
    }
}
