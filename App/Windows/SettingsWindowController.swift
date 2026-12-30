import AppKit
import Observation
import SwiftUI

enum SettingsCategory: Int, CaseIterable, Identifiable {
    case general
    case services
    case permissions
    case logging
    case about

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .general: L10n.string("通用")
        case .services: L10n.string("服务")
        case .permissions: L10n.string("权限")
        case .logging: L10n.string("日志")
        case .about: L10n.string("关于")
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .services: "shippingbox"
        case .permissions: "hand.raised"
        case .logging: "doc.text"
        case .about: "info.circle"
        }
    }

    var toolbarItemIdentifier: NSToolbarItem.Identifier {
        NSToolbarItem.Identifier("inlet-settings.\(rawValue)")
    }

    init?(toolbarItemIdentifier: NSToolbarItem.Identifier) {
        guard let category = Self.allCases.first(where: {
            $0.toolbarItemIdentifier == toolbarItemIdentifier
        }) else {
            return nil
        }
        self = category
    }
}

@MainActor
@Observable
final class SettingsWindowModel {
    var selectedCategory: SettingsCategory = .general
    @ObservationIgnored weak var window: NSWindow?
    @ObservationIgnored var onPreferredHeightChange: ((CGFloat) -> Void)?
}

/// Replicates Alcove's native NSToolbar preference settings window.
@MainActor
final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    static let contentWidth: CGFloat = 420
    static let minimumContentHeight: CGFloat = 450
    private static let contentSize = NSSize(width: contentWidth, height: minimumContentHeight)

    private let model = SettingsWindowModel()
    private let settingsToolbar = NSToolbar(identifier: "inlet-settings")
    private let mihomoViewModel: MihomoViewModel
    private let settingsViewModel: SettingsViewModel
    private var resizeGeneration = 0
    private var lastFittingHeight: CGFloat = minimumContentHeight

    init(
        networkMonitor: NetworkMonitor,
        sceneStore: SceneStore,
        mihomoViewModel: MihomoViewModel,
        settingsViewModel: SettingsViewModel
    ) {
        self.mihomoViewModel = mihomoViewModel
        self.settingsViewModel = settingsViewModel

        let rootView = SettingsView(windowModel: model)
            .environment(networkMonitor)
            .environment(sceneStore)
            .environment(mihomoViewModel)
            .environment(settingsViewModel)
        let hostingController = NSHostingController(rootView: rootView)
        hostingController.sizingOptions = []

        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: Self.contentSize),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = hostingController
        window.setContentSize(Self.contentSize)
        window.contentMinSize = Self.contentSize
        window.title = L10n.string("Inlet 设置")
        window.titleVisibility = .visible
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        window.standardWindowButton(.miniaturizeButton)?.isHidden = true
        window.standardWindowButton(.zoomButton)?.isHidden = true

        super.init(window: window)
        model.window = window
        window.delegate = self
        shouldCascadeWindows = false
        model.onPreferredHeightChange = { [weak self] height in
            self?.scheduleResize(toFit: height)
        }
        configureToolbar(for: window)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleWindowScreenChange(_:)),
            name: NSWindow.didChangeScreenNotification,
            object: window
        )
    }

    @objc private func handleWindowScreenChange(_ notification: Notification) {
        resizeWindow(toFit: lastFittingHeight)
    }

    private func scheduleResize(toFit fittingHeight: CGFloat) {
        resizeGeneration += 1
        let generation = resizeGeneration
        Task { @MainActor [weak self] in
            await Task.yield()
            guard let self, generation == self.resizeGeneration else { return }
            self.resizeWindow(toFit: fittingHeight)
        }
    }

    private func resizeWindow(toFit fittingHeight: CGFloat) {
        guard let window, fittingHeight.isFinite, fittingHeight > 0 else { return }
        lastFittingHeight = fittingHeight
        let visibleFrame = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame
        let chromeHeight = window.frameRect(
            forContentRect: NSRect(x: 0, y: 0, width: Self.contentWidth, height: 100)
        ).height - 100
        let maxAllowedContentHeight: CGFloat
        if let visibleFrame {
            maxAllowedContentHeight = max(0, min(720, visibleFrame.height - chromeHeight - 24))
        } else {
            maxAllowedContentHeight = 720
        }
        let effectiveMinHeight = min(Self.minimumContentHeight, maxAllowedContentHeight)
        let contentHeight = min(max(effectiveMinHeight, fittingHeight), maxAllowedContentHeight)
        let targetMinSize = NSSize(width: Self.contentWidth, height: effectiveMinHeight)
        if abs(window.contentMinSize.height - targetMinSize.height) > 0.5
            || abs(window.contentMinSize.width - targetMinSize.width) > 0.5 {
            window.contentMinSize = targetMinSize
        }

        let oldFrame = window.frame
        let contentRect = NSRect(x: 0, y: 0, width: Self.contentWidth, height: contentHeight)
        var newFrame = window.frameRect(forContentRect: contentRect)
        newFrame.origin.x = oldFrame.origin.x
        newFrame.origin.y = oldFrame.maxY - newFrame.height
        if let visibleFrame {
            if newFrame.minY < visibleFrame.minY {
                newFrame.origin.y = visibleFrame.minY
            }
            if newFrame.maxY > visibleFrame.maxY {
                newFrame.origin.y = visibleFrame.maxY - newFrame.height
            }
            if newFrame.maxX > visibleFrame.maxX {
                newFrame.origin.x = visibleFrame.maxX - newFrame.width
            }
            if newFrame.minX < visibleFrame.minX {
                newFrame.origin.x = visibleFrame.minX
            }
        }
        guard abs(oldFrame.height - newFrame.height) > 0.5
            || abs(oldFrame.origin.x - newFrame.origin.x) > 0.5
            || abs(oldFrame.origin.y - newFrame.origin.y) > 0.5 else { return }
        window.setFrame(newFrame, display: true, animate: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    func selectCategory(_ category: SettingsCategory) {
        model.selectedCategory = category
        settingsToolbar.selectedItemIdentifier = category.toolbarItemIdentifier
    }

    func present(category: SettingsCategory? = nil) {
        guard let window else { return }
        if let category {
            selectCategory(category)
        }
        if !window.isVisible {
            window.center()
        }
        NSApplication.shared.activate()
        showWindow(nil)
        window.makeKeyAndOrderFront(nil)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard sender.attachedSheet == nil else { return false }
        guard settingsViewModel.hasChanges else { return true }

        let alert = NSAlert()
        alert.messageText = L10n.string("存在未保存的修改")
        alert.informativeText = L10n.string("当前存在未保存的修改，关闭窗口前要如何处理？")
        let saveButton = alert.addButton(withTitle: L10n.string("保存"))
        saveButton.isEnabled = settingsViewModel.canSaveConfiguration && !mihomoViewModel.isLoading && !mihomoViewModel.isDownloading
        alert.addButton(withTitle: L10n.string("放弃修改"))
        alert.addButton(withTitle: L10n.string("取消"))

        alert.beginSheetModal(for: sender) { [weak self, weak sender] response in
            guard let self, let sender else { return }
            switch response {
            case .alertFirstButtonReturn:
                do {
                    try self.settingsViewModel.save()
                    self.mihomoViewModel.loadConfig()
                    self.mihomoViewModel.refreshStatus()
                    // close() bypasses windowShouldClose(_:), so no confirmation flag is needed.
                    sender.close()
                } catch {
                    Toast.error(error.localizedDescription)
                }
            case .alertSecondButtonReturn:
                self.settingsViewModel.reload()
                sender.close()
            default:
                break
            }
        }
        return false
    }

    func windowWillClose(_ notification: Notification) {
        PermissionGuidanceService.shared.close(for: .settings)
    }

    private func configureToolbar(for window: NSWindow) {
        settingsToolbar.delegate = self
        settingsToolbar.displayMode = .iconAndLabel
        settingsToolbar.allowsUserCustomization = false
        settingsToolbar.autosavesConfiguration = false
        window.toolbarStyle = .preference
        window.toolbar = settingsToolbar
        window.titlebarSeparatorStyle = .none
        settingsToolbar.selectedItemIdentifier = model.selectedCategory.toolbarItemIdentifier
    }
}

extension SettingsWindowController: NSToolbarDelegate {
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        SettingsCategory.allCases.map(\.toolbarItemIdentifier)
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarAllowedItemIdentifiers(toolbar)
    }

    func toolbarSelectableItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarAllowedItemIdentifiers(toolbar)
    }

    func toolbar(
        _ toolbar: NSToolbar,
        itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        guard let category = SettingsCategory(toolbarItemIdentifier: itemIdentifier) else {
            return nil
        }
        let item = NSToolbarItem(itemIdentifier: itemIdentifier)
        item.label = category.title
        item.paletteLabel = category.title
        item.toolTip = category.title
        item.image = NSImage(
            systemSymbolName: category.symbol,
            accessibilityDescription: category.title
        )?.withSymbolConfiguration(.init(pointSize: 18, weight: .regular))
        item.target = self
        item.action = #selector(selectToolbarCategory(_:))
        item.tag = category.rawValue
        item.isBordered = false
        return item
    }

    @objc private func selectToolbarCategory(_ sender: NSToolbarItem) {
        guard let category = SettingsCategory(rawValue: sender.tag) else { return }
        selectCategory(category)
    }
}
