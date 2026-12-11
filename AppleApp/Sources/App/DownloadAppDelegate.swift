#if os(iOS)
import UIKit
import UserNotifications
import SwiftUI
import BitChordShared

final class DownloadAppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        return true
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                             didReceive response: UNNotificationResponse) async {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier,
              let year = AnnualReplayReminders.year(from: response.notification.request.identifier) else { return }
        await MainActor.run {
            AnnualReplayNotificationPresenter.shared.open(year: year, target: response.targetScene as? UIWindowScene)
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                             willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        AnnualReplayReminders.year(from: notification.request.identifier) == nil ? [] : [.banner, .list, .sound]
    }

    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        FileDownloadTransport.shared.handleBackgroundEvents(identifier: identifier, completion: completionHandler)
    }
}

/// A notification may arrive over any SwiftUI sheet, including view-local
/// pickers. Present from its scene's visible controller to preserve that
/// screen and its edits. An ordinary library tap still uses its SwiftUI cover.
@MainActor
final class AnnualReplayNotificationPresenter {
    static let shared = AnnualReplayNotificationPresenter()
    private var pending: (year: Int, sceneID: String?)?
    private var retry: Task<Void, Never>?
    private weak var shown: UIViewController?
    private var shownYear: Int?

    func open(year: Int, target: UIWindowScene?) {
        guard AnnualReplaySeason.current()?.year == year else { return }
        pending = (year, target?.session.persistentIdentifier)
        resume()
    }

    func resume() {
        let season = AnnualReplaySeason.current()
        if let shown, shownYear != season?.year {
            shown.presentingViewController?.dismiss(animated: false)
        }
        retry?.cancel()
        retry = nil
        guard let pending else { return }
        guard let season, pending.year == season.year else { self.pending = nil; return }

        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: {
            $0.activationState == .foregroundActive &&
                (pending.sceneID == nil || $0.session.persistentIdentifier == pending.sceneID)
        }) else { return } // RootView retries on scene activation, including cold launch.
        guard var top = scene.keyWindow?.rootViewController else { retryWhenStable(); return }
        var stack = [top]
        while let next = top.presentedViewController {
            stack.append(next)
            top = next
        }
        guard top.viewIfLoaded?.window != nil, !(top is UIAlertController),
              !stack.contains(where: { $0.isBeingDismissed || $0.isBeingPresented || $0.transitionCoordinator != nil })
        else { retryWhenStable(); return }

        // A share sheet may cover an existing annual story. Return to that
        // story by closing only its child presentations, preserving its page.
        if let existing = stack.reversed().first(where: { controller in
            if controller === shown, shownYear == season.year { return true }
            guard let view = controller.viewIfLoaded else { return false }
            return AnnualReplayPresentationMarker.isShowing(year: season.year, in: view)
        }) {
            if existing.presentedViewController != nil { existing.dismiss(animated: true) }
            self.pending = nil
            return
        }
        let services = AppServices.shared
        weak var presentedHost: UIViewController?
        let host = UIHostingController(rootView: AnnualReplayEntry(season: season, close: {
            presentedHost?.presentingViewController?.dismiss(animated: true)
        })
            .environment(services.controller)
            .environment(services.appModel)
            .environment(services.auth)
            .environment(\.locale, services.appModel.appLanguage.isEmpty ? .autoupdatingCurrent : Locale(identifier: services.appModel.appLanguage)))
        host.modalPresentationStyle = .overFullScreen
        host.view.backgroundColor = .black
        presentedHost = host
        top.present(host, animated: true)
        guard host.presentingViewController != nil else { retryWhenStable(); return }
        shown = host
        shownYear = season.year
        self.pending = nil
    }

    private func retryWhenStable() {
        retry = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            self?.resume()
        }
    }
}

enum AnnualReplayReminders {
    private static let prefix = "bitchord.annual-replay."

    static func year(from identifier: String) -> Int? {
        guard identifier.hasPrefix(prefix) else { return nil }
        return Int(identifier.dropFirst(prefix.count))
    }

    @MainActor private static var scheduling = false

    @MainActor static func schedule() async {
        #if DEBUG && targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("--verify-annual-replay") { return }
        #endif
        guard !scheduling else { return }
        scheduling = true
        defer { scheduling = false }
        let center = UNUserNotificationCenter.current()
        do {
            switch await center.notificationSettings().authorizationStatus {
            case .notDetermined:
                guard try await center.requestAuthorization(options: [.alert, .sound]) else { return }
            case .authorized, .provisional, .ephemeral: break
            default: return
            }

            // A repeated request would keep the first year's text forever.
            // Queue distinct years, replenishing them when the app is active.
            let pending = await center.pendingNotificationRequests()
            for year in AnnualReplaySeason.reminderYears(after: Date()) {
                let id = prefix + String(year)
                let content = UNMutableNotificationContent()
                content.title = "BitChord"
                content.body = String(format: NSLocalizedString("Check Replay %@ and look back on your year in music!", comment: "Annual Replay reminder"),
                                      String(year))
                content.sound = .default
                if pending.contains(where: { $0.identifier == id && $0.content.body == content.body }) { continue }
                var components = AnnualReplaySeason.reminderComponents(year: year)
                components.calendar = Calendar(identifier: .gregorian)
                let trigger = UNCalendarNotificationTrigger(dateMatching: components, repeats: false)
                try await center.add(UNNotificationRequest(identifier: id, content: content, trigger: trigger))
            }
        } catch {
            DebugLog.shared.d(message: "Annual Replay reminder scheduling failed: \(error.localizedDescription)")
        }
    }
}
#endif
