import AppKit
import Combine
import Foundation
import Observation
import OnboardKit
import UserNotifications

/// Presents Inlet's first-run onboarding flow using OnboardKit's default portrait geometry and animations.
@MainActor
final class OnboardingWindowController {
    private let onFinished: () -> Void
    private let onDismissed: () -> Void
    private var keyWindowObserver: AnyCancellable?
    private var isPresenting = false
    private var observationGeneration = 0
    private var lastObservedHelperStatus: DNSManager.HelperStatus?
    private var helperInstallError: String?

    private lazy var windowController = OnboardWindowController(
        steps: steps,
        configuration: configuration,
        windowTitle: "Inlet",
        onCompleted: { [weak self] in
            self?.endPresentation()
            self?.onFinished()
        },
        onDismissed: { [weak self] in
            self?.endPresentation()
            self?.onDismissed()
        }
    )

    init(
        onFinished: @escaping () -> Void,
        onDismissed: @escaping () -> Void
    ) {
        self.onFinished = onFinished
        self.onDismissed = onDismissed
    }

    func present() {
        if isPresenting, windowController.isBusy || DNSManager.shared.isChangingHelperRegistration {
            WindowCoordinator.shared.hideMainWindow()
            windowController.bringToFront()
            return
        }

        // Dismiss any active onboarding guidance session before re-presenting from Settings.
        PermissionGuidanceService.shared.close(for: .onboarding)
        isPresenting = true
        helperInstallError = nil
        lastObservedHelperStatus = DNSManager.shared.helperStatus
        observationGeneration &+= 1
        WindowCoordinator.shared.hideMainWindow()
        refreshPermissions()

        if let window = windowController.window {
            keyWindowObserver = NotificationCenter.default
                .publisher(for: NSWindow.didBecomeKeyNotification, object: window)
                .sink { [weak self] _ in self?.refreshPermissions() }
        }
        startObservingPermissionState(generation: observationGeneration)

        windowController.present()
    }

    private func endPresentation() {
        isPresenting = false
        observationGeneration &+= 1
        keyWindowObserver = nil
        helperInstallError = nil
        lastObservedHelperStatus = nil
        PermissionGuidanceService.shared.close(for: .onboarding)
    }

