// Internal pages (settings, updates, history, bookmarks, downloads, passwords):
// the polished Electron HTML is bundled and loaded into a WKWebView, with a
// native `breezeInternal` bridge injected so the pages behave like in Electron.

import Cocoa
import WebKit

enum InternalPage: String, CaseIterable {
    case updates, settings, history, bookmarks, downloads, passwords, onboarding, reminders

    var file: String {
        switch self {
        case .passwords: return "passwords.html"
        default: return "\(rawValue).html"
        }
    }
    var title: String {
        switch self {
        case .updates: return "What's New"
        case .settings: return "Settings"
        case .history: return "History"
        case .bookmarks: return "Bookmarks"
        case .downloads: return "Downloads"
        case .passwords: return "Passwords"
        case .onboarding: return "Welcome to Breeze"
        case .reminders: return "Reminders"
        }
    }

    /// Only recognized app-bundled pages have the native settings bridge.
    static func bundledPage(at url: URL?) -> InternalPage? {
        guard let url, url.isFileURL else { return nil }
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        return allCases.first { page in
            Bundle.main.resourceURL?.appendingPathComponent("ui/\(page.file)")
                .standardizedFileURL.resolvingSymlinksInPath().path == path
        }
    }

    private static let bundledPathsJSON: String = {
        let paths = allCases.flatMap { page -> [String] in
            guard let url = Bundle.main.resourceURL?.appendingPathComponent("ui/\(page.file)") else { return [] }
            return [url.standardizedFileURL.path, url.standardizedFileURL.resolvingSymlinksInPath().path]
        }
        return String(decoding: (try? JSONEncoder().encode(paths)) ?? Data("[]".utf8), as: UTF8.self)
    }()

    static var bridgePageGuard: String {
        """
        if (location.protocol !== 'file:') return;
        try { if (!\(bundledPathsJSON).includes(decodeURIComponent(location.pathname))) return; } catch (_) { return; }
        """
    }

    static func guardedScript(_ body: String) -> String {
        "(() => {\n\(bridgePageGuard)\n\(body)\n})();"
    }

    /// Resolve the HTML file: bundled Resources/ui first, dev fallback to repo ui/.
    func fileURL() -> URL? {
        if let r = Bundle.main.resourceURL?.appendingPathComponent("ui/\(file)"),
           FileManager.default.fileExists(atPath: r.path) { return r }
        for p in ["../ui/\(file)", "ui/\(file)"] {
            let u = URL(fileURLWithPath: p)
            if FileManager.default.fileExists(atPath: u.path) { return u }
        }
        return nil
    }
}

