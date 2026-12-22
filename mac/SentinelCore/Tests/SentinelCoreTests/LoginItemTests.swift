// U-65 / AC-809, AC-816, M-036, RA-12:
// Launch at login and last-window-closed termination policy (pure SentinelCore logic).
//
// Expected public Swift API in SentinelCore (pure Foundation, no AppKit/SwiftUI/ServiceManagement):
//
//   public enum LoginItemStatus: Equatable, Sendable {
//       case notRegistered
//       case enabled
//       case requiresApproval
//       case notFound
//   }
//
//   public protocol LoginItemServiceProtocol: AnyObject, Sendable {
//       var status: LoginItemStatus { get }
//       func register() throws
//       func unregister() throws
//   }
//
//   @MainActor
//   public final class LoginItemController {
//       public private(set) var status: LoginItemStatus
//       public private(set) var lastError: String?
//
//       public var isEnabled: Bool { get }
//       public var requiresApproval: Bool { get }
//       public var guidanceMessage: String? { get }
//
//       public init(service: any LoginItemServiceProtocol)
//       public func refresh()
//       public func setEnabled(_ enabled: Bool)
//   }
//
//   public enum LastWindowClosedAction: Equatable, Sendable {
//       case keepRunning
//       case quit
//   }
//
//   public enum TerminationPolicy {
//       public static let preferenceKey: String                 // "quitWhenLastWindowClosed"
//       public static let defaultQuitWhenLastWindowClosed: Bool // false
//       public static let preferenceDescription: String         // states notifications work only while running
//
//       public static func shouldTerminateAfterLastWindowClosed(
//           quitWhenLastWindowClosed: Bool = defaultQuitWhenLastWindowClosed
//       ) -> Bool
//
//       public static func actionOnLastWindowClosed(
//           quitWhenLastWindowClosed: Bool = defaultQuitWhenLastWindowClosed
//       ) -> LastWindowClosedAction
//
//       public static func loadPreference(from defaults: UserDefaults) -> Bool
//       public static func savePreference(_ quitWhenLastWindowClosed: Bool, to defaults: UserDefaults)
//   }

import Foundation
import Testing

@testable import SentinelCore

private struct FakeServiceError: LocalizedError, Sendable {
    let message: String
    var errorDescription: String? { message }
}

private final class FakeLoginItemService: LoginItemServiceProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var _status: LoginItemStatus
    private var _registerCount = 0
    private var _unregisterCount = 0
    private var _registerHandler: ((FakeLoginItemService) throws -> Void)?
    private var _unregisterHandler: ((FakeLoginItemService) throws -> Void)?

    init(status: LoginItemStatus = .notRegistered) {
        self._status = status
    }

    var status: LoginItemStatus {
        get { lock.withLock { _status } }
        set { lock.withLock { _status = newValue } }
    }

    var registerCount: Int { lock.withLock { _registerCount } }
    var unregisterCount: Int { lock.withLock { _unregisterCount } }

    func setRegisterHandler(_ handler: @escaping (FakeLoginItemService) throws -> Void) {
        lock.withLock { _registerHandler = handler }
    }

    func setUnregisterHandler(_ handler: @escaping (FakeLoginItemService) throws -> Void) {
        lock.withLock { _unregisterHandler = handler }
    }

    func register() throws {
        let handler: ((FakeLoginItemService) throws -> Void)? = lock.withLock {
            _registerCount += 1
            return _registerHandler
        }
        if let handler {
            try handler(self)
        } else {
            lock.withLock { _status = .enabled }
        }
    }

    func unregister() throws {
        let handler: ((FakeLoginItemService) throws -> Void)? = lock.withLock {
            _unregisterCount += 1
            return _unregisterHandler
        }
        if let handler {
            try handler(self)
        } else {
            lock.withLock { _status = .notRegistered }
        }
    }
}

private func makeScratchDefaults() -> (UserDefaults, String) {
    let suite = "com.sentineleye.tests.u65.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    return (defaults, suite)
}

@Suite("LoginItemController (U-65, AC-809, M-036)")
@MainActor
struct LoginItemControllerTests {
    @Test("defaults to off when service is notRegistered")
    func defaultsToOff() {
        let service = FakeLoginItemService(status: .notRegistered)
        let controller = LoginItemController(service: service)

        #expect(controller.status == .notRegistered)
        #expect(controller.isEnabled == false)
        #expect(controller.requiresApproval == false)
        #expect(controller.guidanceMessage == nil)
        #expect(controller.lastError == nil)
        #expect(service.registerCount == 0)
        #expect(service.unregisterCount == 0)
    }

