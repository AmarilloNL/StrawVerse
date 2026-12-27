import UIKit
import WebKit

/// The Cloudflare check, shown to the user as it is: a full-screen web view of the page with a Close button,
/// as Android's dialog (CloudflareBypassPlugin.java). The user passes the check; nothing on the page is clicked,
/// filled in or scripted by the app. A new cf_clearance for the page's host closes it with that host's cookies.
final class VerificationViewController: UIViewController, WKNavigationDelegate, WKHTTPCookieStoreObserver {
    struct Result {
        let cookies: String
        let userAgent: String
    }

    private let url: URL
    private let host: String
    private let referer: String?
    private let userAgent: String?
    private var webView: WKWebView!
    /// Set until the sheet answers, so it answers once
    private var onFinish: ((Result?) -> Void)?

    init(url: URL, referer: String?, userAgent: String?, onFinish: @escaping (Result?) -> Void) {
        self.url = url
        host = url.host?.lowercased() ?? ""
        self.referer = referer
        self.userAgent = userAgent
        self.onFinish = onFinish
        super.init(nibName: nil, bundle: nil)
        title = "Verification"
        navigationItem.rightBarButtonItem = UIBarButtonItem(title: "Close", style: .plain, target: self, action: #selector(close))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func loadView() {
        webView = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        webView.navigationDelegate = self
        if let userAgent, !userAgent.isEmpty { webView.customUserAgent = userAgent }
        view = webView
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        // The old cf_clearance goes first, as on Android, so the one the check sets is new
        let store = webView.configuration.websiteDataStore.httpCookieStore
        let host = host
        Task { @MainActor [weak self] in
            for cookie in await store.allCookies() where cookie.name == "cf_clearance" && Self.matches(cookie, host: host) {
                await withCheckedContinuation { done in store.delete(cookie) { done.resume() } }
            }
            guard let self, self.onFinish != nil else { return }
            store.add(self)
            var request = URLRequest(url: self.url)
            if let referer = self.referer, !referer.isEmpty { request.setValue(referer, forHTTPHeaderField: "Referer") }
            self.webView.load(request)
        }
    }

    nonisolated func cookiesDidChange(in cookieStore: WKHTTPCookieStore) {
        Task { @MainActor [weak self] in self?.checkForClearance() }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        checkForClearance()
    }

    @objc private func close() {
        finish(nil)
    }

    private func checkForClearance() {
        let store = webView.configuration.websiteDataStore.httpCookieStore
        Task { @MainActor [weak self] in
            let cookies = await store.allCookies()
            guard let self, self.onFinish != nil,
                  cookies.contains(where: { $0.name == "cf_clearance" && Self.matches($0, host: self.host) }) else { return }
            self.finish(Result(cookies: Self.cookieString(cookies, host: self.host), userAgent: self.effectiveUserAgent))
        }
    }

    private func finish(_ result: Result?) {
        guard let onFinish else { return }
        self.onFinish = nil
        webView.configuration.websiteDataStore.httpCookieStore.remove(self)
        webView.stopLoading()
        guard presentingViewController != nil else { return onFinish(result) }
        // The next sheet is shown from here, so this one must be gone first
        dismiss(animated: true) { onFinish(result) }
    }

    /// The UA the backend sent, or WKWebView's own, which has no public getter.
    private var effectiveUserAgent: String {
        if let agent = webView.customUserAgent, !agent.isEmpty { return agent }
        if webView.responds(to: Selector(("_userAgent"))) || webView.responds(to: Selector(("userAgent"))),
           let agent = webView.value(forKey: "userAgent") as? String, !agent.isEmpty {
            return agent
        }
        let version = UIDevice.current.systemVersion.replacingOccurrences(of: ".", with: "_")
        return "Mozilla/5.0 (iPhone; CPU iPhone OS \(version) like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148"
    }

    /// The cookies `host` gets as "name=value; …", the format /api/cf-bypass/save takes (main.js).
    static func cookieString(_ cookies: [HTTPCookie], host: String) -> String {
        cookies.filter { matches($0, host: host) }.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
    }

    /// The host's own cookies and its parent domains' (".example.com") ones.
    static func matches(_ cookie: HTTPCookie, host: String) -> Bool {
        let domain = cookie.domain.lowercased()
        return domain == host || domain == "." + host || (domain.hasPrefix(".") && host.hasSuffix(domain))
    }
}

/// The checks waiting for a sheet, one entry per domain in the order they came; the first one's sheet is on
/// screen. A call for a domain that is already waiting joins it and gets the same answer.
struct VerificationQueue<Waiter> {
    private var entries: [(domain: String, waiters: [Waiter])] = []

    /// True when this waiter's sheet is to show now: nothing else is waiting.
    mutating func add(_ waiter: Waiter, for domain: String) -> Bool {
        if let index = entries.firstIndex(where: { $0.domain == domain }) {
            entries[index].waiters.append(waiter)
            return false
        }
        entries.append((domain, [waiter]))
        return entries.count == 1
    }

    /// Ends the check on screen: its waiters, and the first waiter of the next check to show, if any.
    mutating func finish() -> (done: [Waiter], next: Waiter?) {
        guard !entries.isEmpty else { return ([], nil) }
        let done = entries.removeFirst().waiters
        return (done, entries.first?.waiters.first)
    }
}
