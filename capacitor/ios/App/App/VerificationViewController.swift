import UIKit

// Not written yet: the tests for it come first.
final class VerificationViewController: UIViewController {
    static func cookieString(_ cookies: [HTTPCookie], host: String) -> String { "" }
}

struct VerificationQueue<Waiter> {
    mutating func add(_ waiter: Waiter, for domain: String) -> Bool { false }
    mutating func finish() -> (done: [Waiter], next: Waiter?) { ([], nil) }
}