    @Test("initializes with real service status without mutating service")
    func reflectsInitialStatusForAllCases() {
        let enabledService = FakeLoginItemService(status: .enabled)
        let enabledController = LoginItemController(service: enabledService)
        #expect(enabledController.status == .enabled)
        #expect(enabledController.isEnabled == true)
        #expect(enabledController.requiresApproval == false)
        #expect(enabledController.guidanceMessage == nil)
        #expect(enabledService.registerCount == 0)

        let approvalService = FakeLoginItemService(status: .requiresApproval)
        let approvalController = LoginItemController(service: approvalService)
        #expect(approvalController.status == .requiresApproval)
        #expect(approvalController.isEnabled == false)
        #expect(approvalController.requiresApproval == true)
        #expect(approvalController.guidanceMessage != nil)
        #expect(approvalService.registerCount == 0)

        let notFoundService = FakeLoginItemService(status: .notFound)
        let notFoundController = LoginItemController(service: notFoundService)
        #expect(notFoundController.status == .notFound)
        #expect(notFoundController.isEnabled == false)
        #expect(notFoundController.requiresApproval == false)
        #expect(notFoundController.guidanceMessage != nil)
        #expect(notFoundService.registerCount == 0)
    }

    @Test("refresh syncs status changed externally in System Settings")
    func refreshReflectsExternalChange() {
        let service = FakeLoginItemService(status: .requiresApproval)
        let controller = LoginItemController(service: service)
        #expect(controller.requiresApproval == true)
        #expect(controller.isEnabled == false)

        service.status = .enabled
        controller.refresh()
        #expect(controller.status == .enabled)
        #expect(controller.isEnabled == true)
        #expect(controller.requiresApproval == false)
        #expect(controller.guidanceMessage == nil)

        service.status = .notRegistered
        controller.refresh()
        #expect(controller.status == .notRegistered)
        #expect(controller.isEnabled == false)
        #expect(controller.requiresApproval == false)
    }

    @Test("setEnabled(true) registers and updates state to enabled")
    func setEnabledTrueRegisters() {
        let service = FakeLoginItemService(status: .notRegistered)
        let controller = LoginItemController(service: service)

        controller.setEnabled(true)

        #expect(service.registerCount == 1)
        #expect(service.unregisterCount == 0)
        #expect(controller.status == .enabled)
        #expect(controller.isEnabled == true)
        #expect(controller.requiresApproval == false)
        #expect(controller.lastError == nil)
    }

    @Test("setEnabled(false) unregisters and updates state to notRegistered")
    func setEnabledFalseUnregisters() {
        let service = FakeLoginItemService(status: .enabled)
        let controller = LoginItemController(service: service)

        controller.setEnabled(false)

        #expect(service.unregisterCount == 1)
        #expect(service.registerCount == 0)
        #expect(controller.status == .notRegistered)
        #expect(controller.isEnabled == false)
        #expect(controller.requiresApproval == false)
        #expect(controller.lastError == nil)
    }

    @Test("requiresApproval after register surfaces guidance without pretending enabled")
    func requiresApprovalSurfacesGuidance() {
        let service = FakeLoginItemService(status: .notRegistered)
        service.setRegisterHandler { svc in
            svc.status = .requiresApproval
        }
        let controller = LoginItemController(service: service)

        controller.setEnabled(true)

        #expect(service.registerCount == 1)
        #expect(controller.status == .requiresApproval)
        #expect(controller.isEnabled == false)
        #expect(controller.requiresApproval == true)
        #expect(controller.lastError == nil)

        let guidance = controller.guidanceMessage ?? ""
        #expect(!guidance.isEmpty)
        #expect(guidance.localizedCaseInsensitiveContains("System Settings"))
        #expect(guidance.localizedCaseInsensitiveContains("Login Items"))
    }

    @Test("setEnabled(false) from requiresApproval unregisters cleanly")
    func disableFromRequiresApprovalUnregisters() {
        let service = FakeLoginItemService(status: .requiresApproval)
        let controller = LoginItemController(service: service)

        controller.setEnabled(false)

        #expect(service.unregisterCount == 1)
        #expect(controller.status == .notRegistered)
        #expect(controller.isEnabled == false)
        #expect(controller.requiresApproval == false)
        #expect(controller.guidanceMessage == nil)
        #expect(controller.lastError == nil)
    }

    @Test("register error reverts to real service status and surfaces error message")
    func registerErrorRevertsAndSurfaces() {
        let service = FakeLoginItemService(status: .notRegistered)
        service.setRegisterHandler { _ in
            throw FakeServiceError(message: "Operation not permitted")
        }
        let controller = LoginItemController(service: service)

        controller.setEnabled(true)

        #expect(service.registerCount == 1)
        #expect(controller.status == .notRegistered)
        #expect(controller.isEnabled == false)
        let error = controller.lastError ?? ""
        #expect(!error.isEmpty)
        #expect(error.contains("Operation not permitted"))
    }

