import AppKit
import Foundation
import Observation
import Sparkle

enum UpdateCheckSchedule: String, CaseIterable, Identifiable, Sendable {
    case onLaunch
    case daily
    case weekly
    case monthly
    case never

    var id: String { rawValue }

    var title: String {
        switch self {
        case .onLaunch: L10n.string("启动时")
        case .daily: L10n.string("每日一次")
        case .weekly: L10n.string("每周一次")
        case .monthly: L10n.string("每月一次")
        case .never: L10n.string("从不")
        }
    }
}

struct UpdateCheckConfiguration: Equatable, Sendable {
    let automaticallyChecksForUpdates: Bool
    let automaticallyDownloadsUpdates: Bool
    let automaticallyInstallsUpdates: Bool
    let updateCheckInterval: TimeInterval?
    let checksInBackgroundOnLaunch: Bool
}

@MainActor
@Observable
final class ApplicationUpdateController: NSObject, SPUUpdaterDelegate {
    static let shared = ApplicationUpdateController()

    static let scheduleDefaultsKey = "InletUpdateCheckSchedule"
    static let autoInstallDefaultsKey = "InletUpdateAutomaticallyInstalls"
    private static let dailyInterval: TimeInterval = 86_400
    private static let weeklyInterval: TimeInterval = 604_800
    private static let monthlyInterval: TimeInterval = 2_592_000

    private let allowedUpdateChannels: Set<String>
    private let hasValidUpdateChannel: Bool
    @ObservationIgnored private let userDefaults: UserDefaults
    @ObservationIgnored private var availabilityObservation: NSKeyValueObservation?
    @ObservationIgnored private var automaticallyDownloadsObservation: NSKeyValueObservation?
    @ObservationIgnored private var isApplyingPreferences = false
    @ObservationIgnored private var updaterController: SPUStandardUpdaterController?

    private(set) var canCheckForUpdates = false
    private(set) var updateCheckSchedule: UpdateCheckSchedule
    private(set) var automaticallyInstallsUpdates: Bool

