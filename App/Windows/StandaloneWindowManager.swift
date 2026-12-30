import AppKit
import OnboardKit
import UserNotifications

/// Owns and presents all standalone windows outside the menu bar popover.
@MainActor
final class StandaloneWindowManager {
    static let shared = StandaloneWindowManager()

    private let onboardingStore = OnboardPresentationStore(dismissedKey: OnboardingLaunchPolicy.dismissedKey)
    private var settingsWindowController: SettingsWindowController?
    private let networkToolWindowController = NetworkToolWindowController()
    private var sceneEditorWindowController: SceneEditorWindowController?
    private var onboardingWindowController: OnboardingWindowController?
    private(set) var isAutomaticLaunchPresentationSuppressed = false

    private init() {}

    var shouldPresentOnboardingAutomatically: Bool {
        onboardingStore.shouldPresentAutomatically
    }

    var isOnboardingDismissed: Bool {
        onboardingStore.isDismissed
    }

    var isSettingsWindowVisible: Bool {
        settingsWindowController?.window?.isVisible == true
    }

    var manualLaunchPresentationAction: OnboardingLaunchPolicy.LaunchPresentationAction {
        OnboardingLaunchPolicy.resolveManualLaunchPresentation(
            shouldPresentOnboardingAutomatically: shouldPresentOnboardingAutomatically,
            isAutomaticPresentationSuppressed: isAutomaticLaunchPresentationSuppressed,
            isSettingsWindowVisible: isSettingsWindowVisible
        )
    }

    func configure(
        networkMonitor: NetworkMonitor,
        sceneStore: SceneStore,
        mihomoViewModel: MihomoViewModel,
        settingsViewModel: SettingsViewModel
    ) {
        settingsWindowController = SettingsWindowController(
            networkMonitor: networkMonitor,
            sceneStore: sceneStore,
            mihomoViewModel: mihomoViewModel,
            settingsViewModel: settingsViewModel
        )
        sceneEditorWindowController = SceneEditorWindowController(
            networkMonitor: networkMonitor,
            sceneStore: sceneStore
        )
        onboardingWindowController = OnboardingWindowController(
            onFinished: { [weak self] in
                self?.markOnboardingCompletedOrSkipped()
                WindowCoordinator.shared.requestShow(tab: 0)
            },
            onDismissed: { [weak self] in
                self?.markOnboardingCompletedOrSkipped()
            }
        )
    }

    func prepareOnboardingLaunch(isDefaultLaunch: Bool, isLoginItem: Bool) {
        isAutomaticLaunchPresentationSuppressed = false
        onboardingStore.prepareLaunch(isDefaultLaunch: isDefaultLaunch, isLoginItem: isLoginItem)
    }

    func reconcileOnboardingNotificationStatus(
        resolution: OnboardingLaunchPolicy.LaunchResolution,
        notificationStatus: UNAuthorizationStatus
    ) {
        let finalState = OnboardingLaunchPolicy.reconcileNotificationAuthorization(
            resolution: resolution,
            notificationStatus: notificationStatus
        )
        if finalState == .completedOrSkipped {
            onboardingStore.markDismissed()
        }
    }

    func markOnboardingCompletedOrSkipped() {
        OnboardingLaunchPolicy.markCompletedOrSkipped()
        onboardingStore.markDismissed()
    }

    func suppressAutomaticOnboarding() {
        isAutomaticLaunchPresentationSuppressed = true
        onboardingStore.suppressAutomaticPresentation()
    }

    func openOnboarding(manual: Bool = false) {
        if manual {
            suppressAutomaticOnboarding()
            PermissionGuidanceService.shared.close(for: .settings)
        }
        onboardingWindowController?.present()
    }

    func openSettings(category: SettingsCategory? = nil) {
        suppressAutomaticOnboarding()
        settingsWindowController?.present(category: category)
    }

    func openNetworkTool(_ tool: StandaloneNetworkTool) {
        networkToolWindowController.present(tool)
    }

    func openAppSceneEditor(draft: AppSceneEditorDraft) {
        sceneEditorWindowController?.presentAppSceneEditor(draft: draft)
    }

    func openDNSSceneEditor(draft: DNSSceneEditorDraft) {
        sceneEditorWindowController?.presentDNSSceneEditor(draft: draft)
    }
}
