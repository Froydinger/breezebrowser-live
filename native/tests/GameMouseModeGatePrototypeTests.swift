import Foundation
@main enum GameMouseModeGatePrototypeTests {
    static func main() {
        let trusted = URL(string: "https://jgames.live/play/highwire/")!
        let token = UUID()
        let focus = GameMouseModeGate.Focus()
        var gate = GameMouseModeGate()
        for bad in [
            "http://jgames.live/play/highwire/", "https://evil.jgames.live/play/highwire/",
            "https://jgames.live.evil.net/play/highwire/", "https://jgames.live@evil.net/play/highwire/",
            "https://x@jgames.live/play/highwire/", "https://jgames.live:444/play/highwire/",
            "https://jgames.live/play/highwire/?next=evil", "https://jgames.live/play/highwire/#a",
            "https://jgames.live/play/../play/highwire/", "https://jgames.live/play/%68ighwire/",
            "https://jgames.live/", "https://jgames.live/play/last-train-home/"
        ] { precondition(!GameMouseModeGate.approved(URL(string: bad)!), bad) }
        precondition(!gate.optIn(nativeUserGesture: false, url: trusted, focus: focus,
                                 expectedToken: token, acknowledgedToken: token))
        precondition(!gate.optIn(nativeUserGesture: true, url: trusted, focus: focus,
                                 expectedToken: token, acknowledgedToken: UUID()))
        func start(_ f: GameMouseModeGate.Focus = focus) -> Bool {
            gate.optIn(nativeUserGesture: true, url: trusted, focus: f, expectedToken: token, acknowledgedToken: token)
        }
        for key in [\GameMouseModeGate.Focus.activeApp, \.keyWindow, \.selectedTab, \.focusedDocument, \.focusedApprovedFrame] {
            var inactive = focus
            inactive[keyPath:key] = false
            precondition(!start(inactive))
            precondition(start())
            precondition(gate.receive(dx: 1, dy: 2, url: trusted, focus: focus))
            precondition(!gate.receive(dx: 4, dy: 5, url: trusted, focus: inactive))
            precondition(!gate.active && gate.token == nil && gate.drain() == nil)
        }
        precondition(start())
        precondition(!gate.receive(dx: .infinity, dy: 0, url: trusted, focus: focus))
        precondition(!gate.receive(dx: .nan, dy: 0, url: trusted, focus: focus))
        precondition(!gate.receive(dx: 600, dy: 0, url: trusted, focus: focus))
        precondition(gate.receive(dx: 12, dy: -3, url: trusted, focus: focus))
        precondition(gate.receive(dx: 8, dy: 6, url: trusted, focus: focus))
        let d = gate.drain()!
        precondition(d.0 == 20 && d.1 == 3)
        gate.stop() // Escape, close or navigation must call this immediately.
        gate.stop()
        precondition(gate.token == nil && gate.drain() == nil)
        precondition(!gate.receive(dx: 1, dy: 2, url: trusted, focus: focus))
        precondition(start())
        precondition(!gate.receive(dx: 1, dy: 2, url: URL(string:"https://example.org"), focus: focus))
        precondition(!gate.active)
        print("PASS: strict origin/path, opt-in/ack, all focus gates, numeric validation, batching, teardown")
    }
}