    private func startObservingPermissionState(generation: Int) {
        guard isPresenting, observationGeneration == generation else { return }
        withObservationTracking {
            let dnsManager = DNSManager.shared
            _ = dnsManager.helperStatus
            _ = dnsManager.isChangingHelperRegistration
            _ = dnsManager.isProbingHelperHealth
            _ = NotificationManager.shared.authorizationStatus
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isPresenting, self.observationGeneration == generation else { return }
                let currentStatus = DNSManager.shared.helperStatus
                if currentStatus != self.lastObservedHelperStatus {
                    self.lastObservedHelperStatus = currentStatus
                    self.helperInstallError = nil
                }
                self.startObservingPermissionState(generation: generation)
                self.updateSteps()
            }
        }
    }

    private func refreshPermissions() {
        DNSManager.shared.validateHelperIfNeeded()
        LoginItemManager.shared.refreshStatus()
        updateSteps()
        Task { @MainActor [weak self] in
            _ = await NotificationManager.shared.refreshAuthorizationStatus()
            self?.updateSteps()
        }
    }

    private func updateSteps() {
        guard isPresenting else { return }
        windowController.update(
            steps: steps,
            isBusy: DNSManager.shared.isChangingHelperRegistration
        )
    }

    private func permissionGranted() {
        guard isPresenting else { return }
        updateSteps()
        windowController.bringToFront()
    }

    private var configuration: OnboardConfiguration {
        let locale = Self.resolvedOnboardLocale()
        var copy = OnboardChromeCopy.resolved(for: locale)
        copy.back = L10n.string("onboarding.action.back")
        copy.next = L10n.string("onboarding.action.continue")
        copy.start = L10n.string("onboarding.action.start")
        copy.finish = L10n.string("onboarding.action.finish")
        copy.grant = L10n.string("onboarding.permissions.authorize")
        copy.granted = L10n.string("onboarding.permissions.granted")
        copy.pendingApproval = L10n.string("onboarding.permissions.pending_approval")
        copy.requiredBadge = L10n.string("onboarding.permissions.required")
        copy.optionalBadge = L10n.string("onboarding.permissions.optional")
        copy.stepCounterFormat = { @Sendable current, total in
            L10n.format("onboarding.step_counter", Int64(current), Int64(total))
        }
        #if DEBUG
        let showsRestartButton = true
        #else
        let showsRestartButton = false
        #endif
        return OnboardConfiguration(
            showsRestartButton: showsRestartButton,
            locale: locale,
            chromeCopy: copy
        )
    }

    private var steps: [OnboardStep] {
        [
            .welcome(.init(
                title: L10n.string("onboarding.welcome.title"),
                subtitle: L10n.string("onboarding.welcome.body")
            )),
            .permissions(permissions),
            .preferences(
                id: "generalPreferences",
                .init(
                    title: L10n.string("onboarding.general.title"),
                    subtitle: L10n.string("onboarding.general.body"),
                    items: generalPreferenceItems
                )
            ),
            .complete(.init(
                title: L10n.string("onboarding.complete.title"),
                subtitle: L10n.string("onboarding.complete.body")
            ))
        ]
    }

    private var permissions: OnboardPermissionsContent {
        let helperPresentation = helperPermissionPresentation()
        let notificationPresentation = notificationPermissionPresentation()

        return OnboardPermissionsContent(
            title: L10n.string("onboarding.permissions.title"),
            subtitle: L10n.string("onboarding.permissions.body"),
            items: [
                .init(
                    id: "dnsHelper",
                    icon: .system("gearshape.2"),
                    title: L10n.string("DNS Helper工具"),
                    description: L10n.string("用于修改系统 DNS 配置（需要系统批准）"),
                    isRequired: true,
                    status: helperPresentation.status,
                    actionTitle: helperPresentation.actionTitle,
                    onRequest: { [weak self] in
                        self?.helperInstallError = nil
                        PermissionGuidanceService.shared.requestHelperAccess(
                            owner: .onboarding,
                            ownerWindow: self?.windowController.window,
                            onUpdated: { [weak self] in self?.updateSteps() },
                            onGranted: { [weak self] in self?.permissionGranted() },
                            onError: { [weak self] message in
                                self?.helperInstallError = message
                            }
                        )
                    }
                ),
                .init(
                    id: "notifications",
                    icon: .system("bell.badge"),
                    title: L10n.string("notifications.permission.title"),
                    description: L10n.string("notifications.permission.description"),
                    isRequired: false,
                    status: notificationPresentation.status,
                    actionTitle: notificationPresentation.actionTitle,
                    onRequest: { [weak self] in
                        PermissionGuidanceService.shared.requestNotifications(
                            owner: .onboarding,
                            ownerWindow: self?.windowController.window,
                            onUpdated: { [weak self] in self?.updateSteps() },
                            onGranted: { [weak self] in self?.permissionGranted() }
                        )
                    }
                )
            ],
            allowsContinueWithoutRequired: true,
            onRefresh: { [weak self] in self?.refreshPermissions() }
        )
    }

    private func helperPermissionPresentation() -> (status: OnboardPermissionStatus, actionTitle: String?) {
        let dnsManager = DNSManager.shared
        if dnsManager.helperStatus == .healthy {
            return (.granted, nil)
        }
        if dnsManager.isChangingHelperRegistration || dnsManager.isProbingHelperHealth {
            return (.checking, nil)
        }
        switch dnsManager.helperStatus {
        case .healthy:
            return (.granted, nil)
        case .requiresApproval:
            return (.requiresApproval, nil)
        case .notInstalled:
            if let helperInstallError {
                return (.denied(helperInstallError), L10n.string("安装 Helper"))
            }
            return (.notGranted, L10n.string("安装 Helper"))
        case .unsupportedSigning:
            return (.unavailable(L10n.string("onboarding.permissions.helper.unsupported_signing")), nil)
        case .enabledUnhealthy(nil):
            return (.denied(L10n.string("已启用，连接未验证")), L10n.string("检查 Helper"))
        case .enabledUnhealthy(let reason?):
            return (.denied(L10n.format("onboarding.permissions.helper.unhealthy_detail", reason)), L10n.string("检查 Helper"))
        }
    }

    private func notificationPermissionPresentation() -> (status: OnboardPermissionStatus, actionTitle: String?) {
        switch NotificationManager.shared.authorizationStatus {
        case .authorized, .provisional:
            return (.granted, nil)
        case .denied:
            return (.denied(L10n.string("notifications.permission.denied_detail")), L10n.string("notifications.action.open_settings"))
        case .notDetermined:
            return (.notGranted, L10n.string("onboarding.permissions.authorize"))
        @unknown default:
            return (.notGranted, L10n.string("onboarding.permissions.authorize"))
        }
    }

    private var generalPreferenceItems: [OnboardPreferenceItem] {
        let loginItemManager = LoginItemManager.shared
        let languageController = ApplicationLanguageController.shared
        let updateController = ApplicationUpdateController.shared

        var items: [OnboardPreferenceItem] = [
            .toggle(
                id: "launchAtLogin",
                title: L10n.string("登录时自动启动"),
                subtitle: loginItemManager.requiresApproval
                    ? L10n.string("需要在「系统设置 → 通用 → 登录项」中批准后生效")
                    : nil,
                isOn: loginItemManager.isEnabled,
                onChange: { [weak self] enabled in
                    do {
                        if enabled {
                            try loginItemManager.enable()
                        } else {
                            try loginItemManager.disable()
                        }
                    } catch {
                        AppLogger.error("更改开机自启状态失败", error: error)
                        loginItemManager.refreshStatus()
                    }
                    // Reconcile the kit's toggle override if macOS rejects or requires approval.
                    if loginItemManager.isEnabled != enabled || loginItemManager.requiresApproval {
                        self?.updateSteps()
                    }
                }
            ),
            .picker(
                id: "language",
                title: L10n.string("language.setting.title"),
                subtitle: languageController.selectedLanguage != languageController.initialLanguage
                    ? L10n.string("onboarding.language.relaunch_hint")
                    : nil,
                options: ApplicationLanguage.allCases.map {
                    OnboardPickerOption(id: $0.rawValue, title: $0.title)
                },
                selection: languageController.selectedLanguage.rawValue,
                onChange: { [weak self] rawValue in
                    guard let language = ApplicationLanguage(rawValue: rawValue) else { return }
                    languageController.setSelectedLanguage(language)
                    self?.updateSteps()
                }
            ),
            .picker(
                id: "updateCheckSchedule",
                title: L10n.string("检查更新"),
                options: UpdateCheckSchedule.allCases.map {
                    OnboardPickerOption(id: $0.rawValue, title: $0.title)
                },
                selection: updateController.updateCheckSchedule.rawValue,
                onChange: { [weak self] rawValue in
                    guard let schedule = UpdateCheckSchedule(rawValue: rawValue) else { return }
                    let wasNever = updateController.updateCheckSchedule == .never
                    updateController.setUpdateCheckSchedule(schedule)
                    if wasNever != (schedule == .never) {
                        self?.updateSteps()
                    }
                }
            )
        ]

        if updateController.updateCheckSchedule != .never {
            items.append(
                .toggle(
                    id: "automaticallyInstallsUpdates",
                    title: L10n.string("自动安装更新"),
                    isOn: updateController.automaticallyInstallsUpdates,
                    onChange: { enabled in
                        updateController.setAutomaticallyInstallsUpdates(enabled)
                    }
                )
            )
        }

        return items
    }

    private static func resolvedOnboardLocale() -> OnboardLocale {
        if let preferred = Bundle.main.preferredLocalizations.first,
           let direct = OnboardLocale(rawValue: preferred) {
            return direct
        }
        return OnboardLocale.resolveLanguage(preferredLanguages: Bundle.main.preferredLocalizations).locale
    }
}
