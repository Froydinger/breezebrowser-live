import Foundation

enum SearchProvider: String, CaseIterable {
    case google, duckduckgo, bing, brave, chatgpt, gemini, googleAIMode = "google-ai-mode"
    // Keep legacy `spectra` settings retired so this is a fresh opt-in.
    case spectraSearch = "spectra-search"

    // Missing/unknown secondary values must not silently opt a user into a new provider.
    static func secondary(savedValue: String?) -> Self? {
        guard let savedValue else { return nil }
        return Self(rawValue: savedValue.lowercased())
    }

    static func destination(for input: String, primary: Self, secondary: Self?, useSecondary: Bool) -> String? {
        let query = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return nil }
        if !useSecondary, let address = address(for: query) { return address }
        return (useSecondary ? secondary ?? primary : primary).searchURL(query: query).absoluteString
    }

    init(savedValue: String?) {
        self = Self(rawValue: savedValue?.lowercased() ?? "") ?? .google
    }

    var displayName: String {
        switch self {
        case .google: "Google"
        case .duckduckgo: "DuckDuckGo"
        case .bing: "Bing"
        case .brave: "Brave"
        case .chatgpt: "ChatGPT"
        case .gemini: "Gemini"
        case .googleAIMode: "Google AI Mode"
        case .spectraSearch: "Spectra Search"
        }
    }

    func searchURL(query: String) -> URL {
        let base: String
        switch self {
        case .google: base = "https://www.google.com/search"
        case .duckduckgo: base = "https://duckduckgo.com/"
        case .bing: base = "https://www.bing.com/search"
        case .brave: base = "https://search.brave.com/search"
        case .chatgpt: base = "https://chatgpt.com/"
        case .gemini: base = "https://gemini.google.com/app"
        case .googleAIMode: base = "https://www.google.com/search"
        case .spectraSearch: base = "https://spectrasearch.info/search"
        }
        var url = URLComponents(string: base)!
        url.queryItems = [URLQueryItem(name: "q", value: query)]
        if self == .chatgpt { url.queryItems?.append(URLQueryItem(name: "hints", value: "search")) }
        if self == .googleAIMode { url.queryItems?.append(URLQueryItem(name: "udm", value: "50")) }
        // A literal '+' is interpreted as a space by form-style query parsers.
        url.percentEncodedQuery = url.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return url.url!
    }

    // Keep actual addresses navigable, including bare domains and local development
    // URLs. Everything else is submitted to the selected web search provider.
    static func address(for text: String) -> String? {
        guard text.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else { return nil }
        if text == "about:blank" { return text }
        if text.contains("://") {
            guard let parts = URLComponents(string: text), let scheme = parts.scheme?.lowercased() else { return nil }
            if scheme == "breeze", parts.host != nil { return text }
            if scheme == "file", parts.path.hasPrefix("/") { return text }
            return ["http", "https"].contains(scheme) && parts.host?.isEmpty == false ? text : nil
        }
        guard let parts = URLComponents(string: "https://" + text), let host = parts.host,
              parts.user == nil, parts.password == nil else { return nil }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        let domain = labels.count > 1 && labels.allSatisfy { label in
            !label.isEmpty && label.first != "-" && label.last != "-" &&
                label.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || $0 == "-" }
        }
        return domain || host.lowercased() == "localhost" || host.hasPrefix("[") ? "https://" + text : nil
    }
}
