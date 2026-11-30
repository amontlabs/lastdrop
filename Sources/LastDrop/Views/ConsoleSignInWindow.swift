import AppKit
import WebKit

/// A small browser window on the Claude Console, to read one Claude account's API credits. Once the user is signed
/// in, the Console's session cookie is checked against the Console and kept in lastdrop's own keychain item for
/// that account. Each window starts with an empty, private store, so two accounts can use two Console logins.
@MainActor
final class ConsoleSignInWindow: NSObject, NSWindowDelegate, WKUIDelegate {
    private static var current: ConsoleSignInWindow?
    private static let startURL = URL(string: ConsoleCredits.base + "/settings/billing")!

    private let accountKey: String
    private let window: NSWindow
    private let web: WKWebView
    private let completion: (Bool) -> Void
    private var timer: Timer?
    private var tried: Set<String> = []
    private var checking = false
    private var finished = false

    static func present(accountKey: String, accountName: String, completion: @escaping (Bool) -> Void) {
        if let current {
            guard current.accountKey != accountKey else { current.window.makeKeyAndOrderFront(nil); NSApp.activate(); return }
            current.window.close()
        }
        current = ConsoleSignInWindow(accountKey: accountKey, accountName: accountName, completion: completion)
    }

    private init(accountKey: String, accountName: String, completion: @escaping (Bool) -> Void) {
        self.accountKey = accountKey
        self.completion = completion
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        web = WKWebView(frame: NSRect(x: 0, y: 0, width: 520, height: 720), configuration: config)
        // Google refuses to sign in inside an app's web view that says so; the Console is a Safari page here.
        web.customUserAgent = ConsoleCredits.userAgent
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 720),
                          styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        super.init()
        web.uiDelegate = self
        window.title = "Claude Console: API credits for \(accountName)"
        window.contentView = web
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        web.load(URLRequest(url: Self.startURL))
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.scan() }
        }
    }

    /// Links and sign-in pages that ask for a new window open here instead.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        webView.load(navigationAction.request)
        return nil
    }

    /// The Console's `sessionKey` cookie, once there is one.
    private func scan() {
        guard !checking, !finished else { return }
        checking = true
        web.configuration.websiteDataStore.httpCookieStore.getAllCookies { cookies in
            MainActor.assumeIsolated {
                let found = cookies.filter { $0.name == "sessionKey" && Self.isConsole($0.domain) }.map(\.value)
                self.check(found)
            }
        }
    }

    nonisolated static func isConsole(_ domain: String) -> Bool {
        let host = domain.hasPrefix(".") ? String(domain.dropFirst()) : domain
        return host == "claude.com" || host.hasSuffix(".claude.com")
    }

    private func check(_ found: [String]) {
        let fresh = found.filter { !$0.isEmpty && !tried.contains($0) }
        tried.formUnion(fresh)
        guard !fresh.isEmpty else { checking = false; return }
        Task {
            var working: String?
            for session in fresh where (try? await ConsoleCredits.organizations(session: session)) != nil {
                working = session
                break
            }
            checking = false
            if let working, Keychain.writeOwn(service: ConsoleCredits.service, account: ConsoleCredits.sessionItem(accountKey), value: working) {
                finished = true
                window.close()
            }
        }
    }

    func windowWillClose(_ notification: Notification) {
        timer?.invalidate()
        completion(finished)
        if Self.current === self { Self.current = nil }
    }
}