    @Test("unregister error keeps real service status and surfaces error message")
    func unregisterErrorRevertsAndSurfaces() {
        let service = FakeLoginItemService(status: .enabled)
        service.setUnregisterHandler { _ in
            throw FakeServiceError(message: "Unregister failed")
        }
        let controller = LoginItemController(service: service)

        controller.setEnabled(false)

        #expect(service.unregisterCount == 1)
        #expect(controller.status == .enabled)
        #expect(controller.isEnabled == true)
        let error = controller.lastError ?? ""
        #expect(!error.isEmpty)
        #expect(error.contains("Unregister failed"))
    }

    @Test("successful operation clears previous error")
    func subsequentSuccessClearsError() {
        let service = FakeLoginItemService(status: .notRegistered)
        service.setRegisterHandler { _ in
            throw FakeServiceError(message: "Temporary failure")
        }
        let controller = LoginItemController(service: service)

        controller.setEnabled(true)
        #expect(controller.lastError != nil)
        #expect(controller.isEnabled == false)

        service.setRegisterHandler { svc in
            svc.status = .enabled
        }
        controller.setEnabled(true)
        #expect(controller.lastError == nil)
        #expect(controller.status == .enabled)
        #expect(controller.isEnabled == true)
    }

    @Test("refresh clears previous error while syncing status")
    func refreshClearsError() {
        let service = FakeLoginItemService(status: .notRegistered)
        service.setRegisterHandler { _ in
            throw FakeServiceError(message: "Failed")
        }
        let controller = LoginItemController(service: service)

        controller.setEnabled(true)
        #expect(controller.lastError != nil)

        controller.refresh()
        #expect(controller.lastError == nil)
        #expect(controller.status == .notRegistered)
    }
}

@Suite("TerminationPolicy (U-65, AC-816, RA-12)")
struct TerminationPolicyTests {
    @Test("constants and description match AC-816 / RA-12")
    func constantsAndDescription() {
        #expect(TerminationPolicy.preferenceKey == "quitWhenLastWindowClosed")
        #expect(TerminationPolicy.defaultQuitWhenLastWindowClosed == false)

        let description = TerminationPolicy.preferenceDescription
        #expect(!description.isEmpty)
        #expect(description.localizedCaseInsensitiveContains("notification"))
        #expect(description.localizedCaseInsensitiveContains("running"))
    }

    @Test("default policy keeps app running in the Dock when last window closes")
    func defaultKeepsRunning() {
        #expect(TerminationPolicy.shouldTerminateAfterLastWindowClosed() == false)
        #expect(TerminationPolicy.actionOnLastWindowClosed() == .keepRunning)
    }

    @Test("explicit preference matrix")
    func explicitPreferenceMatrix() {
        #expect(TerminationPolicy.shouldTerminateAfterLastWindowClosed(quitWhenLastWindowClosed: false) == false)
        #expect(TerminationPolicy.actionOnLastWindowClosed(quitWhenLastWindowClosed: false) == .keepRunning)

        #expect(TerminationPolicy.shouldTerminateAfterLastWindowClosed(quitWhenLastWindowClosed: true) == true)
        #expect(TerminationPolicy.actionOnLastWindowClosed(quitWhenLastWindowClosed: true) == .quit)
    }

    @Test("UserDefaults persistence defaults to false and round-trips explicit choices")
    func defaultsPersistenceRoundTrip() {
        let (defaults, suite) = makeScratchDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(TerminationPolicy.loadPreference(from: defaults) == false)
        #expect(
            TerminationPolicy.actionOnLastWindowClosed(
                quitWhenLastWindowClosed: TerminationPolicy.loadPreference(from: defaults)
            ) == .keepRunning
        )

        TerminationPolicy.savePreference(true, to: defaults)
        #expect(TerminationPolicy.loadPreference(from: defaults) == true)
        #expect(defaults.bool(forKey: TerminationPolicy.preferenceKey) == true)
        #expect(
            TerminationPolicy.actionOnLastWindowClosed(
                quitWhenLastWindowClosed: TerminationPolicy.loadPreference(from: defaults)
            ) == .quit
        )

        TerminationPolicy.savePreference(false, to: defaults)
        #expect(TerminationPolicy.loadPreference(from: defaults) == false)
        #expect(
            TerminationPolicy.actionOnLastWindowClosed(
                quitWhenLastWindowClosed: TerminationPolicy.loadPreference(from: defaults)
            ) == .keepRunning
        )
    }
}
