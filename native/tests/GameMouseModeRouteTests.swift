import Foundation
@main enum GameMouseModeRouteTests {
    static func main() {
        let paths = ["/play/highwire/","/play/lincoln-mall/","/play/blackwater-switchyard/","/play/dock-13/","/play/underroot/","/play/last-train-home/","/play/jakecraft/"]
        for path in paths {
            precondition(GameMouseRoute.path(URL(string:"https://jgames.live"+path)) == path)
            precondition(GameMouseRoute.path(URL(string:"https://jgames.live:443"+path)) == path)
            for host in ["http://jgames.live", "https://www.jgames.live", "https://jgames.live.evil.test", "https://jgames.live@evil.test", "https://user@jgames.live", "https://jgames.live:81"] {
                precondition(GameMouseRoute.path(URL(string:host+path)) == nil)
            }
            for suffix in ["?x=1","#x","index.html"] {
                precondition(GameMouseRoute.path(URL(string:"https://jgames.live"+path+suffix)) == nil)
            }
        }
        for path in ["/", "/play/parkday/", "/play/%68ighwire/", "/play/../play/highwire/"] { precondition(GameMouseRoute.path(URL(string:"https://jgames.live"+path)) == nil) }
        precondition(GameMouseRoute.path(nil) == nil)
        precondition(GameMouseRoute.validDelta(549, -549))
        for value in [Double.infinity, -.infinity, .nan, 550, -550] {
            precondition(!GameMouseRoute.validDelta(value, 0))
            precondition(!GameMouseRoute.validDelta(0, value))
        }
        precondition(GameMouseRoute.quartzPoint(CGPoint(x: -200, y: 900), primaryTop: 1000) == CGPoint(x: -200, y: 100))
        for route in paths { precondition(GameMouseRoute.permitsAutomaticClick(route)) }
        for route in ["/play/parkday/","/play/blackwater-switchyard/evil",nil] { precondition(!GameMouseRoute.permitsAutomaticClick(route)) }
        precondition(GameMouseRoute.permitsSecondaryClick("/play/blackwater-switchyard/"))
        precondition(!GameMouseRoute.permitsSecondaryClick("/play/highwire/"))
        precondition(!GameMouseRoute.permitsSecondaryClick(nil))
        print("PASS: production route allowlist, spoofed origins, query/fragment, delta bounds")
    }
}
