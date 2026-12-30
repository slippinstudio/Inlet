//
//  PermissionManager.swift
//  Inlet
//
//  Created by SlippinDylan on 2025/12/29.
//

import Foundation
import AppKit
import Observation

/// 权限类型
enum PermissionType {
    case helperTool

    var displayName: String {
        switch self {
        case .helperTool: return L10n.string("DNS Helper工具")
        }
    }

    var description: String {
        switch self {
        case .helperTool:
            return L10n.string("用于修改系统 DNS 配置（需要系统批准）")
        }
    }

    var guideText: String {
        switch self {
        case .helperTool:
            return L10n.string("点击「安装 Helper」，然后在系统设置的登录项与扩展中允许 Inlet")
        }
    }
}

/// 权限状态
enum PermissionStatus {
    case helper(DNSManager.HelperStatus)

    var type: PermissionType {
        switch self {
        case .helper: .helperTool
        }
    }

    var isGranted: Bool {
        switch self {
        case .helper(let status): status == .healthy
        }
    }

    var statusText: String {
        switch self {
        case .helper(.unsupportedSigning): L10n.string("签名不支持")
        case .helper(.notInstalled): L10n.string("Helper 未安装")
        case .helper(.requiresApproval): L10n.string("等待系统批准")
        case .helper(.enabledUnhealthy(nil)): L10n.string("已启用，连接未验证")
        case .helper(.enabledUnhealthy): L10n.string("已启用，健康检查失败")
        case .helper(.healthy): L10n.string("连接正常")
        }
    }

    var detailText: String {
        switch self {
        case .helper(.unsupportedSigning): L10n.string("请使用带有效团队签名的 Inlet 安装 Helper")
        case .helper(.requiresApproval): L10n.string("Helper 已注册，请在系统设置的登录项中批准")
        case .helper(.enabledUnhealthy(let reason)): reason ?? L10n.string("点击「检查 Helper」重新验证连接")
        default: isGranted ? type.description : type.guideText
        }
    }

    var statusColor: NSColor { isGranted ? .systemGreen : .systemOrange }
}

/// 统一的权限管理器
@MainActor
@Observable
final class PermissionManager {
    private final class ObserverBox: @unchecked Sendable {
        nonisolated(unsafe) var observer: NSObjectProtocol?
    }

    static let shared = PermissionManager()

    var permissions: [PermissionStatus] {
        [.helper(DNSManager.shared.helperStatus)]
    }
    var allRequiredGranted: Bool { permissions.allSatisfy(\.isGranted) }

    @ObservationIgnored
    private let appDidBecomeActiveObserverBox = ObserverBox()

    private init() {
        setupActivationObserver()
    }

    /// 监听应用重新激活事件，回到前台时自动刷新权限状态
    private func setupActivationObserver() {
        appDidBecomeActiveObserverBox.observer = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refresh()
            }
        }
    }

    // MARK: - 权限刷新
    func refresh() {
        DNSManager.shared.validateHelperIfNeeded()
    }

    // MARK: - 获取特定权限状态
    func getPermissionStatus(_ type: PermissionType) -> PermissionStatus? {
        return permissions.first { $0.type.displayName == type.displayName }
    }

    // MARK: - 打印权限状态（调试用）
    func printStatus() {
        AppLogger.info("=== Inlet 权限状态 ===")
        for permission in permissions {
            let status = permission.isGranted ? "✅" : "❌"
            AppLogger.info("\(status) \(permission.type.displayName): \(permission.statusText)")
            if !permission.isGranted {
                AppLogger.warning("   💡 \(permission.detailText)")
            }
        }
        AppLogger.info("========================")
    }

    deinit {
        if let observer = appDidBecomeActiveObserverBox.observer {
            NotificationCenter.default.removeObserver(observer)
        }
    }
}
