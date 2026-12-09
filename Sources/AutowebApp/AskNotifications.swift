import AppKit
import AutowebCore
import UserNotifications

/// Keeps the Dock badge at the number of workspaces waiting on `autoweb ask`. While another app is active, each new
/// question also posts a macOS notification; clicking it brings Autoweb forward on the waiting tab. It watches the
/// model, so an ask that starts, gets its answer, times out, fails, or loses its tab or workspace updates both.
/// Nothing here activates Autoweb or raises the window for an agent: only the person's click on the notification does.
@MainActor
final class AskNotifications: NSObject, UNUserNotificationCenterDelegate {
    private let model: BrowserModel
    private weak var window: MainWindow?
    /// Each waiting workspace's question, as of the last look at the model.
    private var waiting: [String: AskBadge.Wait] = [:]
    /// nil outside a real, non-test `.app`: an unbundled binary has no notification center, and a test build must
    /// never put the macOS permission prompt in front of an automated run.
    private let center: UNUserNotificationCenter?

    init(model: BrowserModel, window: MainWindow) {
        self.model = model
        self.window = window
        let canNotify = Bundle.main.bundleURL.pathExtension == "app" && !Autoweb.isTestBuild(Autoweb.bundleIdentifier)
        center = canNotify ? UNUserNotificationCenter.current() : nil
        super.init()
        center?.delegate = self
        // A question from before a quit or crash has no agent waiting on it now.
        center?.removeAllDeliveredNotifications()
        track()
    }

    private func track() {
        let now = withObservationTracking {
            Self.waits(in: model)
        } onChange: { [weak self] in
            Task { @MainActor in self?.track() }
        }
        let change = AskBadge.transition(from: waiting, to: now)
        waiting = now
        let label = AskBadge.dockBadgeLabel(waitingCount: now.count) ?? ""
        if (NSApp.dockTile.badgeLabel ?? "") != label { NSApp.dockTile.badgeLabel = label }
        for workspace in change.ended { withdraw(workspace) }
        if !NSApp.isActive { change.started.forEach(post) }
    }

    /// The first tab with an open ask bar in each workspace. `ask` runs one at a time per workspace.
    private static func waits(in model: BrowserModel) -> [String: AskBadge.Wait] {
        var result: [String: AskBadge.Wait] = [:]
        for workspace in model.workspaces {
            for tab in workspace.tabs {
                if let question = tab.askMessage {
                    result[workspace.name] = AskBadge.Wait(workspace: workspace.name, tabID: tab.id, question: question)
                    break
                }
            }
        }
        return result
    }

    private func post(_ wait: AskBadge.Wait) {
        guard let center else { return }
        let content = UNMutableNotificationContent()
        content.title = AskBadge.notificationTitle(workspace: wait.workspace)
        content.body = AskBadge.notificationBody(question: wait.question,
                                                 secrets: window?.browser?.secrets[wait.workspace] ?? [])
        content.sound = .default
        content.userInfo = ["workspace": wait.workspace, "tabID": wait.tabID]
        let request = UNNotificationRequest(
            identifier: AskBadge.notificationIdentifier(workspace: wait.workspace), content: content, trigger: nil)
        // Off the command's path: the ask bar is already up, and the agent never waits on the notification.
        Task { [weak self] in
            let settings = await center.notificationSettings()
            switch settings.authorizationStatus {
            case .notDetermined:
                // macOS shows its prompt as a notification banner; the app does not come forward.
                guard (try? await center.requestAuthorization(options: [.alert, .sound])) == true else { return }
            case .denied:
                return
            default:
                break
            }
            try? await center.add(request)
            // The ask can end while the request is on its way; nothing may stay behind for a question nobody asks.
            if self?.waiting[wait.workspace] != wait { self?.withdraw(wait.workspace) }
        }
    }

    private func withdraw(_ workspace: String) {
        let ids = [AskBadge.notificationIdentifier(workspace: workspace)]
        center?.removePendingNotificationRequests(withIdentifiers: ids)
        center?.removeDeliveredNotifications(withIdentifiers: ids)
    }

    /// The person clicked the notification: Autoweb comes forward on the waiting tab, or on the workspace's current
    /// tab when that one is gone.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse) async {
        let info = response.notification.request.content.userInfo
        let workspace = info["workspace"] as? String
        let tabID = info["tabID"] as? Int
        await reveal(workspace: workspace, tabID: tabID)
    }

    private func reveal(workspace: String?, tabID: Int?) {
        guard let window else { return }
        let tab = tabID.flatMap(model.tab(id:)) ?? workspace.flatMap(model.workspace(named:))?.currentTab
        NSApp.activate()
        if let tab {
            // Shows the tab and raises the window now, or as soon as the activation lands.
            window.open(.tab(tab.id))
        } else {
            window.showForPerson(nil)
        }
    }
}
