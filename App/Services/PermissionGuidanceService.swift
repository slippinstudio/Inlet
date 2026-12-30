import AppKit
import Combine
import Foundation
import GrantKit
import UserNotifications

enum PermissionGuidanceOwner {
    case onboarding
    case settings
}

/// Coordinates GrantKit companion guidance panels and host-specific permission flows.
@MainActor
final class PermissionGuidanceService {
    struct GuidanceSessionToken: Equatable, Sendable {
        fileprivate let id: UInt64
        fileprivate let owner: PermissionGuidanceOwner
    }

    private struct ActiveSession {
        let token: GuidanceSessionToken
        let hasOwnerWindow: Bool
        weak var ownerWindow: NSWindow?
        var onSessionEnded: (@MainActor () -> Void)?
        var didDeliverGrant = false

        @MainActor
        var isWindowStillOpen: Bool {
            guard hasOwnerWindow else { return true }
            guard let ownerWindow else { return false }
            return ownerWindow.isVisible
        }
    }

    static let shared = PermissionGuidanceService()
    static let helperPermission = PermissionKind.backgroundService(displayName: "Inlet")

    private let companion: CompanionPanelController
    private var nextSessionID: UInt64 = 0
    private var activeSession: ActiveSession?
    private var windowCloseObserver: AnyCancellable?
    private var settingsTerminationObserver: AnyCancellable?
    private var sessionStateObserver: AnyCancellable?

    init(registry: PermissionRegistry = PermissionRegistry()) {
        registry.register(statusProbeFor: Self.helperPermission) { @Sendable _ in
            await MainActor.run {
                Self.probeHelperStatus()
            }
        }
        companion = CompanionPanelController(registry: registry)
    }

    /// Always refreshes cached SMAppService status before mapping, and triggers XPC health
    /// verification once enabled so only `.healthy` resolves to `.granted`.
    @MainActor
    static func probeHelperStatus() -> PermissionAuthorizationStatus {
        let dnsManager = DNSManager.shared
        dnsManager.checkHelperStatus()

        if dnsManager.isProbingHelperHealth || dnsManager.isChangingHelperRegistration {
            return .requiresApproval
        }

        switch dnsManager.helperStatus {
        case .healthy:
            return .granted
        case .requiresApproval:
            return .requiresApproval
        case .notInstalled:
            return .notDetermined
        case .enabledUnhealthy(nil):
            dnsManager.validateHelperIfNeeded()
            return .requiresApproval
        case .enabledUnhealthy(let reason?):
            return .unavailable(reason)
        case .unsupportedSigning:
            return .unavailable(L10n.string("请使用带有效团队签名的 Inlet 安装 Helper"))
        }
    }

    /// Starts a guidance session tied to the originating window so late async callbacks cannot
    /// open GrantKit or System Settings after the window has closed or another request superseded it.
    func beginSession(
        owner: PermissionGuidanceOwner,
        ownerWindow: NSWindow?,
        onSessionEnded: (@MainActor () -> Void)? = nil
    ) -> GuidanceSessionToken {
        close()
        nextSessionID &+= 1
        let token = GuidanceSessionToken(id: nextSessionID, owner: owner)
        activeSession = ActiveSession(
            token: token,
            hasOwnerWindow: ownerWindow != nil,
            ownerWindow: ownerWindow,
            onSessionEnded: onSessionEnded
        )
        if let ownerWindow {
            windowCloseObserver = NotificationCenter.default.publisher(
                for: NSWindow.willCloseNotification,
                object: ownerWindow
            )
            .sink { [weak self] _ in
                self?.close(matching: token)
            }
        }
        return token
    }

    func endSession(_ token: GuidanceSessionToken) {
        close(matching: token)
    }

    func openHelperGuide(
        owner: PermissionGuidanceOwner = .settings,
        ownerWindow: NSWindow? = nil,
        onUpdated: (@MainActor () -> Void)? = nil,
        onGranted: (@MainActor () -> Void)? = nil
    ) {
        let dnsManager = DNSManager.shared
        dnsManager.checkHelperStatus()
        if dnsManager.helperStatus == .healthy {
            onUpdated?()
            onGranted?()
            return
        }
        let token = beginSession(
            owner: owner,
            ownerWindow: ownerWindow,
            onSessionEnded: onUpdated
        )
        openHelperGuide(session: token, onUpdated: onUpdated, onGranted: onGranted)
    }

