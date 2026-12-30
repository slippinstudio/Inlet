//
//  AppDelegate.swift
//  Inlet
//
//  Created by SlippinDylan on 2025/12/31.
//

import AppKit
import SwiftUI

/// Owns app-scoped services and the retained menu-bar interface.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    // MARK: - Properties

    /// App-scoped Sparkle controller. The privileged Helper remains independently managed.
    private let applicationUpdater = ApplicationUpdateController.shared

    /// Shared services live as long as the retained menu-bar interface.
    private let networkMonitor = NetworkMonitor()
    private lazy var sceneStore = SceneStore(networkMonitor: networkMonitor)
    private let mihomoViewModel = MihomoViewModel()
    private let settingsViewModel = SettingsViewModel()
    private let networkToolsViewModel = NetworkToolsViewModel()

    private var statusBarController: StatusBarController?

    private func startNetworkMonitoring() {
        Task { @MainActor in
            let loadErrors = sceneStore.loadScenes()
            if !loadErrors.isEmpty {
                Toast.error(loadErrors.joined(separator: "\n"))
            }
        }
    }

    // MARK: - Application Lifecycle

    /// 应用启动完成
    ///
    /// - Parameter notification: 启动通知
    func applicationDidFinishLaunching(_ notification: Notification) {
        AppLogger.info("应用启动完成")
        NSApp.setActivationPolicy(.accessory)
        let statusBarController = StatusBarController(
            onToggle: {
                StandaloneWindowManager.shared.suppressAutomaticOnboarding()
                WindowCoordinator.shared.toggleMainWindow()
            }
        )
        self.statusBarController = statusBarController
        StandaloneWindowManager.shared.configure(
            networkMonitor: networkMonitor,
            sceneStore: sceneStore,
            mihomoViewModel: mihomoViewModel,
            settingsViewModel: settingsViewModel
        )
        WindowCoordinator.shared.onOpenSettingsShortcut = {
            StandaloneWindowManager.shared.openSettings()
        }
        let content = ContentView()
            .environment(networkMonitor)
            .environment(sceneStore)
            .environment(mihomoViewModel)
            .environment(settingsViewModel)
            .environment(networkToolsViewModel)
            .environment(WindowCoordinator.shared)
        WindowCoordinator.shared.configurePopover(
            contentViewController: PopoverContentViewController(rootView: content) {
                WindowCoordinator.shared.handleSafeAreaInsetsChange()
            },
            anchor: statusBarController.button
        )
        // Resolve and persist onboarding eligibility before startup services (such as Sparkle)
        // write keys like SUHasLaunchedBefore into UserDefaults.
        let launchResolution = OnboardingLaunchPolicy.resolveSynchronousLaunchState()
        let isLoginItemLaunch = wasLaunchedAsLoginItem()
        StandaloneWindowManager.shared.prepareOnboardingLaunch(
            isDefaultLaunch: true,
            isLoginItem: isLoginItemLaunch
        )

        startNetworkMonitoring()
        applicationUpdater.start()
        PermissionManager.shared.refresh()

        // 必须在主线程同步配置，确保代理提早设置完毕
        NotificationManager.shared.configure()

        if isLoginItemLaunch {
            AppLogger.info("应用通过开机自启动启动，保持菜单栏界面收起")
            // Login launch starts services without opening the interface.
            WindowCoordinator.shared.requestHide()
            if launchResolution.needsNotificationConfirmation {
                Task { @MainActor in
                    let notificationStatus = await NotificationManager.shared.refreshAuthorizationStatus()
                    StandaloneWindowManager.shared.reconcileOnboardingNotificationStatus(
                        resolution: launchResolution,
                        notificationStatus: notificationStatus
                    )
                }
            }
        } else if launchResolution.needsNotificationConfirmation {
            Task { @MainActor [weak self] in
                let notificationStatus = await NotificationManager.shared.refreshAuthorizationStatus()
                StandaloneWindowManager.shared.reconcileOnboardingNotificationStatus(
                    resolution: launchResolution,
                    notificationStatus: notificationStatus
                )
                self?.presentManualLaunchInterface()
            }
        } else {
            presentManualLaunchInterface()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        StandaloneWindowManager.shared.suppressAutomaticOnboarding()
        WindowCoordinator.shared.showMainWindow()
        return false
    }

    /// 最后一个窗口关闭时是否退出应用
    ///
    /// - Parameter sender: NSApplication 实例
    /// - Returns: false - 不退出应用，只隐藏窗口
    ///
    /// 这是核心逻辑：关闭窗口时，应用继续在菜单栏运行
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        AppLogger.info("最后一个窗口已关闭，隐藏窗口但不退出应用")
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard networkToolsViewModel.hasPendingWiFiRecovery else {
            return .terminateNow
        }
        AppLogger.info("正在等待深度清理恢复 Wi-Fi 后再退出应用")
        Task { @MainActor [weak self] in
            await self?.networkToolsViewModel.waitForWiFiRecoveryBeforeTermination(timeout: .seconds(10))
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    /// 应用即将退出
    ///
    /// - Parameter notification: 退出通知
    func applicationWillTerminate(_ notification: Notification) {
        let finalEntry: LogEntry? = LogPreferences.minimumLevel() <= .info
            ? LogEntry(level: .info, message: "应用即将退出")
            : nil
        LogStore.shared.close(finalEntry: finalEntry)
        ApplicationRelaunchController.shared.relaunchIfRequested()
    }

    // MARK: - Private Methods

    private func presentManualLaunchInterface() {
        switch StandaloneWindowManager.shared.manualLaunchPresentationAction {
        case .presentOnboarding:
            AppLogger.info("首次启动，展示新手引导窗口")
            WindowCoordinator.shared.hideMainWindow()
            StandaloneWindowManager.shared.openOnboarding(manual: false)
        case .presentMainWindow:
            AppLogger.info("应用手动启动，展开菜单栏界面")
            // The popover and its retained content are ready before this request.
            WindowCoordinator.shared.requestShow(tab: 0)
        case .none:
            AppLogger.info("启动期间已由外部交互打开界面，跳过自动展示")
        }
    }

    /// 检测应用是否通过开机自启动启动
    ///
    /// - Returns: true 表示开机自启动，false 表示手动启动
    ///
    /// 技术实现：
    /// - 通过 Apple Event 检测启动来源
    /// - kAEOpenApplication + keyAELaunchedAsLogInItem 表示开机自启动
    private func wasLaunchedAsLoginItem() -> Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent else {
            return false
        }

        let isLoginItem = event.eventID == kAEOpenApplication &&
                         event.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem

        return isLoginItem
    }
}
