import UIKit

/// One open tab. Only the tab on screen is guaranteed to have a page loaded: a tab you leave is
/// paused, then unloaded after a while (or straight away if the TV runs low on memory), keeping
/// just enough to bring it back where you left off.
final class BrowserTab {
    /// The loaded page, or nil while the tab is unloaded.
    var web: LanternWebView?
    var url: URL?
    var title = ""
    /// How far down the page you were, to restore after reloading an unloaded tab.
    var scrollY: CGFloat = 0
    var restoreScrollOnLoad = false
    /// The engine's own record of the tab, kept when it's unloaded: its back and forward
    /// history, scroll positions and what was typed into forms.
    var savedState: Data?
    /// A picture of the page as you last saw it (a JPEG, to stay small), shown over the page
    /// while an unloaded tab reloads so coming back looks instant.
    var cover: Data?
    /// How far into its video you were when you left, for a tab that has to reload. Cleared
    /// once the video has been sent back there.
    var videoTime: Double?
    /// Whether the page had played audio or video, and was showing it full screen, when you
    /// left; a tab still loaded comes back that way.
    var mediaSeen = false
    var inTheater = false
    /// Counts your returns to the tab, so a note from leaving it that only arrives once you're
    /// back is ignored.
    var returns = 0
    /// Pages visited in this tab, newest last, so Back works even after a frozen page.
    var visitedPages: [URL] = []
    /// Unloads the tab once you've left it and it has noted where its video was.
    var unloadWork: DispatchWorkItem?

    var site: Site? {
        guard let url = web?.url ?? url else { return nil }
        let title = web?.title.flatMap { $0.isEmpty ? nil : $0 } ?? self.title
        return Site(url: url, title: title, iconURL: nil, visited: Date())
    }
}
