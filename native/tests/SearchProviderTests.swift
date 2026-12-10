import Foundation

@main enum SearchProviderTests {
    static func main() {
        let query = "C++ & coffee? café #1 100% ☕️"
        for value in [nil, "", "spectra", "unknown"] as [String?] {
            precondition(SearchProvider(savedValue: value) == .google)
        }
        for provider in SearchProvider.allCases {
            precondition(SearchProvider(savedValue: provider.rawValue) == provider)
            let url = provider.searchURL(query: query)
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
            precondition(items.first?.name == "q" && items.first?.value == query)
            precondition(url.absoluteString.contains("C%2B%2B"))
            if provider == .spectraSearch {
                precondition(url.scheme == "https" && url.host == "spectrasearch.info" && url.path == "/search")
                precondition(items.count == 1)
            } else {
                precondition(url.host != "spectrasearch.info")
            }
        }
        let chat = SearchProvider.chatgpt.searchURL(query: "weather")
        precondition(chat.absoluteString == "https://chatgpt.com/?q=weather&hints=search")
        precondition(SearchProvider.google.searchURL(query: "weather").absoluteString == "https://www.google.com/search?q=weather")
        for input in ["who won?", "/research plants", "example.com stocks", "C++", "javascript://example.com", "https://", "f..oo", "user@example.com"] {
            precondition(SearchProvider.address(for: input) == nil, input)
        }
        for (input, expected) in [("example.com/path", "https://example.com/path"), ("https://example.com/?q=x+y", "https://example.com/?q=x+y"),
                                  ("http://localhost:5173/test", "http://localhost:5173/test"), ("localhost:5173", "https://localhost:5173"),
                                  ("127.0.0.1:8080", "https://127.0.0.1:8080"), ("breeze://settings", "breeze://settings"), ("about:blank", "about:blank"), ("file:///tmp/example.html", "file:///tmp/example.html")] {
            precondition(SearchProvider.address(for: input) == expected, input)
        }
        for value in [nil, "", "off", "spectra", "unknown"] as [String?] {
            precondition(SearchProvider.secondary(savedValue: value) == nil)
        }
        for engine in SearchProvider.allCases {
            precondition(SearchProvider.secondary(savedValue: engine.rawValue.uppercased()) == engine)
        }
        let d = SearchProvider.destination(for:primary:secondary:useSecondary:)
        precondition(d("  example.com  ", .google, .chatgpt, false) == "https://example.com")
        precondition(d("  example.com  ", .google, .chatgpt, true) == "https://chatgpt.com/?q=example.com&hints=search")
        precondition(d("weather", .google, .chatgpt, false) == "https://www.google.com/search?q=weather")
        precondition(d("weather", .google, nil, true) == "https://www.google.com/search?q=weather")
        precondition(d("weather", .gemini, .duckduckgo, false) == "https://gemini.google.com/app?q=weather")
        precondition(d("weather", .gemini, .duckduckgo, true) == "https://duckduckgo.com/?q=weather")
        precondition(d("weather", .chatgpt, .bing, true) == "https://www.bing.com/search?q=weather")
        precondition(d("weather", .google, .googleAIMode, true) == "https://www.google.com/search?q=weather&udm=50")
        precondition(d("weather", .spectraSearch, .google, false) == "https://spectrasearch.info/search?q=weather")
        precondition(d("weather", .spectraSearch, .google, true) == "https://www.google.com/search?q=weather")
        precondition(d("example.com", .spectraSearch, nil, false) == "https://example.com")
        precondition(d("example.com", .google, .spectraSearch, true) == "https://spectrasearch.info/search?q=example.com")
        precondition(d("breeze://settings", .gemini, .bing, false) == "breeze://settings")
        precondition(d("  ", .google, .chatgpt, true) == nil)
        precondition(d("\t\n", .google, nil, false) == nil)
        print("Search migration, dual routing, URL navigation, and query encoding passed.")
    }
}
