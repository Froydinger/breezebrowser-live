import AppKit
import CoreGraphics
import WebKit

/// Deliberate native game integration, NOT the DOM Pointer Lock API.
/// No website can request native capture. Only an explicit native menu or
/// keyboard action can initiate a session; a cooperating public game must ACK.
enum GameMouseRoute {
    static let origins: [String:String] = [
        "/play/highwire/": "https://highwire-chicago.froydinger.chatgpt.site",
        "/play/lincoln-mall/": "https://the-dead-mall-lincoln-matteson.froydinger.chatgpt.site",
        "/play/blackwater-switchyard/": "https://blackwater-switchyard.froydinger.chatgpt.site",
        "/play/dock-13/": "https://dock13-neon-rain.froydinger.chatgpt.site",
        "/play/underroot/": "https://underroot-first-rain.froydinger.chatgpt.site",
        "/play/last-train-home/": "https://last-train-home.froydinger.chatgpt.site",
        "/play/jakecraft/": "https://jakecraft.froydinger.chatgpt.site"
    ]
    static func path(_ url: URL?) -> String? {
        guard let url, let c = URLComponents(url: url, resolvingAgainstBaseURL: false),
              c.scheme == "https", c.host == "jgames.live",
              c.port == nil || c.port == 443, c.user == nil, c.password == nil,
              c.query == nil, c.fragment == nil,
              origins[c.percentEncodedPath] != nil else { return nil }
        return c.percentEncodedPath
    }
    static func permitsAutomaticClick(_ path: String?) -> Bool { path.map { origins[$0] != nil } ?? false }
    static func permitsSecondaryClick(_ path: String?) -> Bool {
        // This game consumes its own right-click view control. The native menu
        // tracking observer remains the unconditional emergency release.
        ["/play/blackwater-switchyard/", "/play/dock-13/", "/play/last-train-home/", "/play/jakecraft/"].contains(path ?? "")
    }
    static func quartzPoint(_ appKitPoint: CGPoint, primaryTop: CGFloat) -> CGPoint {
        CGPoint(x: appKitPoint.x, y: primaryTop - appKitPoint.y)
    }
    static func validDelta(_ x: Double, _ y: Double) -> Bool {
        x.isFinite && y.isFinite && abs(x) < 550 && abs(y) < 550
    }
}

private final class GameMouseNotice: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.85).cgColor
        layer?.cornerRadius = 9
        let label = NSTextField(labelWithString: "GAME MOUSE MODE  ·  Esc to release")
        label.font = .systemFont(ofSize: 11, weight: .semibold)
        label.textColor = .white
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6)
        ])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) unsupported") }
}

/// Window-owned controller. All methods are called on AppKit's main thread.
/// The cursor APIs are never called as a result of a page message or navigation.
final class GameMouseMode {
    private weak var window: NSWindow?
    private weak var webView: WKWebView?
    private let selectedView: () -> WKWebView?
    private var session: UUID?
    private var pendingClick: UUID?
    private var route: String?
    private var monitor: Any?
    private var observers: [NSObjectProtocol] = []
    private var timer: Timer?
    private var deadline: DispatchWorkItem?
    private var inFlight = false
    private var pendingX = 0.0
    private var pendingY = 0.0
    private var cursorHidden = false
    private var disassociated = false
    private var cursorAnchor: CGPoint?
    private var oldAcceptsMoved: Bool?
    private var notice: GameMouseNotice?
    private var noticeTimer: DispatchWorkItem?
    private var lastCheck = Date.distantPast
    var enabledOrPending: Bool { session != nil }
    var capturing: Bool { disassociated && monitor != nil }

    init(window: NSWindow, selectedView: @escaping () -> WKWebView?) {
        self.window = window
        self.selectedView = selectedView
    }

    func supportsSelectedRoute() -> Bool { GameMouseRoute.path(selectedView()?.url) != nil }

    private func nativeFocused(_ view: WKWebView) -> Bool {
        guard NSApp.isActive, let window, window.isKeyWindow, window.isVisible,
              !window.isMiniaturized, window.attachedSheet == nil,
              selectedView() === view, view.window === window,
              let responder = window.firstResponder as? NSView,
              responder === view || responder.isDescendant(of: view),
              GameMouseRoute.path(view.url) == route else { return false }
        return true
    }

