import UIKit
import WebKit

/// The backend's requests to a host whose Cloudflare check passed in the sheet, sent by the browser engine that
/// passed it (NativeRequests): Cloudflare accepts that check's cf_clearance only from WebKit, not from URLSession.
/// One hidden WKWebView per origin, on the sheet's cookie store, holds nothing but an empty page of our own
/// (loadHTMLString: no request to the site) and runs only our own fetch script. The site's pages are never
/// loaded, shown, clicked, scripted or submitted: every navigation but our own empty page is cancelled, and a
/// challenge answer comes back as it is, for the sheet to show to the user.
final class BrowserFetch {
    struct Answer {
        let status: Int
        let headers: [String: String]
        let body: Data
    }

    /// The hidden page could not be used (it did not load, or WebKit ended it); URLSession sends the request instead
    struct Unavailable: Error {}

    /// The user agent the sheet passed its check with, per host (CloudflareBypassPlugin.finishVerification)
    @MainActor static var userAgents: [String: String] = [:]

    static let emptyPage = "<!doctype html><meta charset=utf-8>"

    /// Headers WebKit sets itself or refuses from a script; cookies come from the store
    static let browserHeaders: Set<String> = ["cookie", "user-agent", "accept-encoding", "host", "connection",
                                              "content-length", "referer"]

    private let timeout: TimeInterval
    private let idleTimeout: TimeInterval
    @MainActor private var pages: [String: Page] = [:]
    /// Every navigation a hidden page allowed (its own empty page only) or cancelled
    @MainActor private(set) var allowedNavigations = 0
    @MainActor private(set) var cancelledNavigations = 0

    init(timeout: TimeInterval = NativeRequests.timeout, idleTimeout: TimeInterval = 300) {
        self.timeout = timeout
        self.idleTimeout = idleTimeout
    }

    /// "scheme://host[:port]", the page a request is sent from
    static func origin(_ url: URL) -> URL? {
        guard let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme), let host = url.host?.lowercased()
        else { return nil }
        var components = URLComponents()
        components.scheme = scheme
        components.host = host
        components.port = url.port
        components.path = "/"
        return components.url
    }

    /// Sends one request from `url`'s origin; throws CancellationError when its task is cancelled,
    /// NativeRequests.Failure on a timeout or an answer over 30 MB, any other error when the browser could not send it.
    @MainActor func fetch(_ url: URL, method: String, headers: [String: String], body: Data?, userAgent: String?,
                          referer: URL?) async throws -> Answer {
        guard let origin = Self.origin(url) else { throw Unavailable() }
        let host = url.host?.lowercased() ?? ""
        let agent: String
        if let sheet = Self.userAgents[host], !sheet.isEmpty {
            agent = sheet
        } else if let userAgent, !userAgent.isEmpty {
            agent = userAgent
        } else {
            agent = VerificationViewController.defaultUserAgent
        }
        let page = try await self.page(origin, userAgent: agent)
        page.running += 1
        page.idle?.cancel()
        defer {
            page.running -= 1
            if page.running == 0 { scheduleIdle(page, origin: origin) }
        }
        try Task.checkCancellation()

        throw Unavailable()
    }

    /// Tests: the hidden view of `url`'s origin, if there is one
    @MainActor func view(for url: URL) -> WKWebView? {
        Self.origin(url).flatMap { pages[$0.absoluteString]?.view }
    }

    @MainActor private func page(_ origin: URL, userAgent: String) async throws -> Page {
        let key = origin.absoluteString
        let page: Page
        if let existing = pages[key] {
            page = existing
            if page.view.customUserAgent != userAgent { page.view.customUserAgent = userAgent }
        } else {
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = .default()
            let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 1, height: 1), configuration: configuration)
            view.customUserAgent = userAgent
            view.isUserInteractionEnabled = false
            view.accessibilityElementsHidden = true
            page = Page(view: view, origin: origin, owner: self)
            pages[key] = page
            page.start()
        }
        do {
            try await page.ready()
        } catch {
            drop(page, origin: origin)
            throw error
        }
        return page
    }

    @MainActor private func scheduleIdle(_ page: Page, origin: URL) {
        let delay = UInt64(idleTimeout * 1_000_000_000)
        page.idle = Task { @MainActor [weak self, weak page] in
            try? await Task.sleep(nanoseconds: delay)
            guard !Task.isCancelled, let self, let page, page.running == 0 else { return }
            self.drop(page, origin: origin)
        }
    }

    @MainActor fileprivate func drop(_ page: Page, origin: URL) {
        guard pages[origin.absoluteString] === page else { return }
        pages[origin.absoluteString] = nil
        page.view.stopLoading()
        page.view.navigationDelegate = nil
    }

    @MainActor fileprivate func counted(allowed: Bool) {
        if allowed { allowedNavigations += 1 } else { cancelledNavigations += 1 }
    }

    /// One origin's hidden view: our empty page, and every other navigation cancelled
    private final class Page: NSObject, WKNavigationDelegate {
        let view: WKWebView
        var running = 0
        var idle: Task<Void, Never>?
        private let origin: URL
        private weak var owner: BrowserFetch?
        private var navigation: WKNavigation?
        private var pageAllowed = false
        private var loaded = false
        private var failed = false
        private var waiting: [CheckedContinuation<Void, Error>] = []

        init(view: WKWebView, origin: URL, owner: BrowserFetch) {
            self.view = view
            self.origin = origin
            self.owner = owner
            super.init()
            view.navigationDelegate = self
        }

        func start() {
            navigation = view.loadHTMLString(BrowserFetch.emptyPage, baseURL: origin)
        }

        func ready() async throws {
            if loaded { return }
            if failed { throw Unavailable() }
            try await withCheckedThrowingContinuation { waiting.append($0) }
        }

        private func settle(_ ok: Bool) {
            if ok { loaded = true } else { failed = true }
            let done = waiting
            waiting = []
            done.forEach { ok ? $0.resume() : $0.resume(throwing: Unavailable()) }
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async
            -> WKNavigationActionPolicy {
            // Our empty page alone: loadHTMLString's navigation to the origin, once, before it loaded
            let url = navigationAction.request.url?.absoluteString
            let own = !pageAllowed && !loaded && navigationAction.targetFrame?.isMainFrame != false
                && (url == origin.absoluteString || url == "about:blank")
            if own { pageAllowed = true }
            owner?.counted(allowed: own)
            return own ? .allow : .cancel
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            if navigation === self.navigation, !loaded { settle(true) }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            if navigation === self.navigation, !loaded { settle(false) }
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            if navigation === self.navigation, !loaded { settle(false) }
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            NSLog("[cf] hidden page ended")
            if !loaded { settle(false) }
            owner?.drop(self, origin: origin)
        }
    }
}
