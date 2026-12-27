import Foundation
import Observation
import Sparkle

enum UpdateCheckSchedule: String, CaseIterable, Identifiable {
    case silent
    case onLaunch
    case daily
    case weekly
    case monthly
    case never

    var id: String { rawValue }

    var title: String {
        switch self {
        case .silent: L10n.string("运行时静默")
        case .onLaunch: L10n.string("启动时")
        case .daily: L10n.string("每日一次")
        case .weekly: L10n.string("每周一次")
        case .monthly: L10n.string("每月一次")
        case .never: L10n.string("从不")
        }
    }
}

@MainActor
@Observable
final class ApplicationUpdateController: NSObject, SPUUpdaterDelegate {
    static let shared = ApplicationUpdateController()

    private static let scheduleDefaultsKey = "InletUpdateCheckSchedule"
    private static let dailyInterval: TimeInterval = 86_400
    private static let weeklyInterval: TimeInterval = 604_800
    private static let monthlyInterval: TimeInterval = 2_592_000

    private let allowedUpdateChannels: Set<String>
    private let hasValidUpdateChannel: Bool
    @ObservationIgnored private var availabilityObservation: NSKeyValueObservation?
    @ObservationIgnored private var updaterController: SPUStandardUpdaterController?

    private(set) var canCheckForUpdates = false
    private(set) var updateCheckSchedule: UpdateCheckSchedule

    private override init() {
        let updateChannel = Bundle.main.object(forInfoDictionaryKey: "InletUpdateChannel") as? String
        let channels = Self.allowedChannels(for: updateChannel)
        allowedUpdateChannels = channels ?? []
        hasValidUpdateChannel = channels != nil
        updateCheckSchedule = Self.loadInitialSchedule()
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

        // Apply the persisted schedule before starting Sparkle so startup never fires a stale check.
        let controller = SPUStandardUpdaterController(
            startingUpdater: false,
            updaterDelegate: self,
            userDriverDelegate: nil
        )
        applySchedule(updateCheckSchedule, to: controller.updater)
        controller.startUpdater()
        updaterController = controller
        availabilityObservation = controller.updater.observe(\.canCheckForUpdates, options: [.initial, .new]) { [weak self] updater, _ in
            MainActor.assumeIsolated {
                self?.canCheckForUpdates = updater.canCheckForUpdates
            }
        }
        if updateCheckSchedule == .onLaunch {
            controller.updater.checkForUpdatesInBackground()
        }
    }

    func checkForUpdates() {
        updaterController?.checkForUpdates(nil)
    }

    func setUpdateCheckSchedule(_ schedule: UpdateCheckSchedule) {
        updateCheckSchedule = schedule
        UserDefaults.standard.set(schedule.rawValue, forKey: Self.scheduleDefaultsKey)
        if let updater = updaterController?.updater {
            applySchedule(schedule, to: updater)
        }
    }

    func allowedChannels(for updater: SPUUpdater) -> Set<String> {
        allowedUpdateChannels
    }

    private func applySchedule(_ schedule: UpdateCheckSchedule, to updater: SPUUpdater) {
        switch schedule {
        case .silent:
            updater.automaticallyChecksForUpdates = true
            updater.automaticallyDownloadsUpdates = true
            updater.updateCheckInterval = Self.dailyInterval
        case .onLaunch:
            updater.automaticallyChecksForUpdates = false
            updater.automaticallyDownloadsUpdates = false
        case .daily:
            updater.automaticallyChecksForUpdates = true
            updater.automaticallyDownloadsUpdates = false
            updater.updateCheckInterval = Self.dailyInterval
        case .weekly:
            updater.automaticallyChecksForUpdates = true
            updater.automaticallyDownloadsUpdates = false
            updater.updateCheckInterval = Self.weeklyInterval
        case .monthly:
            updater.automaticallyChecksForUpdates = true
            updater.automaticallyDownloadsUpdates = false
            updater.updateCheckInterval = Self.monthlyInterval
        case .never:
            updater.automaticallyChecksForUpdates = false
            updater.automaticallyDownloadsUpdates = false
        }
    }

    private static func loadInitialSchedule() -> UpdateCheckSchedule {
        let defaults = UserDefaults.standard
        if let rawValue = defaults.string(forKey: scheduleDefaultsKey),
           let schedule = UpdateCheckSchedule(rawValue: rawValue) {
            return schedule
        }
        if let automaticChecks = defaults.object(forKey: "SUEnableAutomaticChecks") as? Bool,
           !automaticChecks {
            return .never
        }
        if defaults.bool(forKey: "SUAutomaticallyUpdate") {
            return .silent
        }
        return .daily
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
