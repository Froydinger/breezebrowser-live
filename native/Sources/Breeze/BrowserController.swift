// The browser window: sidebar (pins + tabs + footer), top URL bar, web views,
// and the native new-tab page. Look ported from ui/index.html + style.css
// (urlbar-top mode, matching the screenshots).

import Cocoa
import WebKit
import UserNotifications
import CoreImage
import QuartzCore
import CoreLocation

let SIDEBAR_W: CGFloat = 200

enum BrowserInitialContent {
    case restoredSession, newTab, empty
}

private struct InstalledSafariWebApp {
    let appURL: URL
    let bundleID: String
    let name: String
    let startURL: URL
    let scopePath: String
}

private final class PendingGeolocationRequest {
    weak var webView: WKWebView?
    let id: String
    let watches: Bool
    init(webView: WKWebView, id: String, watches: Bool) {
        self.webView = webView
        self.id = id
        self.watches = watches
    }
}

private struct SiteFullscreenChromeState {
    let topBarHidden: Bool
    let sidebarHidden: Bool
    let edgeHandleHidden: Bool
    let sidebarResizerHidden: Bool
    let leftPaneHidden: Bool
    let rightPaneHidden: Bool
    let splitDividerHidden: Bool
    let webTrailConstant: CGFloat
}

final class BrowserController: NSObject, WKNavigationDelegate, WKUIDelegate, NSTextFieldDelegate, NSSearchFieldDelegate, NSWindowDelegate, WKScriptMessageHandler, WKDownloadDelegate, CLLocationManagerDelegate {
    static let didUpdateState = Notification.Name("BrowserControllerDidUpdateState")
    /// Pinned slots are app-wide: every window shows the same pins. Tabs and
    /// groups are not. Each window owns its own, the way Safari works, so a new
    /// window starts clean and a link handed to one window can never end up
    /// inside another one's web view.
    static var sharedPins: [Pin] = []
    /// Session restore runs once per launch. A later window (a link arriving
    /// while every window is minimised or closed) must not restore it again.
    static var didRestoreSession = false
    private var restoringSession = false
    private var windowTabs: [Tab] = []
    private var privatePins: [Pin] = []
    private lazy var locationManager: CLLocationManager = {
        let manager = CLLocationManager()
        manager.delegate = self
        return manager
    }()
    private var pendingGeolocation: [String: PendingGeolocationRequest] = [:]

    var tabs: [Tab] {
        get { windowTabs }
        set { windowTabs = newValue }
    }
    var pins: [Pin] {
        get { isPrivateWindow ? privatePins : BrowserController.sharedPins }
        set {
            if isPrivateWindow { privatePins = newValue }
            else { BrowserController.sharedPins = newValue }
        }
    }
    var groups: [TabGroup] = []
    var nextGroupId = 1

    let window: NSWindow
    lazy var gameMouseMode = GameMouseMode(window: window) { [weak self] in
        guard let self, !self.isClosing, self.current?.isPrivate == false,
              self.current?.splitPartnerId == nil else { return nil }
        return self.current?.webView
    }
    var active = 0 {
        willSet {
            if newValue != active {
                gameMouseMode.stop()
                if let current {
                    resignWebContentIfNeeded(current.webView)
                }
                if isEditingTextField(address) {
                    window.makeFirstResponder(nil)
                }
            }
        }
    }
    var pinSize: PinSize = .large      // Settings: small / medium / large
    lazy var placeholderView = TabPlaceholderView()
    var downloads: [DownloadItem] = []
    /// yt-dlp processes by DownloadItem id, so Cancel in the downloads list can
    /// stop one without touching the others.
    var grabberProcesses: [String: Process] = [:]
    var activeDownloads: [ObjectIdentifier: WKDownload] = [:]
    var pendingDownloadBroadcast: DispatchWorkItem?
    private var lifecycleObservers: [NSObjectProtocol] = []
    private var sleepTimer: Timer?
    private(set) var isClosing = false
    var contextLinkURL: URL?
    var contextImageURL: URL?
    var contextMediaURL: URL?
    var contextMediaKind = ""
    var contextPageURL: URL?
    var contextPageTitle = ""
    var contextSelectedText = ""
    var contextEditable = false
    var downloadList: [[String: Any]] { downloads.map { $0.dict } }
    var blockedPopups: Set<UUID> = []  // tabs with "Allow Popups" turned off
    var titleObs: [UUID: NSKeyValueObservation] = [:]
    var urlObs: [UUID: NSKeyValueObservation] = [:]
    var fullscreenObs: [UUID: NSKeyValueObservation] = [:]
    var progressObs: [UUID: NSKeyValueObservation] = [:]
    var popupWindows: [UUID: NSWindow] = [:]
    var popupDownloadCandidates: Set<UUID> = []
    var fullscreenWebViews: Set<ObjectIdentifier> = []
    var fullscreenTransitionGeneration: [ObjectIdentifier: UInt] = [:]
    weak var siteFullscreenTab: Tab?
    var siteFullscreenActive = false
    var siteFullscreenExitPending = false
    var siteFullscreenEnteredAppFullscreen = false
    private var siteFullscreenChromeState: SiteFullscreenChromeState?
    private var siteFullscreenFrameObserver: NSObjectProtocol?
    private var siteFullscreenSyncScheduled = false
    private var pipFocusGuardObserver: NSObjectProtocol?
    private var initialPageLoads = InitialPageLoadTracker()
    private lazy var initialPageLoadingView = InitialPageLoadingView(frame: .zero)
    private var initialPageLoadingTab: UUID?

    private func syncInitialPageLoadingView() {
        guard let tab = current, !siteFullscreenActive,
              let ticket = initialPageLoads.tickets[tab.id] else {
            if initialPageLoadingTab != current?.id || !initialPageLoadingView.isDismissing {
                initialPageLoadingView.dismiss(animated: false)
                initialPageLoadingTab = nil
            }
            return
        }
        initialPageLoadingTab = tab.id
        if initialPageLoadingView.superview !== webContainer {
            initialPageLoadingView.removeFromSuperview()
            webContainer.addSubview(initialPageLoadingView)
            initialPageLoadingView.pin(to: webContainer)
        } else {
            webContainer.addSubview(initialPageLoadingView, positioned: .above, relativeTo: nil)
        }
        initialPageLoadingView.show(generation: ticket.generation)
    }

    private func finishInitialPageLoading(_ webView: WKWebView, navigation: WKNavigation?, animated: Bool) {
        guard let tab = tabs.first(where: { $0.webView === webView }),
              initialPageLoads.complete(tab.id, navigation: navigation) else { return }
        if current?.id == tab.id { initialPageLoadingView.dismiss(animated: animated) }
    }

    private func finishInitialPageLoadingAfterPaint(_ webView: WKWebView, navigation: WKNavigation?) {
        guard let tab = tabs.first(where: { $0.webView === webView }),
              tab.id != startupTabID,
              let ticket = initialPageLoads.tickets[tab.id] else { return }
        webView.callAsyncJavaScript("await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve))); return true;",
                                   arguments: [:], in: nil, in: .page) { [weak self, weak webView] result in
            guard let self, let webView, case .success = result,
                  self.initialPageLoads.matches(tab.id, generation: ticket.generation) else { return }
            self.finishInitialPageLoading(webView, navigation: navigation, animated: true)
        }
    }
    /// The http→https attempt currently in flight for a web view, so a site
    /// that answers the upgrade with a downgrade redirect or a failure can be
    /// let back down to plain http instead of ping-ponging.
    private var pendingHTTPSUpgrades: [ObjectIdentifier: (http: URL, https: URL)] = [:]
    /// Watchdogs for https upgrades that never answer. A host can accept the TLS
    /// connection and then simply never reply, which WebKit waits out for a full
    /// minute — a blank page the whole time. See `armHTTPSUpgradeWatchdog`.
    private var httpsUpgradeWatchdogs: [ObjectIdentifier: DispatchWorkItem] = [:]
    /// Hosts that proved they really are http-only. They keep http for the rest
    /// of the session.
    private var httpsUpgradeBlockedHosts: Set<String> = []
    /// When we last upgraded each host to https. `pendingHTTPSUpgrades` cannot
    /// carry this: it is cleared the moment anything commits, and a host that
    /// answers https with a redirect straight back to http commits every time —
    /// so the guard was gone before the bounce arrived and Breeze upgraded, got
    /// bounced, and upgraded again forever. The page never loaded and a manual
    /// refresh was the only way out. Keyed by host and deliberately outside the
    /// per-navigation state.
    private var httpsUpgradeAttempts: [String: Date] = [:]
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    var displayNavigationWebViews: Set<ObjectIdentifier> = []
    var pendingMediaResume: [UUID: (time: Double, wasPlaying: Bool)] = [:]
    var trafficLightBaseFrames: [NSWindow.ButtonType: NSRect] = [:]
    var addressSubmissionPending = false
    private var startupTabID: UUID?
    private var startupRendererWarmupStarted = false
    private var startupRendererReady = false
    private var pendingStartupNavigation: (url: URL, tabID: UUID, focus: Bool)?
    private var startupNavigationRequest: URLRequest?
    private var startupNavigationRetryUsed = false
    private var googlePhotosRepairInFlight = false
    private lazy var installedSafariWebApps = discoverInstalledSafariWebApps()
    private var dismissedWebAppOffers = Set<String>()
    private weak var webAppOffer: WebAppOfferView?

    // chrome
    let root = GradientBackgroundView()
    let sidebar = HoverReportView()
    let sidebarGlass = PassthroughVisualEffectView()
    let sidebarPeekBG = GradientBackgroundView()   // identical bg to `root` for the floating peek
    let edgeHandle = HoverReportView()   // left-edge strip to peek the sidebar
    var sidebarHidden = false
    var peeking = false
    var sidebarLeft: NSLayoutConstraint!
    var sidebarWidthC: NSLayoutConstraint!
    var webLeadingC: NSLayoutConstraint!
    var webOverlayLeadingC: NSLayoutConstraint!
    var sidebarWidth: CGFloat = SIDEBAR_W
    let sidebarResizer = ColumnResizeView()
    let pinsStack = NSStackView()
    let tabsStack = NSStackView()
    let webContainer = NSView()
    let newTab = NewTabView()


    let nowPlaying = NowPlayingView()
    var nowPlayingTab: Tab?
    var splitRatio: CGFloat = 0.5
    /// Just enough to grab without being a bar in the middle of the page.
    let splitDividerWidth: CGFloat = 4
    var splitDragStartRatio: CGFloat = 0.5
    var splitLeftWidthC: NSLayoutConstraint?
    var splitClickMonitor: Any?
    let splitDivider = ColumnResizeView()
    let leftPane = SplitPane()
    let rightPane = SplitPane()

    var webTrailC: NSLayoutConstraint!
    var topTrailC: NSLayoutConstraint!
    var sidebarTopC: NSLayoutConstraint!
    var webContainerTopC: NSLayoutConstraint!
    var pinsTopC: NSLayoutConstraint!
    weak var themeButton: HoverButton?        // footer theme toggle; refreshed from every theme change
    var navLeadingC: NSLayoutConstraint!      // top-bar nav inset; shrinks in fullscreen (traffic lights hide until hover)
    private var reminderPopover: ReminderPopoverPage?
    private var pendingReminderDraft: [String: Any]?
    private weak var reminderDraftTarget: WKWebView?
    let activityBanner = ActivityBannerView()
    /// When the user dismissed the activity banner. We stay quiet for a while
    /// after — an offer declined and then immediately re-made is nagging, not
    /// help. Cleared whenever the banner is acted on instead of dismissed.
    private var activitySnoozedUntil: Date?
    /// Consecutive heavy samples. One spike is a page loading; two in a row,
    /// 15s apart, is a state worth surfacing.
    private var heavySampleStreak = 0
    // top bar
    let topBar = NSView()
    /// Thin determinate load bar across the top of the page area. Driven purely by
    /// WKWebView's `estimatedProgress` — no timer, no repeating animation, and the
    /// view is hidden the moment a load settles, so an idle Breeze still animates
    /// nothing (see the no-perpetual-animations invariant).
    let loadBar = NSView()
    let loadBarFill = NSView()
    var loadBarFillWidthC: NSLayoutConstraint!
    private var loadBarHideWorkItem: DispatchWorkItem?
    let topSidebarBtn = HoverButton(symbol: "sidebar.left")   // shown in top bar when sidebar collapsed
    let back = HoverButton(symbol: "chevron.left", point: 14)
    let forward = HoverButton(symbol: "chevron.right", point: 14)
    let reload = HoverButton(symbol: "arrow.clockwise", point: 13)
    let addressWrap = NSView()
    let address = NSTextField()
    let suggestionsPopover = AddressSuggestionsPopover()
    let bookmarkBtn = HoverButton(symbol: "bookmark", size: 22, point: 14)
    let adblockModeBtn = HoverButton(symbol: "shield.slash", size: 22, point: 13, showsActiveBackground: false)
    /// Split panes float with an even margin inside the window, so their rounded
    /// corners never butt against the window's own (differently rounded) corners.
    let splitOuterMargin: CGFloat = 6
    var splitLeadC: NSLayoutConstraint?
    let findBar = NSView()
    let findField = NSTextField()
    let findStatus = NSTextField(labelWithString: "")
    let findPrev = HoverButton(symbol: "chevron.up", size: 24, point: 11)
    let findNext = HoverButton(symbol: "chevron.down", size: 24, point: 11)
    let findClose = HoverButton(symbol: "xmark", size: 24, point: 10)
    var findLastTerm = ""
    var findOrdinal = 0

    // footer
    /// The clock lives here now, not on the new tab page. It used to be a 72pt
    /// hero on a page you only see when opening a tab; in the sidebar it is
    /// visible the whole time and costs one line.
    private weak var commandTile: CommandTile?
    private var sidebarClockTimer: Timer?
    let adblockPill = NSView()
    let adblockCount = NSTextField(labelWithString: "0")

    var isPrivateWindow = false