    private func pointerInside(_ view: WKWebView) -> Bool {
        guard let window else { return false }
        let point = window.convertPoint(fromScreen: NSEvent.mouseLocation)
        return view.bounds.contains(view.convert(point, from: nil))
    }

    /// A real AppKit click is the first half of automatic consent; the game
    /// must independently attest its trusted play-area click in the ACK.
    /// Never called from a script message handler.
    func observeNativeClick(_ event: NSEvent) {
        guard event.type == .leftMouseDown, !enabledOrPending, !disassociated,
              NSApp.isActive, let window, window.isKeyWindow, window.isVisible,
              window.attachedSheet == nil, event.window === window,
              let view = selectedView(), view.window === window,
              let path = GameMouseRoute.path(view.url), GameMouseRoute.permitsAutomaticClick(path),
              view.bounds.contains(view.convert(event.locationInWindow, from: nil)) else { return }
        let click = UUID()
        pendingClick = click
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.075) { [weak self, weak view] in
            guard let self, let view, self.pendingClick == click else { return }
            self.pendingClick = nil
            guard !self.enabledOrPending, !self.disassociated,
                  self.selectedView() === view, GameMouseRoute.path(view.url) == path else { return }
            self.beginCapture(view, path: path, automatic: true)
        }
    }

    /// Only called from native UI (never from any script message handler).
    func toggleFromNativeUI() {
        pendingClick = nil
        if enabledOrPending || disassociated { stop(); return }
        guard let view = selectedView(), let path = GameMouseRoute.path(view.url) else { return }
        beginCapture(view, path: path, automatic: false)
    }

    private func beginCapture(_ view: WKWebView, path: String, automatic: Bool) {
        route = path
        guard nativeFocused(view), pointerInside(view) else {
            route = nil
            if !automatic { presentNotice("Click the game, place the pointer over its playing area, then press Control–Shift–M.") }
            return
        }
        webView = view
        let token = UUID()
        session = token
        installLifecycleObservers()
        call("begin", token: token, gesture: automatic, timeout: 1.0) { [weak self, weak view] ok in
            guard let self, self.session == token, let view else { return }
            guard ok, self.nativeFocused(view), self.pointerInside(view) else {
                if !automatic { NSLog("Breeze Game Mouse Mode: game acknowledgment/focus denied") }
                self.stop()
                if !automatic { self.presentNotice("This game has not confirmed native mouse mode. Start playing and try again.") }
                return
            }
            guard self.startCapture(view) else {
                NSLog("Breeze Game Mouse Mode: OS capture did not start")
                self.stop()
                if !automatic { self.presentNotice("macOS did not allow native game mouse mode. The normal cursor is unchanged.") }
                return
            }
            NSLog("Breeze Game Mouse Mode: active; native gesture=%@", automatic ? "click" : "manual")
        }
    }

    /// Rechecked before every input and by app/window lifecycle hooks.
    func validateFocus() {
        guard enabledOrPending else { return }
        guard let view = webView, nativeFocused(view) else { stop(); return }
    }
    func stopIf(using view: WKWebView) {
        if webView === view { stop() }
    }

    private func installLifecycleObservers() {
        guard let window else { return }
        let center = NotificationCenter.default
        for name in [NSWindow.didResignKeyNotification, NSWindow.willCloseNotification,
                     NSWindow.didMiniaturizeNotification, NSWindow.willEnterFullScreenNotification,
                     NSWindow.willExitFullScreenNotification] {
            observers.append(center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in self?.stop() })
        }
        for name in [NSApplication.willResignActiveNotification, NSApplication.willTerminateNotification,
                     NSMenu.didBeginTrackingNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in self?.stop() })
        }
    }

    private func maintainCursorAnchor(_ view: WKWebView) -> Bool {
        guard disassociated, nativeFocused(view), let anchor = cursorAnchor,
              let window, let primary = NSScreen.screens.first else { return false }
        // Keep the cursor at the original play-area point. A relative capture
        // session cannot leak out to browser chrome; no global event tap.
        let local = view.convert(window.convertPoint(fromScreen: anchor), from: nil)
        guard view.bounds.contains(local) else { return false }
        let actual = NSEvent.mouseLocation
        guard hypot(actual.x-anchor.x, actual.y-anchor.y) > 1 else { return true }
        return CGWarpMouseCursorPosition(GameMouseRoute.quartzPoint(anchor, primaryTop: primary.frame.maxY)) == .success
    }

    private func startCapture(_ view: WKWebView) -> Bool {
        guard let window, nativeFocused(view), pointerInside(view), monitor == nil,
              !disassociated else { return false }
        // Supported foreground relative mouse input. Never request accessibility
        // or input-monitoring permissions; never install a global event tap.
        let anchor = NSEvent.mouseLocation
        guard CGAssociateMouseAndMouseCursorPosition(0) == .success else { return false }
        disassociated = true
        cursorAnchor = anchor
        guard maintainCursorAnchor(view) else { return false }
        NSCursor.hide()
        cursorHidden = true
        oldAcceptsMoved = window.acceptsMouseMovedEvents
        window.acceptsMouseMovedEvents = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged,
            .rightMouseDragged, .otherMouseDragged, .keyDown, .flagsChanged, .leftMouseDown,
            .rightMouseDown, .otherMouseDown, .scrollWheel]) { [weak self, weak view] event in
            guard let self, let view, self.capturing else { return event }
            guard self.nativeFocused(view) else { self.stop(); return event }
            let isMove = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged].contains(event.type)
            // During an explicit active capture the cursor must remain in the
            // game view, even if AppKit initially routes a move outside it.
            // Never intercept clicks/keys addressed to other windows.
            guard isMove || event.window === window else { self.stop(); return event }
            if event.type == .keyDown {
                if event.keyCode == 53 || event.modifierFlags.contains(.command) {
                    self.stop()
                }
                return event // Escape also reaches game normally to pause.
            }
            if event.type == .flagsChanged && event.modifierFlags.contains(.command) {
                self.stop(); return event
            }
            switch event.type {
            case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
                guard self.maintainCursorAnchor(view) else { self.stop(); return event }
                let x = Double(event.deltaX), y = Double(event.deltaY)
                guard GameMouseRoute.validDelta(x,y) else { return nil }
                self.pendingX = max(-1000, min(1000, self.pendingX + x))
                self.pendingY = max(-1000, min(1000, self.pendingY + y))
                return nil // Consume only local relative movement for this explicit session.
            case .rightMouseDown:
                if !GameMouseRoute.permitsSecondaryClick(self.route) { self.stop() }
                return event // The verified game handles secondary click; native menus still release capture.
            default:
                return event
            }
        }
        guard monitor != nil else { return false }
        let hud = GameMouseNotice()
        hud.translatesAutoresizingMaskIntoConstraints = false
        if let host = view.superview {
            host.addSubview(hud, positioned: .above, relativeTo: view)
            NSLayoutConstraint.activate([hud.centerXAnchor.constraint(equalTo: view.centerXAnchor),
                                         hud.topAnchor.constraint(equalTo: view.topAnchor, constant: 8)])
            notice = hud
            let activeToken = session
            let hide = DispatchWorkItem { [weak self, weak hud] in
                guard let self, let hud, self.session == activeToken, self.notice === hud else { return }
                self.noticeTimer = nil
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.18
                    hud.animator().alphaValue = 0
                } completionHandler: { [weak self, weak hud] in
                    guard let self, let hud, self.session == activeToken, self.notice === hud else { return }
                    hud.removeFromSuperview()
                    self.notice = nil
                }
            }
            noticeTimer = hide
            DispatchQueue.main.asyncAfter(deadline: .now() + 15, execute: hide)
        }
        lastCheck = .distantPast
        // Active-only coalescing, at most one JS call in flight. No idle animation
        // or polling outside Game Mouse Mode.
        let tick = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(tick, forMode: .common)
        timer = tick
        return true
    }

    private func tick() {
        guard let token = session, let view = webView, capturing, nativeFocused(view) else { stop(); return }
        guard maintainCursorAnchor(view) else { stop(); return }
        guard !inFlight else { return }
        if Date().timeIntervalSince(lastCheck) >= 0.1 {
            lastCheck = Date()
            call("check", token: token, timeout: 0.5) { [weak self] ok in if !ok { self?.stop() } }
        } else if pendingX != 0 || pendingY != 0 {
            let x = pendingX, y = pendingY
            pendingX = 0; pendingY = 0
            call("receive", token: token, x: x, y: y, timeout: 0.5) { [weak self] ok in if !ok { self?.stop() } }
        }
    }

    private func call(_ method: String, token: UUID, x: Double = 0, y: Double = 0, gesture: Bool = false,
                      timeout: TimeInterval, completed: @escaping (Bool) -> Void) {
        guard session == token, let view = webView, let route, !inFlight,
              nativeFocused(view) else { completed(false); return }
        inFlight = true
        let watchdog = DispatchWorkItem { [weak self] in
            guard let self, self.session == token else { return }
            self.inFlight = false
            completed(false)
        }
        deadline = watchdog
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: watchdog)
        let script = """
        if (location.origin !== 'https://jgames.live' || location.pathname !== route ||
            location.search || location.hash || !document.hasFocus() || document.visibilityState !== 'visible') return false;
        const api = globalThis.jgamesNativeCameraV1;
        if (!api) return false;
        if (method === 'begin' && gesture) {
            // A cached v1-only launcher must never silently downgrade consent.
            if (typeof api.beginAutomatic !== 'function') return false;
            return (await api.beginAutomatic(token)) === true;
        }
        if (typeof api[method] !== 'function') return false;
        return (await (method === 'receive' ? api.receive(token, dx, dy) : api[method](token))) === true;
        """
        view.callAsyncJavaScript(script, arguments: ["route":route, "method":method,
            "token":token.uuidString, "dx":x, "dy":y, "gesture":gesture], in: nil, in: .page) { [weak self] result in
            guard let self, self.session == token, self.inFlight,
                  self.deadline === watchdog else { return }
            watchdog.cancel()
            self.deadline = nil
            self.inFlight = false
            let ok = (try? result.get()) as? Bool == true
            completed(ok)
        }
    }

    /// Native teardown precedes all asynchronous web notification. Idempotent;
    /// the app never hides a cursor without balancing its own hide again.
    func stop() {
        pendingClick = nil
        let oldSession = session, oldRoute = route, oldView = webView
        session = nil; route = nil; webView = nil
        deadline?.cancel(); deadline = nil; inFlight = false
        timer?.invalidate(); timer = nil
        if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
        if disassociated {
            let restored = CGAssociateMouseAndMouseCursorPosition(1)
            disassociated = restored != .success
            if disassociated {
                // Retry once synchronously; an error is not silently ignored.
                disassociated = CGAssociateMouseAndMouseCursorPosition(1) != .success
                if disassociated { NSLog("Breeze Game Mouse Mode: macOS cursor association restoration failed") }
            }
        }
        cursorAnchor = nil
        if cursorHidden { NSCursor.unhide(); cursorHidden = false }
        if let oldAcceptsMoved { window?.acceptsMouseMovedEvents = oldAcceptsMoved }
        oldAcceptsMoved = nil
        noticeTimer?.cancel(); noticeTimer = nil
        notice?.removeFromSuperview(); notice = nil
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        pendingX = 0; pendingY = 0
        if let oldSession, let oldRoute, let oldView, GameMouseRoute.path(oldView.url) == oldRoute {
            oldView.callAsyncJavaScript("""
              if(location.origin==='https://jgames.live' && location.pathname===route && !location.search && !location.hash)
                  globalThis.jgamesNativeCameraV1?.end(token);
              """, arguments:["route":oldRoute,"token":oldSession.uuidString], in:nil, in:.page, completionHandler:nil)
        }
    }

    private func presentNotice(_ message: String) {
        guard let window, NSApp.isActive, window.isKeyWindow else { return }
        let alert = NSAlert()
        alert.messageText = "Game Mouse Mode"
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        alert.beginSheetModal(for: window)
    }
}
