import Foundation
import ServiceManagement
import UserNotifications

/// Detects persisted pre-onboarding user state so upgraded users silently skip onboarding once.
enum OnboardingLaunchPolicy {
    static let dismissedKey = "inlet.onboarding.dismissed"
    static let launchStateKey = "inlet.onboarding.launchState"

    enum LaunchState: String, Equatable, Sendable {
        /// Launch eligibility has not yet been decided and persisted.
        case undecided
        /// Confirmed as a brand-new user who still needs to complete or dismiss onboarding.
        case pendingOnboarding
        /// Onboarding completed, dismissed, or skipped for an existing upgraded user.
        case completedOrSkipped
    }

    struct LaunchResolution: Equatable, Sendable {
        let state: LaunchState
        /// True only on the initial undecided->pending transition so pre-onboarding notification
        /// authorization can still confirm an upgraded user during that first launch.
        let needsNotificationConfirmation: Bool
    }

    enum LaunchPresentationAction: Equatable, Sendable {
        case presentOnboarding
        case presentMainWindow
        case none
    }

    /// Resolves which UI (if any) should auto-present on a manual launch.
    /// Once external interaction (such as opening Settings, toggling the menu bar item, or reopening
    /// the app) suppresses automatic presentation or the Settings window is already visible, neither
    /// onboarding nor the menu bar popover should overwrite the user's action or steal focus.
    static func resolveManualLaunchPresentation(
        shouldPresentOnboardingAutomatically: Bool,
        isAutomaticPresentationSuppressed: Bool,
        isSettingsWindowVisible: Bool
    ) -> LaunchPresentationAction {
        guard !isAutomaticPresentationSuppressed, !isSettingsWindowVisible else {
            return .none
        }
        return shouldPresentOnboardingAutomatically ? .presentOnboarding : .presentMainWindow
    }

    static let preExistingUserDefaultsKeys: [String] = [
        "Inlet.RegisteredHelperFingerprint",
        "mihomo_config",
        "networkScenes",
        "dnsScenes",
        "InletUpdateCheckSchedule",
        "InletUpdateAutomaticallyInstalls",
        "logging.minimumLevel",
        "application.language",
        "api_key_ipinfo",
        "api_key_ipapi",
        "api_key_dbip",
        "api_key_ipwhois",
        "api_key_abuseipdb",
        "api_key_ip2location",
        "api_key_ipregistry",
        "SUHasLaunchedBefore",
        "SULastCheckTime"
    ]

    static let preExistingAppSupportFiles: [String] = [
        "scenes.json",
        "dnsScenes.json",
        "credentials.json"
    ]

    private static let helperDaemonPlistName = "studio.slippindylan.Inlet.helper.plist"

    struct Signals: Equatable, Sendable {
        var hasPreExistingDefaults: Bool
        var hasPreExistingFiles: Bool
        var isHelperRegistered: Bool
        var isLoginItemEnabled: Bool
        var hasDeterminedNotificationAuthorization: Bool

        var confirmsUpgradedUser: Bool {
            hasPreExistingDefaults
                || hasPreExistingFiles
                || isHelperRegistered
                || isLoginItemEnabled
                || hasDeterminedNotificationAuthorization
        }

        func withNotificationStatus(_ status: UNAuthorizationStatus) -> Signals {
            var copy = self
            copy.hasDeterminedNotificationAuthorization = (status != .notDetermined)
            return copy
        }
    }