    func openHelperGuide(
        session token: GuidanceSessionToken,
        onUpdated: (@MainActor () -> Void)? = nil,
        onGranted: (@MainActor () -> Void)? = nil
    ) {
        guard isSessionValid(token) else { return }
        let dnsManager = DNSManager.shared
        dnsManager.checkHelperStatus()
        if dnsManager.helperStatus == .healthy {
            let hadSessionEndedCallback = activeSession?.onSessionEnded != nil
            clearSession(matching: token)
            if !hadSessionEndedCallback {
                onUpdated?()
            }
            onGranted?()
            return
        }
        openGuide(
            for: Self.helperPermission,
            token: token,
            onUpdated: onUpdated,
            onGranted: onGranted
        )
    }

    func requestHelperAccess(
        owner: PermissionGuidanceOwner = .settings,
        ownerWindow: NSWindow? = nil,
        onUpdated: (@MainActor () -> Void)? = nil,
        onGranted: (@MainActor () -> Void)? = nil,
        onError: (@MainActor (String) -> Void)? = nil
    ) {
        let dnsManager = DNSManager.shared
        dnsManager.checkHelperStatus()

        switch dnsManager.helperStatus {
        case .healthy:
            onUpdated?()
            onGranted?()
        case .unsupportedSigning:
            onUpdated?()
        case .requiresApproval:
            openHelperGuide(
                owner: owner,
                ownerWindow: ownerWindow,
                onUpdated: onUpdated,
                onGranted: onGranted
            )
        case .enabledUnhealthy:
            let token = beginSession(
                owner: owner,
                ownerWindow: ownerWindow,
                onSessionEnded: onUpdated
            )
            dnsManager.checkHelperHealth { [weak self] result in
                guard let self, self.isSessionValid(token) else {
                    if let self, self.activeSession?.token == token {
                        self.clearSession(matching: token)
                    } else {
                        onUpdated?()
                    }
                    return
                }
                self.clearSession(matching: token)
                if case .success = result, dnsManager.helperStatus == .healthy {
                    onGranted?()
                }
            }
            onUpdated?()
        case .notInstalled:
            let token = beginSession(
                owner: owner,
                ownerWindow: ownerWindow,
                onSessionEnded: onUpdated
            )
            dnsManager.installHelper { [weak self] success, error in
                if success && dnsManager.helperStatus == .healthy {
                    guard let self, self.isSessionValid(token) else {
                        if let self, self.activeSession?.token == token {
                            self.clearSession(matching: token)
                        } else {
                            onUpdated?()
                        }
                        return
                    }
                    self.clearSession(matching: token)
                    onGranted?()
                } else if dnsManager.helperStatus == .requiresApproval {
                    onUpdated?()
                    self?.openHelperGuide(
                        session: token,
                        onUpdated: onUpdated,
                        onGranted: onGranted
                    )
                } else {
                    let message = error?.localizedDescription ?? L10n.string("安装失败，请重试")
                    AppLogger.error("安装 DNS Helper 失败", error: error)
                    if let self, self.isSessionValid(token) {
                        onError?(message)
                        self.clearSession(matching: token)
                    } else if let self, self.activeSession?.token == token {
                        self.clearSession(matching: token)
                    } else {
                        onUpdated?()
                    }
                }
            }
            onUpdated?()
        }
    }