/// JS injected at documentStart on file:// pages — defines window.breezeInternal.
/// Query methods round-trip through the `breezeMsg` handler + a promise registry;
/// `theme` and settings are answered from values the native side bakes in via
/// evaluateJavaScript right after navigation commits.
let breezeBridgeJS = """
(function () {
  \(InternalPage.bridgePageGuard)
  window.__bzReq = {}; var __id = 0;
  window.__bzResolve = function (id, json) {
    var r = window.__bzReq[id]; if (r) { r(JSON.parse(json)); delete window.__bzReq[id]; }
  };
  function call(method, args) {
    return new Promise(function (res) {
      var id = ++__id; window.__bzReq[id] = res;
      window.webkit.messageHandlers.breezeMsg.postMessage({ id: id, method: method, args: args || {} });
    });
  }
  function send(method, args) {
    window.webkit.messageHandlers.breezeMsg.postMessage({ method: method, args: args || {} });
  }
  if (window.__bzTheme === undefined) window.__bzTheme = matchMedia('(prefers-color-scheme: dark)').matches ? 'dark' : 'light';
  if (window.__bzSettings === undefined) window.__bzSettings = {};
  window.breezeInternal = {
    get theme() { return window.__bzTheme; },
    getSettings: function () { return Promise.resolve(window.__bzSettings); },
    getSuggestions: function () { return Promise.resolve([]); },
    setSetting: function (key, value) { send('setSetting', { key: key, value: value }); },
    onSettings: function (cb) { window.__bzOnSettings = cb; },
    onTheme: function (cb) { window.__bzOnTheme = cb; },
    getBookmarks: function () { return call('getBookmarks'); },
    removeBookmark: function (url) { send('removeBookmark', { url: url }); },
    onBookmarks: function (cb) { window.__bzOnBookmarks = cb; },
    getHistory: function () { return call('getHistory'); },
    clearHistory: function () { send('clearHistory'); },
    deleteHistoryItem: function (url, ts) { return call('deleteHistoryItem', { url: url, ts: ts }); },
    getDownloads: function () { return call('getDownloads'); },
    onDownloads: function (cb) { window.__bzOnDownloads = cb; },
    cancelDownload: function (id) { send('cancelDownload', { id: id }); },
    openDownload: function (id) { send('openDownload', { id: id }); },
    showDownload: function (id) { send('showDownload', { id: id }); },
    clearDownloads: function () { send('clearDownloads'); },
    setSitePermission: function (origin, permission, value) { send('setSitePermission', { origin: origin, permission: permission, value: value }); },
    getActivity: function () { return call('getActivity'); },
    takeQuickStartAutoplay: function () { return call('takeQuickStartAutoplay'); },
    onActivity: function (cb) { window.__bzOnActivity = cb; },
    freeUpMemory: function () { return call('freeUpMemory'); },
    getReminders: function () { return call('getReminders'); },
    addReminder: function (label, minutes) { return call('addReminder', { label: label, minutes: minutes }); },
    deleteReminder: function (id) { send('deleteReminder', { id: id }); },
    onReminders: function (cb) { window.__bzOnReminders = cb; },
    remindersContext: function () { return call('remindersContext'); },
    takeReminderDraft: function () { return call('takeReminderDraft'); },
    openRemindersTab: function (draft) { send('openRemindersTab', draft); },
    clearBrowsingData: function (opts) { return call('clearBrowsingData', opts); },
    resetBrowser: function () { return call('resetBrowser'); },
    isDefaultBrowser: function () { return call('isDefaultBrowser'); },
    makeDefaultBrowser: function () { return call('makeDefaultBrowser'); },
    openDefaultBrowserSettings: function () { return call('openDefaultBrowserSettings'); },
    openSystemPasswords: function () { send('openSystemPasswords'); },
    switchToTab: function (id) { send('switchToTab', { id: id }); },
    onAIReady: function () {},
    openExternal: function (url) { send('openExternal', { url: url }); },
    finishOnboarding: function () { send('finishOnboarding'); },
    openSettings: function () { send('openSettings'); },
    onFocusInput: function () {},
    importSources: function () { return Promise.resolve([]); },
    importFromBrowser: function () { return Promise.resolve({ ok: false }); },
    importHTML: function () { return Promise.resolve({ ok: false }); },
    vaultList: function () { return call('vaultList'); },
    vaultAdd: function (s, u, p) { send('vaultAdd', { site: s, username: u, password: p }); },
    vaultDelete: function (id) { send('vaultDelete', { id: id }); },
    vaultImportCSV: function (csv) { send('vaultImportCSV', { csv: csv }); },
    onVault: function (cb) { window.__bzOnVault = cb; },
    onVaultImported: function () {},
    getCloudState: function () { return call('cloudState'); },
    cloudSignUp: function (email, password) { return call('cloudSignUp', { email: email, password: password }); },
    cloudSignIn: function (email, password) { return call('cloudSignIn', { email: email, password: password }); },
    cloudGoogleSignIn: function () { return call('cloudGoogleSignIn'); },
    cloudSetSyncPreference: function (collection, enabled) { return call('cloudSetSyncPreference', { collection: collection, enabled: enabled }); },
    cloudSyncNow: function () { return call('cloudSyncNow'); },
    cloudSignOut: function () { return call('cloudSignOut'); },
    cloudDeleteAccount: function () { return call('cloudDeleteAccount'); },
    cloudExport: function () { return call('cloudExport'); },
    onCloudState: function (cb) { window.__bzOnCloudState = cb; }
  };
})();
"""

/// Dedicated nonpersistent web view for the sidebar’s transient Reminders surface.
final class ReminderPopoverPage: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    let popover = NSPopover()
    let webView: WKWebView
    var onMessage: ((WKUserContentController, WKScriptMessage) -> Void)?
    private let url: URL

    init(url: URL) {
        self.url = url
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController.addUserScript(WKUserScript(source: breezeBridgeJS,
            injectionTime: .atDocumentStart, forMainFrameOnly: true))
        config.userContentController.add(BreezeScriptMessageRouter.shared, name: "breezeMsg")
        webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 358, height: 438), configuration: config)
        super.init()
        let viewController = NSViewController()
        viewController.view = webView
        popover.contentViewController = viewController
        popover.contentSize = webView.frame.size
        popover.behavior = .transient
        popover.animates = true
        webView.navigationDelegate = self
        webView.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        onMessage?(controller, message)
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let request = action.request.url
        let isReminderPage = request?.isFileURL == true && request?.standardizedFileURL.path == url.standardizedFileURL.path
        decisionHandler(isReminderPage && action.targetFrame?.isMainFrame == true ? .allow : .cancel)
    }
}
