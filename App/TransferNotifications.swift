import Foundation
import UIKit
import UserNotifications

// Build 75 (NX075-08): when a transfer ends while NewExplorer is in the background or the iPhone is locked,
// a local notification says how it ended. It names no file, folder, path or server: only how many items,
// how much and how it ended. Permission is asked once, the first time a transfer runs longer than a few
// seconds; if it is refused, nothing is posted and transfers are never held up.

/// How a transfer ended, as far as a notification needs to know.
enum TransferNotificationOutcome: Equatable {
    case done
    /// It stopped with an error.
    case failed
    /// The last item may or may not have been written; the person should check it.
    case uncertain
    /// iOS stopped it in the background (the Stop button outside the app, or the system needed the resources).
    case backgroundStopped
    /// iOS let the short background time run out: the transfer waits until NewExplorer is opened again.
    case backgroundPaused
    /// The person stopped it; nothing to tell them.
    case cancelled
}

struct TransferNotificationContent: Equatable {
    let title: String
    let body: String
}

/// What the notifications need from the system, so tests can stand in for it.
@MainActor
protocol TransferNotificationCenter: AnyObject {
    func requestAuthorization() async -> Bool
    func isAuthorized() async -> Bool
    func post(identifier: String, content: TransferNotificationContent) async
}

@MainActor
final class SystemTransferNotificationCenter: TransferNotificationCenter {
    /// Build 75 CI fix: made with nothing to guard, so it can be a default argument outside the main actor.
    nonisolated init() {}
    func requestAuthorization() async -> Bool {
        #if DEBUG
        // The code tests run in the app. On a slow Mac a copy of theirs can take long enough for iOS to ask, nobody answers,
        // and the app stays inactive under that question.
        if NSClassFromString("XCTestCase") != nil { return false }
        #endif
        return (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) ?? false
    }
    func isAuthorized() async -> Bool {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral: return true
        default: return false
        }
    }
    func post(identifier: String, content: TransferNotificationContent) async {
        let made = UNMutableNotificationContent()
        made.title = content.title
        made.body = content.body
        made.sound = .default
        let request = UNNotificationRequest(identifier: identifier, content: made, trigger: nil)
        try? await UNUserNotificationCenter.current().add(request)
    }
}

@MainActor
final class TransferNotifications {
    static let shared = TransferNotifications()
    nonisolated static let askedKey = "transferNotificationsAsked.v1"
    /// A transfer longer than this asks for permission (once).
    nonisolated static let askAfter: TimeInterval = 3

    private let center: TransferNotificationCenter
    private let defaults: UserDefaults
    private let inForeground: @MainActor () -> Bool
    private var asking = false
    /// Build 75 review (MED-09): the notification being handed to iOS, so the background time can be held
    /// until it is.
    private(set) var posting: Task<Void, Never>?

    init(center: TransferNotificationCenter = SystemTransferNotificationCenter(),
         defaults: UserDefaults = .standard,
         inForeground: @escaping @MainActor () -> Bool = { UIApplication.shared.applicationState == .active }) {
        self.center = center
        self.defaults = defaults
        self.inForeground = inForeground
    }

    /// Called while a transfer runs; asks for permission once it has run longer than `askAfter`.
    func transferRunning(for seconds: TimeInterval) {
        guard seconds > Self.askAfter, !asking, !defaults.bool(forKey: Self.askedKey) else { return }
        // Asked only while the person can see the question.
        guard inForeground() else { return }
        asking = true
        defaults.set(true, forKey: Self.askedKey)
        Task {
            _ = await center.requestAuthorization()
            asking = false
        }
    }

    /// A transfer ended. Posts only outside the app, only with permission, and never with a name.
    func transferEnded(_ outcome: TransferNotificationOutcome, move: Bool, finished: Int, count: Int, bytes: Int64) {
        guard !inForeground(), let content = Self.content(outcome, move: move, finished: finished, count: count, bytes: bytes) else {
            return
        }
        let center = self.center
        posting = Task {
            guard await center.isAuthorized() else { return }
            await center.post(identifier: "transfer-" + UUID().uuidString, content: content)
        }
    }

    /// iOS let the transfer's short background time run out (no continued task): it carries on when the
    /// person opens NewExplorer again.
    func backgroundTimeEnded(finished: Int, count: Int) {
        transferEnded(.backgroundPaused, move: false, finished: finished, count: count, bytes: 0)
    }

    /// The words of a notification: counts, size and outcome only.
    nonisolated static func content(_ outcome: TransferNotificationOutcome, move: Bool, finished: Int, count: Int,
                                    bytes: Int64) -> TransferNotificationContent? {
        let size = ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
        let items = count == 1 ? "1 item" : "\(count) items"
        switch outcome {
        case .cancelled:
            return nil
        case .done:
            return TransferNotificationContent(title: move ? "Move finished" : "Copy finished",
                                               body: (move ? "Moved " : "Copied ") + items + " (" + size + ").")
        case .failed:
            return TransferNotificationContent(title: move ? "Move stopped" : "Copy stopped",
                                               body: "\(finished) of \(items) finished. Open NewExplorer to see what happened.")
        case .uncertain:
            return TransferNotificationContent(title: "Check the last item",
                                               body: "NewExplorer couldn’t confirm that the last item was saved. Open the app to check it.")
        case .backgroundStopped:
            let done = count > 0 ? " \(finished) of \(items) finished." : ""
            return TransferNotificationContent(title: move ? "Move stopped" : "Copy stopped",
                                               body: "iOS stopped the transfer in the background." + done + " Open NewExplorer to see what’s left.")
        case .backgroundPaused:
            let done = count > 0 ? " \(finished) of \(items) finished." : ""
            return TransferNotificationContent(title: "Transfer paused",
                                               body: "iOS paused the transfer in the background." + done + " Open NewExplorer to carry on.")
        }
    }
}