    func requestNotifications(
        owner: PermissionGuidanceOwner = .settings,
        ownerWindow: NSWindow? = nil,
        onUpdated: (@MainActor () -> Void)? = nil,
        onGranted: (@MainActor () -> Void)? = nil
    ) {
        let token = beginSession(
            owner: owner,
            ownerWindow: ownerWindow,
            onSessionEnded: onUpdated
        )
        Task { @MainActor [weak self] in
            let status = await NotificationManager.shared.refreshAuthorizationStatus()
            guard let self, self.isSessionValid(token) else {
                if let self, self.activeSession?.token == token {
                    self.clearSession(matching: token)
                } else {
                    onUpdated?()
                }
                return
            }

            switch status {
            case .authorized, .provisional:
                self.clearSession(matching: token)
                onGranted?()
            case .notDetermined:
                // Request directly through NotificationManager to keep options strictly [.alert, .sound].
                let granted = await NotificationManager.shared.requestAuthorization()
                guard self.isSessionValid(token) else {
                    if self.activeSession?.token == token {
                        self.clearSession(matching: token)
                    } else {
                        onUpdated?()
                    }
                    return
                }
                self.clearSession(matching: token)
                if granted {
                    onGranted?()
                }
            case .denied:
                onUpdated?()
                self.openGuide(
                    for: .notifications,
                    token: token,
                    onUpdated: onUpdated,
                    onGranted: { [weak self] in
                        Task { @MainActor [weak self] in
                            _ = await NotificationManager.shared.refreshAuthorizationStatus()
                            guard let self, self.isSessionValid(token) else {
                                onUpdated?()
                                return
                            }
                            onUpdated?()
                            onGranted?()
                        }
                    }
                )
            @unknown default:
                self.clearSession(matching: token)
            }
        }
    }

    func close(for owner: PermissionGuidanceOwner) {
        guard activeSession?.token.owner == owner else { return }
        close()
    }

    func close() {
        let onSessionEnded = resetSessionState()
        companion.dismiss()
        onSessionEnded?()
    }

    private func close(matching token: GuidanceSessionToken) {
        guard activeSession?.token == token else { return }
        close()
    }

    private func isSessionValid(_ token: GuidanceSessionToken) -> Bool {
        guard let activeSession, activeSession.token == token else { return false }
        return activeSession.isWindowStillOpen
    }

    private func clearSession(matching token: GuidanceSessionToken) {
        guard activeSession?.token == token else { return }
        clearSession()
    }

    private func clearSession() {
        let onSessionEnded = resetSessionState()
        onSessionEnded?()
    }

    private func resetSessionState() -> (@MainActor () -> Void)? {
        let onSessionEnded = activeSession?.onSessionEnded
        activeSession = nil
        windowCloseObserver = nil
        settingsTerminationObserver = nil
        sessionStateObserver = nil
        return onSessionEnded
    }

    private func openGuide(
        for permission: PermissionKind,
        token: GuidanceSessionToken,
        onUpdated: (@MainActor () -> Void)?,
        onGranted: (@MainActor () -> Void)?
    ) {
        guard isSessionValid(token) else { return }

        settingsTerminationObserver = NSWorkspace.shared.notificationCenter
            .publisher(for: NSWorkspace.didTerminateApplicationNotification)
            .receive(on: DispatchQueue.main)
            .compactMap { $0.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication }
            .filter { $0.bundleIdentifier == "com.apple.systempreferences" }
            .sink { [weak self] _ in self?.close(matching: token) }

        let locale = Self.resolvedGrantLocale()
        companion.startGuidance(for: permission, locale: locale) { [weak self] in
            guard let self,
                  self.isSessionValid(token),
                  var session = self.activeSession,
                  !session.didDeliverGrant else {
                return
            }
            session.didDeliverGrant = true
            self.activeSession = session
            onUpdated?()
            onGranted?()
        }

        sessionStateObserver = companion.objectWillChange
            // Read the updated state after objectWillChange fires.
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, self.activeSession?.token == token else { return }
                if self.companion.sessionState == .idle {
                    let hadSessionEndedCallback = self.activeSession?.onSessionEnded != nil
                    self.clearSession(matching: token)
                    if !hadSessionEndedCallback {
                        onUpdated?()
                    }
                } else {
                    onUpdated?()
                }
            }
    }

    private static func resolvedGrantLocale() -> GrantLocale {
        if let preferred = Bundle.main.preferredLocalizations.first,
           let direct = GrantLocale(rawValue: preferred) {
            return direct
        }
        return GrantLocale.resolveLanguage(preferredLanguages: Bundle.main.preferredLocalizations).locale
    }
}
