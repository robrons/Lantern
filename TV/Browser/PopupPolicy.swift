import Foundation

/// Which windows a page may open. Sign-in windows and windows from the same site open; other
/// windows opened by scripts are mostly ads, so they're blocked until you ask for them (see
/// `BlockedPopup`).
enum PopupPolicy {
    /// Sites whose sign-in windows other sites open ("Sign in with Google", and so on).
    private static let signInHosts = [
        "accounts.google.com",
        "appleid.apple.com",
        "login.microsoftonline.com",
        "login.live.com",
        "github.com",
        "facebook.com",
        "auth.openai.com",
        "discord.com",
        "x.com",
        "twitter.com",
    ]

    static func allows(_ url: URL, openedFrom opener: URL?) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        if signInHosts.contains(where: { host == $0 || host.hasSuffix("." + $0) }) {
            return true
        }
        if looksLikeSignIn(url) { return true }
        guard let openerHost = opener?.host?.lowercased() else { return false }
        return siteName(host) == siteName(openerHost)
    }

    /// Many sites sign in through a service on another site (Firebase, Auth0, Okta, a company's
    /// own), which then goes on to Google or whoever you chose. There are too many to list, but
    /// they use a few standard kinds of address.
    private static func looksLikeSignIn(_ url: URL) -> Bool {
        // Firebase's sign-in page, which a site can serve from any address.
        if url.path.hasPrefix("/__/auth/") { return true }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let names = Set(items.map { $0.name.lowercased() })
        // OAuth and OpenID Connect, then SAML.
        return names.contains("client_id") && (names.contains("redirect_uri") || names.contains("response_type"))
            || names.contains("samlrequest")
    }

    /// The part of a host name a site owns: "chatgpt.com" for "auth.chatgpt.com", and
    /// "bbc.co.uk" for "www.bbc.co.uk".
    static func siteName(_ host: String) -> String {
        let labels = host.split(separator: ".")
        guard labels.count > 2 else { return host }
        let secondLevel = ["co", "com", "org", "net", "ac", "gov", "edu"]
        let keep = labels.last!.count == 2 && secondLevel.contains(String(labels[labels.count - 2])) ? 3 : 2
        return labels.suffix(keep).joined(separator: ".")
    }
}

/// Opens a window Lantern blocked when you click the same thing again. It has to lead to the same
/// site as before: pages that throw ads at every click tend to send each one somewhere new.
struct BlockedPopup {
    /// How long you have to click again.
    private static let offerLasts: TimeInterval = 15
    /// How long after a click a window still counts as that click's doing. Pages often ask their
    /// server something first.
    private static let clickCounts: TimeInterval = 10

    private var blocked: (site: String, time: Date)?
    private var lastClick: Date?
    /// The site your latest click may open a window to.
    private var allowedSite: String?

    /// `again` is whether the click is on the same thing as the one before.
    mutating func noteClick(again: Bool, at now: Date = Date()) {
        lastClick = now
        if again, let blocked, now.timeIntervalSince(blocked.time) < Self.offerLasts {
            allowedSite = blocked.site
        } else {
            blocked = nil
            allowedSite = nil
        }
    }

    /// Notes a blocked window. Returns whether clicking again will open it, which it won't for a
    /// window you didn't click for, or one to somewhere Lantern never opens.
    mutating func noteBlocked(_ url: URL, at now: Date = Date()) -> Bool {
        allowedSite = nil
        blocked = nil
        guard let host = url.host?.lowercased(), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              let lastClick, now.timeIntervalSince(lastClick) < Self.clickCounts,
              !ContentRules.blocks(host: host), SiteBlocklist.category(of: url) == nil
        else { return false }
        blocked = (PopupPolicy.siteName(host), now)
        return true
    }

    func allows(_ url: URL, at now: Date = Date()) -> Bool {
        guard let allowedSite, let host = url.host?.lowercased(),
              let lastClick, now.timeIntervalSince(lastClick) < Self.clickCounts
        else { return false }
        return PopupPolicy.siteName(host) == allowedSite
    }
}
