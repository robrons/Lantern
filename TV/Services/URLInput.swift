import Foundation

enum URLInput {
    /// Whether the text is a web address rather than words to search for.
    static func looksLikeAddress(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme), url.host != nil {
            return true
        }
        return !trimmed.contains(" ") && (trimmed.contains(".") || trimmed.hasPrefix("localhost"))
    }

    /// Turns what someone typed into a URL: a full address, a bare domain, or a web search.
    static func resolve(_ text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        // Test-only: opens the mic test screen.
        if ["mic test", "mictest"].contains(trimmed.lowercased()) {
            return URL(string: "lantern://mictest")
        }

        if let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(),
           ["http", "https"].contains(scheme), url.host != nil {
            return url
        }

        if looksLikeAddress(trimmed), let url = URL(string: "https://" + trimmed), url.host != nil {
            return url
        }

        var components = URLComponents(string: "https://www.google.com/search")!
        components.queryItems = [URLQueryItem(name: "q", value: trimmed), URLQueryItem(name: "safe", value: "active")]
        return components.url
    }
}
