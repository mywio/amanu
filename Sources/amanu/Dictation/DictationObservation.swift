import Foundation

/// NotificationCenter owns a thread-safe observation token. Keeping its
/// lifetime outside a UI actor lets Swift 6 release it from a nonisolated deinit.
final class DictationObservation: @unchecked Sendable {
    private let center: NotificationCenter
    private let token: NSObjectProtocol

    init(name: Notification.Name, center: NotificationCenter = .default,
         using handler: @escaping @Sendable (Notification) -> Void) {
        self.center = center
        token = center.addObserver(forName: name, object: nil, queue: .main, using: handler)
    }

    deinit { center.removeObserver(token) }
}
