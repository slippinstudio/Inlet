import Foundation
import ServiceManagement
import UserNotifications

@main
struct OnboardingLaunchPolicyTests {
    private static var checks = 0

    static func main() throws {
        let suiteName = "studio.slippindylan.inlet.tests.onboarding.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            preconditionFailure("Unable to create isolated UserDefaults suite")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("inlet-onboarding-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDirectory) }

        // Fresh install: registered default for application.language must not trigger false positive.
        defaults.register(defaults: ["application.language": "system"])
        let freshSignals = OnboardingLaunchPolicy.captureSynchronousSignals(
            defaults: defaults,
            domainName: suiteName,
            appSupportDirectory: tempDirectory,
            helperStatus: .notRegistered,
            loginItemStatus: .notRegistered
        )
        expect(!freshSignals.hasPreExistingDefaults, "registered language default does not count as persisted user state")
        expect(!freshSignals.hasPreExistingFiles, "empty app support directory has no persisted files")
        expect(!freshSignals.confirmsUpgradedUser, "brand-new install is not misclassified as upgraded user")
        expect(
            !OnboardingLaunchPolicy.shouldSkipForUpgradedUser(isAlreadyDismissed: false, signals: freshSignals),
            "brand-new install does not skip onboarding"
        )

        // Not-found SMAppService status (e.g. unsigned debug builds) must not falsely skip onboarding.
        let notFoundSignals = OnboardingLaunchPolicy.captureSynchronousSignals(
            defaults: defaults,
            domainName: suiteName,
            appSupportDirectory: tempDirectory,
            helperStatus: .notFound,
            loginItemStatus: .notFound
        )
        expect(!notFoundSignals.confirmsUpgradedUser, "notFound SMAppService status does not falsely confirm upgrade")

        // Persisted UserDefaults key confirms upgraded user.
        defaults.set("weekly", forKey: "InletUpdateCheckSchedule")
        let persistedDefaultSignals = OnboardingLaunchPolicy.captureSynchronousSignals(
            defaults: defaults,
            domainName: suiteName,
            appSupportDirectory: tempDirectory,
            helperStatus: .notRegistered,
            loginItemStatus: .notRegistered
        )
        expect(persistedDefaultSignals.hasPreExistingDefaults, "persisted update schedule confirms existing defaults")
        expect(
            OnboardingLaunchPolicy.shouldSkipForUpgradedUser(isAlreadyDismissed: false, signals: persistedDefaultSignals),
            "existing defaults trigger one-time silent skip"
        )
        expect(
            !OnboardingLaunchPolicy.shouldSkipForUpgradedUser(isAlreadyDismissed: true, signals: persistedDefaultSignals),
            "already dismissed onboarding does not re-trigger migration"
        )
        defaults.removeObject(forKey: "InletUpdateCheckSchedule")

        // Persisted language key in persistent domain DOES count (unlike register(defaults:)).
        defaults.set("zh-Hans", forKey: "application.language")
        expect(
            OnboardingLaunchPolicy.hasPreExistingUserDefaults(in: defaults, domainName: suiteName),
            "explicitly persisted application.language confirms upgraded user"
        )
        defaults.removeObject(forKey: "application.language")

        // Persisted Application Support file confirms upgraded user.
        let scenesURL = tempDirectory.appendingPathComponent("scenes.json")
        try Data("[]".utf8).write(to: scenesURL)
        let fileSignals = OnboardingLaunchPolicy.captureSynchronousSignals(
            defaults: defaults,
            domainName: suiteName,
            appSupportDirectory: tempDirectory,
            helperStatus: .notRegistered,
            loginItemStatus: .notRegistered
        )
        expect(fileSignals.hasPreExistingFiles, "existing scenes.json confirms upgraded user")
        expect(fileSignals.confirmsUpgradedUser, "file signal confirms upgraded user")
        try FileManager.default.removeItem(at: scenesURL)

        // Registered Helper or enabled Login Item confirms upgraded user.
        let helperSignals = OnboardingLaunchPolicy.captureSynchronousSignals(
            defaults: defaults,
            domainName: suiteName,
            appSupportDirectory: tempDirectory,
            helperStatus: .requiresApproval,
            loginItemStatus: .notRegistered
        )
        expect(helperSignals.isHelperRegistered && helperSignals.confirmsUpgradedUser, "registered Helper confirms upgraded user")

        let loginItemSignals = OnboardingLaunchPolicy.captureSynchronousSignals(
            defaults: defaults,
            domainName: suiteName,
            appSupportDirectory: tempDirectory,
            helperStatus: .notRegistered,
            loginItemStatus: .enabled
        )
        expect(loginItemSignals.isLoginItemEnabled && loginItemSignals.confirmsUpgradedUser, "enabled login item confirms upgraded user")

        // Determined notification authorization status (from pre-onboarding cold launch prompt) confirms upgraded user.
        let undetermined = freshSignals.withNotificationStatus(.notDetermined)
        expect(!undetermined.confirmsUpgradedUser, "notDetermined notification status does not confirm upgrade")
        let authorized = freshSignals.withNotificationStatus(.authorized)
        expect(authorized.confirmsUpgradedUser, "authorized notification status confirms upgraded user")
        let denied = freshSignals.withNotificationStatus(.denied)
        expect(denied.confirmsUpgradedUser, "denied notification status confirms upgraded user")

        // First launch persists pendingOnboarding before Sparkle writes SUHasLaunchedBefore,
        // so a second launch (re-reading from a fresh UserDefaults instance) is never misclassified
        // as an upgraded user even if onboarding wasn't completed/dismissed on launch #1.
        let freshInstallSuite = "studio.slippindylan.inlet.tests.onboarding.sparkle.\(UUID().uuidString)"
        guard let firstLaunchDefaults = UserDefaults(suiteName: freshInstallSuite) else {
            preconditionFailure("Unable to create fresh install UserDefaults suite")
        }
        defer { firstLaunchDefaults.removePersistentDomain(forName: freshInstallSuite) }

        expect(
            OnboardingLaunchPolicy.persistedState(in: firstLaunchDefaults) == .undecided,
            "fresh install starts undecided"
        )
        let firstResolution = OnboardingLaunchPolicy.resolveSynchronousLaunchState(
            defaults: firstLaunchDefaults,
            domainName: freshInstallSuite,
            appSupportDirectory: tempDirectory,
            helperStatus: .notRegistered,
            loginItemStatus: .notRegistered
        )
        expect(firstResolution.state == .pendingOnboarding, "first launch resolves to pendingOnboarding")
        expect(firstResolution.needsNotificationConfirmation, "first undecided launch allows async notification confirmation")
        expect(
            OnboardingLaunchPolicy.persistedState(in: firstLaunchDefaults) == .pendingOnboarding,
            "pendingOnboarding state is persisted before Sparkle starts"
        )
        expect(
            !firstLaunchDefaults.bool(forKey: OnboardingLaunchPolicy.dismissedKey),
            "pendingOnboarding does not set dismissedKey"
        )

        // Simulate Sparkle writing SUHasLaunchedBefore & SULastCheckTime during first launch.
        firstLaunchDefaults.set(true, forKey: "SUHasLaunchedBefore")
        firstLaunchDefaults.set(Date(), forKey: "SULastCheckTime")

        // Simulate relaunch with a fresh UserDefaults instance reading the same persistent domain.
        guard let secondLaunchDefaults = UserDefaults(suiteName: freshInstallSuite) else {
            preconditionFailure("Unable to create second launch UserDefaults instance")
        }
        expect(
            OnboardingLaunchPolicy.hasPreExistingUserDefaults(in: secondLaunchDefaults, domainName: freshInstallSuite),
            "Sparkle keys are persisted in the domain"
        )
        let secondResolution = OnboardingLaunchPolicy.resolveSynchronousLaunchState(
            defaults: secondLaunchDefaults,
            domainName: freshInstallSuite,
            appSupportDirectory: tempDirectory,
            helperStatus: .notRegistered,
            loginItemStatus: .notRegistered
        )
        expect(
            secondResolution.state == .pendingOnboarding,
            "second launch stays pendingOnboarding despite Sparkle writing SUHasLaunchedBefore"
        )
        expect(
            !secondResolution.needsNotificationConfirmation,
            "second launch does not re-evaluate notification status as a legacy upgrade signal"
        )
        expect(
            OnboardingLaunchPolicy.reconcileNotificationAuthorization(
                resolution: secondResolution,
                notificationStatus: .authorized,
                defaults: secondLaunchDefaults
            ) == .pendingOnboarding,
            "reconcileNotificationAuthorization is a no-op on subsequent launches of a pending new user"
        )
        expect(
            !secondLaunchDefaults.bool(forKey: OnboardingLaunchPolicy.dismissedKey),
            "second launch still presents onboarding automatically"
        )

        // Completing or dismissing onboarding transitions to completedOrSkipped permanently.
        OnboardingLaunchPolicy.markCompletedOrSkipped(in: secondLaunchDefaults)
        guard let thirdLaunchDefaults = UserDefaults(suiteName: freshInstallSuite) else {
            preconditionFailure("Unable to create third launch UserDefaults instance")
        }
        let thirdResolution = OnboardingLaunchPolicy.resolveSynchronousLaunchState(
            defaults: thirdLaunchDefaults,
            domainName: freshInstallSuite,
            appSupportDirectory: tempDirectory,
            helperStatus: .notRegistered,
            loginItemStatus: .notRegistered
        )
        expect(thirdResolution.state == .completedOrSkipped, "completed onboarding stays completedOrSkipped")
        expect(
            thirdLaunchDefaults.bool(forKey: OnboardingLaunchPolicy.dismissedKey),
            "completed onboarding persists dismissedKey"
        )

        // Legacy upgraded user with pre-existing Sparkle key and undecided state skips onboarding once.
        let upgradedSuite = "studio.slippindylan.inlet.tests.onboarding.upgraded.\(UUID().uuidString)"
        guard let upgradedDefaults = UserDefaults(suiteName: upgradedSuite) else {
            preconditionFailure("Unable to create upgraded UserDefaults suite")
        }
        defer { upgradedDefaults.removePersistentDomain(forName: upgradedSuite) }
        upgradedDefaults.set(true, forKey: "SUHasLaunchedBefore")
        let upgradedResolution = OnboardingLaunchPolicy.resolveSynchronousLaunchState(
            defaults: upgradedDefaults,
            domainName: upgradedSuite,
            appSupportDirectory: tempDirectory,
            helperStatus: .notRegistered,
            loginItemStatus: .notRegistered
        )
        expect(upgradedResolution.state == .completedOrSkipped, "legacy user with SUHasLaunchedBefore skips onboarding")
        expect(!upgradedResolution.needsNotificationConfirmation, "confirmed legacy user needs no async check")
        expect(
            upgradedDefaults.bool(forKey: OnboardingLaunchPolicy.dismissedKey),
            "legacy skip also marks dismissedKey"
        )

        // Legacy user identified solely via pre-existing notification authorization on first launch.
        let notifUpgradedSuite = "studio.slippindylan.inlet.tests.onboarding.notif.\(UUID().uuidString)"
        guard let notifUpgradedDefaults = UserDefaults(suiteName: notifUpgradedSuite) else {
            preconditionFailure("Unable to create notification upgraded UserDefaults suite")
        }
        defer { notifUpgradedDefaults.removePersistentDomain(forName: notifUpgradedSuite) }
        let notifInitial = OnboardingLaunchPolicy.resolveSynchronousLaunchState(
            defaults: notifUpgradedDefaults,
            domainName: notifUpgradedSuite,
            appSupportDirectory: tempDirectory,
            helperStatus: .notRegistered,
            loginItemStatus: .notRegistered
        )
        let notifFinal = OnboardingLaunchPolicy.reconcileNotificationAuthorization(
            resolution: notifInitial,
            notificationStatus: .authorized,
            defaults: notifUpgradedDefaults
        )
        expect(notifFinal == .completedOrSkipped, "first launch notification authorization confirms upgraded user")
        expect(
            notifUpgradedDefaults.bool(forKey: OnboardingLaunchPolicy.dismissedKey),
            "notification-confirmed upgrade persists dismissedKey"
        )

        // Post-probe manual launch presentation: never pop up popover or onboarding if
        // external interaction (e.g. opening Settings) suppressed auto-presentation or Settings is visible.
        expect(
            OnboardingLaunchPolicy.resolveManualLaunchPresentation(
                shouldPresentOnboardingAutomatically: true,
                isAutomaticPresentationSuppressed: false,
                isSettingsWindowVisible: false
            ) == .presentOnboarding,
            "fresh manual launch without suppression presents onboarding"
        )
        expect(
            OnboardingLaunchPolicy.resolveManualLaunchPresentation(
                shouldPresentOnboardingAutomatically: false,
                isAutomaticPresentationSuppressed: false,
                isSettingsWindowVisible: false
            ) == .presentMainWindow,
            "returning manual launch without suppression presents menu bar popover"
        )
        expect(
            OnboardingLaunchPolicy.resolveManualLaunchPresentation(
                shouldPresentOnboardingAutomatically: false,
                isAutomaticPresentationSuppressed: true,
                isSettingsWindowVisible: true
            ) == .none,
            "suppressed launch with Settings visible does not pop up menu bar popover"
        )
        expect(
            OnboardingLaunchPolicy.resolveManualLaunchPresentation(
                shouldPresentOnboardingAutomatically: false,
                isAutomaticPresentationSuppressed: true,
                isSettingsWindowVisible: false
            ) == .none,
            "suppressed launch after Settings closed does not belatedly pop up menu bar popover"
        )
        expect(
            OnboardingLaunchPolicy.resolveManualLaunchPresentation(
                shouldPresentOnboardingAutomatically: false,
                isAutomaticPresentationSuppressed: false,
                isSettingsWindowVisible: true
            ) == .none,
            "visible Settings window prevents automatic popover presentation"
        )
        expect(
            OnboardingLaunchPolicy.resolveManualLaunchPresentation(
                shouldPresentOnboardingAutomatically: true,
                isAutomaticPresentationSuppressed: true,
                isSettingsWindowVisible: false
            ) == .none,
            "suppressed launch prevents automatic onboarding presentation"
        )
        expect(
            OnboardingLaunchPolicy.resolveManualLaunchPresentation(
                shouldPresentOnboardingAutomatically: true,
                isAutomaticPresentationSuppressed: false,
                isSettingsWindowVisible: true
            ) == .none,
            "visible Settings window prevents automatic onboarding presentation"
        )

        // Non-initial launches resolve without waiting for async notification confirmation,
        // eliminating the race window for returning users and relaunched pending users.
        expect(
            !thirdResolution.needsNotificationConfirmation,
            "completed/skipped user does not wait for async notification confirmation"
        )
        expect(
            OnboardingLaunchPolicy.resolveManualLaunchPresentation(
                shouldPresentOnboardingAutomatically: thirdResolution.state == .pendingOnboarding,
                isAutomaticPresentationSuppressed: false,
                isSettingsWindowVisible: false
            ) == .presentMainWindow,
            "returning user synchronously resolves to presentMainWindow"
        )
        expect(
            !secondResolution.needsNotificationConfirmation,
            "relaunched pending user does not wait for async notification confirmation"
        )
        expect(
            OnboardingLaunchPolicy.resolveManualLaunchPresentation(
                shouldPresentOnboardingAutomatically: secondResolution.state == .pendingOnboarding,
                isAutomaticPresentationSuppressed: false,
                isSettingsWindowVisible: false
            ) == .presentOnboarding,
            "relaunched pending user synchronously resolves to presentOnboarding"
        )

        // During the initial undecided launch's async notification confirmation, a menu-bar toggle
        // or app reopen suppresses automatic presentation (with Settings still closed) regardless
        // of whether notification reconciliation stays pendingOnboarding or becomes completedOrSkipped.
        let menuBarRaceSuite = "studio.slippindylan.inlet.tests.onboarding.menubar.\(UUID().uuidString)"
        guard let menuBarRaceDefaults = UserDefaults(suiteName: menuBarRaceSuite) else {
            preconditionFailure("Unable to create menu bar race UserDefaults suite")
        }
        defer { menuBarRaceDefaults.removePersistentDomain(forName: menuBarRaceSuite) }
        let menuBarInitial = OnboardingLaunchPolicy.resolveSynchronousLaunchState(
            defaults: menuBarRaceDefaults,
            domainName: menuBarRaceSuite,
            appSupportDirectory: tempDirectory,
            helperStatus: .notRegistered,
            loginItemStatus: .notRegistered
        )
        expect(menuBarInitial.needsNotificationConfirmation, "initial undecided launch performs async notification probe")
        let menuBarAfterNotDetermined = OnboardingLaunchPolicy.reconcileNotificationAuthorization(
            resolution: menuBarInitial,
            notificationStatus: .notDetermined,
            defaults: menuBarRaceDefaults
        )
        expect(
            OnboardingLaunchPolicy.resolveManualLaunchPresentation(
                shouldPresentOnboardingAutomatically: menuBarAfterNotDetermined == .pendingOnboarding,
                isAutomaticPresentationSuppressed: true,
                isSettingsWindowVisible: false
            ) == .none,
            "menu-bar toggle or reopen during first-launch probe suppresses delayed onboarding"
        )
        let menuBarAfterAuthorized = OnboardingLaunchPolicy.reconcileNotificationAuthorization(
            resolution: menuBarInitial,
            notificationStatus: .authorized,
            defaults: menuBarRaceDefaults
        )
        expect(
            OnboardingLaunchPolicy.resolveManualLaunchPresentation(
                shouldPresentOnboardingAutomatically: menuBarAfterAuthorized == .pendingOnboarding,
                isAutomaticPresentationSuppressed: true,
                isSettingsWindowVisible: false
            ) == .none,
            "menu-bar toggle or reopen during first-launch probe suppresses delayed popover show"
        )

        expect(OnboardingLaunchPolicy.dismissedKey == "inlet.onboarding.dismissed", "dismissed key matches contract")
        expect(OnboardingLaunchPolicy.launchStateKey == "inlet.onboarding.launchState", "launch state key matches contract")
        print("OnboardingLaunchPolicy: \(checks) checks passed")
    }

    private static func expect(_ condition: Bool, _ name: String) {
        precondition(condition, "FAIL: \(name)")
        checks += 1
    }
}