    init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
        let updateChannel = Bundle.main.object(forInfoDictionaryKey: "InletUpdateChannel") as? String
        let channels = Self.allowedChannels(for: updateChannel)
        allowedUpdateChannels = channels ?? []
        hasValidUpdateChannel = channels != nil
        let initial = Self.loadInitialPreferences(from: userDefaults)
        updateCheckSchedule = initial.schedule
        automaticallyInstallsUpdates = initial.autoInstall
        super.init()
    }

    func start() {
        guard updaterController == nil else { return }
        guard hasValidUpdateChannel else {
            let updateChannel = Bundle.main.object(forInfoDictionaryKey: "InletUpdateChannel") as? String
            AppLogger.error("Unsupported Inlet update channel: \(updateChannel ?? "<missing>"); updates disabled")
            return
        }
        guard (Bundle.main.object(forInfoDictionaryKey: "InletUpdaterEnabled") as? String)?
            .localizedCaseInsensitiveCompare("YES") == .orderedSame else {
            return
        }

        // Apply persisted preferences before starting Sparkle so startup never fires a stale check.
        let controller = SPUStandardUpdaterController(
            startingUpdater: false,
            updaterDelegate: self,
            userDriverDelegate: nil
        )
        applyPreferences(to: controller.updater)
        controller.startUpdater()
        updaterController = controller
        availabilityObservation = controller.updater.observe(\.canCheckForUpdates, options: [.initial, .new]) { [weak self] updater, _ in
            let isReady = updater.canCheckForUpdates
            Task { @MainActor [weak self] in
                self?.canCheckForUpdates = isReady
            }
        }
        automaticallyDownloadsObservation = controller.updater.observe(\.automaticallyDownloadsUpdates, options: [.new]) { [weak self] _, change in
            guard let enabled = change.newValue else { return }
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.handleUpdaterAutomaticallyDownloadsChange(enabled)
                }
            } else {
                Task { @MainActor [weak self] in
                    self?.handleUpdaterAutomaticallyDownloadsChange(enabled)
                }
            }
        }
        if Self.configuration(
            for: updateCheckSchedule,
            automaticallyInstallsUpdates: automaticallyInstallsUpdates
        ).checksInBackgroundOnLaunch {
            controller.updater.checkForUpdatesInBackground()
        }
    }

    func checkForUpdates() {
        guard let updaterController else { return }
        NSApplication.shared.activate()
        updaterController.checkForUpdates(nil)
    }

    func setUpdateCheckSchedule(_ schedule: UpdateCheckSchedule) {
        updateCheckSchedule = schedule
        userDefaults.set(schedule.rawValue, forKey: Self.scheduleDefaultsKey)
        if let updater = updaterController?.updater {
            applyPreferences(to: updater)
        }
    }

    func setAutomaticallyInstallsUpdates(_ enabled: Bool) {
        automaticallyInstallsUpdates = enabled
        userDefaults.set(enabled, forKey: Self.autoInstallDefaultsKey)
        if let updater = updaterController?.updater {
            applyPreferences(to: updater)
        }
    }

    func allowedChannels(for updater: SPUUpdater) -> Set<String> {
        allowedUpdateChannels
    }

    static func configuration(
        for schedule: UpdateCheckSchedule,
        automaticallyInstallsUpdates: Bool
    ) -> UpdateCheckConfiguration {
        let effectiveInstall = schedule != .never && automaticallyInstallsUpdates
        switch schedule {
        case .onLaunch:
            return UpdateCheckConfiguration(
                automaticallyChecksForUpdates: false,
                automaticallyDownloadsUpdates: effectiveInstall,
                automaticallyInstallsUpdates: effectiveInstall,
                updateCheckInterval: nil,
                checksInBackgroundOnLaunch: true
            )
        case .daily:
            return UpdateCheckConfiguration(
                automaticallyChecksForUpdates: true,
                automaticallyDownloadsUpdates: effectiveInstall,
                automaticallyInstallsUpdates: effectiveInstall,
                updateCheckInterval: dailyInterval,
                checksInBackgroundOnLaunch: false
            )
        case .weekly:
            return UpdateCheckConfiguration(
                automaticallyChecksForUpdates: true,
                automaticallyDownloadsUpdates: effectiveInstall,
                automaticallyInstallsUpdates: effectiveInstall,
                updateCheckInterval: weeklyInterval,
                checksInBackgroundOnLaunch: false
            )
        case .monthly:
            return UpdateCheckConfiguration(
                automaticallyChecksForUpdates: true,
                automaticallyDownloadsUpdates: effectiveInstall,
                automaticallyInstallsUpdates: effectiveInstall,
                updateCheckInterval: monthlyInterval,
                checksInBackgroundOnLaunch: false
            )
        case .never:
            return UpdateCheckConfiguration(
                automaticallyChecksForUpdates: false,
                automaticallyDownloadsUpdates: false,
                automaticallyInstallsUpdates: false,
                updateCheckInterval: nil,
                checksInBackgroundOnLaunch: false
            )
        }
    }

    static func loadInitialPreferences(
        from defaults: UserDefaults
    ) -> (schedule: UpdateCheckSchedule, autoInstall: Bool) {
        let rawSchedule = defaults.string(forKey: scheduleDefaultsKey)
        let migratedFromSilent = rawSchedule == "silent"

        let schedule: UpdateCheckSchedule
        if migratedFromSilent {
            schedule = .weekly
        } else if let rawSchedule, let parsed = UpdateCheckSchedule(rawValue: rawSchedule) {
            schedule = parsed
        } else if let automaticChecks = defaults.object(forKey: "SUEnableAutomaticChecks") as? Bool,
                  !automaticChecks {
            schedule = .never
        } else {
            schedule = .weekly
        }

        // SUAutomaticallyUpdate is intentionally not migrated because auto-install is opt-in (default false).
        let autoInstall: Bool
        if defaults.object(forKey: autoInstallDefaultsKey) != nil {
            autoInstall = defaults.bool(forKey: autoInstallDefaultsKey)
        } else if migratedFromSilent {
            autoInstall = true
        } else {
            autoInstall = false
        }

        if migratedFromSilent {
            defaults.set(schedule.rawValue, forKey: scheduleDefaultsKey)
            if defaults.object(forKey: autoInstallDefaultsKey) == nil {
                defaults.set(autoInstall, forKey: autoInstallDefaultsKey)
            }
        }

        return (schedule, autoInstall)
    }

    private func handleUpdaterAutomaticallyDownloadsChange(_ enabled: Bool) {
        guard !isApplyingPreferences else { return }
        if updateCheckSchedule == .never {
            if enabled, let updater = updaterController?.updater {
                isApplyingPreferences = true
                defer { isApplyingPreferences = false }
                updater.automaticallyDownloadsUpdates = false
            }
            return
        }
        guard enabled != automaticallyInstallsUpdates else { return }
        automaticallyInstallsUpdates = enabled
        userDefaults.set(enabled, forKey: Self.autoInstallDefaultsKey)
    }

    private func applyPreferences(to updater: SPUUpdater) {
        isApplyingPreferences = true
        defer { isApplyingPreferences = false }
        let config = Self.configuration(
            for: updateCheckSchedule,
            automaticallyInstallsUpdates: automaticallyInstallsUpdates
        )
        updater.automaticallyChecksForUpdates = config.automaticallyChecksForUpdates
        updater.automaticallyDownloadsUpdates = config.automaticallyDownloadsUpdates
        if let interval = config.updateCheckInterval {
            updater.updateCheckInterval = interval
        }
    }

    private static func allowedChannels(for updateChannel: String?) -> Set<String>? {
        switch updateChannel {
        case "stable": []
        case "beta": ["beta"]
        case "alpha": ["alpha", "beta"]
        default: nil
        }
    }
}
