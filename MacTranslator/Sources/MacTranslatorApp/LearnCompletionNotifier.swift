import Foundation
import MacTranslatorCore
import UserNotifications

enum LearnCompletionNotification: Sendable {
    case practiceReady
    case gradingComplete
    case requestFailed

    fileprivate var title: String {
        switch self {
        case .practiceReady:
            "Learn practice is ready"
        case .gradingComplete:
            "Learn grading is complete"
        case .requestFailed:
            "Learn request failed"
        }
    }

    fileprivate var body: String {
        switch self {
        case .practiceReady:
            "Your next five expressions are ready. Return to Mac Translator to begin."
        case .gradingComplete:
            "Your five answers have been graded. Return to review the feedback."
        case .requestFailed:
            "Return to Mac Translator to view the error and retry."
        }
    }
}

actor LearnCompletionNotifier {
    static let shared = LearnCompletionNotifier()

    private let notificationCenter: UNUserNotificationCenter
    private let diagnosticLogger: DiagnosticLogger
    private var authorizationTask: Task<Bool, Never>?

    init(
        notificationCenter: UNUserNotificationCenter = .current(),
        diagnosticLogger: DiagnosticLogger = .shared
    ) {
        self.notificationCenter = notificationCenter
        self.diagnosticLogger = diagnosticLogger
    }

    func prepareAuthorization() {
        _ = authorizationTaskIfNeeded()
    }

    func post(_ event: LearnCompletionNotification) async {
        _ = await authorizationTaskIfNeeded().value
        let settings = await notificationCenter.notificationSettings()
        guard settings.authorizationStatus == .authorized
            || settings.authorizationStatus == .provisional else {
            return
        }

        let content = UNMutableNotificationContent()
        content.title = event.title
        content.body = event.body
        content.sound = .default
        content.threadIdentifier = "learn"

        do {
            try await notificationCenter.add(
                UNNotificationRequest(
                    identifier: "learn-\(UUID().uuidString)",
                    content: content,
                    trigger: nil
                )
            )
            diagnosticLogger.event(
                "learning_notification_posted",
                component: "learn",
                details: ["title": .string(event.title)]
            )
        } catch {
            diagnosticLogger.event(
                "learning_notification_failed",
                level: .warning,
                component: "learn",
                failure: DiagnosticFailure.from(error),
                details: ["title": .string(event.title)]
            )
        }
    }

    private func authorizationTaskIfNeeded() -> Task<Bool, Never> {
        if let authorizationTask {
            return authorizationTask
        }

        let notificationCenter = notificationCenter
        let diagnosticLogger = diagnosticLogger
        let task = Task {
            let settings = await notificationCenter.notificationSettings()
            switch settings.authorizationStatus {
            case .authorized, .provisional:
                return true
            case .notDetermined:
                do {
                    let granted = try await notificationCenter.requestAuthorization(
                        options: [.alert, .sound]
                    )
                    diagnosticLogger.event(
                        "learning_notification_authorization_completed",
                        component: "learn",
                        details: ["granted": .boolean(granted)]
                    )
                    return granted
                } catch {
                    diagnosticLogger.event(
                        "learning_notification_authorization_failed",
                        level: .warning,
                        component: "learn",
                        failure: DiagnosticFailure.from(error)
                    )
                    return false
                }
            case .denied:
                diagnosticLogger.event(
                    "learning_notification_authorization_denied",
                    level: .warning,
                    component: "learn"
                )
                return false
            @unknown default:
                return false
            }
        }
        authorizationTask = task
        return task
    }
}
