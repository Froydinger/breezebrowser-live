import Foundation

@main enum SearchProviderTests {
    static func main() {
        let query = "C++ & coffee? café #1 100% ☕️"
        for value in [nil, "", "spectra", "unknown"] as [String?] {
            precondition(SearchProvider(savedValue: value) == .google)
        }
        for provider in [SearchProvider.google, .duckduckgo, .bing, .brave, .chatgpt] {
            precondition(SearchProvider(savedValue: provider.rawValue) == provider)
            let url = provider.searchURL(query: query)
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
            precondition(items.first?.name == "q" && items.first?.value == query)
            precondition(url.absoluteString.contains("C%2B%2B"))
            precondition(!url.absoluteString.contains("spectra"))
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
        print("Search provider migration, direct routing, and query encoding passed.")
    }
}