    static func defaultAppSupportDirectory(fileManager: FileManager = .default) -> URL? {
        guard let base = try? fileManager.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: false
        ) else {
            return nil
        }
        return base.appendingPathComponent("Inlet", isDirectory: true)
    }

    static func hasPreExistingUserDefaults(
        in defaults: UserDefaults = .standard,
        domainName: String? = Bundle.main.bundleIdentifier
    ) -> Bool {
        if let domainName, !domainName.isEmpty {
            let persistentDomain = defaults.persistentDomain(forName: domainName) ?? [:]
            return preExistingUserDefaultsKeys.contains { persistentDomain[$0] != nil }
        }
        // Without a persistent domain name, skip keys populated via register(defaults:).
        return preExistingUserDefaultsKeys.contains { key in
            key != "application.language" && defaults.object(forKey: key) != nil
        }
    }

    static func hasPreExistingAppSupportFiles(
        in appSupportDirectory: URL? = defaultAppSupportDirectory(),
        fileManager: FileManager = .default
    ) -> Bool {
        guard let appSupportDirectory else { return false }
        return preExistingAppSupportFiles.contains { filename in
            fileManager.fileExists(atPath: appSupportDirectory.appendingPathComponent(filename).path)
        }
    }

    static func captureSynchronousSignals(
        defaults: UserDefaults = .standard,
        domainName: String? = Bundle.main.bundleIdentifier,
        appSupportDirectory: URL? = defaultAppSupportDirectory(),
        fileManager: FileManager = .default,
        helperStatus: SMAppService.Status = SMAppService.daemon(plistName: helperDaemonPlistName).status,
        loginItemStatus: SMAppService.Status = SMAppService.mainApp.status
    ) -> Signals {
        Signals(
            hasPreExistingDefaults: hasPreExistingUserDefaults(in: defaults, domainName: domainName),
            hasPreExistingFiles: hasPreExistingAppSupportFiles(in: appSupportDirectory, fileManager: fileManager),
            isHelperRegistered: helperStatus == .enabled || helperStatus == .requiresApproval,
            isLoginItemEnabled: loginItemStatus == .enabled || loginItemStatus == .requiresApproval,
            hasDeterminedNotificationAuthorization: false
        )
    }

    static func shouldSkipForUpgradedUser(isAlreadyDismissed: Bool, signals: Signals) -> Bool {
        !isAlreadyDismissed && signals.confirmsUpgradedUser
    }

    static func persistedState(in defaults: UserDefaults = .standard) -> LaunchState {
        if defaults.bool(forKey: dismissedKey) {
            return .completedOrSkipped
        }
        if let rawValue = defaults.string(forKey: launchStateKey),
           let state = LaunchState(rawValue: rawValue) {
            return state
        }
        return .undecided
    }

    static func persistState(_ state: LaunchState, in defaults: UserDefaults = .standard) {
        switch state {
        case .undecided:
            defaults.removeObject(forKey: launchStateKey)
            defaults.removeObject(forKey: dismissedKey)
        case .pendingOnboarding:
            defaults.set(state.rawValue, forKey: launchStateKey)
        case .completedOrSkipped:
            defaults.set(state.rawValue, forKey: launchStateKey)
            defaults.set(true, forKey: dismissedKey)
        }
    }

    static func markCompletedOrSkipped(in defaults: UserDefaults = .standard) {
        persistState(.completedOrSkipped, in: defaults)
    }

    /// Resolves and persists launch eligibility once before startup services (such as Sparkle)
    /// write keys like `SUHasLaunchedBefore` into `UserDefaults`.
    @discardableResult
    static func resolveSynchronousLaunchState(
        defaults: UserDefaults = .standard,
        domainName: String? = Bundle.main.bundleIdentifier,
        appSupportDirectory: URL? = defaultAppSupportDirectory(),
        fileManager: FileManager = .default,
        helperStatus: SMAppService.Status = SMAppService.daemon(plistName: helperDaemonPlistName).status,
        loginItemStatus: SMAppService.Status = SMAppService.mainApp.status
    ) -> LaunchResolution {
        switch persistedState(in: defaults) {
        case .completedOrSkipped:
            persistState(.completedOrSkipped, in: defaults)
            return LaunchResolution(state: .completedOrSkipped, needsNotificationConfirmation: false)
        case .pendingOnboarding:
            return LaunchResolution(state: .pendingOnboarding, needsNotificationConfirmation: false)
        case .undecided:
            let signals = captureSynchronousSignals(
                defaults: defaults,
                domainName: domainName,
                appSupportDirectory: appSupportDirectory,
                fileManager: fileManager,
                helperStatus: helperStatus,
                loginItemStatus: loginItemStatus
            )
            if signals.confirmsUpgradedUser {
                persistState(.completedOrSkipped, in: defaults)
                return LaunchResolution(state: .completedOrSkipped, needsNotificationConfirmation: false)
            }
            persistState(.pendingOnboarding, in: defaults)
            return LaunchResolution(state: .pendingOnboarding, needsNotificationConfirmation: true)
        }
    }

    /// Applies pre-onboarding notification authorization status only during the initial
    /// undecided launch, so later launches of a pending new user are never re-evaluated.
    @discardableResult
    static func reconcileNotificationAuthorization(
        resolution: LaunchResolution,
        notificationStatus: UNAuthorizationStatus,
        defaults: UserDefaults = .standard
    ) -> LaunchState {
        guard resolution.needsNotificationConfirmation else {
            return persistedState(in: defaults)
        }
        let current = persistedState(in: defaults)
        guard current == .pendingOnboarding else {
            return current
        }
        if notificationStatus != .notDetermined {
            persistState(.completedOrSkipped, in: defaults)
            return .completedOrSkipped
        }
        return .pendingOnboarding
    }
}
