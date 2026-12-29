import Foundation

// Isolated prototype, not wired to Breeze or any live game. This is a distinct
// native input contract and makes no changes to the DOM Pointer Lock API.
struct GameMouseModeGate {
    struct Focus: Equatable {
        var activeApp = true
        var keyWindow = true
        var selectedTab = true
        var focusedDocument = true
        var focusedApprovedFrame = true
    }
    private(set) var active = false
    private(set) var token: UUID?
    private(set) var approvedURL: URL?
    private(set) var pendingX = 0.0
    private(set) var pendingY = 0.0

    static func approved(_ url: URL) -> Bool {
        guard let c = URLComponents(url: url, resolvingAgainstBaseURL: false),
              c.scheme == "https", c.host == "jgames.live",
              c.port == nil || c.port == 443,
              c.user == nil, c.password == nil,
              c.query == nil, c.fragment == nil else { return false }
        // Prototype intentionally gates to ONE public gameplay path; expand only
        // after each approved game implements/validates the versioned contract.
        return c.percentEncodedPath == "/play/highwire/"
    }

    static func permits(_ focus: Focus) -> Bool {
        focus.activeApp && focus.keyWindow && focus.selectedTab &&
        focus.focusedDocument && focus.focusedApprovedFrame
    }

    mutating func optIn(nativeUserGesture: Bool, url: URL, focus: Focus, expectedToken: UUID, acknowledgedToken: UUID) -> Bool {
        guard !active, nativeUserGesture, Self.approved(url), Self.permits(focus),
              acknowledgedToken == expectedToken else { return false }
        active = true
        approvedURL = url
        token = expectedToken
        return true
    }

    mutating func receive(dx: Double, dy: Double, url: URL?, focus: Focus) -> Bool {
        guard active else { return false }
        guard let url, Self.approved(url), approvedURL == url, Self.permits(focus) else {
            stop()
            return false
        }
        guard dx.isFinite, dy.isFinite, abs(dx) < 550, abs(dy) < 550 else { return false }
        pendingX = max(-1000, min(1000, pendingX + dx))
        pendingY = max(-1000, min(1000, pendingY + dy))
        return true
    }

    mutating func drain() -> (Double, Double)? {
        guard active else { return nil }
        defer { pendingX = 0; pendingY = 0 }
        return (pendingX, pendingY)
    }

    mutating func stop() {
        active = false
        approvedURL = nil
        token = nil
        pendingX = 0
        pendingY = 0
    }
}