    init(isPrivateWindow: Bool = false, initialContent: BrowserInitialContent = .restoredSession) {
        self.isPrivateWindow = isPrivateWindow
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 832),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                          backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.title = isPrivateWindow ? "Breeze (Private)" : "Breeze"
        // BrowserController owns this window. AppKit's legacy release-on-close
        // behavior can otherwise leave the strongly-held Swift property dangling.
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.center()
        super.init()
        window.delegate = self
        NotificationCenter.default.addObserver(self, selector: #selector(themeDidChange),
                                               name: Theme.didChange, object: nil)
        window.isMovableByWindowBackground = true
        splitClickMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            self?.activateSplitPane(at: event)
            return event
        }

        root.wantsLayer = true
        buildSidebar()
        buildTopBar()
        buildWebArea()

        root.addSubview(webContainer)
        root.addSubview(sidebar)
        root.addSubview(topBar)
        buildFindBar()

        if Store.shared.string("sidebarWidthDefaultVersion") != "5.0.9" {
            sidebarWidth = SIDEBAR_W
            Store.shared.settings["sidebarWidth"] = Double(sidebarWidth)
            Store.shared.settings["sidebarWidthDefaultVersion"] = "5.0.9"
            Store.shared.saveSettings()
        } else if let w = Store.shared.settings["sidebarWidth"] as? Double, w >= 200, w <= 460 {
            sidebarWidth = w
        }
        sidebarLeft = sidebar.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 0)
        sidebarWidthC = sidebar.widthAnchor.constraint(equalToConstant: sidebarWidth)
        topTrailC = addressWrap.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -8)
        topTrailC.isActive = true

        sidebarTopC = sidebar.topAnchor.constraint(equalTo: root.topAnchor)
        sidebarTopC.isActive = true

        NSLayoutConstraint.activate([
            sidebar.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            sidebarWidthC,
            sidebarLeft,

            topBar.topAnchor.constraint(equalTo: root.topAnchor),
            topBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            topBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            topBar.heightAnchor.constraint(equalToConstant: 44),
        ])
        webLeadingC = webContainer.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor)
        webOverlayLeadingC = webContainer.leadingAnchor.constraint(equalTo: root.leadingAnchor)
        NSLayoutConstraint.activate([
            webLeadingC,
            webContainer.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        webTrailC = webContainer.trailingAnchor.constraint(equalTo: root.trailingAnchor)
        webTrailC.isActive = true

        webContainerTopC = webContainer.topAnchor.constraint(equalTo: topBar.bottomAnchor)
        webContainerTopC.isActive = true

        // Load bar lives on `root`, not inside webContainer: showActive() clears
        // every webContainer subview that isn't the active page, which would strip
        // it on each tab switch. Pinned to the page area's top edge either way.
        root.addSubview(loadBar)
        loadBar.translatesAutoresizingMaskIntoConstraints = false
        loadBar.wantsLayer = true
        loadBar.isHidden = true
        loadBar.addSubview(loadBarFill)
        loadBarFill.translatesAutoresizingMaskIntoConstraints = false
        loadBarFill.wantsLayer = true
        loadBarFill.layer?.cornerRadius = 1
        loadBarFillWidthC = loadBarFill.widthAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            loadBar.leadingAnchor.constraint(equalTo: webContainer.leadingAnchor),
            loadBar.trailingAnchor.constraint(equalTo: webContainer.trailingAnchor),
            loadBar.topAnchor.constraint(equalTo: webContainer.topAnchor),
            loadBar.heightAnchor.constraint(equalToConstant: 3),
            loadBarFill.leadingAnchor.constraint(equalTo: loadBar.leadingAnchor),
            loadBarFill.topAnchor.constraint(equalTo: loadBar.topAnchor),
            loadBarFill.bottomAnchor.constraint(equalTo: loadBar.bottomAnchor),
            loadBarFillWidthC,
        ])

        // left-edge peek strip (on top, only live when the sidebar is hidden)
        root.addSubview(edgeHandle)
        edgeHandle.translatesAutoresizingMaskIntoConstraints = false
        edgeHandle.isHidden = true
        NSLayoutConstraint.activate([
            edgeHandle.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            edgeHandle.topAnchor.constraint(equalTo: topBar.bottomAnchor),
            edgeHandle.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            edgeHandle.widthAnchor.constraint(equalToConstant: 8),
        ])
        // sidebar resize handle (straddles the sidebar's right edge)
        root.addSubview(sidebarResizer)
        sidebarResizer.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            sidebarResizer.centerXAnchor.constraint(equalTo: sidebar.trailingAnchor),
            sidebarResizer.topAnchor.constraint(equalTo: topBar.bottomAnchor),
            sidebarResizer.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            sidebarResizer.widthAnchor.constraint(equalToConstant: 8),
        ])
        let pan = NSPanGestureRecognizer(target: self, action: #selector(resizeSidebar(_:)))
        sidebarResizer.addGestureRecognizer(pan)

        // split-view divider (drag to change the ratio)
        splitDivider.wantsLayer = true
        splitDivider.addGestureRecognizer(NSPanGestureRecognizer(target: self, action: #selector(dragSplit(_:))))

        edgeHandle.onEnter = { [weak self] in
            guard let self, self.sidebarHidden else { return }
            self.setSidebarHidden(false, peek: true)
        }
        sidebar.onExit = { [weak self] in
            guard let self, self.peeking else { return }
            self.setSidebarHidden(true); self.peeking = false
        }

        window.contentView = root
        
        window.makeKeyAndOrderFront(nil)
        alignTrafficLights()
        // AppKit performs one final native title-bar layout after activation.
        // Reapply from the saved native frames once that pass has completed.
        DispatchQueue.main.async { [weak self] in self?.alignTrafficLights() }

        // load persisted state + apply settings
        pins = isPrivateWindow ? [] : Store.shared.pins
        pinSize = PinSize(rawValue: Store.shared.string("pinSize")) ?? .large
        applyThemeFromSettings()
        renderPins()
        
        if initialContent == .empty {
            refreshSidebar()
        } else if isPrivateWindow {
            openNewTab(isPrivate: true, playSound: false)
        } else if initialContent == .newTab {
            openNewTab(playSound: false)
        } else if !BrowserController.didRestoreSession {
            BrowserController.didRestoreSession = true
            let savedSession = Store.shared.openTabs
            restoringSession = true
            defer { restoringSession = false; persistOpenTabsSnapshot() }
            let restoreMode = "ask"
            if restoreMode == "always" && !savedSession.isEmpty {
                for url in savedSession { openTab(url: url, playSound: false) }
            } else if restoreMode == "ask" && !savedSession.isEmpty {
                openNewTab(playSound: false)
                let alert = NSAlert()
                alert.messageText = "Restore Previous Session?"
                alert.informativeText = "You had \(savedSession.count) tabs open. Would you like to restore them?"
                alert.addButton(withTitle: "Restore")
                alert.addButton(withTitle: "Start Fresh")
                if alert.runModal() == .alertFirstButtonReturn {
                    for url in savedSession { openTab(url: url, playSound: false) }
                    closeTab(tabs[0]) // close the initial new tab
                } else {
                    Store.shared.openTabs = []; Store.shared.saveOpenTabs()
                }
            } else {
                openNewTab(playSound: false)
            }
        } else {
            openNewTab(playSound: false)
        }
        if let current, current.isNewTab {
            startupTabID = current.id
            warmStartupRenderer()
        }
        startSleepTimer()
        startResourceMonitor()
        startMemoryPressureMonitor()
        initReminders()
        suggestionsPopover.delegate = self
        address.delegate = self
        
        NotificationCenter.default.addObserver(self, selector: #selector(stateDidUpdate), name: BrowserController.didUpdateState, object: nil)
        
        lifecycleObservers.append(NotificationCenter.default.addObserver(forName: NSWindow.didMiniaturizeNotification, object: window, queue: nil) { [weak self] _ in
            guard let self = self else { return }
            if Store.shared.settings["autoPip"] as? Bool != false, let t = self.current, t.isPlaying {
                self.pip(for: t.webView, toggle: false)
            }
        })

        lifecycleObservers.append(NotificationCenter.default.addObserver(forName: NSWindow.willEnterFullScreenNotification, object: window, queue: nil) { [weak self] _ in
            // Traffic lights hide until hover in fullscreen — reclaim the space we
            // normally reserve for them next to the sidebar/nav buttons.
            self?.navLeadingC?.constant = 12
            // Always square off the window in fullscreen. This used to be gated on a
            // "Smoother fullscreen video" setting, but its off-state is not a cosmetic
            // preference — rounded/transparent window edges clip the GPU's hardware
            // video overlay, so the video goes black while audio keeps playing, on
            // every site (reported on YouTube, Xbox Cloud Gaming, and others). The
            // toggle let users silently break their own video with no way to connect
            // cause and effect, so the mitigation is now unconditional and the setting
            // has been retired. See breeze-fullscreen-video-black.
            self?.window.titlebarAppearsTransparent = false
            self?.window.backgroundColor = .black
        })

        lifecycleObservers.append(NotificationCenter.default.addObserver(forName: NSWindow.didEnterFullScreenNotification, object: window, queue: .main) { [weak self] _ in
            guard let self, self.siteFullscreenActive else { return }
            if self.siteFullscreenExitPending, self.siteFullscreenEnteredAppFullscreen {
                self.window.toggleFullScreen(nil)
                return
            }
            self.syncSiteFullscreenViewport()
        })

        lifecycleObservers.append(NotificationCenter.default.addObserver(forName: NSWindow.willExitFullScreenNotification, object: window, queue: nil) { [weak self] _ in
            self?.navLeadingC?.constant = 92   // restore the traffic-light gap when windowed
            self?.window.titlebarAppearsTransparent = true
            self?.window.backgroundColor = .windowBackgroundColor
            guard let self, self.siteFullscreenActive else { return }
            self.siteFullscreenExitPending = true
            self.siteFullscreenTab?.webView.evaluateJavaScript(
                "window.__breezeExitFullscreenFromNative && window.__breezeExitFullscreenFromNative()"
            )
        })

        lifecycleObservers.append(NotificationCenter.default.addObserver(forName: NSWindow.didExitFullScreenNotification, object: window, queue: .main) { [weak self] _ in
            // AppKit may rebuild the title-bar host during fullscreen, but the
            // saved coordinates remain the window's one calibrated source of
            // truth. Recapturing here can sample already-offset frames and apply
            // the offset twice on every fullscreen cycle.
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isClosing else { return }
                self.alignTrafficLights()
                if self.siteFullscreenActive {
                    self.finishSiteFullscreenExit()
                }
            }
        })

    }

    var current: Tab? { tabs.indices.contains(active) ? tabs[active] : nil }

    // MARK: - Sidebar -------------------------------------------------------

    func buildSidebar() {
        sidebar.translatesAutoresizingMaskIntoConstraints = false
        sidebar.wantsLayer = true
        sidebarGlass.translatesAutoresizingMaskIntoConstraints = false
        sidebarGlass.material = .sidebar
        sidebarGlass.blendingMode = .withinWindow
        sidebarGlass.state = .active
        sidebarGlass.wantsLayer = true
        sidebarGlass.layer?.cornerRadius = 12
        sidebarGlass.layer?.masksToBounds = true
        sidebarGlass.isHidden = true
        sidebar.addSubview(sidebarGlass)
        sidebarGlass.pin(to: sidebar)

        // Floating-peek background: a copy of the window's gradient so the peeked
        // sidebar is the exact same color as the docked UI (not a flat shade).
        sidebarPeekBG.translatesAutoresizingMaskIntoConstraints = false
        sidebarPeekBG.wantsLayer = true
        sidebarPeekBG.layer?.cornerRadius = 12
        sidebarPeekBG.layer?.masksToBounds = true
        sidebarPeekBG.isHidden = true
        sidebar.addSubview(sidebarPeekBG, positioned: .above, relativeTo: sidebarGlass)
        sidebarPeekBG.pin(to: sidebar)

        // pins grid (4-wide rows)
        pinsStack.orientation = .vertical; pinsStack.spacing = 7; pinsStack.alignment = .leading
        pinsStack.translatesAutoresizingMaskIntoConstraints = false

        // tabs
        tabsStack.orientation = .vertical; tabsStack.spacing = 3; tabsStack.alignment = .leading
        tabsStack.translatesAutoresizingMaskIntoConstraints = false
        let tabsDoc = FlippedView()
        tabsDoc.translatesAutoresizingMaskIntoConstraints = false
        tabsDoc.addSubview(tabsStack)

        let newTabBtn = LinePlusButton()
        newTabBtn.onTap = { [weak self] in self?.openNewTab() }
        newTabBtn.translatesAutoresizingMaskIntoConstraints = false
        tabsDoc.addSubview(newTabBtn)

        let tabsScroll = NSScrollView()
        tabsScroll.drawsBackground = false
        tabsScroll.hasVerticalScroller = false
        tabsScroll.translatesAutoresizingMaskIntoConstraints = false
        tabsScroll.documentView = tabsDoc

        // footer + now-playing card live in a bottom stack so the card can
        // collapse the layout when hidden.
        let footer = buildFooter()
        nowPlaying.isHidden = true
        nowPlaying.playBtn.onTap = { [weak self] in self?.toggleNowPlaying() }
        nowPlaying.pipBtn.onTap = { [weak self] in self?.nowPlayingPip() }
        nowPlaying.backBtn.onTap = { [weak self] in self?.backToNowPlaying() }
        nowPlaying.dismissBtn.onTap = { [weak self] in self?.dismissNowPlaying() }
        let bottomStack = NSStackView(views: [activityBanner, nowPlaying, footer])
        bottomStack.orientation = .vertical; bottomStack.spacing = 8; bottomStack.alignment = .leading
        bottomStack.translatesAutoresizingMaskIntoConstraints = false
        activityBanner.isHidden = true
        activityBanner.onClean = { [weak self] in self?.freeUpMemory(userInitiated: true) }
        activityBanner.onDismiss = { [weak self] in
            self?.activitySnoozedUntil = Date().addingTimeInterval(30 * 60)
            self?.activityBanner.isHidden = true
        }
        activityBanner.widthAnchor.constraint(equalTo: bottomStack.widthAnchor).isActive = true
        nowPlaying.widthAnchor.constraint(equalTo: bottomStack.widthAnchor).isActive = true
        footer.widthAnchor.constraint(equalTo: bottomStack.widthAnchor).isActive = true

        sidebar.addSubview(pinsStack)
        sidebar.addSubview(tabsScroll)
        sidebar.addSubview(bottomStack)
        pinsTopC = pinsStack.topAnchor.constraint(equalTo: sidebar.topAnchor, constant: 44)
        NSLayoutConstraint.activate([
            pinsTopC,
            pinsStack.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 14),
            pinsStack.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: -10),

            tabsScroll.topAnchor.constraint(equalTo: pinsStack.bottomAnchor, constant: 14),
            tabsScroll.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 14),
            tabsScroll.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: -10),
            tabsScroll.bottomAnchor.constraint(equalTo: bottomStack.topAnchor, constant: -10),
            tabsDoc.widthAnchor.constraint(equalTo: tabsScroll.contentView.widthAnchor),
            tabsStack.topAnchor.constraint(equalTo: tabsDoc.topAnchor),
            tabsStack.leadingAnchor.constraint(equalTo: tabsDoc.leadingAnchor),
            tabsStack.trailingAnchor.constraint(equalTo: tabsDoc.trailingAnchor),

            newTabBtn.topAnchor.constraint(equalTo: tabsStack.bottomAnchor, constant: 10),
            newTabBtn.leadingAnchor.constraint(equalTo: tabsDoc.leadingAnchor),
            newTabBtn.trailingAnchor.constraint(equalTo: tabsDoc.trailingAnchor),
            newTabBtn.centerXAnchor.constraint(equalTo: tabsDoc.centerXAnchor),
            newTabBtn.heightAnchor.constraint(equalToConstant: 24),
            newTabBtn.bottomAnchor.constraint(equalTo: tabsDoc.bottomAnchor, constant: -10),

            bottomStack.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 14),
            bottomStack.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: -10),
            bottomStack.bottomAnchor.constraint(equalTo: sidebar.bottomAnchor, constant: -12),
        ])
    }



    /// Tick on the minute boundary, then once a minute - the display has minute
    /// resolution, so waking every second would be idle work for nothing.
    func startSidebarClock() {
        sidebarClockTimer?.invalidate()
        tickSidebarClock()
        let delay = 60 - Calendar.current.component(.second, from: Date())
        sidebarClockTimer = Timer.scheduledTimer(withTimeInterval: TimeInterval(delay), repeats: false) { [weak self] _ in
            guard let self else { return }
            self.tickSidebarClock()
            self.sidebarClockTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
                self?.tickSidebarClock()
            }
        }
    }

    func tickSidebarClock() {
        guard let tile = commandTile else { return }
        let now = Date()
        let t = DateFormatter()
        t.dateFormat = Store.shared.bool("clock24") ? "H:mm" : "h:mm"
        tile.timeLabel.stringValue = t.string(from: now)
        let d = DateFormatter()
        d.setLocalizedDateFormatFromTemplate("EEEMMMd")
        tile.dateLabel.stringValue = d.string(from: now)
    }

    func buildFooter() -> NSView {
        let footer = NSView(); footer.translatesAutoresizingMaskIntoConstraints = false

        let settings = HoverButton(symbol: "gearshape")
        settings.onTap = { [weak self] in self?.openInternal(.settings) }
        let dl = HoverButton(symbol: "arrow.down.to.line")
        dl.onTap = { [weak self] in self?.openInternal(.downloads) }
        let bookmarks = HoverButton(symbol: "bookmark")
        bookmarks.onTap = { [weak self] in self?.openInternal(.bookmarks) }
        let history = HoverButton(symbol: "clock")
        history.onTap = { [weak self] in self?.openInternal(.history) }
        let theme = HoverButton(symbol: "sun.max"); theme.onTap = { [weak self] in
            self?.cycleThemeSetting()
        }
        themeButton = theme
        let bell = HoverButton(symbol: "bell")
        bell.toolTip = "Reminders"
        bell.setAccessibilityLabel("Reminders")
        bell.isHidden = isPrivateWindow
        let tile = CommandTile(buttons: isPrivateWindow ? [settings, theme, history, bookmarks, dl] :
                               [settings, theme, history, bookmarks, dl, bell])
        bell.onTap = { [weak self, weak bell] in
            if let bell { self?.showReminderPopover(from: bell) }
        }
        tile.onTimeTap = bell.onTap
        tile.onDateTap = { [weak self] in
            guard let self else { return }
            self.openTab(url: self.searchURL(for: "today's news"))
        }
        commandTile = tile
        footer.addSubview(tile)
        tile.pin(to: footer)
        refreshThemeIcon(theme)
        startSidebarClock()
        return footer
    }

    func cycleThemeSetting() {   // Light → Dark → System, persisted
        let next: String
        switch Store.shared.string("theme") {
        case "light": next = "dark"
        case "dark":  next = "system"
        default:      next = "light"
        }
        Store.shared.settings["theme"] = next; Store.shared.saveSettings()
        applySettingsChange()
        if let themeButton { refreshThemeIcon(themeButton) }   // keep the icon in sync for keyboard + button paths
    }

    func refreshThemeIcon(_ b: HoverButton) {
        switch Theme.shared.mode {
        case .light:  b.symbol = "sun.max"
        case .dark:   b.symbol = "moon"
        case .system: b.symbol = "computermouse"   // wireframe mouse = "follow the system"
        }
    }

    func renderPins() {
        pinsStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        guard !pins.isEmpty else { return }
        let gap: CGFloat = 7
        let contentW = sidebarWidth - 14 - 10
        // auto-fill columns at the chosen min size, cells stretch to fill (1fr).
        let cols = max(1, Int((contentW + gap) / (pinSize.minPt + gap)))
        let cell = floor((contentW - CGFloat(cols - 1) * gap) / CGFloat(cols))
        var row: NSStackView? = nil
        var inRow = 0
        for (i, p) in pins.enumerated() {
            if i % cols == 0 {
                let r = NSStackView(); r.spacing = gap; r.distribution = .fillEqually; r.alignment = .centerY
                r.translatesAutoresizingMaskIntoConstraints = false
                r.widthAnchor.constraint(equalToConstant: contentW).isActive = true
                pinsStack.addArrangedSubview(r); row = r; inRow = 0
            }
            let v = PinView(pin: p)
            v.heightAnchor.constraint(equalToConstant: cell).isActive = true   // square (width = cell via fillEqually)
            v.onSelect = { [weak self] in self?.openPin(p.url) }
            v.onUnpin = { [weak self] in self?.unpin(p.url) }
            v.menuProvider = { [weak self] in self?.pinMenu(p.url) ?? [] }
            v.dragPayload = SidebarDragPayload(kind: .pin, id: p.url)
            v.onDropPayload = { [weak self] payload, placement in self?.dropSidebarPayload(payload, onPin: p.url, placement: placement) ?? false }
            let openTab = pinnedTab(p.url)
            v.setState(open: openTab != nil, active: openTab != nil && openTab?.id == current?.id)
            row?.addArrangedSubview(v); inRow += 1
        }
        // pad the last row so fillEqually keeps real pins at one cell width.
        if let r = row, inRow < cols {
            for _ in inRow..<cols {
                let ph = NSView(); ph.translatesAutoresizingMaskIntoConstraints = false
                r.addArrangedSubview(ph)
            }
        }
    }

    // MARK: - Top bar -------------------------------------------------------

    func buildTopBar() {
        topBar.translatesAutoresizingMaskIntoConstraints = false
        back.onTap = { [weak self] in self?.current?.webView.goBack() }
        forward.onTap = { [weak self] in self?.current?.webView.goForward() }
        reload.onTap = { [weak self] in self?.reloadCurrentTab() }

        addressWrap.wantsLayer = true; addressWrap.layer?.cornerRadius = 0
        addressWrap.translatesAutoresizingMaskIntoConstraints = false
        let copylink = HoverButton(symbol: "link", size: 22, point: 12)
        copylink.onTap = { [weak self] in if let t = self?.current { self?.copyLink(t) } }
        address.placeholderString = "Search or enter URL"
        address.font = .systemFont(ofSize: 13.5)
        address.isBordered = false; address.drawsBackground = false; address.focusRingType = .none
        address.usesSingleLineMode = true; address.lineBreakMode = .byTruncatingTail
        address.cell?.truncatesLastVisibleLine = true
        address.translatesAutoresizingMaskIntoConstraints = false
        address.delegate = self
        address.target = self; address.action = #selector(addressSubmit)
        let clearc = HoverButton(symbol: "trash", size: 22, point: 13)
        clearc.onTap = { [weak self] in self?.clearCurrentSiteCache() }
        bookmarkBtn.onTap = { [weak self] in self?.toggleBookmark() }
        adblockModeBtn.onTap = { [weak self] in self?.toggleAdblockForCurrentSite() }
        let share = HoverButton(symbol: "square.and.arrow.up", size: 22, point: 14)
        share.onTap = { [weak self, weak share] in self?.shareCurrentPage(from: share) }
        addressWrap.addSubview(copylink); addressWrap.addSubview(address)
        addressWrap.addSubview(clearc); addressWrap.addSubview(bookmarkBtn); addressWrap.addSubview(adblockModeBtn); addressWrap.addSubview(share)
        let actions = NSStackView(views: [clearc, bookmarkBtn, adblockModeBtn, share]); actions.spacing = 4
        actions.translatesAutoresizingMaskIntoConstraints = false
        addressWrap.addSubview(actions)
        NSLayoutConstraint.activate([
            copylink.leadingAnchor.constraint(equalTo: addressWrap.leadingAnchor, constant: 1),
            copylink.centerYAnchor.constraint(equalTo: addressWrap.centerYAnchor),
            address.leadingAnchor.constraint(equalTo: copylink.trailingAnchor, constant: 11),
            address.centerYAnchor.constraint(equalTo: addressWrap.centerYAnchor),
            address.trailingAnchor.constraint(equalTo: actions.leadingAnchor, constant: -6),
            actions.trailingAnchor.constraint(equalTo: addressWrap.trailingAnchor, constant: -6),
            actions.centerYAnchor.constraint(equalTo: addressWrap.centerYAnchor),
        ])

        topSidebarBtn.onTap = { [weak self] in self?.toggleSidebar() }
        topSidebarBtn.isHidden = false
        let nav = NSStackView(views: [topSidebarBtn, back, forward, reload]); nav.spacing = 2
        nav.translatesAutoresizingMaskIntoConstraints = false
        topBar.addSubview(nav); topBar.addSubview(addressWrap)
        navLeadingC = nav.leadingAnchor.constraint(equalTo: topBar.leadingAnchor, constant: 92)
        NSLayoutConstraint.activate([
            navLeadingC,
            nav.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),
            addressWrap.leadingAnchor.constraint(equalTo: nav.trailingAnchor, constant: 8),
            addressWrap.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),
            addressWrap.heightAnchor.constraint(equalToConstant: 34),
        ])
    }

    func buildFindBar() {
        findBar.translatesAutoresizingMaskIntoConstraints = false
        findBar.wantsLayer = true
        findBar.layer?.cornerRadius = 21
        findBar.layer?.masksToBounds = false
        findBar.layer?.backgroundColor = findBarBackgroundColor().cgColor
        findBar.layer?.shadowColor = NSColor.black.cgColor
        findBar.layer?.shadowOpacity = 0.18
        findBar.layer?.shadowRadius = 18
        findBar.layer?.shadowOffset = NSSize(width: 0, height: -8)
        findBar.layer?.borderWidth = 1
        findBar.layer?.borderColor = Theme.shared.palette.textSoft.withAlphaComponent(0.18).cgColor
        findBar.layer?.zPosition = 1000
        findBar.isHidden = true

        findField.translatesAutoresizingMaskIntoConstraints = false
        findField.placeholderString = "Find in page"
        findField.font = .systemFont(ofSize: 13)
        findField.isBordered = false
        findField.drawsBackground = false
        findField.focusRingType = .none
        findField.textColor = Theme.shared.palette.text
        findField.delegate = self
        findField.target = self
        findField.action = #selector(findFieldSubmit)

        findStatus.translatesAutoresizingMaskIntoConstraints = false
        findStatus.font = .systemFont(ofSize: 11)
        findStatus.textColor = Theme.shared.palette.textSoft
        findStatus.alignment = .right

        findPrev.onTap = { [weak self] in self?.findPrevious() }
        findNext.onTap = { [weak self] in self?.findNextMatch() }
        findClose.onTap = { [weak self] in self?.closeFindBar() }

        let controls = NSStackView(views: [findStatus, findPrev, findNext, findClose])
        controls.translatesAutoresizingMaskIntoConstraints = false
        controls.orientation = .horizontal
        controls.alignment = .centerY
        controls.spacing = 2

        findBar.addSubview(findField)
        findBar.addSubview(controls)
        root.addSubview(findBar)
        NSLayoutConstraint.activate([
            findBar.topAnchor.constraint(equalTo: topBar.bottomAnchor, constant: 8),
            findBar.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -18),
            findBar.widthAnchor.constraint(equalToConstant: 360),
            findBar.heightAnchor.constraint(equalToConstant: 42),

            findField.leadingAnchor.constraint(equalTo: findBar.leadingAnchor, constant: 14),
            findField.centerYAnchor.constraint(equalTo: findBar.centerYAnchor),
            findField.trailingAnchor.constraint(equalTo: controls.leadingAnchor, constant: -8),

            controls.trailingAnchor.constraint(equalTo: findBar.trailingAnchor, constant: -8),
            controls.centerYAnchor.constraint(equalTo: findBar.centerYAnchor),
            findStatus.widthAnchor.constraint(equalToConstant: 76),
        ])
    }

    @objc func openFindBar() {
        guard current?.isNewTab == false else { return }
        findBar.isHidden = false
        updateFindBarAppearance()
        root.addSubview(findBar, positioned: .above, relativeTo: nil)
        if findField.stringValue.isEmpty {
            current?.webView.evaluateJavaScript("window.getSelection().toString()") { [weak self] result, _ in
                guard let self else { return }
                if let s = result as? String, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    self.findField.stringValue = s
                }
                self.window.makeFirstResponder(self.findField)
                self.findField.currentEditor()?.selectAll(nil)
            }
        } else {
            window.makeFirstResponder(findField)
            findField.currentEditor()?.selectAll(nil)
        }
    }

    @objc func closeFindBar() {
        findBar.isHidden = true
        findStatus.stringValue = ""
        findLastTerm = ""
        findOrdinal = 0
        if current?.isNewTab == false, let webView = current?.webView {
            window.makeFirstResponder(webView)
        }
    }

    @objc func findFieldSubmit() { findNextMatch() }
    @objc func findNextMatch() { performFind(backwards: false) }
    @objc func findPrevious() { performFind(backwards: true) }

    func performFind(backwards: Bool) {
        guard current?.isNewTab == false, let webView = current?.webView else { return }
        let term = findField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else {
            findStatus.stringValue = ""
            findLastTerm = ""
            findOrdinal = 0
            return
        }
        if term != findLastTerm {
            findLastTerm = term
            findOrdinal = 0
        }
        let config = WKFindConfiguration()
        config.backwards = backwards
        config.wraps = true
        webView.find(term, configuration: config) { [weak self] result in
            guard let self else { return }
            self.countFindMatches(term, in: webView) { total in
                DispatchQueue.main.async {
                    guard self.findLastTerm == term else { return }
                    if result.matchFound {
                        if total > 0 {
                            if backwards {
                                self.findOrdinal = self.findOrdinal <= 1 ? total : self.findOrdinal - 1
                            } else {
                                self.findOrdinal = self.findOrdinal >= total ? 1 : self.findOrdinal + 1
                            }
                            self.findStatus.stringValue = "\(self.findOrdinal) of \(total)"
                        } else {
                            self.findStatus.stringValue = "1 of ?"
                        }
                    } else {
                        self.findOrdinal = 0
                        self.findStatus.stringValue = "No results"
                    }
                }
            }
        }
    }

    func countFindMatches(_ term: String, in webView: WKWebView, done: @escaping (Int) -> Void) {
        let js = """
        (function(q){
          q = String(q || '').toLowerCase();
          if (!q) return 0;
          var text = (document.body && document.body.innerText ? document.body.innerText : document.documentElement.innerText || '').toLowerCase();
          var count = 0, pos = 0;
          while ((pos = text.indexOf(q, pos)) !== -1) { count++; pos += Math.max(q.length, 1); if (count > 9999) break; }
          return count;
        })('\(term.jsEscaped)');
        """
        webView.evaluateJavaScript(js) { value, _ in
            DispatchQueue.main.async {
                done(value as? Int ?? 0)
            }
        }
    }

    // MARK: - Web area ------------------------------------------------------

    func buildWebArea() {
        webContainer.translatesAutoresizingMaskIntoConstraints = false
        webContainer.wantsLayer = true
        // Never clip an ancestor of WKWebView. WebKit removes the view to create
        // element fullscreen, and beginning that transfer inside a clipped layer
        // tree can produce a permanently blank hardware-video surface.
        webContainer.layer?.cornerRadius = 0
        webContainer.layer?.masksToBounds = false
        newTab.translatesAutoresizingMaskIntoConstraints = false
        newTab.onSubmit = { [weak self] t, cmd in self?.submitQuery(t, isCmdEnter: cmd) }
        NotificationCenter.default.addObserver(forName: NewTabView.suggestionsDismissed,
                                               object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.newTab.reloadSuggestions()
            self.broadcastToInternalPages()
        }
        newTab.onOpenSuggestion = { [weak self] url in
            guard let self, let t = self.current else { return }
            t.isNewTab = false
            self.loadPreparedURL(URL(string: url) ?? URL(fileURLWithPath: "/"), in: t, focus: true)
            self.showActive(); self.refreshSidebar()
        }
        newTab.field.delegate = self
    }

    /// macOS 27's native WKWebView element-fullscreen window loses the decoded
    /// video surface after pause/seek. This path leaves the WKWebView and its
    /// compositor attached to Breeze's window, expands only its existing host,
    /// and uses ordinary AppKit window fullscreen around it.
    private func handleSiteFullscreen(_ message: WKScriptMessage) {
        guard #available(macOS 27.0, *),
              let webView = message.webView,
              let tab = tabs.first(where: { $0.webView === webView }),
              let body = message.body as? [String: Any],
              let action = body["action"] as? String else { return }
        if action == "enter" {
            enterSiteFullscreen(tab: tab)
        } else if action == "exit", siteFullscreenTab?.id == tab.id {
            requestSiteFullscreenExit()
        }
    }

    private func enterSiteFullscreen(tab: Tab) {
        guard !siteFullscreenActive, current?.id == tab.id,
              !tab.isNewTab else { return }

        siteFullscreenChromeState = SiteFullscreenChromeState(
            topBarHidden: topBar.isHidden,
            sidebarHidden: sidebar.isHidden,
            edgeHandleHidden: edgeHandle.isHidden,
            sidebarResizerHidden: sidebarResizer.isHidden,
            leftPaneHidden: leftPane.isHidden,
            rightPaneHidden: rightPane.isHidden,
            splitDividerHidden: splitDivider.isHidden,
            webTrailConstant: webTrailC.constant
        )
        siteFullscreenTab = tab
        siteFullscreenActive = true
        siteFullscreenExitPending = false
        siteFullscreenEnteredAppFullscreen = !window.styleMask.contains(.fullScreen)

        topBar.isHidden = true
        sidebar.isHidden = true
        edgeHandle.isHidden = true
        sidebarResizer.isHidden = true
        webTrailC.constant = 0

        webLeadingC.isActive = false
        webOverlayLeadingC.isActive = true
        webContainerTopC.isActive = false
        webContainerTopC = webContainer.topAnchor.constraint(equalTo: root.topAnchor)
        webContainerTopC.isActive = true

        // A split tab keeps the WKWebView inside its existing pane; expand that
        // pane instead of reparenting the video-bearing view.
        if tab.splitPartnerId != nil, let splitLeftWidthC {
            if tab.splitIsRight {
                leftPane.isHidden = true
                splitDivider.isHidden = true
                splitLeftWidthC.constant = 0
            } else {
                rightPane.isHidden = true
                splitDivider.isHidden = true
                splitLeftWidthC.constant = max(webContainer.bounds.width, root.bounds.width)
            }
        }
        root.layoutSubtreeIfNeeded()
        window.makeFirstResponder(tab.webView)

        // Entering fullscreen is not the only resize this path sees: revealing
        // the auto-hiding title bar, a display change, or the user dragging the
        // window out of fullscreen all resize the web area again, and any one of
        // them can strand the same stale viewport. Watch the container (never the
        // web view itself — the healer resizes that, which would feed back) and
        // re-sync whenever it moves.
        webContainer.postsFrameChangedNotifications = true
        if let siteFullscreenFrameObserver {
            NotificationCenter.default.removeObserver(siteFullscreenFrameObserver)
        }
        siteFullscreenFrameObserver = NotificationCenter.default.addObserver(
            forName: NSView.frameDidChangeNotification, object: webContainer, queue: .main
        ) { [weak self] _ in
            self?.scheduleSiteFullscreenViewportSync()
        }

        if siteFullscreenEnteredAppFullscreen {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.siteFullscreenActive else { return }
                self.window.toggleFullScreen(nil)
            }
        } else {
            // Already fullscreen: no window transition will arrive, but hiding
            // the chrome resized the page all the same.
            syncSiteFullscreenViewport()
        }
    }

    /// Debounced re-check, so a burst of frame changes costs one sync.
    private func scheduleSiteFullscreenViewportSync() {
        guard siteFullscreenActive, !siteFullscreenSyncScheduled else { return }
        siteFullscreenSyncScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self else { return }
            self.siteFullscreenSyncScheduled = false
            self.syncSiteFullscreenViewport()
        }
    }

    /// The substitute keeps the page in our own WKWebView, so hiding the chrome
    /// and taking the window fullscreen resizes that view by a large step in one
    /// beat — and WebKit can miss the change, leaving the page laid out at the
    /// old viewport. The consequences are not cosmetic: the site sees a player
    /// that doesn't match the screen and calls `document.exitFullscreen()`, which
    /// drops Breeze straight back out (YouTube did this ~2s after every entry),
    /// and until it does, the page paints its own background across the area it
    /// doesn't believe it owns — the blank screen, black in dark mode and white
    /// in light mode. Force the viewport to catch up and keep checking until the
    /// page's reported size agrees with the view it actually occupies.
    ///
    /// Safe only for this path: here the WKWebView is still ours. Native element
    /// fullscreen hands the view to WebKit, and it must not be touched then.
    private func syncSiteFullscreenViewport(attempt: Int = 0) {
        guard siteFullscreenActive, let tab = siteFullscreenTab else { return }
        let wv = tab.webView
        guard wv.superview != nil, !wv.isHidden, wv.frame.width > 1, wv.frame.height > 1 else { return }
        let zoom = max(tab.pageZoom, 0.01)
        let expected = CGSize(width: wv.frame.width / zoom, height: wv.frame.height / zoom)
        wv.evaluateJavaScript("window.innerWidth + 'x' + window.innerHeight") { [weak self, weak wv] value, _ in
            guard let self, let wv, self.siteFullscreenActive,
                  self.siteFullscreenTab?.id == tab.id, wv.superview != nil else { return }
            let reported = String(describing: value ?? "").split(separator: "x").compactMap { Double($0) }
            let agrees = reported.count == 2
                && abs(CGFloat(reported[0]) - expected.width) <= 2
                && abs(CGFloat(reported[1]) - expected.height) <= 2
            if agrees {
                // The viewport is right; one resize event settles position:fixed
                // and sticky elements that were anchored to the old edges.
                wv.evaluateJavaScript("window.dispatchEvent(new Event('resize'));")
                return
            }
            guard attempt < 12 else { return }
            // A resize event alone re-fires handlers without updating the
            // viewport. Only a genuine size change does, so shrink the view and
            // let Auto Layout restore the true size on the next pass.
            let size = wv.frame.size
            wv.setFrameSize(NSSize(width: max(size.width - 2, 1), height: max(size.height - 2, 1)))
            DispatchQueue.main.async { [weak self, weak wv] in
                guard let self, let wv, wv.superview != nil else { return }
                wv.needsLayout = true
                self.root.layoutSubtreeIfNeeded()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                    self?.syncSiteFullscreenViewport(attempt: attempt + 1)
                }
            }
        }
    }

    private func requestSiteFullscreenExit() {
        guard siteFullscreenActive, !siteFullscreenExitPending else { return }
        siteFullscreenExitPending = true
        guard siteFullscreenEnteredAppFullscreen else {
            finishSiteFullscreenExit()
            return
        }
        if window.styleMask.contains(.fullScreen) {
            window.toggleFullScreen(nil)
        }
        // If entry is still animating, didEnterFullScreen completes the exit.
    }

    private func finishSiteFullscreenExit() {
        guard siteFullscreenActive else { return }
        let tab = siteFullscreenTab
        tab?.webView.evaluateJavaScript(
            "window.__breezeExitFullscreenFromNative && window.__breezeExitFullscreenFromNative()"
        )

        if let state = siteFullscreenChromeState {
            topBar.isHidden = state.topBarHidden
            sidebar.isHidden = state.sidebarHidden
            edgeHandle.isHidden = state.edgeHandleHidden
            sidebarResizer.isHidden = state.sidebarResizerHidden
            leftPane.isHidden = state.leftPaneHidden
            rightPane.isHidden = state.rightPaneHidden
            splitDivider.isHidden = state.splitDividerHidden
            webTrailC.constant = state.webTrailConstant
        }
        webOverlayLeadingC.isActive = false
        webLeadingC.isActive = true

        if let siteFullscreenFrameObserver {
            NotificationCenter.default.removeObserver(siteFullscreenFrameObserver)
        }
        siteFullscreenFrameObserver = nil
        siteFullscreenSyncScheduled = false
        siteFullscreenActive = false
        siteFullscreenExitPending = false
        siteFullscreenEnteredAppFullscreen = false
        siteFullscreenTab = nil
        siteFullscreenChromeState = nil

        showActive()
        if let tab { refreshMediaStateAfterFullscreen(tab, webView: tab.webView) }
    }

    func isElementFullscreen(_ webView: WKWebView) -> Bool {
        return webView.fullscreenState != .notInFullscreen ||
            fullscreenWebViews.contains(ObjectIdentifier(webView))
    }

    /// Actual view ownership is narrower than logical fullscreen state. Use this
    /// only before changing the AppKit hierarchy—never to gate navigation or UI.
    func webKitOwnsFullscreenView(_ webView: WKWebView) -> Bool {
        if isElementFullscreen(webView) { return true }
        guard webView.url != nil, let host = webView.window else { return false }
        return host !== window
    }

    func hasActiveElementFullscreen() -> Bool {
        siteFullscreenActive || visibleWebTabs().contains { isElementFullscreen($0.webView) }
    }

    func showActive() {
        if initialPageLoadingTab != current?.id || siteFullscreenActive {
            initialPageLoadingView.dismiss(animated: false)
            initialPageLoadingTab = nil
        }
        guard !siteFullscreenActive else { return }
        // Apple removes a fullscreen WKWebView from our hierarchy until its
        // fullscreenState returns to notInFullscreen. Never touch its ownership.
        if let current, webKitOwnsFullscreenView(current.webView) {
            return
        }
        var expectedBackgroundViews = Set<NSView>()
        for tab in tabs {
            if tab.isInPiP && tab.id != current?.id {
                expectedBackgroundViews.insert(tab.webView)
                if tab.webView.superview != webContainer {
                    tab.webView.removeFromSuperview()
                    webContainer.addSubview(tab.webView, positioned: .below, relativeTo: nil)
                    tab.webView.pin(to: webContainer)
                }
                tab.webView.isHidden = false
                tab.webView.alphaValue = 1
            }
        }
        if let tab = current, initialPageLoadingTab == tab.id, !siteFullscreenActive,
           (initialPageLoads.contains(tab.id) || initialPageLoadingView.isDismissing) {
            expectedBackgroundViews.insert(initialPageLoadingView)
        }
        let isNewTabActive = current?.isNewTab == true
        for subview in webContainer.subviews {
            if subview !== current?.webView && (!isNewTabActive || subview !== newTab) && !expectedBackgroundViews.contains(subview) {
                if subview !== leftPane && subview !== rightPane && subview !== splitDivider {
                    subview.removeFromSuperview()
                }
            }
        }
        splitLeftWidthC = nil
        guard let t = current else { return }

        // Keep the current tab's WKWebView joined to this window even while a
        // native New Tab surface covers it. The remote WebKit renderer is
        // then established before the first top-bar navigation, so revealing the
        // page never races its initial attachment.
        if t.splitPartnerId == nil, (t.isNewTab),
           t.webView.superview !== webContainer {
            t.webView.removeFromSuperview()
            webContainer.addSubview(t.webView, positioned: .below, relativeTo: nil)
            t.webView.pin(to: webContainer)
            t.webView.isHidden = false
            t.webView.alphaValue = 1
            webContainer.layoutSubtreeIfNeeded()
        }

        let primary: NSView = t.isNewTab ? newTab : t.webView
        if t.isNewTab {
            newTab.startClock()
            newTab.reloadSuggestions()
            window.makeFirstResponder(newTab.field)
        } else {
            newTab.stopClock()
            t.webView.isHidden = false
            t.webView.alphaValue = 1
        }

        if let partnerId = t.splitPartnerId, let s = tabs.first(where: { $0.id == partnerId }) {
            topBar.isHidden = true                       // per-pane URL bars replace the global one
            
            sidebarTopC.isActive = false
            sidebarTopC = sidebar.topAnchor.constraint(equalTo: root.topAnchor)
            sidebarTopC.isActive = true

            webContainerTopC.isActive = false
            webContainerTopC = webContainer.topAnchor.constraint(equalTo: root.topAnchor, constant: 6)
            webContainerTopC.isActive = true

            pinsTopC.constant = 44   // matches the 44pt top-bar clearance now that the frame sits higher

            let isCurrentOnRight = t.splitIsRight
            let leftTab = isCurrentOnRight ? s : t
            let rightTab = isCurrentOnRight ? t : s
            
            leftPane.host(leftTab.isNewTab ? newTab : leftTab.webView)
            rightPane.host(rightTab.isNewTab ? newTab : rightTab.webView)
            wireSplitPane(leftPane, tab: leftTab)
            wireSplitPane(rightPane, tab: rightTab)
            leftPane.setURL(leftTab.isNewTab ? "" : (leftTab.webView.url?.absoluteString ?? ""))
            rightPane.setURL(rightTab.isNewTab ? "" : (rightTab.webView.url?.absoluteString ?? ""))
            leftPane.setActive(leftTab.id == t.id)
            rightPane.setActive(rightTab.id == t.id)
            leftPane.showsSidebarToggle = true
            rightPane.showsSidebarToggle = false
            leftPane.setLeftSpacingForTrafficLights(sidebarHidden)
            rightPane.setLeftSpacingForTrafficLights(false)

            splitDivider.layer?.backgroundColor = Theme.shared.palette.surfaceHover.cgColor
            [leftPane, splitDivider, rightPane].forEach {
                webContainer.addSubview($0); $0.translatesAutoresizingMaskIntoConstraints = false
            }
            let w = max(webContainer.bounds.width, 1)
            let lw = leftPane.widthAnchor.constraint(equalToConstant: splitLeftWidth(for: w))
            splitLeftWidthC = lw
            // Against the sidebar the left edge stays flush; against the window
            // edge it gets the same margin as the other sides.
            let lead = leftPane.leadingAnchor.constraint(equalTo: webContainer.leadingAnchor,
                                                         constant: sidebarHidden ? splitOuterMargin : 0)
            splitLeadC = lead
            NSLayoutConstraint.activate([
                lead,
                leftPane.topAnchor.constraint(equalTo: webContainer.topAnchor),
                leftPane.bottomAnchor.constraint(equalTo: webContainer.bottomAnchor, constant: -splitOuterMargin),
                lw,
                splitDivider.leadingAnchor.constraint(equalTo: leftPane.trailingAnchor),
                splitDivider.widthAnchor.constraint(equalToConstant: splitDividerWidth),
                splitDivider.topAnchor.constraint(equalTo: webContainer.topAnchor),
                splitDivider.bottomAnchor.constraint(equalTo: webContainer.bottomAnchor, constant: -splitOuterMargin),
                rightPane.leadingAnchor.constraint(equalTo: splitDivider.trailingAnchor),
                rightPane.trailingAnchor.constraint(equalTo: webContainer.trailingAnchor, constant: -splitOuterMargin),
                rightPane.topAnchor.constraint(equalTo: webContainer.topAnchor),
                rightPane.bottomAnchor.constraint(equalTo: webContainer.bottomAnchor, constant: -splitOuterMargin),
            ])
        } else {
            // Clean up partner if it was set but partner is no longer in tabs list
            if t.splitPartnerId != nil {
                t.splitPartnerId = nil
                t.splitIsRight = false
            }
            topBar.isHidden = false
            
            sidebarTopC.isActive = false
            sidebarTopC = sidebar.topAnchor.constraint(equalTo: root.topAnchor)
            sidebarTopC.isActive = true

            webContainerTopC.isActive = false
            webContainerTopC = webContainer.topAnchor.constraint(equalTo: topBar.bottomAnchor)
            webContainerTopC.isActive = true

            pinsTopC.constant = 44

            // PiP enter/leave can refresh chrome while WebKit is returning its
            // video surface. Keep an already-attached view in the same window:
            // detaching it here disrupts the renderer and its input routing.
            if primary.superview !== webContainer {
                primary.removeFromSuperview()
                webContainer.addSubview(primary)
                primary.pin(to: webContainer)
            }
            // A new-tab webview may already be mounted below retained PiP media.
            // Raise it without detaching WebKit's renderer or changing constraints.
            if webContainer.subviews.last !== primary {
                webContainer.addSubview(primary, positioned: .above, relativeTo: nil)
            }
        }
        updateWebViewDisplay()
        syncInitialPageLoadingView()
        syncChrome()
        alignTrafficLights()  // split view seats them 4pt lower
        leftPane.needsLayout = true
        scheduleReflow()      // a re-shown web view may have a stale layout width
    }

    func updateWebViewDisplay() {
        guard let t = current else { return }
        if webKitOwnsFullscreenView(t.webView) { return }
        if t.isNewTab || t.splitPartnerId != nil {
            placeholderView.removeFromSuperview()
            t.webView.isHidden = false
            return
        }
        if t.webView.superview == webContainer {
            placeholderView.removeFromSuperview()
            t.webView.isHidden = false
        } else {
            // A detached view may currently belong to WebKit's fullscreen
            // window. Hiding it here blanks the video surface permanently.
            // The placeholder is sufficient for genuinely pulled-out tabs.
            if placeholderView.superview != webContainer {
                webContainer.addSubview(placeholderView)
                placeholderView.pin(to: webContainer)
                placeholderView.onPull = { [weak self] in
                    self?.pullActiveTab()
                }
            }
        }
    }

    func pullActiveTab() {
        guard let t = current else { return }
        t.webView.removeFromSuperview()
        webContainer.addSubview(t.webView)
        t.webView.pin(to: webContainer)
        t.webView.isHidden = false
        placeholderView.removeFromSuperview()
        NotificationCenter.default.post(name: BrowserController.didUpdateState, object: nil)
    }

    @objc private func stateDidUpdate() {
        guard !isClosing else { return }
        guard !hasActiveElementFullscreen() else { return }
        refreshSidebar()
        syncChrome()
        updateWebViewDisplay()
        syncInitialPageLoadingView()
    }

    func wireSplitPane(_ pane: SplitPane, tab: Tab) {
        pane.address.delegate = self
        pane.onNavigate = { [weak self, weak tab] text, secondary in
            if let tab { self?.navigateTab(tab, text, useSecondary: secondary) }
        }
        pane.back.onTap = { [weak tab] in tab?.webView.goBack() }
        pane.forward.onTap = { [weak tab] in tab?.webView.goForward() }
        pane.reload.onTap = { [weak self, weak pane, weak tab] in
            if let pane { self?.spinReloadButton(pane.reload) }
            if let tab { self?.reloadTabPreservingMedia(tab) }
        }
        pane.onSidebarToggle = { [weak self] in self?.toggleSidebar() }
        pane.onCopyLink = { [weak self, weak tab] in if let tab { self?.copyLink(tab) } }
        // The page actions work on current, so focus this pane's tab first.
        pane.onClearCache = { [weak self, weak tab] in
            guard let self, let tab else { return }
            self.activateSplitTab(tab); self.clearCurrentSiteCache()
        }
        pane.onBookmark = { [weak self, weak tab] in
            guard let self, let tab else { return }
            self.activateSplitTab(tab); self.toggleBookmark()
        }
        pane.onShare = { [weak self, weak tab, weak pane] in
            guard let self, let tab else { return }
            self.activateSplitTab(tab); self.shareCurrentPage(from: pane?.share)
        }
    }

    func navigateTab(_ t: Tab, _ text: String, useSecondary: Bool = false) {
        guard let destination = searchDestination(for: text, useSecondary: useSecondary),
              let url = URL(string: destination) else { return }
        loadPreparedURL(url, in: t, focus: false)
    }

    // MARK: - Split view ----------------------------------------------------

    func splitPartner(for tab: Tab) -> Tab? {
        guard let id = tab.splitPartnerId else { return nil }
        return tabs.first { $0.id == id }
    }

    func orderedSplitPair(containing tab: Tab) -> (left: Tab, right: Tab)? {
        guard let partner = splitPartner(for: tab) else { return nil }
        return tab.splitIsRight ? (partner, tab) : (tab, partner)
    }

    /// Pinned apps remain single, stable app instances. Splitting one creates a
    /// normal tab clone so closing/rearranging the split never mutates the pin.
    func regularCloneForSplit(_ source: Tab) -> Tab? {
        guard let url = source.webView.url else { return nil }
        let clone = Tab(isPrivate: source.isPrivate)
        clone.isNewTab = false
        clone.title = source.title
        clone.groupId = source.groupId
        clone.pageZoom = source.pageZoom
        wire(clone)
        tabs.append(clone)
        clone.webView.load(URLRequest(url: url))
        return clone
    }

    func activateSplitPane(at event: NSEvent) {
        guard event.window === window, let current,
              let pair = orderedSplitPair(containing: current) else { return }
        let point = webContainer.convert(event.locationInWindow, from: nil)
        if leftPane.frame.contains(point) {
            activateSplitTab(pair.left)
        } else if rightPane.frame.contains(point) {
            activateSplitTab(pair.right)
        }
    }

    func activateSplitTab(_ tab: Tab) {
        guard tab.splitPartnerId != nil,
              let index = tabs.firstIndex(where: { $0.id == tab.id }) else { return }
        guard active != index else { return }
        active = index
        tab.lastActive = Date()
        leftPane.setActive(!tab.splitIsRight)
        rightPane.setActive(tab.splitIsRight)
        refreshSidebar()
        syncChrome()
    }

    func splitLeftWidth(for containerWidth: CGFloat) -> CGFloat {
        let width = max(containerWidth, 1)
        let minimumPane = min(240, max(140, (width - 8) * 0.4))
        return max(minimumPane, min(width - minimumPane - 8, width * splitRatio - 4))
    }

    func enterSplit(_ t: Tab) {
        guard let selected = current, t.id != selected.id,
              selected.splitPartnerId == nil, t.splitPartnerId == nil else { return }
        // Ensure both are fully populated
        guard !selected.isNewTab && !t.isNewTab else { return }

        let left: Tab
        if selected.pinUrl != nil {
            guard let clone = regularCloneForSplit(selected) else { return }
            left = clone
        } else {
            left = selected
        }
        let right: Tab
        if t.pinUrl != nil {
            guard let clone = regularCloneForSplit(t) else { return }
            right = clone
        } else {
            right = t
        }
        guard left.id != right.id else { return }

        // A pair is one logical sidebar item, so both partners share its group.
        let pairGroup = left.groupId ?? right.groupId
        left.groupId = pairGroup
        right.groupId = pairGroup
        left.splitPartnerId = right.id
        left.splitIsRight = false
        right.splitPartnerId = left.id
        right.splitIsRight = true
        if let index = tabs.firstIndex(where: { $0.id == left.id }) { active = index }
        
        showActive()
        refreshSidebar()
        BreezeSounds.shared.play(.splitOpened)
    }
    func exitSplit(_ t: Tab) {
        guard t.splitPartnerId != nil else { return }
        if let partnerId = t.splitPartnerId, let partner = tabs.first(where: { $0.id == partnerId }) {
            partner.splitPartnerId = nil
            partner.splitIsRight = false
        }
        t.splitPartnerId = nil
        t.splitIsRight = false
        showActive()
        refreshSidebar()
        BreezeSounds.shared.play(.splitClosed)
    }

    @objc func dragSplit(_ g: NSPanGestureRecognizer) {
        let w = max(webContainer.bounds.width, 1)
        if g.state == .began { splitDragStartRatio = splitRatio }
        let proposed = splitDragStartRatio + g.translation(in: webContainer).x / w
        let minimumRatio = min(0.4, max(0.15, 240 / w))
        splitRatio = max(minimumRatio, min(1 - minimumRatio, proposed))
        splitLeftWidthC?.constant = splitLeftWidth(for: w)
        if g.state == .ended { scheduleReflow() }
    }

    func windowDidResize(_ n: Notification) {
        guard !hasActiveElementFullscreen() else { return }
        splitLeftWidthC?.constant = splitLeftWidth(for: max(webContainer.bounds.width, 1))
        alignTrafficLights()
        scheduleReflow()
    }

    func windowDidMove(_ n: Notification) {
        alignTrafficLights()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in self?.alignTrafficLights() }
    }

    func windowDidUpdate(_ notification: Notification) {
        gameMouseMode.validateFocus()
        // Screen-control indicators and other AppKit title-bar accessories can
        // rebuild the native button host without moving/resizing the window.
        // Reapply from the saved native frames after any such update.
        alignTrafficLights()
    }

    func alignTrafficLights() {
        // Never touch AppKit's button host while it is transitioning. macOS 27
        // rebuilds that host for fullscreen; didExitFullScreen reapplies it.
        guard !window.styleMask.contains(.fullScreen) else { return }

        let offsetX: CGFloat = 10
        // Split view drops the 44pt top bar (lights centred at 22pt) for pane
        // toolbars centred at 26pt; sit the lights on that line instead.
        let offsetY: CGFloat = current?.splitPartnerId != nil ? -10 : -6
        for type in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            guard let button = window.standardWindowButton(type) else { continue }
            if trafficLightBaseFrames[type] == nil {
                trafficLightBaseFrames[type] = button.frame
            }
            guard var frame = trafficLightBaseFrames[type] else { continue }
            frame.origin.x += offsetX
            frame.origin.y += offsetY
            button.setFrameOrigin(frame.origin)
        }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard sender === window else { return true }
        let alert = NSAlert()
        alert.messageText = "Close This Window?"
        alert.informativeText = "This will close its tabs. The last normal window’s tabs will be saved for reopening."
        alert.addButton(withTitle: "Close Window")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    func windowWillClose(_ notification: Notification) {
        if let win = notification.object as? NSWindow {
            if win === window {
                reminderPopover?.popover.close()
                beginWindowClosure()
                for (_, w) in popupWindows {
                    w.close()
                }
                popupWindows.removeAll()
            } else {
                for (id, w) in popupWindows {
                    if w === win {
                        popupWindows.removeValue(forKey: id)
                        break
                    }
                }
            }
        }
    }

    func makeTabRow(_ t: Tab) -> TabRowView {
        let i = tabs.firstIndex { $0.id == t.id } ?? 0
        let title = t.title
        let sleepingURL = t.sleptURL.flatMap(URL.init(string:))
        let host = hostOf(t.sleeping ? sleepingURL : t.webView.url)
        let inSplit = (t.splitPartnerId != nil)
        let row = TabRowView(title: title, host: host, active: i == active,
                             perf: t.perfMode, asleep: t.sleeping, inSplit: inSplit, isPrivate: t.isPrivate)
        row.onSelect = { [weak self] in self?.select(i) }
        row.onClose = { [weak self] in self?.closeTab(t) }
        row.menuProvider = { [weak self] in self?.tabMenu(for: t) ?? [] }
        row.dragPayload = SidebarDragPayload(kind: .tab, id: t.id.uuidString)
        row.onDropPayload = { [weak self] payload, placement in self?.dropSidebarPayload(payload, onTab: t.id, placement: placement) ?? false }
        return row
    }

    func makeSplitTabRow(_ first: Tab, _ second: Tab) -> TabRowView {
        let pair = first.splitIsRight ? (left: second, right: first) : (left: first, right: second)
        let leftTitle = pair.left.title.isEmpty ? "New Tab" : pair.left.title
        let rightTitle = pair.right.title.isEmpty ? "New Tab" : pair.right.title
        let selected = current?.id == pair.right.id ? pair.right : pair.left
        let row = TabRowView(title: "\(leftTitle)  +  \(rightTitle)",
                             host: hostOf(pair.left.webView.url),
                             active: current?.id == pair.left.id || current?.id == pair.right.id,
                             perf: pair.left.perfMode || pair.right.perfMode,
                             asleep: false, inSplit: true,
                             isPrivate: pair.left.isPrivate || pair.right.isPrivate,
                             secondHost: hostOf(pair.right.webView.url))
        row.onSelect = { [weak self, weak selected] in
            guard let self, let selected,
                  let index = self.tabs.firstIndex(where: { $0.id == selected.id }) else { return }
            if self.current?.splitPartnerId == selected.id || self.current?.id == selected.id {
                self.activateSplitTab(selected)
            } else {
                self.select(index)
            }
        }
        row.onClose = { [weak self, weak first] in
            if let first { self?.closeSplitPair(containing: first) }
        }
        row.menuProvider = { [weak self, weak selected] in
            guard let self, let selected else { return [] }
            return [
                .item("Focus Left Pane", { [weak self, weak pairLeft = pair.left] in
                    if let pairLeft { self?.activateSplitTab(pairLeft) }
                }),
                .item("Focus Right Pane", { [weak self, weak pairRight = pair.right] in
                    if let pairRight { self?.activateSplitTab(pairRight) }
                }),
                .separator,
                .item("Exit Split View", { [weak self, weak selected] in
                    if let selected { self?.exitSplit(selected) }
                }),
                .item("Close Split Pair", { [weak self, weak selected] in
                    if let selected { self?.closeSplitPair(containing: selected) }
                }),
            ]
        }
        return row
    }

    /// Tab right-click menu — mirrors the Electron showTabContextMenu.
    func tabMenu(for t: Tab) -> [MenuEntry] {
        let url = t.webView.url?.absoluteString
        let isWeb = !t.isNewTab && url != nil && !(url!.hasPrefix("file://"))
        let isPinned = url != nil && pins.contains { $0.url == url }
        var e: [MenuEntry] = []
        // Pin / Unpin
        if isWeb {
            e.append(.item(isPinned ? "Unpin" : "Pin Tab", { [weak self] in
                isPinned ? self?.unpin(url!) : self?.pinTab(t)
            }))
        } else { e.append(.disabled(isPinned ? "Unpin" : "Pin Tab")) }
        // Move to Group (only when ungrouped, like Electron) / Remove from Group
        if isWeb && t.groupId == nil {
            var sub: [MenuEntry] = groups.map { g in .item(g.name, { [weak self] in self?.addToGroup(t, g.id) }) }
            if !groups.isEmpty { sub.append(.separator) }
            sub.append(.item("New Group…", { [weak self] in self?.newGroup(with: t) }))
            e.append(.submenu("Move to Group", sub))
        } else if t.groupId != nil {
            e.append(.item("Remove from Group", { [weak self] in self?.removeFromGroup(t) }))
        } else {
            e.append(.disabled("Move to Group"))
        }
        // Duplicate
        if isWeb { e.append(.item("Duplicate Tab", { [weak self] in self?.openTab(url: url!) })) }
        else { e.append(.disabled("Duplicate Tab")) }
        // Sleep Tab (Electron: web && not sleeping && not active)
        if canSleepTab(t) {
            e.append(.item("Sleep Tab", { [weak self] in self?.sleepTab(t) }))
        } else if t.sleeping {
            e.append(.item("Wake Tab", { [weak self] in self?.wake(t) }))
        }
        // Keep Awake — exempt this tab from every sleep path. Pinned apps are
        // already held awake by the keepPinnedAppsAwake setting, so offering the
        // toggle there would be a switch that does nothing.
        if isWeb && t.pinUrl == nil {
            e.append(.check("Keep Awake", t.keepAwake, { [weak self] in self?.setKeepAwake(t, !t.keepAwake) }))
        }
        e.append(.separator)
        // Split view
        if t.splitPartnerId != nil {
            e.append(.item("Exit Split View", { [weak self] in self?.exitSplit(t) }))
        } else {
            let canSplit = !t.isNewTab && t.id != current?.id && tabs.count > 1 &&
                           (current != nil && !current!.isNewTab)
            if canSplit {
                e.append(.item("Open in Split View", { [weak self] in self?.enterSplit(t) }))
            } else {
                e.append(.disabled("Open in Split View"))
            }
        }
        e.append(.separator)
        // Performance Mode (boost) + Allow Popups — checkboxes, like Electron
        if isWeb {
            e.append(.check("🚀 Performance Mode", t.perfMode, { [weak self] in self?.setPerfMode(t, !t.perfMode) }))
            e.append(.check("Allow Popups", !blockedPopups.contains(t.id), { [weak self] in self?.togglePopups(t) }))
        }
        e.append(.separator)
        if tabs.count > 1 {
            e.append(.item("Close Other Tabs", { [weak self] in self?.closeOtherTabs(keeping: t) }))
        } else {
            e.append(.disabled("Close Other Tabs"))
        }
        e.append(.item("Close Tab", { [weak self] in self?.closeTab(t) }))
        return e
    }

    /// Toggle "never sleep this tab". Turning it on wakes the tab if it is
    /// already asleep — the user asking for it to stay loaded means now, not
    /// only from the next sweep onward.
    func setKeepAwake(_ t: Tab, _ on: Bool) {
        t.keepAwake = on
        if on && t.sleeping { wake(t) }
        refreshSidebar()
    }

    func setPerfMode(_ t: Tab, _ on: Bool) {
        t.perfMode = on
        refreshSidebar()
    }
    func togglePopups(_ t: Tab) {
        if blockedPopups.contains(t.id) { blockedPopups.remove(t.id) } else { blockedPopups.insert(t.id) }
    }

    func renderTabs() {
        tabsStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        var rendered = Set<UUID>()
        func add(_ v: NSView) {
            tabsStack.addArrangedSubview(v)
            v.widthAnchor.constraint(equalTo: tabsStack.widthAnchor).isActive = true
        }
        func logicalCount(_ members: [Tab]) -> Int {
            var seen = Set<UUID>()
            var count = 0
            for tab in members where !seen.contains(tab.id) {
                count += 1
                seen.insert(tab.id)
                if let partner = splitPartner(for: tab), members.contains(where: { $0.id == partner.id }) {
                    seen.insert(partner.id)
                }
            }
            return count
        }
        func addLogicalTab(_ tab: Tab) {
            guard !rendered.contains(tab.id) else { return }
            rendered.insert(tab.id)
            if let partner = splitPartner(for: tab) {
                rendered.insert(partner.id)
                add(makeSplitTabRow(tab, partner))
            } else {
                add(makeTabRow(tab))
            }
        }
        // grouped tabs first, under collapsible headers
        for g in groups {
            let members = tabs.filter { $0.groupId == g.id }
            if members.isEmpty { continue }
            let header = GroupHeaderView(name: g.name, count: logicalCount(members), collapsed: g.collapsed)
            header.onToggle = { [weak self] in
                guard let self, let gi = self.groups.firstIndex(where: { $0.id == g.id }) else { return }
                self.groups[gi].collapsed.toggle(); self.renderTabs()
            }
            header.menuProvider = { [weak self] in self?.groupMenu(for: g) ?? [] }
            header.dragPayload = SidebarDragPayload(kind: .group, id: "\(g.id)")
            header.onDropPayload = { [weak self] payload, placement in self?.dropSidebarPayload(payload, onGroup: g.id, placement: placement) ?? false }
            add(header)
            if !g.collapsed { for t in members { addLogicalTab(t) } }
        }
        // ungrouped, non-pinned tabs (pinned tabs are housed in their pin icon)
        for t in tabs where t.groupId == nil && t.pinUrl == nil { addLogicalTab(t) }
    }

    func dropSidebarPayload(_ payload: SidebarDragPayload, onPin targetURL: String, placement: SidebarDropPlacement) -> Bool {
        guard payload.kind == .pin, payload.id != targetURL,
              let from = pins.firstIndex(where: { $0.url == payload.id }),
              let to = pins.firstIndex(where: { $0.url == targetURL }) else { return false }
        let pin = pins.remove(at: from)
        var target = to
        if from < to { target -= 1 }
        if placement == .after { target += 1 }
        pins.insert(pin, at: max(0, min(target, pins.count)))
        persistPins()
        renderPins()
        return true
    }

    func dropSidebarPayload(_ payload: SidebarDragPayload, onTab targetID: UUID, placement: SidebarDropPlacement) -> Bool {
        guard payload.kind == .tab,
              let sourceID = UUID(uuidString: payload.id),
              sourceID != targetID,
              let from = tabs.firstIndex(where: { $0.id == sourceID }),
              let to = tabs.firstIndex(where: { $0.id == targetID }) else { return false }
        let currentID = current?.id
        let targetGroup = tabs[to].groupId
        let tab = tabs.remove(at: from)
        tab.groupId = targetGroup
        var target = to
        if from < to { target -= 1 }
        if placement == .after { target += 1 }
        tabs.insert(tab, at: max(0, min(target, tabs.count)))
        if let currentID, let idx = tabs.firstIndex(where: { $0.id == currentID }) { active = idx }
        renderTabs()
        NotificationCenter.default.post(name: BrowserController.didUpdateState, object: nil)
        return true
    }

    func dropSidebarPayload(_ payload: SidebarDragPayload, onGroup targetID: Int, placement: SidebarDropPlacement) -> Bool {
        switch payload.kind {
        case .tab:
            guard let sourceID = UUID(uuidString: payload.id),
                  let idx = tabs.firstIndex(where: { $0.id == sourceID }) else { return false }
            let currentID = current?.id
            tabs[idx].groupId = targetID
            if let lastMember = tabs.lastIndex(where: { $0.groupId == targetID && $0.id != sourceID }) {
                let tab = tabs.remove(at: idx)
                let insertAt = idx < lastMember ? lastMember : min(lastMember + 1, tabs.count)
                tabs.insert(tab, at: insertAt)
            }
            if let currentID, let activeIndex = tabs.firstIndex(where: { $0.id == currentID }) { active = activeIndex }
            renderTabs()
            NotificationCenter.default.post(name: BrowserController.didUpdateState, object: nil)
            return true
        case .group:
            guard let sourceID = Int(payload.id), sourceID != targetID,
                  let from = groups.firstIndex(where: { $0.id == sourceID }),
                  let to = groups.firstIndex(where: { $0.id == targetID }) else { return false }
            let group = groups.remove(at: from)
            var target = to
            if from < to { target -= 1 }
            if placement == .after { target += 1 }
            groups.insert(group, at: max(0, min(target, groups.count)))
            renderTabs()
            return true
        case .pin:
            return false
        }
    }

    // MARK: - Tab groups ----------------------------------------------------

    func pinMenu(_ url: String) -> [MenuEntry] {
        if let tab = pinnedTab(url) {
            var entries: [MenuEntry] = [
                .item(tab.id == current?.id ? "Open" : "Switch to Pin", { [weak self] in self?.openPin(url) }),
                replacePinMenuEntry(url),
                .separator,
            ]
            entries.append(contentsOf: tabMenu(for: tab))
            return entries
        }
        return [
            .item("Open", { [weak self] in self?.openPin(url) }),
            .disabled("Close Tab"),
            replacePinMenuEntry(url),
            .separator,
            .item("Unpin", { [weak self] in self?.unpin(url) }),
        ]
    }
    func newGroup(with t: Tab) {
        let g = TabGroup(id: nextGroupId, name: suggestedGroupName(for: t)); nextGroupId += 1
        groups.append(g); t.groupId = g.id; renderTabs()
    }
    func addToGroup(_ t: Tab, _ id: Int) { t.groupId = id; renderTabs() }
    func removeFromGroup(_ t: Tab) {
        let gid = t.groupId; t.groupId = nil
        if let gid, !tabs.contains(where: { $0.groupId == gid }) { groups.removeAll { $0.id == gid } }
        renderTabs()
    }
    func groupMenu(for g: TabGroup) -> [MenuEntry] {
        [
            .item("Rename Group…", { [weak self] in self?.renameGroup(g.id) }),
            .item("Disband Group", { [weak self] in self?.disbandGroup(g.id) }),
            .separator,
            .item("Delete Group Tabs", { [weak self] in self?.deleteGroup(g.id) }),
        ]
    }
    func suggestedGroupName(for t: Tab) -> String {
        let host = hostOf(t.webView.url)
        return host.isEmpty ? "Group \(nextGroupId)" : host
    }
    func renameGroup(_ id: Int) {
        guard let idx = groups.firstIndex(where: { $0.id == id }) else { return }
        let alert = NSAlert()
        alert.messageText = "Rename Group"
        alert.informativeText = "Choose a short name for this tab group."
        alert.addButton(withTitle: "Rename")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = groups[idx].name
        alert.accessoryView = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        groups[idx].name = name.isEmpty ? "Group \(id)" : name
        renderTabs()
    }
    func disbandGroup(_ id: Int) {
        for t in tabs where t.groupId == id { t.groupId = nil }
        groups.removeAll { $0.id == id }
        renderTabs()
    }
    func deleteGroup(_ id: Int) {
        let members = tabs.filter { $0.groupId == id }
        guard !members.isEmpty else { groups.removeAll { $0.id == id }; renderTabs(); return }
        let alert = NSAlert()
        alert.messageText = "Delete Group Tabs?"
        alert.informativeText = "This closes \(members.count) tab\(members.count == 1 ? "" : "s") in this group."
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        for t in members { closeTab(t) }
        groups.removeAll { $0.id == id }
        renderTabs()
    }

    // MARK: - Tab ops -------------------------------------------------------

    func openNewTab(isPrivate: Bool = false, playSound: Bool = true) {
        let pipped = autoPipLeavingTab()          // keep a playing video alive via PiP
        if playSound { BreezeSounds.shared.play(.newTab) }
        let p = isPrivate || isPrivateWindow
        let t = Tab(isPrivate: p)
        wire(t)
        tabs.append(t); active = tabs.count - 1
        showActive(); refreshSidebar()
        window.makeFirstResponder(newTab.field)
        if pipped { reclaimNewTabFocusAfterPiP(t) }
        NotificationCenter.default.post(name: BrowserController.didUpdateState, object: nil)
    }

    /// Auto-PiP asks WebKit for a system Picture-in-Picture panel, and that panel
    /// takes key status when it appears — asynchronously, a beat *after* the new
    /// tab has already been handed the caret. The search bar goes dead and whatever
    /// is typed into the gap is dropped. No panel is created when PiP is already
    /// up, which is why this only ever bites the first time. Measured on a paused
    /// video (no panel) every character landed; on a playing one 11 of 24 were
    /// lost.
    ///
    /// Polling for it is too slow — the keystrokes are already gone by the time a
    /// timer notices. Hand key status back in the same run loop turn the panel
    /// takes it, listening for the moment rather than looking for it after the
    /// fact. Only a window other than ours re-arms this, so giving ourselves key
    /// status back cannot loop. A short timer backstops the case where the panel
    /// takes key without announcing it, and the guard is torn down either way.
    private func reclaimNewTabFocusAfterPiP(_ tab: Tab) {
        endPipFocusGuard()
        pipFocusGuardObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main
        ) { [weak self, weak tab] note in
            guard let self, let tab,
                  let keyed = note.object as? NSWindow, keyed !== self.window else { return }
            self.restoreNewTabCaret(tab)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            self?.endPipFocusGuard()
        }
        pollNewTabCaret(tab)
    }

    private func pollNewTabCaret(_ tab: Tab, attempt: Int = 0) {
        guard attempt < 12, pipFocusGuardObserver != nil else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self, weak tab] in
            guard let self, let tab else { return }
            self.restoreNewTabCaret(tab)
            self.pollNewTabCaret(tab, attempt: attempt + 1)
        }
    }

    /// Never steals from a different window's tab, a tab the user has moved on
    /// from, or a field they have already started typing into.
    private func restoreNewTabCaret(_ tab: Tab) {
        guard !isClosing, current?.id == tab.id, tab.isNewTab else { return }
        if let editor = window.firstResponder as? NSText,
           editor.delegate !== newTab.field { return }
        // A system PiP panel may take key status. Do not override an actual
        // browser-window switch or pull Breeze in front of another app.
        guard NSApp.isActive else { return }
        if let key = NSApp.keyWindow, key !== window, key.delegate is BrowserController { return }
        if !window.isKeyWindow { window.makeKeyAndOrderFront(nil) }
        if newTab.field.currentEditor() == nil {
            window.makeFirstResponder(newTab.field)
        }
    }

    private func endPipFocusGuard() {
        if let pipFocusGuardObserver {
            NotificationCenter.default.removeObserver(pipFocusGuardObserver)
        }
        pipFocusGuardObserver = nil
    }

    @discardableResult
    func openTab(url: String, isPrivate: Bool = false, playSound: Bool = true) -> Tab {
        if playSound { BreezeSounds.shared.play(.newTab) }
        let p = isPrivate || isPrivateWindow
        let t = Tab(isPrivate: p); t.isNewTab = false
        wire(t)
        tabs.append(t); active = tabs.count - 1
        
        var targetURL: URL?
        if url.hasPrefix("file://") {
            let path = String(url.dropFirst(7)).removingPercentEncoding ?? String(url.dropFirst(7))
            targetURL = URL(fileURLWithPath: path)
        } else if url.hasPrefix("/") {
            targetURL = URL(fileURLWithPath: url)
        } else if let u = URL(string: url) {
            targetURL = u
        } else if let escaped = url.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            targetURL = URL(string: escaped)
        }
        
        if let raw = targetURL {
            // Every way of opening a link that isn't the address bar funnels
            // through here: the context menu, a link handed to Breeze by another
            // app, session restore, `openTab(url:from:)`.
            //
            // Load the address EXACTLY as given. This used to pre-upgrade http to
            // https right here, which quietly broke every http-only link handed to
            // Breeze from another app ("Open in Breeze" loading nothing): the
            // upgrade happened before the request reached
            // decidePolicyForNavigationAction, so that handler only ever saw an
            // https navigation, never recorded a pendingHTTPSUpgrades entry, and
            // the http-only host had no fallback to retry with. The page just
            // dead-ended. The policy handler already upgrades every main-frame
            // http GET with exactly the same rules AND remembers the attempt, so
            // handing it the raw URL keeps the upgrade and gains the retry.
            if raw.isFileURL {
                t.webView.loadFileURL(raw, allowingReadAccessTo: raw)
            } else {
                t.webView.load(URLRequest(url: raw))
            }
        }

        showActive(); refreshSidebar()
        enforceLiveTabBudget()
        NotificationCenter.default.post(name: BrowserController.didUpdateState, object: nil)
        return t
    }

    /// Opens an AuthenticationServices login request as a first-class tab. The
    /// registration closure runs before WebKit starts the request so its exact
    /// callback can be intercepted without ever handing a sign-in code to a
    /// normal external-scheme handler.
    @discardableResult
    func openWebAuthenticationTab(url: URL, isPrivate: Bool,
                                  register: (Tab) -> Void) -> Tab {
        let tab = Tab(isPrivate: isPrivate || isPrivateWindow)
        tab.isNewTab = false
        wire(tab)
        tabs.append(tab)
        active = tabs.count - 1
        register(tab)
        showActive()
        refreshSidebar()
        tab.webView.load(URLRequest(url: url))
        enforceLiveTabBudget()
        NotificationCenter.default.post(name: BrowserController.didUpdateState, object: nil)
        return tab
    }

    @discardableResult
    func openTab(url: URL, from source: Tab? = nil, autoGroupSameSite: Bool = false) -> Tab {
        let t = openTab(url: url.absoluteString, isPrivate: source?.isPrivate ?? false)
        if autoGroupSameSite, let source, sameSite(source.webView.url, url) {
            if let gid = source.groupId {
                t.groupId = gid
            } else {
                let g = TabGroup(id: nextGroupId, name: suggestedGroupName(for: source))
                nextGroupId += 1
                groups.append(g)
                source.groupId = g.id
                t.groupId = g.id
            }
            renderTabs()
        }
        return t
    }

    func sameSite(_ a: URL?, _ b: URL?) -> Bool {
        guard let ah = normalizedSiteHost(a), let bh = normalizedSiteHost(b) else { return false }
        return ah == bh
    }

    func normalizedSiteHost(_ url: URL?) -> String? {
        guard var h = url?.host?.lowercased(), !h.isEmpty else { return nil }
        if h.hasPrefix("www.") { h.removeFirst(4) }
        return h
    }

    func reloadCurrentTab() {
        if NSEvent.modifierFlags.contains(.shift) { hardReloadCurrentTab(); return }
        spinReloadButton(reload)
        if let current { reloadTabPreservingMedia(current) }
    }

    /// Shift-click the reload button, or View ▸ Reload Ignoring Cache (⇧⌘R).
    /// Throws away everything the site has cached locally — HTTP cache, the
    /// Cache Storage API, and any service worker holding an old build — then
    /// reloads. This is the "why am I still seeing the old version" button.
    func hardReloadCurrentTab() {
        spinReloadButton(reload)
        clearCurrentSiteCache(includingServiceWorkers: true)
    }

    /// Keep HTML5 video at the same point across a user-initiated refresh. This is
    /// intentionally per-tab and in-memory: navigation to another video starts fresh.
    ///
    /// The reload itself is `reloadFromOrigin`, not `reload`: plain `reload` obeys
    /// each response's Cache-Control, so a site that hands out long-lived script
    /// and style files keeps serving the copies already on disk and a refresh
    /// shows the old build — the thing that sends you to Safari while developing.
    /// `reloadFromOrigin` revalidates end to end, which is what Safari's ⌘R does;
    /// unchanged files still come back as cheap 304s.
    func reloadTabPreservingMedia(_ tab: Tab) {
        let js = """
        (() => {
          const video = document.querySelector('video');
          if (!video || !Number.isFinite(video.currentTime) || video.currentTime < 0.5) return null;
          return { time: video.currentTime, wasPlaying: !video.paused && !video.ended };
        })()
        """
        tab.webView.evaluateJavaScript(js) { [weak self, weak tab] result, _ in
            guard let self, let tab else { return }
            if let state = result as? [String: Any],
               let time = state["time"] as? Double {
                self.pendingMediaResume[tab.id] = (time, state["wasPlaying"] as? Bool ?? false)
            }
            tab.webView.reloadFromOrigin()
        }
    }

    func zoomPage(by delta: CGFloat) {
        guard let t = current, !t.isNewTab else { return }
        let next = min(3.0, max(0.5, t.pageZoom + delta))
        t.pageZoom = next
        t.webView.magnification = next
    }

    func resetPageZoom() {
        guard let t = current, !t.isNewTab else { return }
        t.pageZoom = 1.0
        t.webView.magnification = 1.0
    }

    func spinReloadButton(_ button: NSView) {
        if let button = button as? HoverButton {
            button.spinGlyph()
            return
        }
    }

    func wire(_ t: Tab) {
        guard !isClosing else { return }
        t.webView.navigationDelegate = self
        t.webView.uiDelegate = self
        titleObs[t.id] = t.webView.observe(\.title, options: [.new]) { [weak self] wv, _ in
            // Discarding the page makes WebKit briefly publish an empty title.
            // Keep the last real title as the sleeping tab's stable identity.
            guard !t.sleeping else { return }
            t.title = (wv.title?.isEmpty == false) ? wv.title! : "New Tab"
            self?.refreshSidebar()
            NotificationCenter.default.post(name: BrowserController.didUpdateState, object: nil)
        }
        progressObs[t.id] = t.webView.observe(\.estimatedProgress, options: [.new]) { [weak self] wv, _ in
            guard let self, self.current?.webView === wv else { return }
            self.updateLoadBar(for: wv)
        }
        urlObs[t.id] = t.webView.observe(\.url, options: [.new]) { [weak self] webView, _ in
            self?.gameMouseMode.validateFocus()
            self?.syncYouTubePostsUserAgent(for: webView)
            self?.syncChrome(); self?.refreshSidebar()
            NotificationCenter.default.post(name: BrowserController.didUpdateState, object: nil)
        }
        fullscreenObs[t.id] = t.webView.observe(\.fullscreenState, options: [.new]) { [weak self, weak t] webView, _ in
            let applyState = { [weak self, weak t, weak webView] in
                guard let self, let t, let webView else { return }
                let key = ObjectIdentifier(webView)
                let generation = (self.fullscreenTransitionGeneration[key] ?? 0) &+ 1
                self.fullscreenTransitionGeneration[key] = generation
                if webView.fullscreenState == .notInFullscreen {
                    guard self.fullscreenWebViews.contains(key) else { return }
                    self.finishElementFullscreenExit(webView, tab: t, key: key,
                                                     generation: generation)
                } else {
                    // WebKit exclusively owns the WKWebView for the entire native
                    // fullscreen transition. Track state only; do not mutate the
                    // view or its layer while WebKit is preparing the transfer.
                    self.fullscreenWebViews.insert(key)
                }
            }
            // WKWebView state changes normally arrive on main. Handle them in the
            // same turn so no sidebar/title refresh can touch WebKit's detached
            // fullscreen view before the ownership guard is installed.
            if Thread.isMainThread { applyState() }
            else { DispatchQueue.main.async(execute: applyState) }
        }
    }

    /// `fullscreenState` returns to `.notInFullscreen` before macOS 27 has
    /// necessarily moved the WKWebView out of WebKit's private fullscreen window.
    /// Rapid double-click toggles can begin another complete cycle before an older
    /// delayed exit check fires, so every check is also tied to its exact KVO
    /// generation. Never let stale cleanup from cycle N release cycle N+1's guard.
    private func finishElementFullscreenExit(_ webView: WKWebView, tab: Tab,
                                             key: ObjectIdentifier, generation: UInt,
                                             attempt: Int = 0) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self, weak webView, weak tab] in
            guard let self, let webView, let tab,
                  self.fullscreenTransitionGeneration[key] == generation,
                  webView.fullscreenState == .notInFullscreen else { return }
            guard webView.window === self.window else {
                // A nil window is the transfer gap, not proof that ownership has
                // returned. Keep waiting, but never force-reparent a failed view.
                if attempt < 80 {
                    self.finishElementFullscreenExit(webView, tab: tab, key: key,
                                                     generation: generation,
                                                     attempt: attempt + 1)
                }
                return
            }
            self.fullscreenWebViews.remove(key)
            self.fullscreenTransitionGeneration.removeValue(forKey: key)
            self.refreshMediaStateAfterFullscreen(tab, webView: webView)
            if self.current?.id == tab.id {
                webView.isHidden = false
                webView.alphaValue = 1
                self.webContainer.layoutSubtreeIfNeeded()
                self.syncChrome()
                self.refreshSidebar()
            }
        }
    }

    /// Fullscreen play/pause events deliberately do not update native chrome.
    /// Read the final media state only after WebKit has returned the WKWebView to
    /// Breeze's window, so Now Playing can update without disturbing the video
    /// compositor while it is owned by WebKit's private fullscreen window.
    private func refreshMediaStateAfterFullscreen(_ tab: Tab, webView: WKWebView) {
        let js = """
        (function () {
          var media = Array.from(document.querySelectorAll('video,audio'));
          var active = media.find(function (m) { return !m.paused && !m.ended; }) || media[0];
          if (!active) return null;
          return { playing: !active.paused && !active.ended, title: document.title || '' };
        })()
        """
        webView.evaluateJavaScript(js) { [weak self, weak tab, weak webView] value, _ in
            guard let self, let tab, let webView,
                  webView.window === self.window,
                  self.tabs.contains(where: { $0.id == tab.id }),
                  let state = value as? [String: Any],
                  let playing = state["playing"] as? Bool else { return }
            tab.isPlaying = playing
            if !playing { tab.lastMediaPauseAt = Date() }
            if let title = state["title"] as? String, !title.isEmpty { tab.mediaTitle = title }
            if playing { self.nowPlayingTab = tab }
            self.updateNowPlaying()
        }
    }

    /// A WebKit editor can have an autocorrection panel request in flight. Make
    /// its content view resign before removing the WKWebView from the hierarchy so
    /// AppKit cancels that UI against the still-valid host window.
    private func resignWebContentIfNeeded(_ webView: WKWebView) {
        guard let responder = window.firstResponder as? NSView,
              responder === webView || responder.isDescendant(of: webView) else { return }
        window.makeFirstResponder(nil)
    }

    private func tearDownClosedTab(_ t: Tab, blankPage: Bool = true) {
        gameMouseMode.stopIf(using: t.webView)
        resignWebContentIfNeeded(t.webView)
        initialPageLoads.remove(t.id)
        if current?.id == t.id { initialPageLoadingView.dismiss(animated: false) }
        titleObs[t.id] = nil
        urlObs[t.id] = nil
        fullscreenObs[t.id] = nil
        progressObs[t.id] = nil
        let fullscreenKey = ObjectIdentifier(t.webView)
        fullscreenWebViews.remove(fullscreenKey)
        fullscreenTransitionGeneration.removeValue(forKey: fullscreenKey)
        displayNavigationWebViews.remove(ObjectIdentifier(t.webView))
        popupDownloadCandidates.remove(t.id)
        if nowPlayingTab?.id == t.id { nowPlayingTab = nil }
        t.isPlaying = false
        t.isInPiP = false
        if #available(macOS 12.0, *) {
            t.webView.setAllMediaPlaybackSuspended(true, completionHandler: nil)
        }
        t.webView.stopLoading()
        t.webView.navigationDelegate = nil
        t.webView.uiDelegate = nil
        t.webView.removeFromSuperview()
        if blankPage {
            t.webView.loadHTMLString("", baseURL: nil)
        }
    }

    /// Stop all callbacks as soon as AppKit starts closing the window. The app
    /// broadcasts tab URL/title changes across controllers, so this guard must be
    /// installed before a late redirect can repaint chrome owned by a closed window.
    func beginWindowClosure() {
        guard !isClosing else { return }
        gameMouseMode.stop()
        isClosing = true
        initialPageLoadingView.dismiss(animated: false)
        initialPageLoadingTab = nil
        window.makeFirstResponder(nil)
        NotificationCenter.default.removeObserver(self)
        for observer in lifecycleObservers { NotificationCenter.default.removeObserver(observer) }
        lifecycleObservers.removeAll()
        if let siteFullscreenFrameObserver {
            NotificationCenter.default.removeObserver(siteFullscreenFrameObserver)
        }
        siteFullscreenFrameObserver = nil
        endPipFocusGuard()
        if let monitor = splitClickMonitor { NSEvent.removeMonitor(monitor) }
        splitClickMonitor = nil
        sleepTimer?.invalidate()
        sleepTimer = nil
        sidebarClockTimer?.invalidate()
        sidebarClockTimer = nil
        memoryPressureSource?.cancel()
        memoryPressureSource = nil
        ResourceMonitor.shared.stop()
        pendingDownloadBroadcast?.cancel()
        pendingDownloadBroadcast = nil
        newTab.stopClock()
        suggestionsPopover.hide()
        locationManager.stopUpdatingLocation()
        pendingGeolocation.removeAll()
    }

    /// Every window owns its tabs, so closing one destroys them, like Safari.
    /// The saved session then reflects whichever normal windows remain.
    func finalizeWindowClosure() {
        beginWindowClosure()
        for download in activeDownloads.values { download.cancel { _ in } }
        activeDownloads.removeAll()

        let closingTabs = tabs
        for t in closingTabs { tearDownClosedTab(t) }
        tabs.removeAll()
        nowPlayingTab = nil
        updateNowPlaying()
        persistOpenTabsSnapshot()
    }

    /// The session covers every open normal window, not just this one. Private
    /// windows never write it: their tabs must not survive a relaunch.
    private func persistOpenTabsSnapshot() {
        guard !isPrivateWindow, !restoringSession else { return }
        var windows = (NSApp.delegate as? AppDelegate)?.restorableBrowsers() ?? []
        // Still inside init (session restore) this window isn't registered yet.
        if !isClosing && !windows.contains(where: { $0 === self }) { windows.append(self) }
        guard !windows.isEmpty else { return }
        Store.shared.openTabs = windows.flatMap { $0.restorableTabURLs() }
        Store.shared.saveOpenTabs()
    }

    func restorableTabURLs() -> [String] {
        tabs.compactMap { tab in
            guard !tab.isNewTab, !tab.isPrivate else { return nil }
            return tab.sleeping ? tab.sleptURL : tab.webView.url?.absoluteString
        }
    }

    func closeSplitPair(containing tab: Tab) {
        guard let partner = splitPartner(for: tab) else {
            closeTab(tab)
            return
        }
        let pairIDs: Set<UUID> = [tab.id, partner.id]
        let oldActiveID = current?.id
        let firstIndex = tabs.enumerated()
            .filter { pairIDs.contains($0.element.id) }
            .map(\.offset).min() ?? active
        tearDownClosedTab(tab)
        tearDownClosedTab(partner)
        tabs.removeAll { pairIDs.contains($0.id) }
        persistOpenTabsSnapshot()
        if tabs.isEmpty {
            openNewTab()
            return
        }
        if let oldActiveID, !pairIDs.contains(oldActiveID),
           let keptIndex = tabs.firstIndex(where: { $0.id == oldActiveID }) {
            active = keptIndex
        } else {
            active = min(firstIndex, tabs.count - 1)
        }
        showActive()
        refreshSidebar()
        updateNowPlaying()
        NotificationCenter.default.post(name: BrowserController.didUpdateState, object: nil)
    }

    func closeTab(_ t: Tab) {
        gameMouseMode.stop()
        guard let i = tabs.firstIndex(where: { $0.id == t.id }) else { return }
        if let partnerId = t.splitPartnerId, let partner = tabs.first(where: { $0.id == partnerId }) {
            partner.splitPartnerId = nil
            partner.splitIsRight = false
        }
        tearDownClosedTab(t)
        tabs.remove(at: i)
        persistOpenTabsSnapshot()
        if tabs.isEmpty { openNewTab(); return }
        active = min(active, tabs.count - 1); showActive(); refreshSidebar(); updateNowPlaying()
        NotificationCenter.default.post(name: BrowserController.didUpdateState, object: nil)
    }

    func closeOtherTabs(keeping keeper: Tab) {
        guard tabs.contains(where: { $0.id == keeper.id }) else { return }
        let victims = tabs.filter { $0.id != keeper.id }
        guard !victims.isEmpty else { return }
        for tab in victims { closeTab(tab) }
        if let idx = tabs.firstIndex(where: { $0.id == keeper.id }) {
            select(idx)
        }
    }

    /// When leaving a tab that's playing a video, pop it into Picture-in-Picture so
    /// it keeps playing (otherwise WebKit pauses it once the web view leaves the
    /// window). Gated by the autoPip setting. Must be called BEFORE the active tab
    /// changes — the video has to still be on screen/ready for the request to take.
    @discardableResult
    func autoPipLeavingTab() -> Bool {
        guard Store.shared.settings["autoPip"] as? Bool != false,
              let t = current, t.isPlaying else { return false }
        pip(for: t.webView, toggle: false)
        return true
    }

    func select(_ i: Int) {
        if active != i { autoPipLeavingTab() }

        active = i
        if let t = current {
            t.lastActive = Date()
            if t.sleeping { wake(t) }
        }
        showActive(); refreshSidebar()
        syncLoadBarToCurrentTab()
        enforceLiveTabBudget()
    }

    // MARK: - Load progress bar ---------------------------------------------

    /// Paint the load bar from a web view's `estimatedProgress`. Called only from
    /// the KVO observer and the places that change which page is on screen, so it
    /// costs nothing while a page just sits there. When the load settles the bar
    /// runs to full once, fades, and hides itself — nothing keeps animating.
    func updateLoadBar(for w: WKWebView) {
        guard current?.webView === w, let t = current, !t.isNewTab else {
            hideLoadBar(animated: false)
            return
        }
        let progress = w.estimatedProgress
        guard w.isLoading, progress < 1.0 else {
            finishLoadBar()
            return
        }
        loadBarHideWorkItem?.cancel()
        loadBarHideWorkItem = nil
        loadBarFill.layer?.backgroundColor = Theme.shared.palette.accent.cgColor
        if loadBar.isHidden {
            loadBar.isHidden = false
            loadBar.alphaValue = 1
            // Start from the current fraction rather than sliding in from zero.
            loadBarFillWidthC.constant = webContainer.bounds.width * CGFloat(max(progress, 0.08))
            root.layoutSubtreeIfNeeded()
            return
        }
        // Never let the bar travel backwards inside one load — that reads as an error.
        let target = webContainer.bounds.width * CGFloat(max(progress, 0.08))
        guard target > loadBarFillWidthC.constant else { return }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            loadBarFillWidthC.animator().constant = target
        }
    }

    /// Run the bar to 100%, then fade it out. One-shot.
    private func finishLoadBar() {
        guard !loadBar.isHidden else { return }
        loadBarHideWorkItem?.cancel()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.16
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            loadBarFillWidthC.animator().constant = webContainer.bounds.width
        }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.22
                self.loadBar.animator().alphaValue = 0
            }, completionHandler: { [weak self] in
                self?.hideLoadBar(animated: false)
            })
        }
        loadBarHideWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18, execute: work)
    }

    func hideLoadBar(animated: Bool) {
        loadBarHideWorkItem?.cancel()
        loadBarHideWorkItem = nil
        loadBar.isHidden = true
        loadBar.alphaValue = 1
        loadBarFillWidthC.constant = 0
    }

    /// Bring the bar in line with whatever page is now on screen — after a tab
    /// switch, a split change, or a window restore.
    func syncLoadBarToCurrentTab() {
        guard let t = current, !t.isNewTab, t.webView.isLoading else {
            hideLoadBar(animated: false)
            return
        }
        hideLoadBar(animated: false)
        updateLoadBar(for: t.webView)
    }

    // MARK: - Tab sleeping --------------------------------------------------

    func canSleepTab(_ t: Tab) -> Bool {
        if t.sleeping || t.isNewTab || t.id == current?.id { return false }
        if t.keepAwake { return false }                       // explicit "never sleep this one"
        if t.pinUrl != nil && Store.shared.settings["keepPinnedAppsAwake"] as? Bool != false { return false }
        // Everything below would be destroyed, not merely paused, by sleeping.
        // Idle-hours sleeping rarely collided with these; count- and pressure-driven
        // sleeping runs while you are actually using the browser, so they matter now.
        if t.isPlaying || t.isInPiP { return false }           // audio/video the user is listening to
        if t.splitPartnerId != nil { return false }            // half of a visible split view
        if t.webView.isLoading { return false }                // mid-load; sleeping strands it
        if t.webView.url == nil { return false }               // nothing to restore it from
        return true
    }

    func sleepTab(_ t: Tab) {
        guard canSleepTab(t) else { return }
        t.sleptURL = t.webView.url?.absoluteString
        if #available(macOS 12.0, *) { t.sleptInteractionState = t.webView.interactionState }
        t.sleeping = true
        t.webView.loadHTMLString("", baseURL: nil)   // discard the page to free memory
        refreshSidebar()
    }
    func wake(_ t: Tab) {
        t.sleeping = false
        // Prefer the saved interaction state: it restores scroll position and the
        // whole back/forward list. Fall back to a plain load when it is missing or
        // WebKit rejects it (a state blob from another OS version, say).
        if #available(macOS 12.0, *), let state = t.sleptInteractionState {
            t.webView.interactionState = state
            t.sleptInteractionState = nil
            // Restoring state kicks off its own load. Only treat it as handled if
            // the web view actually took it — otherwise fall through to a plain
            // load rather than leaving the tab on a blank page.
            if t.webView.url != nil || t.webView.isLoading {
                t.sleptURL = nil
                refreshSidebar()
                return
            }
        }
        t.sleptInteractionState = nil
        if let u = t.sleptURL, let url = URL(string: u) { t.webView.load(URLRequest(url: url)) }
        t.sleptURL = nil
        refreshSidebar()
    }

    /// Tabs that may be put to sleep right now, least-recently-used first.
    private func sleepCandidatesLRU(idleAtLeast seconds: TimeInterval) -> [Tab] {
        let cutoff = Date().addingTimeInterval(-seconds)
        return tabs.filter { canSleepTab($0) && $0.lastActive < cutoff }
                   .sorted { $0.lastActive < $1.lastActive }
    }

    /// How many web pages Breeze keeps live at once. Each awake tab is a separate
    /// WebKit content process holding its own JS heap, DOM, and decoded images, so
    /// a dozen ordinary tabs can outweigh the rest of the machine — that is the
    /// "had to quit after a few tabs" slowdown. Beyond this count the
    /// least-recently-used background tabs sleep; opening them wakes them exactly
    /// where they were. 0 disables the cap.
    private var liveTabBudget: Int {
        if let n = (Store.shared.settings["maxLiveTabs"] as? NSNumber)?.intValue { return n }
        return 12
    }

    /// Sleep the least-recently-used background tabs until the live count is back
    /// within budget. Cheap and idempotent; safe to call after any tab change.
    func enforceLiveTabBudget() {
        let budget = liveTabBudget
        guard budget > 0 else { return }
        var live = tabs.filter { !$0.sleeping && !$0.isNewTab }.count
        guard live > budget else { return }
        // 90s of grace so a tab you just glanced at is never yanked out from under you.
        for t in sleepCandidatesLRU(idleAtLeast: 90) {
            if live <= budget { break }
            sleepTab(t)
            live -= 1
        }
    }

    /// macOS telling us memory is tight. Shed background pages immediately rather
    /// than letting the whole machine swap — this is the moment that used to end
    /// in the user quitting Breeze.
    func startMemoryPressureMonitor() {
        let src = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        src.setEventHandler { [weak self] in
            guard let self else { return }
            let critical = src.mask.contains(.critical)
            // macOS hands memory-pressure notices freely to apps that are in the
            // BACKGROUND — that is the whole point of the signal. The old code
            // answered critical with `idleAtLeast: 0`, i.e. sleep every tab that
            // is not the current one, with no grace at all. So simply minimising
            // Breeze could shed the entire session, which is not a saving, it is
            // losing your work. Keep a real idle window in both cases: a tab you
            // were reading a minute ago is not a memory leak.
            let candidates = self.sleepCandidatesLRU(idleAtLeast: critical ? 120 : 600)
            let toSleep = critical ? candidates : Array(candidates.prefix(max(1, candidates.count / 2)))
            for t in toSleep { self.sleepTab(t) }
            if !toSleep.isEmpty {
                print("Breeze: memory pressure (\(critical ? "critical" : "warning")) — slept \(toSleep.count) background tab(s)")
            }
            URLCache.shared.removeAllCachedResponses()
        }
        src.resume()
        memoryPressureSource = src
    }
    // MARK: - Resource monitoring & cleanup ---------------------------------

    /// Tabs a cleanup would actually free. This is the number the button
    /// promises, so it must be the same set `freeUpMemory` sleeps — a button
    /// that says "sleep 8 tabs" and sleeps 2 is worse than no button.
    func cleanupCandidates() -> [Tab] {
        // 30s of grace: a tab you glanced at seconds ago should not vanish
        // out from under you just because you pressed the button.
        sleepCandidatesLRU(idleAtLeast: 30)
    }

    /// The cleanup. Sleeps every eligible background tab and drops the URL
    /// cache. Everything protected stays protected: the tab you are on, audio
    /// and video that is playing, split-view halves, pinned apps,
    /// and anything marked Keep Awake. Nothing is closed — slept tabs stay in
    /// the sidebar and come back exactly where they were.
    @discardableResult
    func freeUpMemory(userInitiated: Bool = false) -> Int {
        let before = ResourceMonitor.shared.latest.memoryBytes
        let targets = cleanupCandidates()
        for t in targets { sleepTab(t) }
        URLCache.shared.removeAllCachedResponses()
        activityBanner.isHidden = true
        activitySnoozedUntil = nil
        heavySampleStreak = 0
        if userInitiated && !targets.isEmpty { BreezeSounds.shared.play(.splitClosed) }
        // Footprint does not drop the instant a web process is torn down, so
        // re-read on the next sample rather than reporting a stale number.
        ResourceMonitor.shared.sample()
        if !targets.isEmpty {
            print("Breeze: cleanup slept \(targets.count) tab(s) (was \(String(format: "%.1f", Double(before) / 1_073_741_824)) GB)")
        }
        return targets.count
    }

    func startResourceMonitor() {
        ResourceMonitor.shared.onSample = { [weak self] sample in
            self?.handleResourceSample(sample)
        }
        ResourceMonitor.shared.start()
    }

    /// Decide whether Breeze is working hard enough to say so. Two independent
    /// signals, because they are different complaints: memory is "my machine is
    /// swapping", CPU is "my fan is on". Either one, sustained, with tabs that
    /// could actually be freed.
    private func handleResourceSample(_ s: ResourceSample) {
        broadcastActivity(s)

        // BREEZE_FORCE_ACTIVITY=1 shows the banner immediately with the real
        // readings, so the card can be looked at without waiting for the machine
        // to actually get into trouble. Testing affordance only.
        let forced = ProcessInfo.processInfo.environment["BREEZE_FORCE_ACTIVITY"] == "1"

        if let until = activitySnoozedUntil, Date() < until, !forced { return }

        let heavy = s.memoryGB >= 4.0 || s.cpuLoad >= 35.0
        heavySampleStreak = heavy ? heavySampleStreak + 1 : 0

        let targets = cleanupCandidates()
        guard forced || (heavySampleStreak >= 2 && targets.count >= 2) else {
            if !heavy { activityBanner.isHidden = true }
            return
        }
        let mem = String(format: "%.1f GB", s.memoryGB)
        let detail = s.cpuLoad >= 35.0 && s.memoryGB < 4.0
            ? "Breeze is busy — \(Int(s.cpuLoad))% CPU"
            : "Breeze is using \(mem)"
        let action = targets.isEmpty
            ? "Free up memory"
            : "Sleep \(targets.count) idle tab\(targets.count == 1 ? "" : "s")"
        activityBanner.update(detail: detail, action: action)
        activityBanner.isHidden = false
    }

    /// The current reading, shaped for the Settings page.
    func activityPayload() -> [String: Any] {
        let s = ResourceMonitor.shared.latest
        return [
            "memoryGB": s.memoryGB,
            "cpuPercent": s.cpuLoad,
            "processes": s.processCount,
            "liveTabs": tabs.filter { !$0.sleeping && !$0.isNewTab }.count,
            "sleepingTabs": tabs.filter { $0.sleeping }.count,
            "keptAwake": tabs.filter { $0.keepAwake }.count,
            "canFree": cleanupCandidates().count,
        ]
    }

    /// Push the live reading to any open Settings page.
    private func broadcastActivity(_ s: ResourceSample) {
        let json = Store.json(activityPayload())
        for t in tabs where t.webView.url?.absoluteString.contains("settings.html") == true {
            t.webView.evaluateJavaScript("window.__bzOnActivity && window.__bzOnActivity(\(json))")
        }
    }

    func startSleepTimer() {
        sleepTimer?.invalidate()
        sleepTimer = Timer.scheduledTimer(withTimeInterval: 120, repeats: true) { [weak self] _ in self?.sweepIdleTabs() }
    }
    func sweepIdleTabs() {
        let hours = (Store.shared.settings["tabSleepHours"] as? NSNumber)?.doubleValue ?? 0
        guard hours > 0 else { return }                 // 0 = never
        let cutoff = Date().addingTimeInterval(-hours * 3600)
        for t in tabs where canSleepTab(t) && t.lastActive < cutoff {
            sleepTab(t)
        }
    }

    // MARK: - Pins & context actions ---------------------------------------

    /// The open tab that represents a pin — ONLY a tab opened via the pin
    /// (pinUrl set). A coincidental same-site tab in the list must not light it.
    func pinnedTab(_ url: String) -> Tab? {
        tabs.first { $0.pinUrl == url }
    }

    /// Pin Tab — keeps the tab open and links it to the new pin (does NOT close).
    func pinTab(_ t: Tab) {
        guard let url = t.webView.url?.absoluteString else { return }
        if !pins.contains(where: { $0.url == url }) {
            pins.append(Pin(url: url, title: t.title)); persistPins()
            BreezeSounds.shared.play(.sitePinned)
        }
        t.pinUrl = url
        refreshSidebar()
    }

    /// Click a pin → focus its open tab, or open it in a new tab.
    func openPin(_ url: String) {
        if let t = pinnedTab(url), let i = tabs.firstIndex(where: { $0.id == t.id }) {
            t.pinUrl = url
            select(i)
            reloadPinnedTabIfBlank(t, url: url)
            return
        }
        openTab(url: url, playSound: false)
        current?.pinUrl = url
        if let t = current { reloadPinnedTabIfBlank(t, url: url) }
        refreshSidebar()
    }

    /// Pinned tabs should never strand the user on a blank WKWebView. If WebKit
    /// dropped the provisional load or the tab was resurrected in a URL-less state,
    /// kick the saved pin URL again instead of just focusing an empty shell.
    func reloadPinnedTabIfBlank(_ t: Tab, url: String) {
        guard !t.sleeping else { return }
        let currentURL = t.webView.url?.absoluteString
        guard currentURL == nil || currentURL == "about:blank" else { return }
        if let u = URL(string: url) {
            t.isNewTab = false
            t.webView.load(URLRequest(url: u))
        }
    }

    /// Pin "Close" — closes the tab but keeps the pin.
    func closePin(_ url: String) {
        if let t = pinnedTab(url) { closeTab(t) }
    }

    func unpin(_ url: String) {
        pins.removeAll { $0.url == url }; persistPins()
        for t in tabs where t.pinUrl == url { t.pinUrl = nil }
        refreshSidebar()
    }

    private func replacementPinURL(_ pinURL: String) -> String? {
        guard let tab = current, !tab.isNewTab,
              let url = (tab.sleeping ? tab.sleptURL.flatMap(URL.init(string:)) : tab.webView.url),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              pins.contains(where: { $0.url == pinURL }),
              !pins.contains(where: { $0.url != pinURL && $0.url == url.absoluteString }) else { return nil }
        return url.absoluteString
    }

    private func replacePinMenuEntry(_ url: String) -> MenuEntry {
        guard replacementPinURL(url) != nil else { return .disabled("Replace Pin") }
        return .item("Replace Pin", { [weak self] in self?.replacePin(url) })
    }

    /// Update the saved destination in place, preserving the pin's sidebar order.
    func replacePin(_ oldURL: String) {
        guard let newURL = replacementPinURL(oldURL), let tab = current,
              let index = pins.firstIndex(where: { $0.url == oldURL }) else { return }
        pins[index] = Pin(url: newURL, title: tab.title.isEmpty ? newURL : tab.title)
        for previous in tabs where previous.pinUrl == oldURL { previous.pinUrl = nil }
        tab.pinUrl = newURL
        persistPins()
        refreshSidebar()
        persistOpenTabsSnapshot()
    }

    func persistPins() { Store.shared.pins = pins; Store.shared.savePins() }

    func refreshSidebar() {
        guard !hasActiveElementFullscreen() else { return }
        renderPins()
        renderTabs()
    }

    func closeOthers(keep t: Tab) {
        for other in tabs where other.id != t.id {
            tearDownClosedTab(other)
        }
        t.splitPartnerId = nil
        t.splitIsRight = false
        tabs = [t]
        active = 0
        showActive()
        renderTabs()
        updateNowPlaying()
        persistOpenTabsSnapshot()
        NotificationCenter.default.post(name: BrowserController.didUpdateState, object: nil)
    }

    func copyLink(_ t: Tab) {
        guard let url = t.webView.url?.absoluteString else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url, forType: .string)
    }

    func toggleBookmark() {
        guard let t = current, !t.isNewTab, let url = t.webView.url?.absoluteString else { return }
        Store.shared.toggleBookmark(url: url, title: t.title)
        syncChrome()
    }

    func navigate(_ text: String) {
        let q = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, let t = current else { return }
        suggestionsPopover.hide()
        if q.hasPrefix("breeze://"), let page = InternalPage(rawValue: String(q.dropFirst(9))) {
            openInternal(page)
            if let activeTab = current {
                window.makeFirstResponder(activeTab.webView)
            }
            return
        }
        let destination = SearchProvider.address(for: q) ?? searchURL(for: q)
        guard let u = URL(string: destination) else { return }
        loadPreparedURL(u, in: t, focus: true)
    }

    /// Auto-upgrade plain `http://` to `https://` so legitimate sites that don't
    /// redirect themselves don't dead-end on a connection error. Local/dev hosts
    /// (localhost, loopback, *.local, bare IPv4 literals) keep http — they often
    /// have no TLS. Applied to user-initiated navigations only, never to server
    /// redirects, so a site that genuinely downgrades https→http can't loop.
    func httpsUpgraded(_ url: URL) -> URL {
        guard url.scheme?.lowercased() == "http" else { return url }
        let host = (url.host ?? "").lowercased()
        if httpsUpgradeBlockedHosts.contains(host) { return url }
        if host.isEmpty || host == "localhost" || host.hasSuffix(".local")
            || host == "127.0.0.1" || host == "0.0.0.0" || host == "::1"
            || host.range(of: "^\\d{1,3}(\\.\\d{1,3}){3}$", options: .regularExpression) != nil {
            return url
        }
        guard var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        comps.scheme = "https"
        return comps.url ?? url
    }

    /// YouTube's channel-post composer embeds an account frame that rejects the
    /// Safari compatibility suffix used elsewhere for modern site styling. Keep
    /// this exception deliberately limited to /@handle/posts pages.
    func isYouTubeChannelPostsURL(_ url: URL) -> Bool {
        var host = (url.host ?? "").lowercased()
        if host.hasPrefix("www.") { host.removeFirst(4) }
        guard host == "youtube.com" else { return false }
        let parts = url.path.split(separator: "/", omittingEmptySubsequences: true)
        return parts.count == 2 && parts[0].hasPrefix("@") && parts[1] == "posts"
    }

    /// Covers YouTube's client-side routing, where the URL can change without a
    /// normal main-frame navigation-policy callback.
    func syncYouTubePostsUserAgent(for webView: WKWebView) {
        guard let url = webView.url else { return }
        if isYouTubeChannelPostsURL(url) {
            guard webView.customUserAgent == nil else { return }
            resolveBreezeNativeUserAgent(from: webView) { [weak self, weak webView] nativeUA in
                guard let self, let webView, let nativeUA,
                      let currentURL = webView.url,
                      self.isYouTubeChannelPostsURL(currentURL),
                      webView.customUserAgent == nil else { return }
                webView.customUserAgent = nativeUA
                webView.reload()
            }
        } else if webView.customUserAgent != nil {
            webView.customUserAgent = nil
        }
    }

    /// Apply the posts-only UA before the request starts. Returns true when it
    /// takes ownership of the asynchronous navigation decision.
    func decideYouTubePostsUserAgent(for webView: WKWebView,
                                     action: WKNavigationAction,
                                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) -> Bool {
        guard action.targetFrame?.isMainFrame == true,
              let url = action.request.url else { return false }
        let wantsNativeUA = isYouTubeChannelPostsURL(url)
        if wantsNativeUA && webView.customUserAgent == nil {
            resolveBreezeNativeUserAgent(from: webView) { [weak webView] nativeUA in
                if let webView, let nativeUA { webView.customUserAgent = nativeUA }
                decisionHandler(.allow)
            }
            return true
        }
        if !wantsNativeUA && webView.customUserAgent != nil {
            webView.customUserAgent = nil
        }
        return false
    }

    /// Start the launch tab's WebContent process while the native New Tab is
    /// visible. Later tabs inherit an already-running process; without this warmup,
    /// a large established WebKit profile can lose the very first real request.
    private func warmStartupRenderer() {
        guard !startupRendererWarmupStarted,
              let startupTabID,
              let tab = tabs.first(where: { $0.id == startupTabID }) else { return }
        startupRendererWarmupStarted = true
        root.layoutSubtreeIfNeeded()
        webContainer.layoutSubtreeIfNeeded()
        tab.webView.evaluateJavaScript("void 0") { [weak self] _, _ in
            DispatchQueue.main.async { self?.finishStartupRendererWarmup() }
        }
        // A terminated or overloaded WebContent process must never hold a user's
        // navigation indefinitely. Continue after one second even without a reply.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            self?.finishStartupRendererWarmup()
        }
    }

    private func finishStartupRendererWarmup() {
        guard !startupRendererReady else { return }
        startupRendererReady = true
        guard let pending = pendingStartupNavigation,
              let tab = tabs.first(where: { $0.id == pending.tabID }) else {
            pendingStartupNavigation = nil
            return
        }
        pendingStartupNavigation = nil
        prepareGooglePhotosIfNeeded(pending.url, in: tab, focus: pending.focus)
    }

    func loadPreparedURL(_ rawURL: URL, in t: Tab, focus: Bool) {
        // Raw, unupgraded: the policy handler owns the http→https upgrade and the
        // fallback that retries a host which turns out to be http-only. Upgrading
        // here first hid the http scheme from it and stranded such addresses.
        let url = rawURL
        if ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
           t.isNewTab || initialPageLoads.contains(t.id) {
            initialPageLoads.begin(t.id)
            syncInitialPageLoadingView()
        }
        if t.id == startupTabID && !startupRendererReady {
            pendingStartupNavigation = (url, t.id, focus)
            warmStartupRenderer()
            return
        }
        prepareGooglePhotosIfNeeded(url, in: t, focus: focus)
    }

    /// Existing Breeze profiles can retain a broken Google Photos service worker
    /// or fetch cache even though the same site works in a fresh BreezeTest
    /// profile. Repair only transient data once; cookies, logins, local storage,
    /// and IndexedDB remain untouched.
    private func prepareGooglePhotosIfNeeded(_ url: URL, in tab: Tab, focus: Bool) {
        guard url.host?.lowercased() == "photos.google.com",
              !Store.shared.bool("googlePhotosTransientRepairV1"),
              !googlePhotosRepairInFlight else {
            performPreparedURLLoad(url, in: tab, focus: focus)
            return
        }
        googlePhotosRepairInFlight = true
        let store = tab.webView.configuration.websiteDataStore
        let transientTypes: Set<String> = [
            WKWebsiteDataTypeDiskCache,
            WKWebsiteDataTypeMemoryCache,
            WKWebsiteDataTypeOfflineWebApplicationCache,
            WKWebsiteDataTypeServiceWorkerRegistrations,
            WKWebsiteDataTypeFetchCache,
        ]
        store.fetchDataRecords(ofTypes: transientTypes) { [weak self, weak tab] records in
            guard let self, let tab else { return }
            let googleRecords = records.filter {
                let name = $0.displayName.lowercased()
                return name == "google.com" || name == "photos.google.com" ||
                    name.hasSuffix(".photos.google.com")
            }
            let finish = {
                Store.shared.settings["googlePhotosTransientRepairV1"] = true
                Store.shared.saveSettings()
                self.googlePhotosRepairInFlight = false
                guard self.tabs.contains(where: { $0.id == tab.id }) else { return }
                self.performPreparedURLLoad(url, in: tab, focus: focus)
            }
            if googleRecords.isEmpty {
                finish()
            } else {
                store.removeData(ofTypes: transientTypes, for: googleRecords,
                                 completionHandler: finish)
            }
        }
    }

    private func performPreparedURLLoad(_ url: URL, in t: Tab, focus: Bool) {
        let request = URLRequest(url: url)
        if t.id == startupTabID {
            startupNavigationRequest = request
            startupNavigationRetryUsed = false
            displayNavigationWebViews.insert(ObjectIdentifier(t.webView))
            t.sleeping = false
            t.sleptURL = nil
            initialPageLoads.bind(t.id, navigation: t.webView.load(request))
            address.attributedStringValue = styledAddress(url.absoluteString)
            scheduleStartupNavigationRecovery(for: t)
            return
        }

        t.isNewTab = false
        t.sleeping = false
        t.sleptURL = nil
        displayNavigationWebViews.insert(ObjectIdentifier(t.webView))
        // Establish the WebKit renderer while the view is already attached to
        // this window, avoiding a blank first frame during new-tab navigation.
        showActive()
        t.webView.isHidden = false
        t.webView.alphaValue = 1
        initialPageLoads.bind(t.id, navigation: t.webView.load(request))
        if focus { window.makeFirstResponder(t.webView) }
    }

    private func scheduleStartupNavigationRecovery(for tab: Tab) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self, weak tab] in
            guard let self, let tab,
                  tab.id == self.startupTabID,
                  let request = self.startupNavigationRequest,
                  self.tabs.contains(where: { $0.id == tab.id }),
                  !self.startupNavigationRetryUsed else { return }
            self.startupNavigationRetryUsed = true
            tab.webView.stopLoading()
            var retry = request
            retry.cachePolicy = .reloadIgnoringLocalCacheData
            self.initialPageLoads.bind(tab.id, navigation: tab.webView.load(retry))
            self.scheduleStartupNavigationFailure(for: tab, request: request)
        }
    }

    private func scheduleStartupNavigationFailure(for tab: Tab, request: URLRequest) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self, weak tab] in
            guard let self, let tab,
                  tab.id == self.startupTabID,
                  self.startupNavigationRequest != nil,
                  self.tabs.contains(where: { $0.id == tab.id }) else { return }
            tab.webView.stopLoading()
            self.finishStartupNavigationIfNeeded(tab.webView)
            let error = NSError(
                domain: NSURLErrorDomain,
                code: NSURLErrorTimedOut,
                userInfo: [
                    NSLocalizedDescriptionKey: "The page did not finish loading.",
                    NSURLErrorFailingURLErrorKey: request.url as Any,
                ]
            )
            self.showLoadFailureIfNeeded(for: tab.webView, error: error)
        }
    }

    private func finishStartupNavigationIfNeeded(_ webView: WKWebView) {
        guard let tab = tabs.first(where: { $0.webView === webView }),
              tab.id == startupTabID,
              startupNavigationRequest != nil else { return }
        startupNavigationRequest = nil
        startupTabID = nil
        tab.isNewTab = false
        showActive()
        window.makeFirstResponder(webView)
    }

    @objc func addressSubmit() {
        let text = address.currentEditor()?.string ?? address.stringValue
        let isCmd = NSApp.currentEvent?.modifierFlags.contains(.command) ?? false
        queueAddressSubmission(text, isCmdEnter: isCmd)
    }

    /// NSTextField can deliver Return through both its field-editor delegate and
    /// target/action. Defer the resulting navigation until AppKit finishes the
    /// current key event, and coalesce those two callbacks into one submission.
    private func queueAddressSubmission(_ text: String, isCmdEnter: Bool,
                                        useSecondary: Bool = false) {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, !addressSubmissionPending else { return }
        addressSubmissionPending = true
        suggestionsPopover.hide()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.addressSubmissionPending = false
            self.submitQuery(query, isCmdEnter: isCmdEnter, useSecondary: useSecondary)
        }
    }

    /// Friendly address for internal pages: file://…/ui/settings.html → breeze://settings
    func displayURL(_ wv: WKWebView) -> String {
        guard let u = wv.url else { return "" }
        if let page = InternalPage.bundledPage(at: u) { return "breeze://" + page.rawValue }
        return u.absoluteString
    }

    /// Address text with the path/slug dimmed to 50% opacity so the domain stands
    /// out. Applied only when the field isn't being edited (full opacity returns on
    /// focus — see controlTextDidBeginEditing). breeze:// pages have no slug → full.
    func styledAddress(_ s: String) -> NSAttributedString {
        let p = Theme.shared.palette
        let font = address.font ?? .systemFont(ofSize: 13.5)
        let attr = NSMutableAttributedString(string: s, attributes: [.foregroundColor: p.accent, .font: font])
        let ns = s as NSString
        let scheme = ns.range(of: "://")
        if scheme.location != NSNotFound {
            let afterScheme = scheme.location + scheme.length
            let slash = ns.range(of: "/", options: [], range: NSRange(location: afterScheme, length: ns.length - afterScheme))
            if slash.location != NSNotFound {
                attr.addAttribute(.foregroundColor, value: p.accent.withAlphaComponent(0.65),
                                  range: NSRange(location: slash.location, length: ns.length - slash.location))
            }
        }
        return attr
    }

    func submitQuery(_ text: String, isCmdEnter: Bool, useSecondary: Bool = false) {
        guard let destination = searchDestination(for: text, useSecondary: useSecondary) else { return }
        navigate(destination)
    }

    func syncChrome() {
        guard !isClosing else { return }
        guard !hasActiveElementFullscreen() else { return }
        applyChromeTheme()
        guard let wv = current?.webView else { return }
        back.isEnabled = wv.canGoBack; forward.isEnabled = wv.canGoForward
        let urlStr = (current?.isNewTab ?? false) ? "" : displayURL(wv)
        if !isEditingTextField(address) { address.attributedStringValue = styledAddress(urlStr) }
        let bookmarked = (current?.isNewTab ?? true) ? false : Store.shared.isBookmarked(wv.url?.absoluteString ?? "")
        bookmarkBtn.symbol = bookmarked ? "bookmark.fill" : "bookmark"
        updateAdblockModeButton()
        // keep split panes' address bars and nav buttons current
        if let t = current, let partnerId = t.splitPartnerId, let s = tabs.first(where: { $0.id == partnerId }) {
            let isCurrentOnRight = t.splitIsRight
            let leftTab = isCurrentOnRight ? s : t
            let rightTab = isCurrentOnRight ? t : s
            leftPane.setURL(leftTab.isNewTab ? "" : (leftTab.webView.url?.absoluteString ?? ""))
            rightPane.setURL(rightTab.isNewTab ? "" : (rightTab.webView.url?.absoluteString ?? ""))
            leftPane.back.isEnabled = leftTab.webView.canGoBack
            leftPane.forward.isEnabled = leftTab.webView.canGoForward
            rightPane.back.isEnabled = rightTab.webView.canGoBack
            rightPane.forward.isEnabled = rightTab.webView.canGoForward
            leftPane.setBookmarked(!leftTab.isNewTab && Store.shared.isBookmarked(leftTab.webView.url?.absoluteString ?? ""))
            rightPane.setBookmarked(!rightTab.isNewTab && Store.shared.isBookmarked(rightTab.webView.url?.absoluteString ?? ""))
        }
    }

    /// After the web area is resized by a *discrete* chrome change (sidebar /
    /// split drag, window snap, tab switch) WebKit doesn't
    /// always re-anchor position:fixed / sticky elements to the new edge — so a
    /// page can render with a few elements pinned to the old width. Telling the
    /// page its viewport changed forces those elements to re-layout. Fired after
    /// the chrome animation settles.
    func scheduleReflow() {
        guard !hasActiveElementFullscreen() else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.28) { [weak self] in
            guard let self, !self.hasActiveElementFullscreen() else { return }
            self.reflowWebViews()
        }
    }
    func reflowWebViews() {
        guard !hasActiveElementFullscreen() else { return }
        verifyChromeGeometry()
        let js = "window.dispatchEvent(new Event('resize'));"
        for t in tabs where !t.isNewTab && !isInternal(t.webView) {
            t.webView.evaluateJavaScript(js, completionHandler: nil)
        }
        for t in visibleWebTabs() where !t.isNewTab && !isInternal(t.webView) {
            verifyViewportWidth(of: t)
        }
    }

    /// Re-assert the resting chrome constraints for the current mode. Animated
    /// toggles that race each other (sidebar + tab switch landing in the
    /// same beat) can strand a stale constant, which leaves the web area wider
    /// than the visible page — sites then lay out past the window's right edge.
    /// Idempotent when nothing drifted.
    func verifyChromeGeometry() {
        let wantTrail: CGFloat = 0
        if webTrailC.constant != wantTrail { webTrailC.constant = wantTrail }
        let wantTop: CGFloat = -8
        if topTrailC.constant != wantTop { topTrailC.constant = wantTop }
        if !peeking && !sidebarHidden {
            if webOverlayLeadingC.isActive { webOverlayLeadingC.isActive = false }
            if !webLeadingC.isActive { webLeadingC.isActive = true }
            webOverlayLeadingC.constant = 0
        }
        root.layoutSubtreeIfNeeded()
    }

    /// The web view(s) the user can actually see: the current tab, plus its
    /// split partner when a split pair is on screen.
    func visibleWebTabs() -> [Tab] {
        guard let current else { return [] }
        var out = [current]
        if let pid = current.splitPartnerId,
           let partner = tabs.first(where: { $0.id == pid }) { out.append(partner) }
        return out
    }

    /// Ask the page what width it believes it has and heal any disagreement.
    /// WebKit can miss a frame change when a view is resized while detached or
    /// hidden, or when an animated toggle is interrupted — the page then keeps
    /// rendering to the old right edge and the overflow is clipped. A JS resize
    /// event alone cannot fix that (it re-fires handlers but doesn't update the
    /// viewport), so when the reported width is stale, force a genuine size
    /// change and let Auto Layout restore the true width on the next pass.
    func verifyViewportWidth(of t: Tab) {
        let w = t.webView
        guard w.superview != nil, !w.isHidden, w.frame.width > 1 else { return }
        if w.magnification != t.pageZoom { w.magnification = t.pageZoom }   // stray gesture zoom
        let expected = w.frame.width / max(t.pageZoom, 0.01)
        w.evaluateJavaScript("window.innerWidth") { [weak self, weak w] value, _ in
            guard let self, let w, !self.hasActiveElementFullscreen(),
                  let n = value as? NSNumber else { return }
            let reported = CGFloat(truncating: n)
            guard abs(reported - expected) > 2, w.superview != nil else { return }
            let size = w.frame.size
            w.setFrameSize(NSSize(width: max(size.width - 2, 1), height: size.height))
            DispatchQueue.main.async { [weak self, weak w] in
                guard let self, let w, w.superview != nil else { return }
                w.needsLayout = true
                self.root.layoutSubtreeIfNeeded()
            }
        }
    }

    func toggleSidebar() { setSidebarHidden(!sidebarHidden) }

    /// The toggle button inside the sidebar: if the sidebar is only peeking
    /// (hover-revealed), clicking it DOCKS it open instead of hiding it again.
    func sidebarToggleClicked() {
        if peeking { setSidebarHidden(false) }                       // dock open
        else { setSidebarHidden(true) }                             // collapse
    }

    func setSidebarHidden(_ hidden: Bool, peek: Bool = false) {
        let showingPeek = peek && !hidden
        let wasPeeking = peeking
        let peekWidth = sidebarWidth   // match the user's docked width exactly

        if showingPeek {
            peeking = true
            sidebarHidden = true
            edgeHandle.isHidden = true
            sidebarResizer.isHidden = true
            if webLeadingC.isActive { webLeadingC.isActive = false }
            if !webOverlayLeadingC.isActive { webOverlayLeadingC.isActive = true }
            sidebarWidthC.constant = peekWidth
            // Match the docked UI exactly: paint the same window gradient, not a flat shade.
            sidebarGlass.isHidden = true
            sidebarPeekBG.isHidden = false
            sidebarPeekBG.needsDisplay = true
            sidebar.layer?.cornerRadius = 12
            sidebar.layer?.shadowColor = NSColor.black.cgColor
            sidebar.layer?.shadowOpacity = 0.32
            sidebar.layer?.shadowRadius = 24
            sidebar.layer?.shadowOffset = NSSize(width: 8, height: 0)
            // Establish the offscreen start before beginning the quick hover-in.
            sidebarLeft.constant = -peekWidth
            sidebar.alphaValue = 0
            root.layoutSubtreeIfNeeded()
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.12
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                ctx.allowsImplicitAnimation = true
                sidebarLeft.constant = 0
                sidebar.animator().alphaValue = 1
                root.layoutSubtreeIfNeeded()
            }
            return
        }

        if hidden && wasPeeking {
            peeking = false
            sidebarHidden = true
            sidebarResizer.isHidden = true
            // Keep the wide glass panel alive until the slide-out finishes.
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.15
                ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
                ctx.allowsImplicitAnimation = true
                sidebarLeft.constant = -peekWidth
                sidebar.animator().alphaValue = 0
                root.layoutSubtreeIfNeeded()
            }, completionHandler: { [weak self] in
                guard let self, !self.peeking else { return }
                self.sidebarGlass.isHidden = true
                self.sidebarPeekBG.isHidden = true
                self.sidebarWidthC.constant = self.sidebarWidth
                self.sidebarLeft.constant = -self.sidebarWidth
                self.webOverlayLeadingC.isActive = false
                self.webLeadingC.isActive = true
                self.webOverlayLeadingC.constant = 0
                self.sidebar.layer?.cornerRadius = 0
                self.sidebar.layer?.shadowOpacity = 0
                self.edgeHandle.isHidden = false
                self.root.layoutSubtreeIfNeeded()
            })
            return
        }

        peeking = false
        // A peek remains logically collapsed. The page stays full width while
        // the saved-width sidebar floats above it until explicitly docked.
        sidebarHidden = hidden
        edgeHandle.isHidden = !hidden
        root.layoutSubtreeIfNeeded()
        let dockingPeek = wasPeeking && !hidden
        if dockingPeek {
            // The page stayed full width while peeking. Animate that one overlay
            // edge inward, then return to the sidebar-linked resting constraint.
            webOverlayLeadingC.constant = webContainer.frame.minX
            if webLeadingC.isActive { webLeadingC.isActive = false }
            if !webOverlayLeadingC.isActive { webOverlayLeadingC.isActive = true }
        } else {
            // Normal open/close has one physical relationship: the page is tied
            // to the sidebar's trailing edge, so AppKit cannot start them on
            // different frames.
            if webOverlayLeadingC.isActive { webOverlayLeadingC.isActive = false }
            if !webLeadingC.isActive { webLeadingC.isActive = true }
            webOverlayLeadingC.constant = 0
        }
        if !wasPeeking { sidebarGlass.isHidden = true }
        sidebarPeekBG.isHidden = true   // docked sidebar is transparent over the window bg
        sidebarResizer.isHidden = hidden
        sidebarWidthC.constant = sidebarWidth
        sidebar.layer?.cornerRadius = wasPeeking ? 12 : 0
        sidebar.layer?.shadowColor = NSColor.black.cgColor
        sidebar.layer?.shadowOpacity = wasPeeking ? 0.32 : 0
        sidebar.layer?.shadowRadius = wasPeeking ? 24 : 0
        sidebar.layer?.shadowOffset = NSSize(width: 8, height: 0)
        if let current = current, current.splitPartnerId != nil {
            leftPane.setLeftSpacingForTrafficLights(sidebarHidden)
            splitLeadC?.constant = sidebarHidden ? splitOuterMargin : 0
        }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.18
            ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            ctx.allowsImplicitAnimation = true
            sidebarLeft.constant = hidden ? -sidebarWidth : 0
            if dockingPeek { webOverlayLeadingC.constant = sidebarWidth }
            sidebar.animator().alphaValue = hidden ? 0 : 1
            root.layoutSubtreeIfNeeded()
        }, completionHandler: { [weak self] in
            guard let self, !self.peeking, self.sidebarHidden == hidden else { return }
            if dockingPeek {
                self.webOverlayLeadingC.isActive = false
                self.webLeadingC.isActive = true
                self.webOverlayLeadingC.constant = 0
                self.root.layoutSubtreeIfNeeded()
            }
            self.sidebarGlass.isHidden = true
            self.sidebar.layer?.cornerRadius = 0
            self.sidebar.layer?.shadowOpacity = 0
        })
        scheduleReflow()
    }

    @objc func resizeSidebar(_ g: NSPanGestureRecognizer) {
        let dx = g.translation(in: root).x
        g.setTranslation(.zero, in: root)
        sidebarWidth = max(200, min(460, sidebarWidth + dx))
        sidebarWidthC.constant = sidebarWidth
        renderPins()                                  // pin cell size depends on width
        if g.state == .ended {
            Store.shared.settings["sidebarWidth"] = Double(sidebarWidth); Store.shared.saveSettings()
            scheduleReflow()
        }
    }


    @MainActor private func addReminder(label: String, minutes: Int) async throws {
        let text = String(label.trimmingCharacters(in: .whitespacesAndNewlines).prefix(160))
        guard !text.isEmpty, (1...10_080).contains(minutes) else {
            throw NSError(domain: "BreezeReminder", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Enter a reminder and a delay from 1 to 10,080 minutes."
            ])
        }
        let center = UNUserNotificationCenter.current()
        guard try await center.requestAuthorization(options: [.alert, .sound]) else {
            throw NSError(domain: "BreezeReminder", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "Allow Breeze notifications in System Settings to set a reminder."
            ])
        }
        let id = UUID().uuidString
        let seconds = Double(minutes) * 60
        let content = UNMutableNotificationContent()
        content.title = "Breeze reminder"
        content.body = text
        content.sound = BreezeSounds.shared.notificationSound()
        try await center.add(UNNotificationRequest(identifier: id, content: content,
            trigger: UNTimeIntervalNotificationTrigger(timeInterval: seconds, repeats: false)))
        var reminders = Store.shared.settings["reminders"] as? [[String: Any]] ?? []
        reminders.append(["id": id, "label": text, "fireAt": Date().addingTimeInterval(seconds).timeIntervalSince1970 * 1000])
        Store.shared.settings["reminders"] = reminders
        Store.shared.saveSettings()
        broadcastToInternalPages()
    }

    func deleteReminderById(_ id: String) {
        var rems = Store.shared.settings["reminders"] as? [[String: Any]] ?? []
        rems.removeAll { ($0["id"] as? String) == id }
        Store.shared.settings["reminders"] = rems
        Store.shared.saveSettings()
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [id])
        broadcastToInternalPages()
    }

    private func showReminderPopover(from anchor: NSView) {
        guard !isPrivateWindow, current?.isPrivate != true,
              let url = InternalPage.reminders.fileURL() else { return }
        if let reminderPopover, reminderPopover.popover.isShown {
            reminderPopover.popover.performClose(nil)
            return
        }
        let page = ReminderPopoverPage(url: url)
        page.onMessage = { [weak self] controller, message in
            self?.userContentController(controller, didReceive: message)
        }
        reminderPopover = page
        page.popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .maxY)
    }

    private func updateReminderPopover() {
        let theme = effectiveTheme()
        let rems = Store.shared.settings["reminders"] as? [[String: Any]] ?? []
        reminderPopover?.webView.evaluateJavaScript("""
            window.__bzOnTheme?.('\(theme)');
            window.__bzOnReminders?.(\(Store.json(rems)));
            """)
    }

    private func isTrustedReminderPage(_ message: WKScriptMessage) -> Bool {
        guard message.frameInfo.isMainFrame, !isPrivateWindow, let wv = message.webView,
              let actual = wv.url?.standardizedFileURL, let expected = InternalPage.reminders.fileURL()?.standardizedFileURL,
              actual.isFileURL, actual.path == expected.path else { return false }
        if wv === reminderPopover?.webView {
            return current?.isPrivate != true && reminderPopover?.popover.isShown == true
        }
        return tabs.contains { $0.webView === wv && !$0.isPrivate }
    }

    private func initReminders() {
        let now = Date().timeIntervalSince1970 * 1000
        let rems = Store.shared.settings["reminders"] as? [[String: Any]] ?? []
        let center = UNUserNotificationCenter.current()
        var live: [[String: Any]] = []
        for r in rems {
            if let fireAt = r["fireAt"] as? Double, fireAt > now {
                let secs = max(1.0, (fireAt - now) / 1000)
                let id = r["id"] as? String ?? UUID().uuidString
                let txt = r["label"] as? String ?? "Reminder"
                let content = UNMutableNotificationContent()
                content.title = "Breeze reminder"; content.body = txt
                content.sound = BreezeSounds.shared.notificationSound()
                let trig = UNTimeIntervalNotificationTrigger(timeInterval: secs, repeats: false)
                center.add(UNNotificationRequest(identifier: id, content: content, trigger: trig))
                live.append(r)
            }
        }
        if live.count != rems.count {
            Store.shared.settings["reminders"] = live
            Store.shared.saveSettings()
        }
    }

    func clearCurrentSiteCache(includingServiceWorkers: Bool = false) {
        guard let url = current?.webView.url,
              !url.isFileURL,
              let host = url.host?.lowercased() else { return }
        let store = WKWebsiteDataStore.default()
        var cacheTypes: Set<String> = [
            WKWebsiteDataTypeDiskCache,
            WKWebsiteDataTypeMemoryCache,
            WKWebsiteDataTypeOfflineWebApplicationCache,
            // What `fetch()` and the Cache Storage API keep. A site that caches
            // its own assets this way is unaffected by clearing the HTTP cache
            // alone, so a refresh kept serving the old build.
            WKWebsiteDataTypeFetchCache
        ]
        if includingServiceWorkers {
            // A service worker can answer from its own cache without the network
            // being consulted at all. Nothing else here reaches it, and while
            // developing it is usually the thing pinning the old version.
            cacheTypes.insert(WKWebsiteDataTypeServiceWorkerRegistrations)
        }
        store.fetchDataRecords(ofTypes: cacheTypes) { [weak self] records in
            let matching = records.filter { self?.record($0, matchesHost: host) == true }
            guard !matching.isEmpty else {
                DispatchQueue.main.async { self?.finishCacheClear(for: host) }
                return
            }
            store.removeData(ofTypes: cacheTypes, for: matching) {
                DispatchQueue.main.async { self?.finishCacheClear(for: host) }
            }
        }
    }

    /// Clearing a site's cache is what you do while working on that site, so the
    /// icon is refreshed alongside the page — it lives in its own cache that the
    /// website data store never touches, and would otherwise stay stale.
    private func finishCacheClear(for host: String) {
        current?.webView.reloadFromOrigin()
        Favicons.shared.reload(for: host) { [weak self] _ in
            self?.refreshSidebar()
            self?.renderPins()
        }
    }

    private func record(_ record: WKWebsiteDataRecord, matchesHost host: String) -> Bool {
        let site = record.displayName.lowercased()
        let bareHost = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        let bareSite = site.hasPrefix("www.") ? String(site.dropFirst(4)) : site
        return bareHost == bareSite || bareHost.hasSuffix("." + bareSite) || bareSite.hasSuffix("." + bareHost)
    }

    func originString(_ origin: WKSecurityOrigin) -> String {
        let scheme = (origin.value(forKey: "protocol") as? String) ?? "https"
        let host = origin.host
        let port = origin.port
        let defaultPort = (scheme == "https" && port == 443) || (scheme == "http" && port == 80)
        return port > 0 && !defaultPort ? "\(scheme)://\(host):\(port)" : "\(scheme)://\(host)"
    }

    func storedPermission(origin: String, permission: String) -> Bool? {
        guard let permissions = Store.shared.settings["permissions"] as? [String: Any],
              let byPerm = permissions[origin] as? [String: Any] else { return nil }
        if let value = byPerm[permission] as? Bool { return value }
        if (permission == "camera" || permission == "microphone"),
           let legacy = byPerm["media"] as? Bool { return legacy }
        return nil
    }

    func setSitePermission(origin: String, permission: String, allowed: Bool?) {
        var permissions = Store.shared.settings["permissions"] as? [String: Any] ?? [:]
        var byPerm = permissions[origin] as? [String: Any] ?? [:]
        if let allowed {
            byPerm[permission] = allowed
        } else {
            byPerm.removeValue(forKey: permission)
        }
        if byPerm.isEmpty { permissions.removeValue(forKey: origin) }
        else { permissions[origin] = byPerm }
        Store.shared.settings["permissions"] = permissions
        Store.shared.saveSettings()
        broadcastToInternalPages()
    }

    func permissionKeys(for type: WKMediaCaptureType) -> [String] {
        switch type {
        case .camera: return ["camera"]
        case .microphone: return ["microphone"]
        case .cameraAndMicrophone: return ["camera", "microphone"]
        @unknown default: return ["camera", "microphone"]
        }
    }

    func mediaPermissionTitle(for type: WKMediaCaptureType) -> String {
        switch type {
        case .camera: return "Camera"
        case .microphone: return "Microphone"
        case .cameraAndMicrophone: return "Camera and Microphone"
        @unknown default: return "Camera and Microphone"
        }
    }

    @available(macOS 12.0, *)
    func webView(_ webView: WKWebView,
                 requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo,
                 type: WKMediaCaptureType,
                 decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        let originText = originString(origin)
        let keys = permissionKeys(for: type)
        let stored = keys.compactMap { storedPermission(origin: originText, permission: $0) }
        if stored.count == keys.count, stored.allSatisfy({ $0 }) {
            decisionHandler(.grant)
            return
        }
        if stored.contains(false) {
            decisionHandler(.deny)
            return
        }

        let alert = NSAlert()
        alert.messageText = "\(originText) wants to use your \(mediaPermissionTitle(for: type).lowercased())"
        alert.informativeText = "Breeze can allow this once, remember the choice for this site, or block it. You can change saved choices in Settings → Site Permissions."
        alert.addButton(withTitle: "Allow Once")
        alert.addButton(withTitle: "Always Allow")
        alert.addButton(withTitle: "Block")
        presentPermissionAlert(alert) { [weak self] result in
            switch result {
            case .alertFirstButtonReturn:
                decisionHandler(.grant)
            case .alertSecondButtonReturn:
                for key in keys { self?.setSitePermission(origin: originText, permission: key, allowed: true) }
                decisionHandler(.grant)
            default:
                for key in keys { self?.setSitePermission(origin: originText, permission: key, allowed: false) }
                decisionHandler(.deny)
            }
        }
    }

    /// Permission prompts arrive from WebKit callbacks that can land while
    /// another prompt is already on screen — a page asking for the camera while
    /// a location prompt is open. `NSAlert.runModal` spins a nested modal loop,
    /// and ordering a second alert on screen inside the first one's session
    /// makes AppKit route it through ViewBridge as a sheet, which throws an
    /// uncaught ObjC exception and aborts the process. That is the crash in the
    /// 2026-08-02 report: a geolocation prompt from `userContentController`,
    /// then a media-capture prompt on top of it, then `abort()`.
    ///
    /// Sheets have no such problem: AppKit queues them per window, so a second
    /// prompt waits its turn instead of re-entering, and the run loop is never
    /// blocked. Anything that prevents presentation answers as the last button,
    /// which every caller treats as a denial — a prompt that cannot be shown
    /// must never silently grant.
    func presentPermissionAlert(_ alert: NSAlert,
                                completion: @escaping (NSApplication.ModalResponse) -> Void) {
        guard !isClosing, window.isVisible else {
            completion(.alertThirdButtonReturn)
            return
        }
        alert.beginSheetModal(for: window, completionHandler: completion)
    }

    /// JavaScript dialogs are not presented automatically by WKWebView. Handle
    /// `window.confirm()` as a sheet so internal pages can get an explicit,
    /// accessible confirmation instead of silently receiving `false`.
    func webView(_ webView: WKWebView,
                 runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (Bool) -> Void) {
        let alert = NSAlert()
        alert.messageText = message
        alert.addButton(withTitle: "Continue")
        alert.addButton(withTitle: "Cancel")
        presentPermissionAlert(alert) { response in
            completionHandler(response == .alertFirstButtonReturn)
        }
    }

    @available(macOS 27.0, *)
    func webView(_ webView: WKWebView,
                 requestGeolocationPermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo,
                 decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        let originText = originString(origin)
        if let stored = storedPermission(origin: originText, permission: "geolocation") {
            decisionHandler(stored ? .grant : .deny)
            return
        }
        let alert = NSAlert()
        alert.messageText = "\(originText) wants to use your location"
        alert.informativeText = "Breeze can allow this once, remember the choice for this site, or block it. You can change saved choices in Settings → Site Permissions."
        alert.addButton(withTitle: "Allow Once")
        alert.addButton(withTitle: "Always Allow")
        alert.addButton(withTitle: "Block")
        presentPermissionAlert(alert) { [weak self] result in
            switch result {
            case .alertFirstButtonReturn:
                decisionHandler(.grant)
            case .alertSecondButtonReturn:
                self?.setSitePermission(origin: originText, permission: "geolocation", allowed: true)
                decisionHandler(.grant)
            default:
                self?.setSitePermission(origin: originText, permission: "geolocation", allowed: false)
                decisionHandler(.deny)
            }
        }
    }

    private func handleGeolocationMessage(_ message: WKScriptMessage) {
        guard let body = message.body as? [String: Any],
              let action = body["action"] as? String,
              let id = body["id"] as? String,
              let webView = message.webView else { return }
        if action == "clear" {
            pendingGeolocation.removeValue(forKey: id)
            stopLocationUpdatesIfIdle()
            return
        }
        guard action == "request" else { return }

        let originText = originString(message.frameInfo.securityOrigin)
        let isPrivateRequest = tabs.first(where: { $0.webView === webView })?.isPrivate == true
        let watches = body["watch"] as? Bool ?? false
        let wantsHighAccuracy = body["highAccuracy"] as? Bool == true
        // The prompt is a sheet now, so everything that used to follow the modal
        // return has to run from its completion instead.
        let start = { [weak self, weak webView] in
            guard let self, let webView else { return }
            self.pendingGeolocation[id] = PendingGeolocationRequest(webView: webView, id: id, watches: watches)
            self.locationManager.desiredAccuracy = wantsHighAccuracy
                ? kCLLocationAccuracyBest : kCLLocationAccuracyKilometer
            self.beginLocationRequest()
        }

        if let stored = storedPermission(origin: originText, permission: "geolocation") {
            guard stored else {
                resolveGeolocation(webView: webView, id: id, ok: false,
                                   value: ["code": 1, "message": "Location access is blocked for this site."])
                return
            }
            start()
            return
        }

        let alert = NSAlert()
        alert.messageText = "\(originText) wants to use your location"
        alert.informativeText = "Breeze can allow this once, remember the choice for this site, or block it. You can change saved choices in Settings → Site Permissions."
        alert.addButton(withTitle: "Allow Once")
        alert.addButton(withTitle: "Always Allow")
        alert.addButton(withTitle: "Block")
        presentPermissionAlert(alert) { [weak self, weak webView] response in
            guard let self else { return }
            switch response {
            case .alertFirstButtonReturn:
                break
            case .alertSecondButtonReturn:
                if !isPrivateRequest {
                    self.setSitePermission(origin: originText, permission: "geolocation", allowed: true)
                }
            default:
                if !isPrivateRequest {
                    self.setSitePermission(origin: originText, permission: "geolocation", allowed: false)
                }
                if let webView {
                    self.resolveGeolocation(webView: webView, id: id, ok: false,
                                            value: ["code": 1, "message": "Location access was denied."])
                }
                return
            }
            start()
        }
    }

    private func beginLocationRequest() {
        guard CLLocationManager.locationServicesEnabled() else {
            failPendingGeolocation(code: 2, message: "Location Services are turned off on this Mac.")
            return
        }
        switch locationManager.authorizationStatus {
        case .notDetermined:
            locationManager.requestWhenInUseAuthorization()
        case .authorizedAlways, .authorizedWhenInUse:
            locationManager.startUpdatingLocation()
        case .denied, .restricted:
            failPendingGeolocation(code: 1, message: "Breeze does not have access to Location Services. Enable it in System Settings → Privacy & Security → Location Services.")
        @unknown default:
            failPendingGeolocation(code: 2, message: "Location is unavailable.")
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        guard !pendingGeolocation.isEmpty else { return }
        beginLocationRequest()
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let location = locations.last else { return }
        let position: [String: Any] = [
            "coords": [
                "latitude": location.coordinate.latitude,
                "longitude": location.coordinate.longitude,
                "accuracy": location.horizontalAccuracy,
                "altitude": location.verticalAccuracy >= 0 ? location.altitude as Any : NSNull(),
                "altitudeAccuracy": location.verticalAccuracy >= 0 ? location.verticalAccuracy as Any : NSNull(),
                "heading": location.course >= 0 ? location.course as Any : NSNull(),
                "speed": location.speed >= 0 ? location.speed as Any : NSNull(),
            ],
            "timestamp": location.timestamp.timeIntervalSince1970 * 1000,
        ]
        for (id, request) in pendingGeolocation {
            guard let webView = request.webView else {
                pendingGeolocation.removeValue(forKey: id)
                continue
            }
            resolveGeolocation(webView: webView, id: id, ok: true, value: position)
            if !request.watches { pendingGeolocation.removeValue(forKey: id) }
        }
        stopLocationUpdatesIfIdle()
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        let message = (error as? CLError)?.code == .denied
            ? "Location access was denied."
            : "Your location could not be determined."
        failPendingGeolocation(code: (error as? CLError)?.code == .denied ? 1 : 2, message: message)
    }

    private func failPendingGeolocation(code: Int, message: String) {
        let requests = pendingGeolocation
        pendingGeolocation.removeAll()
        for (id, request) in requests {
            if let webView = request.webView {
                resolveGeolocation(webView: webView, id: id, ok: false,
                                   value: ["code": code, "message": message])
            }
        }
        locationManager.stopUpdatingLocation()
    }

    private func stopLocationUpdatesIfIdle() {
        pendingGeolocation = pendingGeolocation.filter { $0.value.webView != nil }
        if pendingGeolocation.isEmpty { locationManager.stopUpdatingLocation() }
    }

    private func resolveGeolocation(webView: WKWebView, id: String, ok: Bool, value: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: value),
              let json = String(data: data, encoding: .utf8) else { return }
        webView.evaluateJavaScript("window.__breezeGeoResolve(\(id.debugDescription), \(ok ? "true" : "false"), \(json));")
    }

    func clearAllBrowsingData() {
        let store = WKWebsiteDataStore.default()
        store.fetchDataRecords(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes()) { [weak self] records in
            store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), for: records) {
                DispatchQueue.main.async { self?.current?.webView.reload() }
            }
        }
    }

    func clearBrowsingData(options: [String: Any], completion: @escaping (Bool) -> Void) {
        var types = Set<String>()
        if options["cache"] as? Bool == true {
            types.insert(WKWebsiteDataTypeDiskCache)
            types.insert(WKWebsiteDataTypeMemoryCache)
            types.insert(WKWebsiteDataTypeOfflineWebApplicationCache)
        }
        if options["cookies"] as? Bool == true {
            types.insert(WKWebsiteDataTypeCookies)
            types.insert(WKWebsiteDataTypeLocalStorage)
            types.insert(WKWebsiteDataTypeSessionStorage)
            types.insert(WKWebsiteDataTypeIndexedDBDatabases)
            types.insert(WKWebsiteDataTypeWebSQLDatabases)
        }
        let clearsHistory = options["history"] as? Bool == true
        guard clearsHistory || !types.isEmpty else { completion(false); return }
        if clearsHistory && !Store.shared.replaceHistory(with: []) {
            completion(false)
            return
        }
        guard !types.isEmpty else { completion(true); return }
        let store = WKWebsiteDataStore.default()
        store.removeData(ofTypes: types, modifiedSince: .distantPast) {
            DispatchQueue.main.async { completion(true) }
        }
    }

    // MARK: - Now playing ---------------------------------------------------

    func handleMedia(_ message: WKScriptMessage) {
        guard let wv = message.webView,
              let t = tabs.first(where: { $0.webView === wv }),
              let body = message.body as? [String: Any] else { return }
        let playing = body["playing"] as? Bool ?? false
        let pipEvent = body["pip"] as? String
        if pipEvent == nil && !playing {
            t.lastMediaPauseAt = Date()
        }
        t.isPlaying = playing
        if let title = body["title"] as? String, !title.isEmpty { t.mediaTitle = title }
        // Defensive native guard for pages/frames whose legacy fullscreen API
        // does not expose document.fullscreenElement to the injected script.
        // Keep the state, but never touch AppKit UI while WebKit owns the view.
        if pipEvent == nil &&
            (webKitOwnsFullscreenView(wv) || (siteFullscreenActive && siteFullscreenTab?.id == t.id)) {
            return
        }
        if pipEvent == "enter" {
            t.isInPiP = true
            nowPlayingTab = t
            showActive()
        } else if pipEvent == "leave" {
            t.isInPiP = false
            t.webView.alphaValue = 1
            if current?.id != t.id, playing {
                // Restore (back to tab) button clicked. Switch focus to the tab.
                if let index = tabs.firstIndex(where: { $0.id == t.id }) {
                    select(index)
                }
            } else if !playing {
                // Closing PiP leaves the background tab paused and detached.
                t.isPlaying = false
            }
            showActive()
        } else if playing {
            nowPlayingTab = t
        }
        updateNowPlaying()
    }

    func updateNowPlaying() {
        // The card stays pinned to the tracked tab even when its media is PAUSED —
        // it only changes when another tab starts playing (handleMedia switches it),
        // when the user taps the dismiss X (dismissNowPlaying), or when the tab is
        // gone. So a pause in a background tab no longer makes the card vanish.
        guard let t = nowPlayingTab, tabs.contains(where: { $0.id == t.id }) else {
            nowPlaying.isHidden = true; nowPlayingTab = nil; return
        }
        nowPlaying.isHidden = false
        nowPlaying.configure(host: hostOf(t.webView.url),
                             title: t.mediaTitle.isEmpty ? t.title : t.mediaTitle,
                             playing: t.isPlaying)
    }

    /// Dismiss the now-playing card (the X). Pauses the media so we don't leave
    /// audio playing with nothing on screen, then clears the card.
    func dismissNowPlaying() {
        if let t = nowPlayingTab {
            t.webView.evaluateJavaScript("(function(){var m=document.querySelector('video,audio');if(m&&!m.paused)m.pause();})()")
            t.isPlaying = false
        }
        nowPlayingTab = nil
        updateNowPlaying()
    }

    func toggleNowPlaying() {
        guard let t = nowPlayingTab else { return }
        t.webView.evaluateJavaScript("(function(){var m=document.querySelector('video,audio');if(!m)return;m.paused?m.play():m.pause();})()")
    }
    func nowPlayingPip() {
        pip(for: nowPlayingTab?.webView, toggle: true)
    }

    /// Toggle/enter Picture-in-Picture for a tab's main <video>. Uses
    /// callAsyncJavaScript (which AWAITS the promise, unlike evaluateJavaScript) so
    /// rejections don't get silently swallowed. PiP itself is enabled on the web
    /// view config via `enablePictureInPictureAPI()`; without that the request
    /// rejects with NotSupportedError on macOS.
    func pip(for webView: WKWebView?, toggle: Bool) {
        guard let webView else { return }
        let onAlready = toggle ? "if (document.pictureInPictureElement && document.exitPictureInPicture) { await document.exitPictureInPicture(); } else if (v.webkitSetPresentationMode) { v.webkitSetPresentationMode('inline'); } return 'exited';"
                               : "return 'already-pip';"
        let body = """
        const videos = Array.from(document.querySelectorAll('video'));
        const v = document.pictureInPictureElement || videos.find(v => v.webkitPresentationMode === 'picture-in-picture') || videos.find(v => !v.paused) || videos[0];
        if (!v) return 'no-video';
        if (document.pictureInPictureElement || v.webkitPresentationMode === 'picture-in-picture') { \(onAlready) }
        if (v.disablePictureInPicture || !document.pictureInPictureEnabled) return 'unsupported';
        try { await v.requestPictureInPicture(); return 'ok'; }
        catch (e) { return 'error: ' + (e && e.name ? e.name : String(e)); }
        """
        webView.callAsyncJavaScript(body, arguments: [:], in: nil, in: .page) { result in
            switch result {
            case .success(let val):
                print("Breeze PiP JS success: \(String(describing: val))")
            case .failure(let err):
                print("Breeze PiP JS failure: \(err.localizedDescription)")
            }
        }
    }
    func backToNowPlaying() {
        guard let t = nowPlayingTab, let i = tabs.firstIndex(where: { $0.id == t.id }) else { return }
        if current?.id != t.id {
            select(i)
        } else {
            pip(for: t.webView, toggle: true)
        }
    }

    // MARK: - Downloads -----------------------------------------------------

    func broadcastDownloads() {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in self?.broadcastDownloads() }
            return
        }
        pendingDownloadBroadcast?.cancel()
        pendingDownloadBroadcast = nil
        let js = "if(window.__bzOnDownloads)window.__bzOnDownloads(\(Store.json(downloadList)));"
        for t in tabs where isInternal(t.webView) { t.webView.evaluateJavaScript(js) }
    }

    /// WKDownload progress can report many times per second. Coalesce those
    /// ticks so internal pages update smoothly without flooding WebKit's JS
    /// bridge. State changes still call broadcastDownloads() immediately.
    func scheduleDownloadBroadcast() {
        guard pendingDownloadBroadcast == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingDownloadBroadcast = nil
            self.broadcastDownloads()
        }
        pendingDownloadBroadcast = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: work)
    }

    func item(for d: WKDownload) -> DownloadItem? { downloads.first { $0.wk === d } }

    func cancelDownload(_ id: String) {
        guard let it = downloads.first(where: { $0.id == id }) else { return }
        // A yt-dlp download is a child process, not a WKDownload - terminating it
        // is what stops it, and its termination handler marks the item cancelled.
        if let process = grabberProcesses[id] {
            process.terminate()
            grabberProcesses[id] = nil
            return
        }
        it.wk?.cancel(); it.state = .cancelled; broadcastDownloads()
    }
    func openDownload(_ id: String) {
        if let u = downloads.first(where: { $0.id == id })?.localURL { NSWorkspace.shared.open(u) }
    }
    func showDownload(_ id: String) {
        if let u = downloads.first(where: { $0.id == id })?.localURL {
            NSWorkspace.shared.activateFileViewerSelecting([u])
        }
    }

    func webView(_ w: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if navigationAction.targetFrame?.isMainFrame == true { gameMouseMode.stopIf(using: w) }
        guard let url = navigationAction.request.url else {
            decisionHandler(.allow)
            return
        }
        let scheme = url.scheme?.lowercased() ?? ""
        let authHandler = BreezeWebAuthenticationHandler.shared
        if authHandler.isHandling(w) {
            print("Breeze authentication navigation: \(url.host ?? "unknown")\(url.path)")
            if authHandler.completeIfCallback(url, from: w) {
                decisionHandler(.cancel)
                return
            }
        } else {
            // Do not print query strings or fragments: OAuth authorize URLs
            // carry PKCE state, and callback URLs can carry one-time codes.
            let safeLocation = "\(url.host ?? url.scheme ?? "unknown")\(url.path)"
            print("Breeze decidePolicyFor: \(safeLocation) (scheme: \(scheme))")
        }
        if isBreezeAuthCallbackURL(url) {
            decisionHandler(.cancel)
            Task { @MainActor in
                do { try await BreezeCloud.shared.finishAuthCallback(url) }
                catch {
                    let alert = NSAlert()
                    alert.messageText = "Breeze Cloud sign-in didn’t finish"
                    alert.informativeText = error.localizedDescription
                    alert.alertStyle = .warning
                    alert.runModal()
                }
            }
            return
        }
        // The insecure-site interstitial's "Load anyway" button. It is a private
        // scheme rather than a plain http link so the click cannot be confused
        // with an ordinary navigation: reaching here means the user explicitly
        // accepted an unencrypted connection for this host, so record it and stop
        // upgrading that host for the rest of the session.
        if scheme == BrowserController.allowHTTPScheme {
            if let plain = Self.plainHTTPURL(fromAllowScheme: url) {
                httpsUpgradeBlockedHosts.insert((plain.host ?? "").lowercased())
                httpsUpgradeAttempts[(plain.host ?? "").lowercased()] = nil
                pendingHTTPSUpgrades[ObjectIdentifier(w)] = nil
                cancelHTTPSUpgradeWatchdog(for: w)
                w.load(URLRequest(url: plain))
            }
            decisionHandler(.cancel)
            return
        }
        // Breeze's own internal scheme. Without this it fell through to the
        // unknown-scheme branch below and got handed to NSWorkspace, which asked
        // macOS to find an app for "breeze://settings" and produced a Finder alert
        // saying no application is set to open it — for a URL Breeze itself shows
        // in its address bar.
        if scheme == "breeze" {
            let slug = (url.host?.isEmpty == false ? url.host! : String(url.absoluteString.dropFirst("breeze://".count)))
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if let page = InternalPage(rawValue: slug.lowercased()) {
                openInternal(page)
            }
            decisionHandler(.cancel)
            return
        }
        let whitelist = ["http", "https", "file", "about", "blob", "data"]
        if !scheme.isEmpty && !whitelist.contains(scheme) {
            print("Breeze: Opening custom scheme natively: \(url.absoluteString)")
            NSWorkspace.shared.open(url)
            decisionHandler(.cancel)
            return
        }
        if navigationAction.navigationType == .linkActivated,
           navigationAction.modifierFlags.contains(.command),
           let source = tabs.first(where: { $0.webView === w }) {
            // Raw url, not httpsUpgraded: openTab loads what it is given and the
            // policy handler performs the upgrade with its http-only fallback.
            let tab = openTab(url: url, from: source, autoGroupSameSite: true)
            popupDownloadCandidates.insert(tab.id)
            decisionHandler(.cancel)
            return
        }
        // A clicked link aimed at a new window has no target frame. Handle it
        // before current-frame URL rewriting so target="_blank" never hijacks
        // the source tab. Keep the new tab marked until real content commits so
        // response-driven downloads can close the otherwise blank tab.
        if navigationAction.navigationType == .linkActivated, navigationAction.targetFrame == nil,
           scheme == "http" || scheme == "https" {
            // Raw url for the same reason as above — the upgrade (and its
            // fallback to plain http) belongs to the policy handler alone.
            let dest = url
            let tab: Tab
            if let source = tabs.first(where: { $0.webView === w }) {
                tab = openTab(url: dest, from: source, autoGroupSameSite: true)
            } else {
                tab = openTab(url: dest)
            }
            popupDownloadCandidates.insert(tab.id)
            decisionHandler(.cancel)
            return
        }
        // Upgrade any plain-http main-frame navigation to https, same policy as
        // the address bar. This deliberately covers every navigation type, not
        // just .linkActivated: plenty of links navigate through JavaScript
        // (`location.href = ...`, routers, interstitials) and arrive as .other,
        // which is why clicking them dead-ended on http while a manual reload of
        // the same address worked. Looping is prevented by remembering the
        // attempt — a site that redirects the https attempt back to http, or
        // fails it outright, is recorded as http-only and left alone after that.
        // Non-GET navigations are skipped because re-issuing the URL would drop
        // the form body.
        if navigationAction.targetFrame?.isMainFrame ?? true, scheme == "http",
           (navigationAction.request.httpMethod ?? "GET").uppercased() == "GET" {
            let key = ObjectIdentifier(w)
            if let pending = pendingHTTPSUpgrades[key],
               pending.https.host?.lowercased() == url.host?.lowercased() {
                pendingHTTPSUpgrades[key] = nil
                httpsUpgradeBlockedHosts.insert((url.host ?? "").lowercased())
            } else {
                let host = (url.host ?? "").lowercased()
                // Landing back on http shortly after we upgraded this very host
                // means the site sent us back: it is http-only in practice. Stop
                // upgrading it and let the user decide, rather than bouncing.
                if let last = httpsUpgradeAttempts[host],
                   Date().timeIntervalSince(last) < 20 {
                    httpsUpgradeAttempts[host] = nil
                    httpsUpgradeBlockedHosts.insert(host)
                    pendingHTTPSUpgrades[key] = nil
                    cancelHTTPSUpgradeWatchdog(for: w)
                    decisionHandler(.cancel)
                    showInsecureSiteNotice(for: w, httpURL: url)
                    return
                }
                let upgraded = httpsUpgraded(url)
                if upgraded != url {
                    httpsUpgradeAttempts[host] = Date()
                    pendingHTTPSUpgrades[key] = (http: url, https: upgraded)
                    armHTTPSUpgradeWatchdog(for: w)
                    let navigation = w.load(URLRequest(url: upgraded))
                    if let tab = tabs.first(where: { $0.webView === w }) {
                        initialPageLoads.bind(tab.id, navigation: navigation)
                    }
                    decisionHandler(.cancel)
                    return
                }
            }
        }
        // `<a download>`, blob:/data: download links, and right-click "Download
        // Linked File" set shouldPerformDownload. WebKit won't save the file
        // unless we answer .download here — otherwise it just navigates and the
        // download silently never happens (the "can't download anything" bug).
        let displayNavigation = displayNavigationWebViews.contains(ObjectIdentifier(w))
        if #available(macOS 11.3, *), navigationAction.shouldPerformDownload, !displayNavigation {
            decisionHandler(.download)
            return
        }
        if decideYouTubePostsUserAgent(for: w, action: navigationAction,
                                       decisionHandler: decisionHandler) {
            return
        }
        decisionHandler(.allow)
    }

    // route undisplayable responses to a download
    func webView(_ w: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        if shouldDownloadResponse(navigationResponse.response,
                                  isMainFrame: navigationResponse.isForMainFrame) {
            displayNavigationWebViews.remove(ObjectIdentifier(w))
            if let tab = tabs.first(where: { $0.webView === w }) {
                initialPageLoads.remove(tab.id)
                if current?.id == tab.id { initialPageLoadingView.dismiss(animated: false) }
            }
            decisionHandler(.download)
            return
        }
        let mime = navigationResponse.response.mimeType?.lowercased() ?? ""
        let displayNavigation = displayNavigationWebViews.contains(ObjectIdentifier(w))
        if displayNavigation || isKnownDisplayableMIMEType(mime) ||
            navigationResponse.canShowMIMEType || navigationResponse.isForMainFrame || !navigationResponse.isForMainFrame {
            decisionHandler(.allow)
        } else {
            decisionHandler(.download)
        }
    }

    func webView(_ w: WKWebView, didReceive challenge: URLAuthenticationChallenge,
                 completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let method = challenge.protectionSpace.authenticationMethod
        guard method == NSURLAuthenticationMethodHTTPBasic ||
                method == NSURLAuthenticationMethodHTTPDigest else {
            completionHandler(.performDefaultHandling, nil)
            return
        }

        let host = challenge.protectionSpace.host
        let realm = challenge.protectionSpace.realm ?? host
        DispatchQueue.main.async {
            let alert = NSAlert()
            alert.messageText = "Authentication Required"
            alert.informativeText = "The server \(host) (\(realm)) requires a username and password."

            let userField = NSTextField(frame: NSRect(x: 0, y: 26, width: 240, height: 24))
            userField.placeholderString = "Username"
            let passField = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
            passField.placeholderString = "Password"

            let container = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 52))
            container.addSubview(userField)
            container.addSubview(passField)
            alert.accessoryView = container
            alert.addButton(withTitle: "Log In")
            alert.addButton(withTitle: "Cancel")

            if alert.runModal() == .alertFirstButtonReturn {
                let credential = URLCredential(user: userField.stringValue,
                                               password: passField.stringValue,
                                               persistence: .forSession)
                completionHandler(.useCredential, credential)
            } else {
                completionHandler(.cancelAuthenticationChallenge, nil)
            }
        }
    }
    func webView(_ w: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        trackDownload(download, from: w)
    }
    func webView(_ w: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        trackDownload(download, from: w)
    }

    private func trackDownload(_ download: WKDownload, from webView: WKWebView) {
        activeDownloads[ObjectIdentifier(download)] = download
        download.delegate = self
        if let tab = tabs.first(where: { $0.webView === webView }),
           popupDownloadCandidates.contains(tab.id) {
            DispatchQueue.main.async { [weak self, weak tab] in
                guard let self, let tab, self.tabs.contains(where: { $0.id == tab.id }) else { return }
                self.closeTab(tab)
            }
        }
    }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse,
                  suggestedFilename: String, completionHandler: @escaping (URL?) -> Void) {
        let dir = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        var dest = dir.appendingPathComponent(suggestedFilename)
        var n = 1
        while FileManager.default.fileExists(atPath: dest.path) {
            let ext = (suggestedFilename as NSString).pathExtension
            let base = (suggestedFilename as NSString).deletingPathExtension
            dest = dir.appendingPathComponent(ext.isEmpty ? "\(base) (\(n))" : "\(base) (\(n)).\(ext)")
            n += 1
        }
        let it = DownloadItem(filename: dest.lastPathComponent, url: download.originalRequest?.url?.absoluteString ?? "")
        it.wk = download; it.localURL = dest
        it.total = response.expectedContentLength
        it.obs = download.progress.observe(\.completedUnitCount) { [weak self, weak it] p, _ in
            let received = p.completedUnitCount
            let total = p.totalUnitCount
            DispatchQueue.main.async {
                guard let self, let it else { return }
                it.received = received
                it.total = total
                self.scheduleDownloadBroadcast()
            }
        }
        downloads.insert(it, at: 0)
        broadcastDownloads()
        BreezeSounds.shared.play(.downloadStarted)
        completionHandler(dest)
    }
    func downloadDidFinish(_ download: WKDownload) {
        if let it = item(for: download) { it.state = .completed; it.received = it.total }
        activeDownloads[ObjectIdentifier(download)] = nil
        BreezeSounds.shared.play(.downloadComplete)
        broadcastDownloads()
    }
    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        let wasCancelled = item(for: download)?.state == .cancelled
        if let it = item(for: download), !wasCancelled { it.state = .failed }
        activeDownloads[ObjectIdentifier(download)] = nil
        print("Breeze download failed: \(error.localizedDescription) [\(download.originalRequest?.url?.absoluteString ?? "unknown URL")] ")
        if !wasCancelled { BreezeSounds.shared.play(.downloadFailed) }
        broadcastDownloads()
    }

    func isGoogleDriveConfirmedDownload(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        let path = url.path.lowercased()
        let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let items = comps?.queryItems ?? []
        let hasConfirm = items.contains { $0.name.lowercased() == "confirm" && !($0.value ?? "").isEmpty }
        let exportDownload = items.contains { $0.name.lowercased() == "export" && ($0.value ?? "").lowercased() == "download" }
        if host == "drive.usercontent.google.com" && path.contains("/download") { return true }
        if host.hasSuffix("drive.google.com") && path == "/uc" && (hasConfirm || exportDownload) { return true }
        if host.hasSuffix("googleusercontent.com") && path.contains("/download") && hasConfirm { return true }
        return false
    }

    func shouldDownloadResponse(_ response: URLResponse, isMainFrame: Bool = false) -> Bool {
        if let url = response.url, isGoogleDriveConfirmedDownload(url) { return true }
        guard let http = response as? HTTPURLResponse else { return false }
        let headers = http.allHeaderFields.reduce(into: [String: String]()) { out, pair in
            out[String(describing: pair.key).lowercased()] = String(describing: pair.value).lowercased()
        }
        if headers["content-disposition"]?.contains("attachment") == true { return true }
        return false
    }

    func isKnownDisplayableMIMEType(_ mime: String) -> Bool {
        if mime.hasPrefix("text/") || mime.hasPrefix("image/") ||
            mime.hasPrefix("audio/") || mime.hasPrefix("video/") { return true }
        return [
            "application/xhtml+xml", "application/xml", "application/json",
            "application/ld+json", "application/pdf", "image/svg+xml"
        ].contains(mime)
    }

    private func discoverInstalledSafariWebApps() -> [InstalledSafariWebApp] {
        let appsDirectory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications", isDirectory: true)
        guard let appURLs = try? FileManager.default.contentsOfDirectory(
            at: appsDirectory,
            includingPropertiesForKeys: [.isApplicationKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        var found: [InstalledSafariWebApp] = []
        for appURL in appURLs where appURL.pathExtension.lowercased() == "app" {
            guard let bundle = Bundle(url: appURL),
                  let bundleID = bundle.bundleIdentifier,
                  bundleID.hasPrefix("com.apple.Safari.WebApp."),
                  bundle.object(forInfoDictionaryKey: "LSTemplateApplication") as? Bool == true,
                  let manifest = bundle.object(forInfoDictionaryKey: "Manifest") as? [String: Any],
                  let start = manifest["start_url"] as? String,
                  let startURL = URL(string: start),
                  let startHost = startURL.host, !startHost.isEmpty else { continue }
            let name = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
                ?? appURL.deletingPathExtension().lastPathComponent
            let rawScope = manifest["scope"] as? String ?? "/"
            let scopeURL = URL(string: rawScope, relativeTo: startURL)?.absoluteURL
            let scopePath = scopeURL?.path.isEmpty == false ? scopeURL!.path : "/"
            found.append(InstalledSafariWebApp(appURL: appURL, bundleID: bundleID,
                                               name: name, startURL: startURL,
                                               scopePath: scopePath))
        }
        return found
    }

    private func installedSafariWebApp(for url: URL) -> InstalledSafariWebApp? {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              let host = url.host?.lowercased() else { return nil }
        return installedSafariWebApps.first {
            $0.startURL.host?.lowercased() == host && url.path.hasPrefix($0.scopePath)
        }
    }

    private func removeWebAppOffer() {
        webAppOffer?.removeFromSuperview()
        webAppOffer = nil
    }

    private func updateWebAppOffer(for webView: WKWebView) {
        removeWebAppOffer()
        guard current?.webView === webView,
              let url = webView.url,
              let app = installedSafariWebApp(for: url),
              !dismissedWebAppOffers.contains(app.bundleID) else { return }

        let icon = NSWorkspace.shared.icon(forFile: app.appURL.path)
        let offer = WebAppOfferView(appName: app.name, icon: icon)
        offer.onDismiss = { [weak self, weak offer] in
            self?.dismissedWebAppOffers.insert(app.bundleID)
            offer?.removeFromSuperview()
        }
        offer.onOpen = { [weak self, weak offer] in
            offer?.removeFromSuperview()
            self?.webAppOffer = nil
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            NSWorkspace.shared.open([url], withApplicationAt: app.appURL,
                                    configuration: configuration, completionHandler: nil)
        }
        root.addSubview(offer, positioned: .above, relativeTo: nil)
        NSLayoutConstraint.activate([
            offer.topAnchor.constraint(equalTo: topBar.bottomAnchor, constant: 10),
            offer.centerXAnchor.constraint(equalTo: webContainer.centerXAnchor),
            offer.leadingAnchor.constraint(greaterThanOrEqualTo: webContainer.leadingAnchor, constant: 16),
            offer.trailingAnchor.constraint(lessThanOrEqualTo: webContainer.trailingAnchor, constant: -16),
        ])
        webAppOffer = offer
    }

    func startExplicitDownload(_ url: URL, in webView: WKWebView) {
        if #available(macOS 11.3, *) {
            webView.startDownload(using: URLRequest(url: url)) { [weak self] download in
                guard let self else { return }
                self.activeDownloads[ObjectIdentifier(download)] = download
                download.delegate = self
                self.broadcastDownloads()
                self.syncChrome()
            }
        } else {
            NSWorkspace.shared.open(url)
        }
    }

    func showLinkMenu(url: URL) {
        contextLinkURL = url
        showPageMenu(link: url, image: nil, pageURL: current?.webView.url, pageTitle: current?.title ?? "", selection: "", editable: false)
    }

    func showPageMenu(link: URL?, image: URL?, media: URL? = nil, mediaKind: String = "", pageURL: URL?, pageTitle: String, selection: String, editable: Bool) {
        contextLinkURL = link
        contextImageURL = image
        contextMediaURL = media
        contextMediaKind = mediaKind
        contextPageURL = pageURL
        contextPageTitle = pageTitle
        contextSelectedText = selection
        contextEditable = editable

        let menu = NSMenu()
        menu.autoenablesItems = false

        if link != nil {
            menu.addTargetedItem("Open Link", #selector(openContextLink), self)
            menu.addTargetedItem("Open Link in New Tab", #selector(openContextLinkInNewTab), self)
            menu.addTargetedItem("Open Link in New Window", #selector(openContextLinkInNewWindow), self)
            menu.addItem(.separator())
            menu.addTargetedItem("Download Linked File", #selector(downloadContextLink), self)
            menu.addTargetedItem("Copy Link", #selector(copyContextLink), self)
            menu.addItem(.separator())
        }

        if image != nil {
            menu.addTargetedItem("Open Image in New Tab", #selector(openContextImageInNewTab), self)
            menu.addTargetedItem("Copy Image", #selector(copyContextImage), self)
            menu.addTargetedItem("Download Image", #selector(downloadContextImage), self)
            menu.addTargetedItem("Copy Image Address", #selector(copyContextImageAddress), self)
            menu.addItem(.separator())
        }

        if media != nil {
            let label: String
            if mediaKind == "video" { label = "Video" }
            else if mediaKind == "audio" { label = "Audio" }
            else { label = "Media" }
            menu.addTargetedItem("Open \(label) in New Tab", #selector(openContextMediaInNewTab), self)
            menu.addTargetedItem("Download \(label)", #selector(downloadContextMedia), self)
            menu.addTargetedItem("Copy \(label) Address", #selector(copyContextMediaAddress), self)
            menu.addItem(.separator())
        }

        // A YouTube video is streamed in segments, so the ordinary media download
        // has nothing to grab. Offer the real thing instead.
        if Self.isStreamingVideoPage(pageURL) {
            menu.addTargetedItem("Download Video", #selector(downloadPageVideo), self)
            menu.addTargetedItem("Download Audio Only", #selector(downloadPageAudio), self)
            menu.addItem(.separator())
        }

        if !selection.isEmpty {
            menu.addTargetedItem("Copy", #selector(copyContextSelection), self)
            let short = selection.count > 32 ? String(selection.prefix(32)) + "..." : selection
            menu.addTargetedItem("Search for \"\(short)\"", #selector(searchContextSelection), self)
            menu.addItem(.separator())
        } else if editable {
            menu.addTargetedItem("Cut", #selector(cutContextEditable), self)
            menu.addTargetedItem("Copy", #selector(copyContextEditable), self)
            menu.addTargetedItem("Paste", #selector(pasteContextEditable), self)
            menu.addTargetedItem("Select All", #selector(selectAllContextEditable), self)
            menu.addItem(.separator())
        }

        let back = menu.addTargetedItem("Back", #selector(contextBack), self)
        back.isEnabled = current?.webView.canGoBack ?? false
        let forward = menu.addTargetedItem("Forward", #selector(contextForward), self)
        forward.isEnabled = current?.webView.canGoForward ?? false
        menu.addTargetedItem("Reload", #selector(contextReload), self)
        menu.addItem(.separator())
        menu.addTargetedItem("Bookmark This Page", #selector(bookmarkContextPage), self)
        menu.addTargetedItem("Copy Page URL", #selector(copyContextPageURL), self)
        menu.addTargetedItem("Share Page...", #selector(shareContextPage), self)
        menu.addTargetedItem("Find in Page...", #selector(contextFindInPage), self)
        menu.addTargetedItem("Print Page...", #selector(printContextPage), self)
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }

    @objc func openContextLink() {
        guard let url = contextLinkURL else { return }
        navigate(url.absoluteString)
    }

    @objc func openContextLinkInNewTab() {
        guard let url = contextLinkURL else { return }
        let tab = openTab(url: url, from: current, autoGroupSameSite: true)
        popupDownloadCandidates.insert(tab.id)
    }

    @objc func openContextLinkInNewWindow() {
        guard let url = contextLinkURL else { return }
        let browser = BrowserController(isPrivateWindow: current?.isPrivate ?? false, initialContent: .empty)
        (NSApp.delegate as? AppDelegate)?.browsers.append(browser)
        browser.openTab(url: url.absoluteString)
    }

    @objc func downloadContextLink() {
        guard let url = contextLinkURL, let webView = current?.webView else { return }
        startExplicitDownload(url, in: webView)
    }

    @objc func copyContextLink() {
        guard let value = contextLinkURL?.absoluteString else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }

    @objc func openContextImageInNewTab() {
        guard let url = contextImageURL else { return }
        let tab = openTab(url: url, from: current, autoGroupSameSite: false)
        popupDownloadCandidates.insert(tab.id)
    }

    @objc func downloadContextImage() {
        guard let url = contextImageURL, let webView = current?.webView else { return }
        startExplicitDownload(url, in: webView)
    }

    @objc func copyContextImage() {
        guard let url = contextImageURL else { return }
        if url.isFileURL, let image = NSImage(contentsOf: url) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.writeObjects([image])
            return
        }
        URLSession.shared.dataTask(with: url) { data, _, _ in
            DispatchQueue.main.async {
                if let data, let image = NSImage(data: data) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.writeObjects([image])
                } else {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(url.absoluteString, forType: .string)
                }
            }
        }.resume()
    }

    @objc func copyContextImageAddress() {
        guard let value = contextImageURL?.absoluteString else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }

    @objc func openContextMediaInNewTab() {
        guard let url = contextMediaURL else { return }
        let tab = openTab(url: url, from: current, autoGroupSameSite: false)
        popupDownloadCandidates.insert(tab.id)
    }

    @objc func downloadContextMedia() {
        guard let url = contextMediaURL, let webView = current?.webView else { return }
        startExplicitDownload(url, in: webView)
    }

    static func isStreamingVideoPage(_ url: URL?) -> Bool {
        guard var host = url?.host?.lowercased() else { return false }
        if host.hasPrefix("www.") { host.removeFirst(4) }
        guard host == "youtube.com" || host == "m.youtube.com" || host == "youtu.be" else { return false }
        // The homepage and the subscriptions feed are not a video.
        if host == "youtu.be" { return true }
        let path = url?.path ?? ""
        let query = url?.query ?? ""
        return path.hasPrefix("/watch") || path.hasPrefix("/shorts/") || query.contains("v=")
    }

    @objc func downloadPageVideo() { downloadPageMedia(kind: .video) }
    @objc func downloadPageAudio() { downloadPageMedia(kind: .audio) }

    /// Breeze fetches and updates its own yt-dlp, so a download can fix itself
    /// once - refresh the tool and try again - before bothering the user.
    private func startPageMediaDownload(kind: MediaGrabber.Kind, page: URL, retrying: Bool = false) {
        let dir = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        let item = DownloadItem(filename: kind == .audio ? "Audio…" : "Video…",
                                url: page.absoluteString)
        downloads.insert(item, at: 0)
        broadcastDownloads()

        let process = MediaGrabber.download(
            pageURL: page.absoluteString, kind: kind, into: dir,
            onTitle: { [weak self] title in
                guard let self else { return }
                item.filename = title + (kind == .audio ? ".m4a" : ".mp4")
                self.broadcastDownloads()
            },
            onProgress: { [weak self] got, total in
                guard let self else { return }
                item.received = got
                item.total = total
                self.scheduleDownloadBroadcast()
            },
            onFinish: { [weak self] result in
                guard let self else { return }
                self.grabberProcesses[item.id] = nil
                switch result {
                case .success(let file):
                    item.localURL = file
                    item.filename = file.lastPathComponent
                    item.state = .completed
                    if item.total == 0 { item.total = item.received }
                    BreezeSounds.shared.play(.downloadComplete)
                case .failure(let error):
                    let message = error.message
                    if message == "Cancelled." {
                        item.state = .cancelled
                        break
                    }
                    // A refusal from YouTube is nearly always a stale yt-dlp. Update
                    // it and try once more before saying anything - most of the time
                    // the user never learns there was a problem.
                    if !retrying, MediaGrabber.isLikelyStaleToolFailure(message) {
                        item.filename = "Updating the downloader…"
                        item.state = .progressing
                        self.broadcastDownloads()
                        MediaGrabber.fetchLatestTool { fetchError in
                            self.downloads.removeAll { $0.id == item.id }
                            if fetchError == nil {
                                self.startPageMediaDownload(kind: kind, page: page, retrying: true)
                            } else {
                                let failed = DownloadItem(filename: "Couldn\u{2019}t update the downloader",
                                                          url: page.absoluteString)
                                failed.state = .failed
                                self.downloads.insert(failed, at: 0)
                                BreezeSounds.shared.play(.downloadFailed)
                                self.broadcastDownloads()
                            }
                        }
                        return
                    }
                    item.state = .failed
                    item.filename = "Couldn\u{2019}t download — " + message
                    BreezeSounds.shared.play(.downloadFailed)
                }
                self.broadcastDownloads()
            })

        if let process { grabberProcesses[item.id] = process }
    }

    /// Hand the page URL to yt-dlp and track the result like any other download.
    func downloadPageMedia(kind: MediaGrabber.Kind) {
        guard let page = contextPageURL ?? current?.webView.url else { return }

        // Merging needs ffmpeg, and without it quality is capped at whatever
        // YouTube serves as a single file. Say so once rather than letting the
        // user wonder why a 1080p video arrived at 360p.
        if kind == .video && !MediaGrabber.hasFFmpeg { noteMissingFFmpegOnce() }

        var placeholder: DownloadItem?
        MediaGrabber.prepareTool(onNeedsFetch: { [weak self] in
            guard let self else { return }
            // First ever download: there is nothing to run yet, so show that
            // something is happening instead of an apparently dead menu item.
            let item = DownloadItem(filename: "Getting the downloader ready…",
                                    url: page.absoluteString)
            placeholder = item
            self.downloads.insert(item, at: 0)
            self.broadcastDownloads()
        }, completion: { [weak self] error in
            guard let self else { return }
            if let placeholder {
                self.downloads.removeAll { $0.id == placeholder.id }
                self.broadcastDownloads()
            }
            if let error {
                let failed = DownloadItem(filename: "Couldn\u{2019}t get the downloader — " + error,
                                          url: page.absoluteString)
                failed.state = .failed
                self.downloads.insert(failed, at: 0)
                BreezeSounds.shared.play(.downloadFailed)
                self.broadcastDownloads()
                return
            }
            BreezeSounds.shared.play(.downloadStarted)
            self.startPageMediaDownload(kind: kind, page: page)
        })
    }

    private static var warnedAboutFFmpeg = false

    /// ffmpeg is the one piece Breeze does not manage for you. There is no
    /// official static build to fetch, and quietly downloading an unofficial
    /// binary to run on your machine is not a decision to make on your behalf.
    private func noteMissingFFmpegOnce() {
        guard !Self.warnedAboutFFmpeg else { return }
        Self.warnedAboutFFmpeg = true
        let alert = NSAlert()
        alert.messageText = "Downloading at full quality needs ffmpeg"
        alert.informativeText = """
        YouTube sends anything above 360p as separate video and audio, and ffmpeg \
        is what joins them back together. Without it this still works, but you get \
        the best single file YouTube offers, which is usually 360p.

        To install it, open Terminal and paste:

        \(MediaGrabber.ffmpegInstallCommand)
        """
        alert.addButton(withTitle: "Copy Command & Open Terminal")
        alert.addButton(withTitle: "Continue Anyway")
        if alert.runModal() == .alertFirstButtonReturn {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(MediaGrabber.ffmpegInstallCommand, forType: .string)
            if let terminal = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") {
                NSWorkspace.shared.openApplication(at: terminal,
                                                   configuration: NSWorkspace.OpenConfiguration())
            }
        }
    }

    /// Only nag once per run of Breeze - the same stale tool will fail every
    /// download, and an alert per attempt would be its own problem.
    private static var warnedAboutStaleGrabber = false

    private func showStaleGrabberNotice() {
        guard !Self.warnedAboutStaleGrabber else { return }
        Self.warnedAboutStaleGrabber = true
        let alert = NSAlert()
        alert.messageText = "YouTube refused the download"
        alert.informativeText = """
        This almost always means yt-dlp is out of date rather than anything being \
        wrong with the video. YouTube keeps changing how it serves the \
        higher-quality streams, and yt-dlp ships fixes within days — which is why \
        some videos still work and most do not.

        \(MediaGrabber.upgradeCommand)
        """
        alert.addButton(withTitle: "Copy Command")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(MediaGrabber.upgradeCommand, forType: .string)
        }
    }

    /// yt-dlp is the user's own tool, so the honest thing is to say so and give
    /// them the one command that installs it, not to fail quietly.
    private func showMissingGrabberNotice() {
        let alert = NSAlert()
        alert.messageText = "Downloading video needs yt-dlp"
        alert.informativeText = """
        YouTube streams video in pieces, so it takes a dedicated tool to put it back \
        together. Install it once with Homebrew and this works from then on:

        \(MediaGrabber.installCommand)
        """
        alert.addButton(withTitle: "Copy Command")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(MediaGrabber.installCommand, forType: .string)
        }
    }

    @objc func copyContextMediaAddress() {
        guard let value = contextMediaURL?.absoluteString else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }

    @objc func copyContextSelection() {
        guard !contextSelectedText.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(contextSelectedText, forType: .string)
    }

    @objc func searchContextSelection() {
        guard !contextSelectedText.isEmpty else { return }
        openTab(url: searchURL(for: contextSelectedText))
    }

    @objc func cutContextEditable() { current?.webView.evaluateJavaScript("document.execCommand('cut')") }
    @objc func copyContextEditable() { current?.webView.evaluateJavaScript("document.execCommand('copy')") }
    @objc func selectAllContextEditable() { current?.webView.evaluateJavaScript("document.execCommand('selectAll')") }
    @objc func pasteContextEditable() {
        let text = NSPasteboard.general.string(forType: .string) ?? ""
        guard let data = try? JSONSerialization.data(withJSONObject: text),
              let json = String(data: data, encoding: .utf8) else { return }
        current?.webView.evaluateJavaScript("""
        (function(text){
          var el = document.activeElement;
          if (!el) return;
          if (el.isContentEditable) { document.execCommand('insertText', false, text); return; }
          var tag = (el.tagName || '').toLowerCase();
          if (tag === 'textarea' || tag === 'input') {
            var start = el.selectionStart || 0, end = el.selectionEnd || start;
            var value = el.value || '';
            el.value = value.slice(0, start) + text + value.slice(end);
            var pos = start + text.length;
            el.setSelectionRange(pos, pos);
            el.dispatchEvent(new Event('input', { bubbles: true }));
            el.dispatchEvent(new Event('change', { bubbles: true }));
          }
        })(\(json));
        """)
    }

    @objc func contextBack() { current?.webView.goBack() }
    @objc func contextForward() { current?.webView.goForward() }
    @objc func contextReload() { reloadCurrentTab() }
    @objc func contextFindInPage() { openFindBar() }
    @objc func bookmarkContextPage() {
        guard let url = contextPageURL ?? current?.webView.url else { return }
        let title = contextPageTitle.isEmpty ? (current?.title ?? url.absoluteString) : contextPageTitle
        Store.shared.toggleBookmark(url: url.absoluteString, title: title)
        syncChrome()
    }
    @objc func copyContextPageURL() {
        guard let value = (contextPageURL ?? current?.webView.url)?.absoluteString else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }
    @objc func shareContextPage() {
        guard let url = contextPageURL ?? current?.webView.url else { return }
        let picker = NSSharingServicePicker(items: [url])
        picker.show(relativeTo: webContainer.bounds, of: webContainer, preferredEdge: .maxY)
    }
    @objc func printContextPage() {
        guard let webView = current?.webView else { return }
        webView.printOperation(with: NSPrintInfo.shared).run()
    }

    // MARK: - Internal pages ------------------------------------------------

    private var quickStartAutoplayTabID: UUID?

    func openInternal(_ page: InternalPage, fragment: String? = nil, autoplayQuickStart: Bool = false) {
        if page == .reminders, isPrivateWindow || current?.isPrivate == true { return }
        guard let url = page.fileURL() else { NSSound.beep(); return }
        let targetURL: URL
        if let fragment, var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            comps.fragment = fragment
            targetURL = comps.url ?? url
        } else {
            targetURL = url
        }
        // reuse an already-open internal tab for this page, else open a new one
        if let i = tabs.firstIndex(where: { InternalPage.bundledPage(at: $0.webView.url) == page }) {
            select(i)
            if let fragment {
                tabs[i].webView.evaluateJavaScript("location.hash = \(("#" + fragment).debugDescription); window.dispatchEvent(new HashChangeEvent('hashchange'));", completionHandler: nil)
            }
            return
        }
        let t = Tab(); t.isNewTab = false; t.title = page.title
        if page == .onboarding && autoplayQuickStart && !isPrivateWindow { quickStartAutoplayTabID = t.id }
        wire(t)
        tabs.append(t); active = tabs.count - 1
        showActive(); renderTabs()
        t.webView.loadFileURL(targetURL, allowingReadAccessTo: url.deletingLastPathComponent())
    }

    func isInternal(_ wv: WKWebView) -> Bool { InternalPage.bundledPage(at: wv.url) != nil }

    /// On the first launch after an update, auto-open What's New (gated on the
    /// stored lastSeenVersion, like the Electron build). Fresh installs don't pop
    /// it. `BREEZE_WHATSNEW_FROM=<ver>` forces it for testing.
    func showWhatsNewIfUpdated() {
        let current = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        let lastSeen = Store.shared.string("lastSeenVersion")
        let forced = ProcessInfo.processInfo.environment["BREEZE_WHATSNEW_FROM"] != nil
        let hasOnboarded = Store.shared.bool("hasOnboarded")
        let forceOnboard = ProcessInfo.processInfo.environment["BREEZE_ONBOARD"] != nil
        Store.shared.settings["lastSeenVersion"] = current; Store.shared.saveSettings()

        // Fresh install (or a build that predates onboarding) → show the native
        // welcome flow instead of What's New. `BREEZE_ONBOARD=1` forces it for testing.
        if forceOnboard || !hasOnboarded {
            Store.shared.settings["hasOnboarded"] = true; Store.shared.saveSettings()
            let isFirstRun = !hasOnboarded && lastSeen.isEmpty
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                self?.openInternal(.onboarding, autoplayQuickStart: isFirstRun)
            }
            return
        }
        // Existing install that just updated → What's New.
        guard forced || (!lastSeen.isEmpty && lastSeen != current) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in self?.openInternal(.updates) }
    }

    /// 'system' resolves to the actual effective light/dark for the HTML pages.
    func effectiveTheme() -> String {
        let m = Store.shared.string("theme")
        if m == "light" || m == "dark" { return m }
        return Theme.shared.palette.isDark ? "dark" : "light"
    }

    func applyThemeFromSettings() {
        switch Store.shared.string("theme") {
        case "light": Theme.shared.set(.light)
        case "dark":  Theme.shared.set(.dark)
        default:      Theme.shared.set(.system)
        }
    }

    /// Breeze uses one stable teal accent; old saved custom accents are ignored.
    func effectiveAccentHex() -> String {
        return Theme.defaultAccent
    }

    func onAccentTextHex() -> String {
        guard let color = Theme.hex(effectiveAccentHex()) else { return "#ffffff" }
        let c = color.usingColorSpace(.deviceRGB) ?? color
        guard c.numberOfComponents >= 3 else { return "#ffffff" }
        let lum = 0.299 * c.redComponent + 0.587 * c.greenComponent + 0.114 * c.blueComponent
        return lum > 0.6 ? "#16161a" : "#ffffff"
    }

    private func bridgeStateJS() -> String {
        let theme = effectiveTheme()
        var settings = Store.shared.settings
        settings["rawAccent"] = Theme.defaultAccent
        settings["accent"] = Theme.defaultAccent
        let settingsJSON = Store.json(settings)
        let onText = onAccentTextHex()
        return """
        window.__bzTheme = '\(theme)';
        window.__bzSettings = \(settingsJSON);
        if (window.__bzOnTheme) window.__bzOnTheme('\(theme)');
        if (window.__bzOnSettings) window.__bzOnSettings(window.__bzSettings);
        (function(){var s=document.getElementById('bz-accent-fix')||document.createElement('style');
          s.id='bz-accent-fix';
          s.textContent='.seg button.on,.dz-btn:hover,.tag{color:\(onText) !important;}';
          if(!s.parentNode)document.head.appendChild(s);})();
        """
    }

    /// Bake theme + settings into a freshly-loaded internal page.
    func injectBridgeState(into wv: WKWebView) { wv.evaluateJavaScript(InternalPage.guardedScript(bridgeStateJS())) }

    /// Push theme/settings changes to every open internal page.
    func broadcastToInternalPages() {
        let js = InternalPage.guardedScript(bridgeStateJS())
        for t in tabs where isInternal(t.webView) { t.webView.evaluateJavaScript(js) }
        updateReminderPopover()
    }

    func broadcastCloudState() {
        let json = Store.json(BreezeCloud.shared.state())
        let js = InternalPage.guardedScript("if(window.__bzOnCloudState)window.__bzOnCloudState(\(json));")
        for t in tabs where isInternal(t.webView) { t.webView.evaluateJavaScript(js) }
    }

    // MARK: - Bridge message handler ---------------------------------------

    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
        if message.name == "breezeGeolocation" {
            handleGeolocationMessage(message)
            return
        }
        if message.name == "breezeLinkMenu",
           let body = message.body as? [String: Any] {
            let link = (body["url"] as? String).flatMap { $0.isEmpty ? nil : URL(string: $0) }
            let image = (body["image"] as? String).flatMap { $0.isEmpty ? nil : URL(string: $0) }
            let media = (body["media"] as? String).flatMap { $0.isEmpty ? nil : URL(string: $0) }
            let mediaKind = body["mediaKind"] as? String ?? ""
            let page = (body["pageURL"] as? String).flatMap { $0.isEmpty ? nil : URL(string: $0) }
            let title = body["pageTitle"] as? String ?? ""
            let selection = body["selection"] as? String ?? ""
            let editable = body["editable"] as? Bool ?? false
            showPageMenu(link: link, image: image, media: media, mediaKind: mediaKind, pageURL: page, pageTitle: title, selection: selection, editable: editable)
            return
        }
        if message.name == "breezeFullscreen" {
            handleSiteFullscreen(message)
            return
        }
        if message.name == "breezeMedia" {
            handleMedia(message); return
        }
        guard message.name == "breezeMsg",
              message.frameInfo.isMainFrame,
              let wv = message.webView,
              isInternal(wv),
              InternalPage.bundledPage(at: message.frameInfo.request.url) != nil,
              let body = message.body as? [String: Any],
              let method = body["method"] as? String else { return }
        let args = body["args"] as? [String: Any] ?? [:]
        let id = body["id"] as? Int
        if wv === reminderPopover?.webView,
           !(["remindersContext", "getReminders", "addReminder", "deleteReminder", "openRemindersTab"].contains(method)) {
            return
        }

        func resolve(_ jsonValue: String) {
            guard let id else { return }
            wv.evaluateJavaScript(InternalPage.guardedScript("window.__bzResolve(\(id), \(jsonValue.debugDescription))"))
        }

        switch method {
        case "cloudState":
            Task { @MainActor [weak wv] in
                let state = await BreezeCloud.shared.refreshState()
                guard let id, let wv else { return }
                _ = try? await wv.evaluateJavaScript(InternalPage.guardedScript("window.__bzResolve(\(id), \(Store.json(state).debugDescription))"))
            }
        case "cloudSignUp", "cloudSignIn", "cloudGoogleSignIn", "cloudSetSyncPreference",
             "cloudSyncNow", "cloudSignOut", "cloudDeleteAccount", "cloudExport":
            Task { @MainActor [weak self, weak wv] in
                do {
                    let account = BreezeCloud.shared
                    var messageText = ""
                    var export: [String: Any]?
                    switch method {
                    case "cloudSignUp":
                        messageText = try await account.signUp(email: args["email"] as? String ?? "",
                                                               password: args["password"] as? String ?? "")
                    case "cloudSignIn":
                        try await account.signIn(email: args["email"] as? String ?? "",
                                                 password: args["password"] as? String ?? "")
                        messageText = "Signed in. Only the categories you enable will sync."
                    case "cloudGoogleSignIn":
                        guard let browser = self else {
                            throw NSError(domain: "BreezeCloud", code: 2,
                                          userInfo: [NSLocalizedDescriptionKey: "The Breeze window closed before sign-in started."])
                        }
                        let completed = try await account.signInWithGoogle(in: browser)
                        messageText = completed
                            ? "Signed in with Google. Your selected sync categories are ready."
                            : "Google sign-in opened in a Breeze tab. Finish there and Breeze will return to your account settings."
                    case "cloudSetSyncPreference":
                        try await account.setSyncPreference(args["collection"] as? String ?? "",
                                                            enabled: args["enabled"] as? Bool ?? false)
                        messageText = "Sync choice saved."
                    case "cloudSyncNow":
                        try await account.syncNow()
                        messageText = "Sync complete."
                    case "cloudSignOut":
                        await account.signOut()
                        messageText = "Signed out. This Mac’s copies of selected cloud categories were cleared."
                    case "cloudDeleteAccount":
                        try await account.deleteAccount()
                        messageText = "Your Breeze account was deleted."
                    case "cloudExport":
                        export = try await account.exportCloudData()
                    default: break
                    }
                    var result: [String: Any] = ["ok": true, "state": account.state()]
                    if !messageText.isEmpty { result["message"] = messageText }
                    if let export { result["data"] = export }
                    if let wv { _ = try? await wv.evaluateJavaScript(InternalPage.guardedScript("window.__bzResolve(\(id ?? 0), \(Store.json(result).debugDescription))")) }
                    self?.broadcastCloudState()
                } catch {
                    let result: [String: Any] = ["ok": false, "error": error.localizedDescription,
                                                 "state": BreezeCloud.shared.state()]
                    if let wv { _ = try? await wv.evaluateJavaScript(InternalPage.guardedScript("window.__bzResolve(\(id ?? 0), \(Store.json(result).debugDescription))")) }
                    self?.broadcastCloudState()
                }
            }
        case "setSetting":
            if let key = args["key"] as? String {
                if key == "accent" {
                    Store.shared.settings["accent"] = Theme.defaultAccent
                } else if key == "searchEngine" {
                    Store.shared.settings[key] = SearchProvider(savedValue: args["value"] as? String).rawValue
                    Store.shared.settings["searchEngineExplicit"] = true
                } else if key == "secondarySearchEngine" {
                    Store.shared.settings[key] = SearchProvider.secondary(savedValue: args["value"] as? String)?.rawValue ?? "off"
                } else {
                    Store.shared.settings[key] = args["value"]
                }
                Store.shared.saveSettings()
                applySettingsChange(changedKey: key)
            }
        case "setSitePermission":
            if let origin = args["origin"] as? String,
               let permission = args["permission"] as? String {
                let value = args["value"]
                let allowed = value is NSNull || value == nil ? nil : (value as? Bool)
                setSitePermission(origin: origin, permission: permission, allowed: allowed)
            }
        case "openExternal":
            if let s = args["url"] as? String, let url = URL(string: s),
               url.scheme == "https" || url.scheme == "http" {
                openTab(url: url)
            }
        case "getHistory":
            resolve(Store.json(Store.shared.history))
        case "clearHistory":
            Store.shared.history = []; Store.shared.saveHistory()
        case "deleteHistoryItem":
            guard InternalPage.bundledPage(at: message.frameInfo.request.url) == .history,
                  let url = args["url"] as? String, let ts = args["ts"] as? Double else {
                resolve(Store.json(["ok": false]))
                return
            }
            let entries = Store.shared.history.filter {
                ($0["url"] as? String != url) || ($0["ts"] as? Double != ts)
            }
            resolve(Store.json(["ok": Store.shared.replaceHistory(with: entries)]))
        case "getBookmarks":
            resolve(Store.json(Store.shared.bookmarks))
        case "removeBookmark":
            if let url = args["url"] as? String { Store.shared.bookmarks.removeAll { $0["url"] as? String == url }; Store.shared.saveBookmarks(); syncChrome() }
        case "getDownloads":
            resolve(Store.json(downloadList))
        case "cancelDownload":
            if let id = args["id"] as? String { cancelDownload(id) }
        case "openDownload":
            if let id = args["id"] as? String { openDownload(id) }
        case "showDownload":
            if let id = args["id"] as? String { showDownload(id) }
        case "clearDownloads":
            downloads.removeAll { $0.state != .progressing }; broadcastDownloads()
        case "getActivity":
            resolve(Store.json(activityPayload()))
        case "freeUpMemory":
            let n = freeUpMemory(userInitiated: true)
            resolve(Store.json(["freed": n]))
        case "remindersContext":
            guard isTrustedReminderPage(message) else { resolve("{}"); return }
            resolve(Store.json(["popup": wv === reminderPopover?.webView, "theme": effectiveTheme()]))
        case "getReminders":
            guard isTrustedReminderPage(message) else { resolve("[]"); return }
            let rems = Store.shared.settings["reminders"] as? [[String: Any]] ?? []
            resolve(Store.json(rems))
        case "openRemindersTab":
            guard isTrustedReminderPage(message), wv === reminderPopover?.webView else { return }
            let draft: [String: Any] = [
                "label": String((args["label"] as? String ?? "").prefix(160)),
                "minutes": String((args["minutes"] as? String ?? "20").prefix(5)),
                "dialMinutes": min(60, max(1, Int(args["dialMinutes"] as? String ?? "") ?? 20)),
                "custom": args["custom"] as? Bool ?? false
            ]
            reminderPopover?.popover.performClose(nil)
            openInternal(.reminders)
            if let target = current?.webView {
                pendingReminderDraft = draft
                reminderDraftTarget = target
                target.evaluateJavaScript("window.__bzReminderDraftAvailable?.()")
            }
        case "takeReminderDraft":
            guard isTrustedReminderPage(message), wv === reminderDraftTarget else { resolve("{}"); return }
            resolve(Store.json(pendingReminderDraft ?? [:]))
            pendingReminderDraft = nil
            reminderDraftTarget = nil
        case "addReminder":
            guard isTrustedReminderPage(message),
                  let label = args["label"] as? String, let minutes = args["minutes"] as? Int else {
                resolve(Store.json(["ok": false, "error": "Open Reminders in a normal Breeze window."]))
                return
            }
            Task { @MainActor [weak self, weak wv] in
                guard let self, let wv else { return }
                let result: [String: Any]
                do {
                    try await self.addReminder(label: label, minutes: minutes)
                    result = ["ok": true]
                } catch {
                    result = ["ok": false, "error": error.localizedDescription]
                }
                _ = try? await wv.evaluateJavaScript(InternalPage.guardedScript("window.__bzResolve(\(id ?? 0), \(Store.json(result).debugDescription))"))
            }
        case "deleteReminder":
            guard isTrustedReminderPage(message) else { return }
            if let id = args["id"] as? String {
                deleteReminderById(id)
            }
        case "vaultList":
            resolve("[]")
        case "switchToTab":
            if let id = args["id"] as? String, let i = tabs.firstIndex(where: { $0.id.uuidString == id }) { select(i) }
        case "takeQuickStartAutoplay":
            guard message.frameInfo.isMainFrame,
                  InternalPage.bundledPage(at: message.frameInfo.request.url) == .onboarding,
                  let t = tabs.first(where: { $0.webView === wv }),
                  quickStartAutoplayTabID == t.id else { resolve("false"); return }
            quickStartAutoplayTabID = nil
            resolve("true")
        case "finishOnboarding":
            // Replace the onboarding page with a fresh new tab.
            if let t = tabs.first(where: { $0.webView === wv }) {
                openNewTab()
                closeTab(t)
            }
        case "openSettings":
            openInternal(.settings)
        case "clearBrowsingData":
            guard InternalPage.bundledPage(at: message.frameInfo.request.url) == .history else {
                resolve(Store.json(["ok": false]))
                return
            }
            clearBrowsingData(options: args) { ok in resolve(Store.json(["ok": ok])) }
        case "resetBrowser":
            Store.shared.settings = Store.defaults; Store.shared.pins = []
            Store.shared.history = []; Store.shared.bookmarks = []
            Store.shared.saveSettings(); Store.shared.savePins(); Store.shared.saveHistory(); Store.shared.saveBookmarks()
            pins = []; renderPins(); applySettingsChange(); resolve("{}")
        case "makeDefaultBrowser", "openDefaultBrowserSettings":
            guard let page = InternalPage.bundledPage(at: message.frameInfo.request.url),
                  page == .settings || page == .onboarding, let id else {
                resolve("false")
                return
            }
            let opensSettings = method == "openDefaultBrowserSettings"
            Task { @MainActor [weak self, weak wv] in
                guard let self else { return }
                let ok = opensSettings
                    ? await self.openDefaultBrowserSettings()
                    : await self.requestDefaultBrowser()
                let json = ok ? "true" : "false"
                _ = try? await wv?.evaluateJavaScript(InternalPage.guardedScript("window.__bzResolve(\(id), \(json.debugDescription))"))
            }
        case "isDefaultBrowser":
            resolve(isDefaultBrowser() ? "true" : "false")
        case "openSystemPasswords":
            // Prefer the real Passwords app (macOS 15+). The old path only ever
            // opened the System Settings AutoFill pane and ignored whether that
            // even succeeded, so on a machine where the URL scheme is stale the
            // button silently did nothing. Fall back down the chain instead.
            let ws = NSWorkspace.shared
            let passwordsApp = URL(fileURLWithPath: "/System/Applications/Passwords.app")
            let settingsPane = URL(string: "x-apple.systempreferences:com.apple.Passwords-Settings.extension")
            if FileManager.default.fileExists(atPath: passwordsApp.path) {
                ws.openApplication(at: passwordsApp, configuration: NSWorkspace.OpenConfiguration()) { _, error in
                    guard error != nil, let settingsPane else { return }
                    DispatchQueue.main.async { ws.open(settingsPane) }
                }
            } else if let settingsPane {
                ws.open(settingsPane)
            }
        default:
            break
        }
    }

    @MainActor
    private func requestDefaultBrowser() async -> Bool {
        guard !isDefaultBrowser() else { return true }
        let ws = NSWorkspace.shared
        let app = Bundle.main.bundleURL
        do {
            // macOS owns the confirmation. If the first request is declined,
            // stop before asking about the other scheme.
            for scheme in ["http", "https"] where !handlesWebScheme(scheme) {
                try await ws.setDefaultApplication(at: app, toOpenURLsWithScheme: scheme)
            }
            return isDefaultBrowser()
        } catch {
            return isDefaultBrowser()
        }
    }

    @MainActor
    private func openDefaultBrowserSettings() async -> Bool {
        let ws = NSWorkspace.shared
        if let pane = URL(string: "x-apple.systempreferences:com.apple.Desktop-Settings.extension") {
            do {
                try await ws.open(pane, configuration: NSWorkspace.OpenConfiguration())
                return true
            } catch {
                // The deep link may fail on some versions. Open Settings itself.
            }
        }
        guard let app = ws.urlForApplication(withBundleIdentifier: "com.apple.systempreferences") else { return false }
        do {
            _ = try await ws.openApplication(at: app, configuration: NSWorkspace.OpenConfiguration())
            return true
        } catch {
            return false
        }
    }

    private func handlesWebScheme(_ scheme: String) -> Bool {
        guard let bid = Bundle.main.bundleIdentifier,
              let url = URL(string: "\(scheme)://example.com"),
              let app = NSWorkspace.shared.urlForApplication(toOpen: url) else { return false }
        return Bundle(url: app)?.bundleIdentifier == bid
    }

    private func isDefaultBrowser() -> Bool {
        handlesWebScheme("http") && handlesWebScheme("https")
    }

    func applySettingsChange(changedKey: String? = nil) {
        if changedKey == nil || changedKey == "swipePageNavigation" {
            let enabled = Store.shared.settings["swipePageNavigation"] as? Bool ?? true
            let browsers = (NSApp.delegate as? AppDelegate)?.browsers ?? []
            for browser in [self] + browsers.filter({ $0 !== self }) {
                for tab in browser.tabs { tab.webView.allowsBackForwardNavigationGestures = enabled }
                if browser !== self { browser.broadcastToInternalPages() }
            }
        }
        applyThemeFromSettings()                  // posts Theme.didChange → chrome restyles
        if changedKey == nil || changedKey == "pinSize" {
            pinSize = PinSize(rawValue: Store.shared.string("pinSize")) ?? .large
            renderPins()
        }
        applyChromeTheme()
        if changedKey == nil || changedKey == "adblockEnabled" || changedKey == "adblockMode" || changedKey == "adblockSiteExceptions" {
            if Store.shared.settings["adblockEnabled"] as? Bool ?? true {
                AdBlocker.shared.rebuild()
            } else {
                AdBlocker.shared.remove(from: sharedConfig.userContentController)
                // Rule lists only stop applying on the next load, so a page that
                // is already open would still look blocked until it is refreshed.
                current?.webView.reload()
            }
            updateAdblockModeButton()
        }
        broadcastToInternalPages()
        newTab.applyTheme()
        if changedKey == nil || changedKey == "newTabSuggestions" {
            newTab.reloadSuggestions()
        }
        if changedKey == nil || changedKey == "clock24" { tickSidebarClock() }
        if changedKey == nil || changedKey == "clock24" || changedKey == "showGreeting" || changedKey == "userName" || changedKey == "searchEngine" || changedKey == "secondarySearchEngine" {
            newTab.tick()
        }
        if changedKey == "notificationSounds" || changedKey == "browserSoundVolume" {
            initReminders()
        }
    }

    func shareCurrentPage(from view: NSView?) {
        guard let url = current?.webView.url, let view = view else { return }
        let picker = NSSharingServicePicker(items: [url])
        picker.show(relativeTo: view.bounds, of: view, preferredEdge: .maxY)
    }

    private var primarySearchProvider: SearchProvider {
        SearchProvider(savedValue: Store.shared.string("searchEngine"))
    }

    func searchURL(for query: String) -> String {
        primarySearchProvider.searchURL(query: query).absoluteString
    }

    private func searchDestination(for text: String, useSecondary: Bool) -> String? {
        SearchProvider.destination(
            for: text, primary: primarySearchProvider,
            secondary: SearchProvider.secondary(savedValue: Store.shared.string("secondarySearchEngine")),
            useSecondary: useSecondary
        )
    }

    func currentHost() -> String? {
        guard let host = current?.webView.url?.host?.lowercased() else { return nil }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    /// True when the site in the address bar is on the "don't block here" list.
    func adblockDisabledForCurrentSite() -> Bool {
        guard let host = currentHost() else { return false }
        let exceptions = Store.shared.settings["adblockSiteExceptions"] as? [String] ?? []
        return exceptions.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    /// The shield in the address bar. Filled = blocking on for this site, struck
    /// through = off. Hidden on internal pages and when blocking is off globally,
    /// where there is nothing for it to toggle.
    func updateAdblockModeButton() {
        let globallyOn = (Store.shared.settings["adblockEnabled"] as? Bool ?? true)
            && Store.shared.string("adblockMode") != "off"
        let host = currentHost()
        let onHere = !adblockDisabledForCurrentSite()
        let internalPage = current?.isNewTab ?? true
        adblockModeBtn.isHidden = !globallyOn || host == nil || internalPage
        adblockModeBtn.symbol = onHere ? "shield.fill" : "shield.slash"
        adblockModeBtn.isOn = onHere
        adblockModeBtn.toolTip = onHere
            ? "Ad blocking is on for \(host ?? "this site") — click to turn it off here"
            : "Ad blocking is off for \(host ?? "this site") — click to turn it back on"
    }

    /// Turn blocking off (or back on) for just the site in the address bar and
    /// reload so the change takes effect immediately.
    func toggleAdblockForCurrentSite() {
        guard let host = currentHost() else { return }
        var exceptions = Store.shared.settings["adblockSiteExceptions"] as? [String] ?? []
        if adblockDisabledForCurrentSite() {
            exceptions.removeAll { host == $0 || host.hasSuffix("." + $0) }
        } else if !exceptions.contains(host) {
            exceptions.append(host)
        }
        Store.shared.settings["adblockSiteExceptions"] = exceptions
        Store.shared.saveSettings()
        updateAdblockModeButton()
        AdBlocker.shared.rebuild { [weak self] in
            DispatchQueue.main.async {
                self?.updateAdblockModeButton()
                self?.reloadCurrentTabPreservingScroll()
            }
        }
    }

    private func reloadCurrentTabPreservingScroll() {
        guard let t = current, !t.isNewTab else { return }
        t.webView.reload()
    }

    // MARK: - Theme ---------------------------------------------------------

    func findBarBackgroundColor() -> NSColor {
        let p = Theme.shared.palette
        return p.isDark ? NSColor(srgbRed: 0.10, green: 0.11, blue: 0.13, alpha: 0.98) : NSColor(srgbRed: 0.97, green: 0.99, blue: 1.0, alpha: 0.98)
    }

    func updateFindBarAppearance() {
        let p = Theme.shared.palette
        findBar.layer?.backgroundColor = findBarBackgroundColor().cgColor
        findBar.layer?.borderColor = p.textSoft.withAlphaComponent(p.isDark ? 0.28 : 0.22).cgColor
        findBar.layer?.shadowOpacity = p.isDark ? 0.34 : 0.18
        findField.textColor = p.text
        findField.placeholderAttributedString = NSAttributedString(
            string: "Find in page",
            attributes: [.foregroundColor: p.textSoft.withAlphaComponent(0.72)]
        )
        findStatus.textColor = p.textSoft
    }

    func applyChromeTheme() {
        guard !isClosing else { return }
        let p = Theme.shared.palette
        addressWrap.layer?.backgroundColor = NSColor.clear.cgColor
        address.textColor = isEditingTextField(address) ? p.text : p.accent
        address.placeholderAttributedString = NSAttributedString(
            string: "Search or enter URL",
            attributes: [.foregroundColor: p.textSoft]
        )
        if !isEditingTextField(address), let webView = current?.webView {
            let url = (current?.isNewTab ?? false) ? "" : displayURL(webView)
            address.attributedStringValue = styledAddress(url)
        }
        address.needsDisplay = true
        // Tint within-window blur with the same accent wash used by the chrome
        // background, so hover-peek reads as chrome floating over the page.
        // In dark mode this accent tint sat over the
        // neutral background and turned the sidebar teal. Neutral glass in dark.
        sidebarGlass.layer?.backgroundColor = p.bg.cgColor
        updateFindBarAppearance()
        adblockPill.layer?.backgroundColor = p.surface.cgColor
        adblockCount.textColor = p.textSoft
        window.backgroundColor = p.bg
        root.needsDisplay = true
    }

    /// Refresh the surfaces owned by the controller when macOS changes its
    /// effective appearance while Breeze is following the System theme.
    @objc private func themeDidChange() {
        guard !isClosing else { return }
        applyChromeTheme()
        initialPageLoadingView.applyTheme()
        activityBanner.applyTheme()
        broadcastToInternalPages()
    }

    // MARK: - WK delegates --------------------------------------------------

    /// macOS killed this tab's WebKit content process — jetsam does this to
    /// background apps under memory pressure, and it is not something Breeze
    /// asks for or can veto. Until now nothing handled it, so the tab was left
    /// on a blank page with no way back except reopening the window: that is
    /// the "even my active tab went to sleep" symptom, and it was never our
    /// sleeping at all.
    ///
    /// On screen, reload straight away. Off screen, record it as an ordinary
    /// Breeze sleep so the tab shows as sleeping in the sidebar and restores
    /// through the normal wake path when it is next selected.
    func webViewWebContentProcessDidTerminate(_ w: WKWebView) {
        gameMouseMode.stopIf(using: w)
        guard let t = tabs.first(where: { $0.webView === w }) else { return }
        initialPageLoads.remove(t.id)
        if current?.id == t.id { initialPageLoadingView.dismiss(animated: false) }
        let onScreen = t.id == current?.id && window.isVisible && !window.isMiniaturized
        if onScreen {
            w.reload()
            return
        }
        guard !t.sleeping else { return }
        if let u = w.url?.absoluteString, !u.isEmpty { t.sleptURL = u }
        guard t.sleptURL != nil else { return }   // nothing to restore it from
        t.sleptInteractionState = nil             // the process is gone; state died with it
        t.sleeping = true
        refreshSidebar()
    }

    func webView(_ w: WKWebView, didFinish n: WKNavigation!) {
        finishInitialPageLoading(w, navigation: n, animated: true)
        displayNavigationWebViews.remove(ObjectIdentifier(w))
        finishStartupNavigationIfNeeded(w)
        if current?.webView === w { updateLoadBar(for: w) }
        syncChrome()
        updateWebAppOffer(for: w)
        if let tab = tabs.first(where: { $0.webView === w }),
           let resume = pendingMediaResume.removeValue(forKey: tab.id) {
            let shouldPlay = resume.wasPlaying ? "true" : "false"
            let js = """
            (() => {
              let tries = 0;
              const restore = () => {
                const video = document.querySelector('video');
                if (video && video.readyState > 0 && Number.isFinite(video.duration)) {
                  video.currentTime = \(resume.time);
                  if (\(shouldPlay)) video.play().catch(() => {});
                  return;
                }
                if (++tries < 40) setTimeout(restore, 250);
              };
              restore();
            })()
            """
            w.evaluateJavaScript(js, completionHandler: nil)
        }
        if isInternal(w) { injectBridgeState(into: w) }
        else if let u = w.url?.absoluteString {
            let isPrivateTab = tabs.first(where: { $0.webView === w })?.isPrivate ?? false
            if !isPrivateTab {
                Store.shared.addHistory(url: u, title: (w.title?.isEmpty == false ? w.title! : u))
            }
        }
    }
    func webView(_ w: WKWebView, didStartProvisionalNavigation n: WKNavigation!) {
        gameMouseMode.stopIf(using: w)
        if current?.webView === w {
            removeWebAppOffer()
            updateLoadBar(for: w)
        }
    }
    func webView(_ w: WKWebView, didFailProvisionalNavigation n: WKNavigation!, withError error: Error) {
        finishInitialPageLoading(w, navigation: n, animated: false)
        displayNavigationWebViews.remove(ObjectIdentifier(w))
        print("Breeze Navigation didFailProvisionalNavigation: \(error.localizedDescription) (URL: \(w.url?.absoluteString ?? "none"))")
        if fellBackToPlainHTTP(for: w, error: error) { return }
        if !isIgnorableNavigationFailure(error) {
            finishStartupNavigationIfNeeded(w)
        }
        showLoadFailureIfNeeded(for: w, error: error)
        if current?.webView === w { hideLoadBar(animated: false) }
        syncChrome()
    }
    func webView(_ w: WKWebView, didFail n: WKNavigation!, withError error: Error) {
        finishInitialPageLoading(w, navigation: n, animated: false)
        displayNavigationWebViews.remove(ObjectIdentifier(w))
        print("Breeze Navigation didFail: \(error.localizedDescription) (URL: \(w.url?.absoluteString ?? "none"))")
        if !isIgnorableNavigationFailure(error) {
            finishStartupNavigationIfNeeded(w)
        }
        showLoadFailureIfNeeded(for: w, error: error)
        if current?.webView === w { hideLoadBar(animated: false) }
        syncChrome()
    }
    private func isIgnorableNavigationFailure(_ error: Error) -> Bool {
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain &&
            [NSURLErrorCancelled, NSURLErrorUserCancelledAuthentication].contains(ns.code) {
            return true
        }
        // Policy/redirect interruptions can be followed by a valid main-frame
        // request. Keep the startup cover in place for that replacement load.
        return ns.domain == "WebKitErrorDomain" && ns.code == 102
    }
    /// An https upgrade we performed failed to connect: the host really is
    /// http-only, so retry the original address and stop upgrading that host.
    private func fellBackToPlainHTTP(for w: WKWebView, error: Error) -> Bool {
        let key = ObjectIdentifier(w)
        guard let pending = pendingHTTPSUpgrades[key] else { return false }
        let ns = error as NSError
        guard ns.domain == NSURLErrorDomain,
              ![NSURLErrorCancelled, NSURLErrorUserCancelledAuthentication].contains(ns.code) else { return false }
        let failing = (ns.userInfo[NSURLErrorFailingURLErrorKey] as? URL)?.absoluteString
        guard failing == nil || failing == pending.https.absoluteString else { return false }
        pendingHTTPSUpgrades[key] = nil
        cancelHTTPSUpgradeWatchdog(for: w)
        // Do NOT quietly drop back to http. The secure version genuinely isn't
        // there, and silently serving the unencrypted page is a decision the user
        // should make, not one Breeze should make for them. Show the interstitial;
        // its "Load anyway" button is what allows http for this host.
        showInsecureSiteNotice(for: w, httpURL: pending.http)
        return true
    }

    /// Give an https upgrade a bounded amount of time to produce something. Some
    /// http-only hosts accept the TLS connection and then never reply, so WebKit
    /// sits on the request for its full timeout and the user watches a blank page
    /// for a minute — which is what "the link just loads nothing" felt like. If
    /// nothing has committed by the deadline, stop and show the notice, which lets
    /// the user retry https or accept plain http instead of waiting blindly.
    private func armHTTPSUpgradeWatchdog(for w: WKWebView) {
        let key = ObjectIdentifier(w)
        cancelHTTPSUpgradeWatchdog(for: w)
        let work = DispatchWorkItem { [weak self, weak w] in
            guard let self, let w else { return }
            self.httpsUpgradeWatchdogs[key] = nil
            // Still pending means the upgraded load never committed.
            guard let pending = self.pendingHTTPSUpgrades[key] else { return }
            self.pendingHTTPSUpgrades[key] = nil
            w.stopLoading()
            self.showInsecureSiteNotice(for: w, httpURL: pending.http, timedOut: true)
        }
        httpsUpgradeWatchdogs[key] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: work)
    }

    private func cancelHTTPSUpgradeWatchdog(for w: WKWebView) {
        let key = ObjectIdentifier(w)
        httpsUpgradeWatchdogs[key]?.cancel()
        httpsUpgradeWatchdogs[key] = nil
    }

    /// URL scheme behind the insecure-site interstitial's "Load anyway" button.
    static let allowHTTPScheme = "breeze-allow-http"

    /// `breeze-allow-http://example.com/path` → `http://example.com/path`.
    static func plainHTTPURL(fromAllowScheme url: URL) -> URL? {
        guard var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        comps.scheme = "http"
        return comps.url
    }

    /// Shown when Breeze's automatic https upgrade fails because the host serves
    /// no secure version at all. Offers the plain-http address as a deliberate,
    /// clearly-labelled choice instead of loading it silently.
    func showInsecureSiteNotice(for w: WKWebView, httpURL: URL, timedOut: Bool = false) {
        BreezeSounds.shared.play(.error)
        var allowComps = URLComponents(url: httpURL, resolvingAgainstBaseURL: false)
        allowComps?.scheme = BrowserController.allowHTTPScheme
        let allowURL = (allowComps?.url?.absoluteString ?? httpURL.absoluteString).jsEscaped
        let host = (httpURL.host ?? httpURL.absoluteString).htmlEscaped
        let escapedURL = httpURL.absoluteString.htmlEscaped
        var httpsComps = URLComponents(url: httpURL, resolvingAgainstBaseURL: false)
        httpsComps?.scheme = "https"
        let retryHTTPS = (httpsComps?.url?.absoluteString ?? "").jsEscaped
        let explanation = timedOut
            ? "<strong>\(host)</strong> didn't answer on a secure (https) connection, so Breeze stopped waiting. It most likely serves http only — anything you send over that travels unencrypted and can be read or altered on the way."
            : "<strong>\(host)</strong> has no secure (https) version, so Breeze couldn't upgrade it. Anything you send here travels unencrypted and can be read or altered on the way."
        let retryButton = retryHTTPS.isEmpty ? "" :
            "<button class=\"btn secondary\" onclick=\"location.href='\(retryHTTPS)'\">Try https again</button>"
        let html = """
        <!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
        <title>This site isn't secure</title>
        <style>
        :root{color-scheme:light dark;font-family:-apple-system,BlinkMacSystemFont,"SF Pro Display","Segoe UI",sans-serif;background:#eef8f8;color:#10252a}
        body{margin:0;min-height:100vh;display:grid;place-items:center;background:radial-gradient(circle at 25% 12%,rgba(94,211,223,.32),transparent 34%),linear-gradient(145deg,#eef8f8,#dcebed)}
        main{width:min(560px,calc(100vw - 44px));padding:34px;border-radius:24px;background:rgba(255,255,255,.72);box-shadow:0 24px 70px rgba(15,45,52,.18);backdrop-filter:blur(22px);border:1px solid rgba(255,255,255,.68)}
        h1{font-size:32px;line-height:1.05;margin:0 0 12px;font-weight:800}p{font-size:15px;line-height:1.45;margin:0 0 18px;color:rgba(16,37,42,.72)}
        .url{font:13px ui-monospace,SFMono-Regular,Menlo,monospace;padding:12px 14px;border-radius:14px;background:rgba(16,37,42,.07);overflow-wrap:anywhere;color:rgba(16,37,42,.82)}
        .actions{display:flex;gap:10px;flex-wrap:wrap;margin-top:22px}.btn{appearance:none;border:0;border-radius:999px;padding:10px 16px;font-weight:700;background:#2d9aac;color:white;text-decoration:none;cursor:pointer}.secondary{background:rgba(16,37,42,.10);color:#10252a}
        @media (prefers-color-scheme:dark){:root{background:#14252b;color:#f7fbfb}body{background:radial-gradient(circle at 25% 12%,rgba(94,211,223,.20),transparent 34%),linear-gradient(145deg,#14252b,#0f1c21)}main{background:rgba(20,30,35,.78);border-color:rgba(255,255,255,.10);box-shadow:0 24px 70px rgba(0,0,0,.34)}p,.url{color:rgba(247,251,251,.72)}.url{background:rgba(255,255,255,.08)}.secondary{background:rgba(255,255,255,.12);color:#f7fbfb}}
        </style></head><body><main><h1>This site isn't secure.</h1>
        <p>\(explanation)</p>
        <div class="url">\(escapedURL)</div>
        <div class="actions"><button class="btn secondary" onclick="history.back()">Go back</button>\(retryButton)<button class="btn" onclick="location.href='\(allowURL)'">Load anyway</button></div>
        </main></body></html>
        """
        // Base the notice on the address the user actually asked for, so the URL
        // bar keeps showing it (about:blank made the tab look like it went nowhere)
        // and "Go back" has somewhere to return to.
        w.loadHTMLString(html, baseURL: httpURL)
    }

    func showLoadFailureIfNeeded(for w: WKWebView, error: Error) {
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain && [NSURLErrorCancelled, NSURLErrorUserCancelledAuthentication].contains(ns.code) { return }
        // WebKit reports policy/redirect interruptions as navigation failures even when
        // a reload or follow-up main-frame load can proceed normally.
        if ns.domain == "WebKitErrorDomain" && ns.code == 102 { return }
        guard let failing = (ns.userInfo[NSURLErrorFailingURLErrorKey] as? URL) ?? w.url else { return }
        // A navigation that was superseded or abandoned leaves the web view still
        // showing the page it already had. Sounding an error - and replacing that
        // page - for a load the user never saw is why typing the first character
        // of a tweet made an error noise: the composer kicks off a navigation that
        // is immediately dropped. Only report a failure that actually left the
        // user somewhere broken.
        if let showing = w.url, !showing.absoluteString.isEmpty, showing != failing { return }
        BreezeSounds.shared.play(.error)
        let escapedURL = failing.absoluteString.htmlEscaped
        let escapedMessage = error.localizedDescription.htmlEscaped
        let retryURL = failing.absoluteString.jsEscaped
        let html = """
        <!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
        <title>Page failed to load</title>
        <style>
        :root{color-scheme:light dark;font-family:-apple-system,BlinkMacSystemFont,"SF Pro Display","Segoe UI",sans-serif;background:#eef8f8;color:#10252a}
        body{margin:0;min-height:100vh;display:grid;place-items:center;background:radial-gradient(circle at 25% 12%,rgba(94,211,223,.32),transparent 34%),linear-gradient(145deg,#eef8f8,#dcebed)}
        main{width:min(560px,calc(100vw - 44px));padding:34px;border-radius:24px;background:rgba(255,255,255,.72);box-shadow:0 24px 70px rgba(15,45,52,.18);backdrop-filter:blur(22px);border:1px solid rgba(255,255,255,.68)}
        h1{font-size:32px;line-height:1.05;margin:0 0 12px;font-weight:800;letter-spacing:0}p{font-size:15px;line-height:1.45;margin:0 0 18px;color:rgba(16,37,42,.72)}
        .url{font:13px ui-monospace,SFMono-Regular,Menlo,monospace;padding:12px 14px;border-radius:14px;background:rgba(16,37,42,.07);overflow-wrap:anywhere;color:rgba(16,37,42,.82)}
        .actions{display:flex;gap:10px;flex-wrap:wrap;margin-top:22px}.btn{appearance:none;border:0;border-radius:999px;padding:10px 16px;font-weight:700;background:#2d9aac;color:white;text-decoration:none;cursor:pointer}.secondary{background:rgba(16,37,42,.10);color:#10252a}
        ul{margin:18px 0 0;padding-left:19px;color:rgba(16,37,42,.72);font-size:14px;line-height:1.55}
        @media (prefers-color-scheme:dark){:root{background:#14252b;color:#f7fbfb}body{background:radial-gradient(circle at 25% 12%,rgba(94,211,223,.20),transparent 34%),linear-gradient(145deg,#14252b,#0f1c21)}main{background:rgba(20,30,35,.78);border-color:rgba(255,255,255,.10);box-shadow:0 24px 70px rgba(0,0,0,.34)}p,.url,ul{color:rgba(247,251,251,.72)}.url{background:rgba(255,255,255,.08)}.secondary{background:rgba(255,255,255,.12);color:#f7fbfb}}
        </style></head><body><main><h1>This page couldn't load.</h1><p>\(escapedMessage)</p><div class="url">\(escapedURL)</div><div class="actions"><button class="btn" onclick="location.href='\(retryURL)'">Try again</button><button class="btn secondary" onclick="history.back()">Go back</button></div><ul><li>Check the address for typos.</li><li>Try again after a moment if the site is busy.</li><li>If this is a login or app page, try again after site compatibility updates finish.</li></ul></main></body></html>
        """
        w.loadHTMLString(html, baseURL: failing.deletingLastPathComponent())
    }
    func webView(_ w: WKWebView, didCommit n: WKNavigation!) {
        finishInitialPageLoadingAfterPaint(w, navigation: n)
        displayNavigationWebViews.remove(ObjectIdentifier(w))
        pendingHTTPSUpgrades[ObjectIdentifier(w)] = nil
        cancelHTTPSUpgradeWatchdog(for: w)
        w.magnification = tabs.first(where: { $0.webView === w })?.pageZoom ?? 1.0
        if let tab = tabs.first(where: { $0.webView === w }),
           popupDownloadCandidates.contains(tab.id),
           let url = w.url,
           url.scheme?.lowercased() != "about" {
            popupDownloadCandidates.remove(tab.id)
        }
        syncChrome()
        if isInternal(w) { injectBridgeState(into: w) }
    }
    func webView(_ w: WKWebView, createWebViewWith cfg: WKWebViewConfiguration,
                 for a: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let t = tabs.first(where: { $0.webView === w }), blockedPopups.contains(t.id) { return nil }
        if let url = a.request.url, a.shouldPerformDownload {
                startExplicitDownload(url, in: w)
                return nil
        }
        
        cfg.websiteDataStore = w.configuration.websiteDataStore
        let isPrivateTab = tabs.first(where: { $0.webView === w })?.isPrivate ?? false
        
        let t = Tab(configuration: cfg, isPrivate: isPrivateTab)
        t.isNewTab = false
        wire(t)
        popupDownloadCandidates.insert(t.id)
        BreezeSounds.shared.play(.newTab)
        
        tabs.append(t)
        active = tabs.count - 1
        showActive()
        refreshSidebar()
        NotificationCenter.default.post(name: BrowserController.didUpdateState, object: nil)
        
        return t.webView
    }
    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping ([URL]?) -> Void) {
        // On macOS 27, WebKit can briefly make one of its remote text-input
        // windows key while a file input is clicked. Attaching an NSOpenPanel
        // sheet to that helper window makes AppKit reattach its NSRemoteView and
        // abort (seen when opening YouTube Studio's upload picker). Resign the
        // WebKit editor first, then always present from this controller's stable
        // Breeze window rather than NSApp.keyWindow.
        guard !isClosing, webView.window === window,
              tabs.contains(where: { $0.webView === webView }) else {
            completionHandler(nil)
            return
        }
        resignWebContentIfNeeded(webView)
        let openPanel = NSOpenPanel()
        openPanel.canChooseFiles = true
        openPanel.canChooseDirectories = parameters.allowsDirectories
        openPanel.allowsMultipleSelection = parameters.allowsMultipleSelection

        // Let the remote input view complete its teardown before AppKit orders
        // the sheet on screen. The completion remains one-shot for WebKit.
        DispatchQueue.main.async { [weak self, weak webView] in
            guard let self, let webView, !self.isClosing,
                  webView.window === self.window,
                  self.tabs.contains(where: { $0.webView === webView }) else {
                completionHandler(nil)
                return
            }
            openPanel.beginSheetModal(for: self.window) { response in
                completionHandler(response == .OK ? openPanel.urls : nil)
            }
        }
    }
    func webViewDidClose(_ webView: WKWebView) {
        if let t = tabs.first(where: { $0.webView === webView }) {
            closeTab(t)
        }
    }
}

extension BrowserController: AddressSuggestionsDelegate {
    func didSelectSuggestion(_ url: String) {
        navigate(url)
    }
    
    func textChanged(to text: String) {
        if let f = window.firstResponder as? NSTextView, let tf = f.delegate as? NSTextField {
            tf.stringValue = text
        }
    }
    
    // MARK: - NSTextFieldDelegate

    func controlTextDidBeginEditing(_ obj: Notification) {
        guard let field = obj.object as? NSTextField, field === address else { return }
        if current?.isNewTab == true {
            window.makeFirstResponder(newTab.field)
            return
        }
        // Edit at full opacity — drop the dimmed-slug styling while typing.
        field.textColor = Theme.shared.palette.text
        field.stringValue = field.stringValue
    }

    func controlTextDidChange(_ obj: Notification) {
        guard let field = obj.object as? NSTextField else { return }
        if field === findField {
            findLastTerm = ""
            findOrdinal = 0
            performFind(backwards: false)
            return
        }
        guard field === address || field === newTab.field else { return }
        if field === newTab.field { newTab.updateFieldHeight() }
        if suggestionsPopover.isInternalUpdate { return }
        
        let q = field.stringValue.lowercased()
        if q.isEmpty {
            suggestionsPopover.hide()
            return
        }

        var items: [SuggestionItem] = []
        
        let bms = Store.shared.bookmarks.filter { 
            let t = ($0["title"] as? String ?? "").lowercased()
            let u = ($0["url"] as? String ?? "").lowercased()
            return t.contains(q) || u.contains(q)
        }.prefix(3)
        for b in bms { items.append(SuggestionItem(title: b["title"] as? String ?? "", url: b["url"] as? String ?? "", type: .bookmark)) }
        
        let hist = Store.shared.history.filter {
            let t = ($0["title"] as? String ?? "").lowercased()
            let u = ($0["url"] as? String ?? "").lowercased()
            return t.contains(q) || u.contains(q)
        }.prefix(7)
        
        var seen = Set(items.map { $0.url })
        for h in hist {
            let u = h["url"] as? String ?? ""
            if !seen.contains(u) {
                items.append(SuggestionItem(title: h["title"] as? String ?? "", url: u, type: .history))
                seen.insert(u)
            }
        }
        
        if items.isEmpty {
            suggestionsPopover.hide()
        } else {
            let edge: NSRectEdge = field === newTab.field ? .maxY : .minY
            suggestionsPopover.show(relativeTo: field, items: items, preferredEdge: edge)
        }
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard let field = obj.object as? NSTextField, field === address else { return }
        if let movement = obj.userInfo?["NSTextMovement"] as? NSNumber,
           movement.intValue == 0x10 {
            let isCmd = NSApp.currentEvent?.modifierFlags.contains(.command) ?? false
            queueAddressSubmission(field.stringValue, isCmdEnter: isCmd)
        } else {
            field.attributedStringValue = styledAddress(field.stringValue)
        }
    }

    private func isFieldSubmitCommand(_ selector: Selector) -> Bool {
        selector == #selector(NSResponder.insertNewline(_:)) ||
            selector == NSSelectorFromString("insertNewlineIgnoringFieldEditor:") ||
            selector == NSSelectorFromString("insertLineBreak:")
    }
    
    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if control === findField {
            if isFieldSubmitCommand(commandSelector) {
                findNextMatch()
                return true
            } else if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                closeFindBar()
                return true
            }
        }
        let shiftSearch = isFieldSubmitCommand(commandSelector) &&
            SearchShortcut.usesSecondary(NSApp.currentEvent)
        if shiftSearch, !textView.hasMarkedText() {
            if control === leftPane.address || control === rightPane.address {
                let pane = control === leftPane.address ? leftPane : rightPane
                let text = textView.string
                let action = pane.onNavigate
                DispatchQueue.main.async { action?(text, true) }
                return true
            }
        }
        if control === address || control === newTab.field {
            if isFieldSubmitCommand(commandSelector), textView.hasMarkedText() { return false }
            if suggestionsPopover.isShown {
                if commandSelector == #selector(NSResponder.moveUp(_:)) {
                    suggestionsPopover.moveSelectionUp()
                    return true
                } else if commandSelector == #selector(NSResponder.moveDown(_:)) {
                    suggestionsPopover.moveSelectionDown()
                    return true
                } else if isFieldSubmitCommand(commandSelector) {
                    if shiftSearch {
                        submitField(control, textView: textView, useSecondary: true)
                        return true
                    }
                    if suggestionsPopover.triggerSelected() {
                        return true
                    }
                    submitField(control, textView: textView)
                    return true
                } else if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                    suggestionsPopover.hide()
                    return true
                }
            } else if isFieldSubmitCommand(commandSelector) {
                submitField(control, textView: textView, useSecondary: shiftSearch)
                return true
            }
        }
        return false
    }

    private func submitField(_ control: NSControl, textView: NSTextView, useSecondary: Bool = false) {
        guard let field = control as? NSTextField else { return }
        let text = textView.string
        let isCmd = NSApp.currentEvent?.modifierFlags.contains(.command) ?? false
        suggestionsPopover.hide()
        if field === address {
            queueAddressSubmission(text, isCmdEnter: isCmd, useSecondary: useSecondary)
            return
        }
        if field === newTab.field {
            field.stringValue = ""
            newTab.updateFieldHeight()
        }
        queueAddressSubmission(text, isCmdEnter: isCmd, useSecondary: useSecondary)
    }
}
