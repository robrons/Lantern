import SwiftUI
import UIKit

/// The page on screen. The Siri Remote drives a pointer: swipes move it, clicks are passed to
/// the page as mouse clicks, and the clickpad edges, Back and Play/Pause do what they do
/// elsewhere on tvOS.
final class BrowserViewController: UIViewController {
    var onClose: (() -> Void)?
    /// The page now open, for the home screen's Continue tile.
    var onPageChange: ((Site?) -> Void)?
    /// The open tabs and which one is on screen, for the home screen.
    var onTabsChange: (([Site], Int) -> Void)?

    private let library: Library
    /// Open tabs, at most five. Only the one on screen has its page loaded: two heavy pages at
    /// once (a video site and a news site with live video) are more than the TV can hold. The
    /// others reload where you left off when you return, behind a picture of how you left them.
    private var tabs: [BrowserTab] = []
    private var currentTabIndex = 0
    static let maxTabs = 5
    /// A returning tab's picture, over its page until the page has drawn where you were.
    private let coverView = UIImageView()
    private var coverTimeout: DispatchWorkItem?
    /// The returning tab being scrolled back to where you were, if any.
    private weak var restoringTab: BrowserTab?
    /// Set by New Tab: the next page you open from the home screen gets a tab of its own.
    private var openNextInNewTab = false
    private var currentTab: BrowserTab? { tabs.indices.contains(currentTabIndex) ? tabs[currentTabIndex] : nil }
    /// The page on screen.
    private var web: LanternWebView? { currentTab?.web }
    private let canvas = CanvasView()
    private let pointer = PointerView()
    private let progressBar = UIProgressView(progressViewStyle: .default)
    private let toast = ToastView()
    private let targetOutline = UIView()
    private let hint = RemoteHintView()
    private let toolbarModel = ToolbarModel()
    private lazy var toolbarHost = UIHostingController(rootView: BrowserToolbar(model: toolbarModel))

    private var pendingURL: URL?
    private var currentPageKey: String?
    private var toolbarVisible = false
    private var inTheater = false
    /// Set once the page has played audio or video, so Play/Pause controls it.
    private var mediaSeen = false

    // Pointer
    private var pointerPosition = CGPoint.zero
    private var pointerVisible = true
    private var trail: [(time: CFTimeInterval, point: CGPoint)] = []
    private var panStart: (time: CFTimeInterval, point: CGPoint)?
    /// What the current swipe does, decided by how it starts: a quick up-or-down start scrolls
    /// the page with the thumb, anything else moves the pointer.
    private enum SwipeKind { case undecided, pointer, scroll, tabFlick }
    /// How long a quick sideways swipe has to be a flick to another tab before it counts as
    /// moving the pointer instead.
    private static let tabFlickTime: CFTimeInterval = 0.22
    /// When the last swipe ended and whether it switched tabs. A flick to another tab comes on
    /// its own: one straight after pointing or scrolling is taken as part of that.
    private var lastSwipeEnd: CFTimeInterval = 0
    private var lastSwipeSwitchedTab = false
    private var tabFlickStartVelocity = CGPoint.zero
    private var swipeKind = SwipeKind.undecided
    private var scriptDragInFlight = false
    private var pendingScriptDrag: CGFloat = 0
    private var lastTranslation = CGPoint.zero
    private var lastHover: CFTimeInterval = 0
    private var hoverWork: DispatchWorkItem?
    private var hideWork: DispatchWorkItem?
    /// Pointer movement too small to show yet; kept so slow, careful swipes still add up.
    private var pendingMove = CGPoint.zero
    /// Where the pointer is drawn. It glides toward `pointerPosition` each frame, so fast
    /// swipes look smooth instead of jumping.
    private var drawnPointer = CGPoint.zero
    private var pointerLink: CADisplayLink?
    /// A smoothed swipe speed, so the pointer's speed doesn't lurch from frame to frame.
    private var swipeSpeed: CGFloat = 0
    private var hoverInFlight = false
    private var hoverAgain = false

    // Scrolling
    /// Whether the pointer is over a scrollable box inside the page (scrolled by the page
    /// script) rather than the page itself (scrolled natively). Checked as each swipe starts.
    private var scrollsInnerBox = false
    private var scriptScrollInFlight = false
    private var pendingScriptScroll = CGPoint.zero
    /// Scrolling glides, like a Mac's: each click, flick or push adds speed, and the page slows
    /// to a stop by itself. Speed falls by e^-glideRate a second, so a glide covers
    /// speed / glideRate points. The page script uses the same rate for boxes inside the page.
    private static let glideRate: CGFloat = 4.5
    private static let maxGlideSpeed: CGFloat = 6000
    private var glideVelocity = CGPoint.zero
    /// The exact position, since the scroll view rounds what it's given to whole pixels.
    private var glidePosition = CGPoint.zero
    private var glideLink: CADisplayLink?
    private weak var glideScrollView: UIScrollView?
    private var glideLastStep: CFTimeInterval = 0

    // Keeping the page from being swamped
    /// Page script calls still waiting for an answer, with when each was sent.
    private var pendingCalls: [Int: CFTimeInterval] = [:]
    private var nextCallID = 0
    private var busyNoticeShown = false
    private var lastPageCrash: Date?
    /// What to do once a frozen page has been shut down (go back, go home, load something).
    private var afterFrozenPageStops: (() -> Void)?
    /// Pages visited in this session, newest last. Shutting down a frozen page also clears the
    /// engine's own back list, so Lantern keeps this to still be able to go back.
    private var visitedPages: [URL] {
        get { currentTab?.visitedPages ?? [] }
        set { currentTab?.visitedPages = newValue }
    }
    private var fullScreenTipPage: String?
    private var verificationNoticePage: String?

    // Pop-up windows (sign-ins). While one is open, the pointer and remote work in it.
    private var popup: LanternWebView?
    private let popupBackdrop = UIView()
    private let popupTitle = UILabel()
    /// A pop-up just blocked, which clicking the same thing again opens.
    private var blockedPopup = BlockedPopup()
    /// The page the remote is working in: an open pop-up, otherwise the main page.
    private var activeWeb: LanternWebView? { popup ?? web }

    /// How long the screen stays on after a page goes quiet, so a pause between chapters, or
    /// while more of an audiobook loads, doesn't bring up the screen saver.
    private static let quietTime: TimeInterval = 60
    private var quietWork: DispatchWorkItem?

    // Presses the browser has taken charge of, so their release is handled here too.
    private var ownedPresses = Set<ObjectIdentifier>()
    private var clickPoint: CGPoint?
    private var longPressWork: DispatchWorkItem?
    private var longPressFired = false

    private static let hintCountKey = "remoteHintShown"
    private static let pointerSpeedKey = "pointerSpeedLevel"
    private static let pointerSpeeds: [(name: String, value: CGFloat)] = [("Slow", 1), ("Normal", 1.6), ("Fast", 2.3)]
    /// How fast the pointer moves, by name. Scrolling scales with it too: Fast scrolls further.
    private var pointerSpeedName: String {
        get {
            let stored = UserDefaults.standard.string(forKey: Self.pointerSpeedKey) ?? ""
            return Self.pointerSpeeds.contains { $0.name == stored } ? stored : "Normal"
        }
        set { UserDefaults.standard.set(newValue, forKey: Self.pointerSpeedKey) }
    }
    private var pointerSpeed: CGFloat {
        Self.pointerSpeeds.first { $0.name == pointerSpeedName }?.value ?? 1.6
    }
    /// Scrolling speed relative to Normal.
    private var flickScale: CGFloat { pointerSpeed / 1.6 }
    /// Page points scrolled per point of thumb movement; faster pointer speeds scroll further.
    private var dragGain: CGFloat { 0.4 * flickScale }
    /// What "100%" means underneath. Pages lay out to the TV's full width, where text is as
    /// small as on a computer screen; 1.5x makes 100% comfortable from the couch.
    static let baseZoom: CGFloat = 1.5

    /// Pixels pages are drawn with per point. A 4K TV has two per point, which makes everything
    /// a page draws (and the images it picks) take four times the memory it does at 1080p, and
    /// tvOS stops a page at about 900 MB, sooner when other apps hold memory. At 1.5 text still
    /// looks sharp from the couch, for a little over half the memory.
    static let renderScale: CGFloat = 1.5
    /// A page that has run out of memory comes back drawn at 1080p sharpness, a quarter of
    /// what 4K takes, and its site stays that way until Lantern is next launched.
    static let lightRenderScale: CGFloat = 1
    private var lightSites = Set<String>()

    private func renderScale(for url: URL?) -> CGFloat {
        // Before the browser is first on screen its traits don't know the screen yet.
        let screen = traitCollection.displayScale > 0 ? traitCollection.displayScale : UIScreen.main.scale
        let full = min(Self.renderScale, screen)
        guard let site = url.flatMap(Library.siteKey(for:)), lightSites.contains(site) else { return full }
        return min(Self.lightRenderScale, full)
    }

    /// The current page's zoom as shown in the menu; each site remembers its own.
    private var zoom: CGFloat {
        web?.url.map(library.zoom(for:)) ?? 1
    }

    init(library: Library) {
        self.library = library
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .fullScreen
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        view = canvas
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        guard LanternWebView.isEngineAvailable() else {
            let label = UILabel()
            label.text = "This Apple TV's web engine couldn't be loaded."
            label.textColor = .white
            label.textAlignment = .center
            label.frame = view.bounds
            label.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            view.addSubview(label)
            return
        }

        NotificationCenter.default.addObserver(self, selector: #selector(memoryIsLow),
                                               name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(leftLantern),
                                               name: UIApplication.didEnterBackgroundNotification, object: nil)

        progressBar.trackTintColor = .clear
        progressBar.progressTintColor = .systemBlue
        progressBar.frame = CGRect(x: 0, y: 0, width: view.bounds.width, height: 8)
        progressBar.autoresizingMask = [.flexibleWidth]
        progressBar.alpha = 0
        view.addSubview(progressBar)

        targetOutline.isUserInteractionEnabled = false
        targetOutline.layer.borderColor = UIColor.white.cgColor
        targetOutline.layer.borderWidth = 4
        targetOutline.layer.cornerRadius = 12
        targetOutline.layer.shadowColor = UIColor.black.cgColor
        targetOutline.layer.shadowOpacity = 0.5
        targetOutline.layer.shadowRadius = 10
        targetOutline.backgroundColor = UIColor.white.withAlphaComponent(0.08)
        targetOutline.alpha = 0
        view.addSubview(targetOutline)

        coverView.isUserInteractionEnabled = false
        coverView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(pointer)

        toast.translatesAutoresizingMaskIntoConstraints = false
        hint.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(toast)
        view.addSubview(hint)
        NSLayoutConstraint.activate([
            toast.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            toast.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -80),
            hint.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            hint.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -80),
        ])

        addChild(toolbarHost)
        toolbarHost.view.frame = view.bounds
        toolbarHost.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        toolbarHost.view.backgroundColor = .clear
        toolbarHost.view.isHidden = true
        view.addSubview(toolbarHost.view)
        toolbarHost.didMove(toParent: self)
        toolbarModel.perform = { [weak self] action in self?.perform(action) }

        let link = CADisplayLink(target: self, selector: #selector(stepPointer))
        link.add(to: .main, forMode: .common)
        pointerLink = link

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        pan.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirect.rawValue)]
        view.addGestureRecognizer(pan)

        if let pendingURL {
            self.pendingURL = nil
            load(pendingURL)
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // The view has no size until its first layout; start the pointer in the middle.
        if pointerPosition == .zero, view.bounds.width > 0 {
            setPointer(CGPoint(x: view.bounds.midX, y: view.bounds.midY))
            drawnPointer = pointerPosition
            pointer.center = drawnPointer
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        let shown = UserDefaults.standard.integer(forKey: Self.hintCountKey)
        if shown < 3 {
            UserDefaults.standard.set(shown + 1, forKey: Self.hintCountKey)
            hint.show()
        }
        showPointer()
    }

    override var preferredFocusEnvironments: [UIFocusEnvironment] {
        toolbarVisible ? [toolbarHost] : [canvas]
    }

    // MARK: Pages

    func load(_ url: URL) {
        if url.scheme == "lantern" {
            // Test-only screens, shown over whatever is up once the browser is on screen.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in
                guard let self else { return }
                var top: UIViewController = self.view.window?.rootViewController ?? self
                while let presented = top.presentedViewController { top = presented }
                top.present(MicTestViewController(), animated: true)
            }
            return
        }
        guard isViewLoaded, LanternWebView.isEngineAvailable() else {
            pendingURL = url
            return
        }
        // A window left open would cover the new page.
        closePopup()
        hideToolbar()
        if inTheater { setTheater(false) }
        if tabs.isEmpty || (openNextInNewTab && tabs.count < Self.maxTabs) {
            openNextInNewTab = false
            tabs.append(BrowserTab())
            switchToTab(at: tabs.count - 1, loading: url)
            return
        }
        openNextInNewTab = false
        guard let tab = currentTab else { return }
        // A new page in this tab; the video you left is gone.
        tab.videoTime = nil
        loadedPage(for: tab).loadURL(url)
    }

    /// Returns to the tab you were on (the home screen's Continue tile).
    func resumeCurrentTab() {
        openNextInNewTab = false
        guard let tab = currentTab else { return }
        if let page = tab.web {
            tab.returns += 1
            returnToVideo(of: tab, in: page)
        } else {
            switchToTab(at: currentTabIndex)
        }
    }

    /// Opens one of the tabs from the home screen.
    func resumeTab(at index: Int) {
        openNextInNewTab = false
        switchToTab(at: index)
    }

    private func makePage() -> LanternWebView {
        let web = LanternWebView(frame: view.bounds, isolatedScript: PageScripts.isolated, pageScript: PageScripts.page)
        web.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        web.delegate = self
        web.desktopUserAgent = UserAgent.desktopSafari
        web.mobileUserAgent = UserAgent.iPhoneSafari
        web.prefersMobileSite = { [weak self] url in self?.library.prefersMobileSite(url) ?? false }
        web.layoutZoom = Self.baseZoom
        web.renderScale = renderScale(for: nil)
        web.installContentRules(ContentRules.blockedDomains)
        return web
    }

    /// The tab's page, creating it if the tab was unloaded.
    private func loadedPage(for tab: BrowserTab) -> LanternWebView {
        if let web = tab.web { return web }
        let web = makePage()
        tab.web = web
        view.insertSubview(web, at: 0)
        return web
    }

    private func switchToTab(at index: Int, loading url: URL? = nil) {
        guard tabs.indices.contains(index) else { return }
        closePopup()
        hideCover()
        let leaving = index != currentTabIndex ? currentTab : nil
        if let leaving { sendToBackground(leaving) }
        currentTabIndex = index
        let tab = tabs[index]
        tab.returns += 1
        tab.unloadWork?.cancel()
        // Nothing else stays loaded; the tab you just left goes as soon as it has noted where its
        // video was.
        for other in tabs where other !== tab && other !== leaving { unload(other) }
        let wasUnloaded = tab.web == nil
        let page = loadedPage(for: tab)
        page.isHidden = false
        if let url {
            page.loadURL(url)
        } else if wasUnloaded, let saved = tab.url {
            tab.restoreScrollOnLoad = true
            // The engine's saved state brings back the tab's history and form contents too, and
            // loads the page the way Back does, from the disk cache where it can.
            let restored = tab.savedState.map(page.restoreSavedState) ?? false
            if !restored { page.loadURL(saved) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak page] in
                // The saved state didn't take; load the address instead.
                guard let page, page.url == nil, !page.isLoading else { return }
                page.loadURL(saved)
            }
            showCover(for: tab, over: page)
        } else if tab.restoreScrollOnLoad {
            // You left it before it got back to where you were; carry on.
            restoreScroll(of: tab, in: page)
        }
        for other in tabs where other !== tab { other.web?.isHidden = true }

        // Start fresh for the page now on screen.
        currentPageKey = nil
        resetPageWork()
        mediaSeen = false
        if inTheater { setTheater(false) }
        webViewStateDidChange(page)
        publishTabs()
        showPointer()
        if !wasUnloaded && url == nil {
            // Still loaded: its video is paused where you left it, full screen if it was.
            mediaSeen = tab.mediaSeen
            if tab.inTheater { setTheater(true) }
            returnToVideo(of: tab, in: page)
        }
    }

    /// A quick flick left goes to the next tab and a flick right to the one before, as swiping
    /// along the address bar does in Safari on an iPhone.
    private func flickToTab(_ step: Int) {
        let index = currentTabIndex + step
        guard tabs.indices.contains(index) else {
            toast.show(step > 0 ? "This is the last tab." : "This is the first tab.", for: 2)
            return
        }
        captureCover()
        switchToTab(at: index)
        let title = toolbarModel.tabTitles.indices.contains(index) ? toolbarModel.tabTitles[index] : ""
        toast.show("Tab \(index + 1) of \(tabs.count)  \u{00B7}  \(title)", for: 2)
    }

    /// Pauses a tab you've left and unloads it as soon as its page has said where its video was
    /// (or after a second, if the page doesn't answer), freeing its memory.
    private func sendToBackground(_ tab: BrowserTab) {
        guard let page = tab.web else { return }
        noteAddress(of: tab, from: page)
        // A page still coming back isn't where you were yet; keep where you were.
        if !tab.restoreScrollOnLoad { tab.scrollY = page.scrollView?.contentOffset.y ?? tab.scrollY }
        page.isHidden = true
        let work = DispatchWorkItem { [weak self, weak tab] in
            // Unless you've already come back to it.
            guard let self, let tab, tab !== self.currentTab else { return }
            self.unload(tab)
        }
        tab.unloadWork?.cancel()
        tab.unloadWork = work
        leave(tab, page: page) {
            if !work.isCancelled { work.perform() }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
    }

    /// Pauses the tab on screen as you leave it, and notes how it was (where its video was, and
    /// whether it was full screen) to bring it back that way. Sites like YouTube start their
    /// video over once it's off screen, so its place is noted now.
    private func leave(_ tab: BrowserTab, page: LanternWebView, then done: (() -> Void)? = nil) {
        tab.mediaSeen = mediaSeen
        tab.inTheater = inTheater
        let returns = tab.returns
        run(PageScripts.call("leaveTab"), in: page) { [weak tab] result in
            // A tab still waiting to put its video back keeps where that was, and an answer that
            // comes after you're back is too late to matter.
            if let tab, tab.videoTime == nil, tab.returns == returns {
                tab.videoTime = result as? Double
            }
            done?()
        }
    }

    private func unload(_ tab: BrowserTab) {
        tab.unloadWork?.cancel()
        tab.unloadWork = nil
        guard let page = tab.web else { return }
        noteAddress(of: tab, from: page)
        // A page still coming back isn't where you were yet, and the engine's record of it is
        // missing what hasn't loaded; keep what the tab had.
        if !tab.restoreScrollOnLoad {
            tab.scrollY = page.scrollView?.contentOffset.y ?? tab.scrollY
            tab.savedState = page.savedState
        }
        // The page comes back fresh: not full screen, and its video is announced again once
        // it has been put back.
        tab.mediaSeen = false
        tab.inTheater = false
        page.delegate = nil
        page.removeFromSuperview()
        tab.web = nil
        updateScreenSaver()
    }

    /// The TV is running low on memory: unload every tab that isn't on screen.
    @objc private func memoryIsLow() {
        for tab in tabs where tab !== currentTab { unload(tab) }
        LanternWebView.clearEngineMemoryCaches()
        library.clearMemoryCaches()
        Task { await IconLoader.shared.clear() }
    }

    /// You switched to another app: pause the video and keep only the tab you were on, so
    /// Lantern takes up as little memory as possible while you're away.
    @objc private func leftLantern() {
        if let page = web { run(PageScripts.call("media", "pause"), in: page) }
        for tab in tabs where tab !== currentTab { unload(tab) }
        LanternWebView.clearEngineMemoryCaches()
        library.clearMemoryCaches()
    }

    private func startNewTab() {
        guard tabs.count < Self.maxTabs else {
            toast.show("You can have up to \(Self.maxTabs) tabs. Close one first.", for: 3)
            return
        }
        openNextInNewTab = true
        close()
    }

    private func closeTab(at index: Int) {
        guard tabs.indices.contains(index) else { return }
        let tab = tabs[index]
        tab.unloadWork?.cancel()
        closePopup()
        hideCover()
        unload(tab)
        tabs.remove(at: index)
        if tabs.isEmpty {
            currentTabIndex = 0
            currentPageKey = nil
            onPageChange?(nil)
            publishTabs()
            close()
            return
        }
        // No tab is on screen any more, so there is nothing to send to the background.
        currentTabIndex = -1
        switchToTab(at: min(index, tabs.count - 1))
    }

    private func publishTabs() {
        let sites = tabs.compactMap(\.site)
        onTabsChange?(sites, max(0, currentTabIndex))
        toolbarModel.tabTitles = tabs.map { tab in
            let title = Self.shortTitle(tab.title)
            return title.isEmpty ? (tab.site?.host ?? "New Tab") : title
        }
        toolbarModel.currentTab = currentTabIndex
        toolbarModel.canAddTab = tabs.count < Self.maxTabs
    }

    /// A page title without the site's name after it ("Paris - Wikipedia" is "Paris"), since
    /// with five tabs each title gets only a few words.
    private static func shortTitle(_ title: String) -> String {
        for separator in [" - ", " \u{2013} ", " \u{2014} ", " | "] {
            if let range = title.range(of: separator) {
                let first = title[..<range.lowerBound].trimmingCharacters(in: .whitespaces)
                if first.count >= 3 { return first }
            }
        }
        return title
    }

    /// Keeps a tab's address and title up to date. A page reloading has no title until it
    /// loads, so the tab keeps the one it had, unless it's on a different page now.
    private func noteAddress(of tab: BrowserTab, from page: LanternWebView) {
        let newPage = page.url != nil && page.url.map(Library.key(for:)) != tab.url.map(Library.key(for:))
        tab.url = page.url ?? tab.url
        if let title = page.title, !title.isEmpty || newPage { tab.title = title }
    }

    private func tab(for page: LanternWebView) -> BrowserTab? {
        tabs.first { $0.web === page }
    }

    private var currentSite: Site? {
        guard let web, let url = web.url else { return nil }
        return Site(url: url, title: web.title ?? "", iconURL: nil, visited: Date())
    }

    private func close() {
        hideToolbar()
        hint.hide()
        saveSnapshot()
        captureCover()
        if let tab = currentTab, let page = tab.web { leave(tab, page: page) }
        onClose?()
    }

    // MARK: Returning to a tab

    /// Keeps a picture of the page as it looks now, to show while the tab reloads if it gets
    /// unloaded. Taken as you open the menu or go home, the two ways to leave a tab.
    private func captureCover() {
        // A page still coming back would be pictured half drawn; its old picture still holds.
        guard let tab = currentTab, let page = tab.web, page.url != nil, !tab.restoreScrollOnLoad else { return }
        // 1920 pixels across even on a 4K TV: it's only up for a moment, and stays small.
        page.takeSnapshot(withWidth: view.bounds.width / max(1, traitCollection.displayScale)) { [weak tab] image in
            guard let image else { return }
            DispatchQueue.global(qos: .utility).async {
                let data = image.jpegData(compressionQuality: 0.6)
                DispatchQueue.main.async { tab?.cover = data }
            }
        }
    }

    /// Shows a returning tab's picture over its page while the page reloads.
    private func showCover(for tab: BrowserTab, over page: LanternWebView) {
        guard let data = tab.cover, let image = UIImage(data: data) else { return }
        coverView.image = image
        coverView.frame = view.bounds
        coverView.alpha = 1
        view.insertSubview(coverView, aboveSubview: page)
        // A page that never gets there is shown as it is.
        let work = DispatchWorkItem { [weak self] in self?.hideCover(animated: true) }
        coverTimeout?.cancel()
        coverTimeout = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: work)
    }

    private func hideCover(animated: Bool = false) {
        coverTimeout?.cancel()
        coverTimeout = nil
        guard coverView.superview != nil else { return }
        guard animated else {
            coverView.removeFromSuperview()
            coverView.image = nil
            return
        }
        UIView.animate(withDuration: 0.25, animations: {
            self.coverView.alpha = 0
        }, completion: { _ in
            // Unless another tab's picture went up meanwhile.
            guard self.coverView.alpha == 0 else { return }
            self.coverView.removeFromSuperview()
            self.coverView.image = nil
        })
    }

    /// Scrolls a returning tab back to where you were, then uncovers it. Pages often grow as
    /// they load, so it keeps trying for a few seconds until the page is long enough.
    private func restoreScroll(of tab: BrowserTab, in webView: LanternWebView, attempt: Int = 0) {
        guard attempt > 0 || restoringTab !== tab else { return }
        restoringTab = tab
        guard tab === currentTab, webView === tab.web, tab.restoreScrollOnLoad, let scrollView = webView.scrollView else {
            if restoringTab === tab { restoringTab = nil }
            return
        }
        let maxY = max(0, scrollView.contentSize.height - scrollView.bounds.height)
        let y = min(tab.scrollY, maxY)
        if abs(scrollView.contentOffset.y - y) > 1 {
            scrollView.setContentOffset(CGPoint(x: scrollView.contentOffset.x, y: y), animated: false)
        }
        guard maxY >= tab.scrollY || attempt >= 20 else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self, weak tab, weak webView] in
                guard let self, let tab, let webView else { return }
                self.restoreScroll(of: tab, in: webView, attempt: attempt + 1)
            }
            return
        }
        restoringTab = nil
        tab.restoreScrollOnLoad = false
        // A moment for the page to draw at its new position.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self, weak tab] in
            guard let self, tab === self.currentTab else { return }
            self.hideCover(animated: true)
        }
    }

    /// You've started using a returning tab: leave it where it is and show the real page.
    private func stopRestoring() {
        currentTab?.restoreScrollOnLoad = false
        currentTab?.videoTime = nil
        hideCover(animated: true)
    }

    /// Sends a tab's video back to where you were when you left: once the page has started
    /// drawing for a tab that reloaded, straight away for one still loaded.
    private func returnToVideo(of tab: BrowserTab, in webView: LanternWebView) {
        guard let time = tab.videoTime, tab === currentTab, webView === tab.web else { return }
        tab.videoTime = nil
        run(PageScripts.call("returnToVideo", time), in: webView)
    }

    private func saveSnapshot() {
        guard let web, let url = web.url else { return }
        web.takeSnapshot(withWidth: 640) { [weak self] image in
            guard let image else { return }
            self?.library.saveSnapshot(image, for: url)
        }
    }

    /// The pointer in the active page's own coordinates, and that page's width.
    private func pagePoint(_ point: CGPoint) -> CGPoint {
        guard let page = activeWeb else { return point }
        return view.convert(point, to: page)
    }

    private var pageWidth: CGFloat { activeWeb?.bounds.width ?? view.bounds.width }

    /// Runs a script in the page the remote is working in (or `target`, if given).
    private func run(_ script: String, in target: LanternWebView? = nil, completion: ((Any?) -> Void)? = nil) {
        guard let web = target ?? activeWeb else {
            completion?(nil)
            return
        }
        web.evaluateJavaScript(script, completion: tracked(completion))
    }

    /// `run`, for a script that may have to wait, such as for an answer from a frame.
    private func runWaiting(_ script: String, completion: @escaping (Any?) -> Void) {
        guard let web = activeWeb else {
            completion(nil)
            return
        }
        web.evaluateAsyncJavaScript("return \(script)", completion: tracked(completion))
    }

    /// Notes that the page owes an answer, for `pageIsResponsive`, until the handler is called.
    private func tracked(_ completion: ((Any?) -> Void)?) -> (Any?, Error?) -> Void {
        let id = nextCallID
        nextCallID += 1
        pendingCalls[id] = CACurrentMediaTime()
        return { [weak self] result, _ in
            if let self {
                self.pendingCalls[id] = nil
                if self.pendingCalls.isEmpty { self.busyNoticeShown = false }
            }
            completion?(result)
        }
    }

    /// Whether the page is keeping up. A page that hasn't answered for a few seconds gets no
    /// more work until it catches up, so it can never be buried under a backlog; Back, Home and
    /// the menu keep working regardless.
    private func pageIsResponsive() -> Bool {
        guard let oldest = pendingCalls.values.min(), CACurrentMediaTime() - oldest > 3 else { return true }
        if !busyNoticeShown {
            busyNoticeShown = true
            toast.show("This page isn't responding. Press Back to leave it, or hold the click and choose Reload.", for: 6)
        }
        return false
    }

    /// Leaves the current page with `action`. If the page has frozen, the engine would wait for
    /// it forever, so when it doesn't answer within a few seconds Lantern shuts it down and runs
    /// `afterStopping` instead (by default, `action` again).
    private func leavePage(_ action: @escaping () -> Void, afterStopping: (() -> Void)? = nil) {
        action()
        guard web != nil, afterFrozenPageStops == nil else { return }
        var answered = false
        run("true") { _ in answered = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            guard let self, !answered, let web = self.web, self.afterFrozenPageStops == nil else { return }
            self.afterFrozenPageStops = afterStopping ?? action
            self.toast.show("This page froze, so it was closed.", for: 4)
            web.stopFrozenPage()
        }
    }

    /// Goes back a page, even from a page that has frozen.
    private func goBackOnePage() {
        guard let web else { return }
        // Decided now, before shutting a frozen page down shuffles the engine's own history.
        let previous = visitedPages.count >= 2 ? visitedPages[visitedPages.count - 2] : nil
        leavePage({ web.goBack() }, afterStopping: { [weak self] in
            guard let self else { return }
            if let previous {
                self.load(previous)
            } else {
                self.close()
            }
        })
    }

    /// Notes each new page so Lantern can go back without the engine's help.
    private func notePageVisit(_ url: URL) {
        if visitedPages.count >= 2, Library.key(for: visitedPages[visitedPages.count - 2]) == Library.key(for: url) {
            visitedPages.removeLast()
        } else if visitedPages.last.map({ Library.key(for: $0) }) != Library.key(for: url) {
            visitedPages.append(url)
            if visitedPages.count > 50 { visitedPages.removeFirst() }
        }
    }

    /// Shows a window a page opened, over the page, until it closes itself or you press Back.
    private func showPopup(_ newPopup: LanternWebView) {
        closePopup()
        hideToolbar()
        hideTargetOutline()
        popup = newPopup
        newPopup.delegate = self
        newPopup.layoutZoom = Self.baseZoom
        newPopup.renderScale = renderScale(for: nil)

        popupBackdrop.backgroundColor = UIColor.black.withAlphaComponent(0.6)
        popupBackdrop.frame = view.bounds
        popupBackdrop.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        popupTitle.textColor = .white
        popupTitle.font = .preferredFont(forTextStyle: .callout)
        popupTitle.textAlignment = .center
        popupTitle.frame = CGRect(x: 0, y: 40, width: view.bounds.width, height: 50)
        popupTitle.autoresizingMask = [.flexibleWidth]
        popupTitle.text = "Opening a window\u{2026}"
        popupBackdrop.addSubview(popupTitle)

        newPopup.frame = view.bounds.inset(by: UIEdgeInsets(top: 110, left: 180, bottom: 70, right: 180))
        newPopup.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        newPopup.layer.cornerRadius = 24
        newPopup.clipsToBounds = true
        popupBackdrop.addSubview(newPopup)
        if let web {
            view.insertSubview(popupBackdrop, aboveSubview: web)
        }
        popupBackdrop.alpha = 0
        UIView.animate(withDuration: 0.25) { self.popupBackdrop.alpha = 1 }
        resetPageWork()
        showPointer()
    }

    private func closePopup() {
        guard let closing = popup else { return }
        popup = nil
        updateScreenSaver()
        resetPageWork()
        hideTargetOutline()
        scheduleHover(after: 0.3)
        UIView.animate(withDuration: 0.2, animations: {
            self.popupBackdrop.alpha = 0
        }, completion: { _ in
            closing.removeFromSuperview()
            if self.popup == nil { self.popupBackdrop.removeFromSuperview() }
        })
        showPointer()
    }

    private func updatePopupTitle() {
        guard let popup else { return }
        let host = popup.url?.host ?? ""
        popupTitle.text = host.isEmpty ? "Window" : "\(host) \u{2014} press Back to close"
    }

    /// Forgets work sent to a page that has gone away.
    private func resetPageWork() {
        pendingCalls.removeAll()
        busyNoticeShown = false
        hoverInFlight = false
        hoverAgain = false
        scriptScrollInFlight = false
        pendingScriptScroll = .zero
        scriptDragInFlight = false
        pendingScriptDrag = 0
        stopGlide()
    }

    // MARK: Remote buttons

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var unhandled = Set<UIPress>()
        for press in presses {
            if canHandle(press) {
                ownedPresses.insert(ObjectIdentifier(press))
                pressBegan(press.type)
            } else {
                unhandled.insert(press)
            }
        }
        if !unhandled.isEmpty { super.pressesBegan(unhandled, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var unhandled = Set<UIPress>()
        for press in presses {
            if ownedPresses.remove(ObjectIdentifier(press)) != nil {
                pressEnded(press.type)
            } else {
                unhandled.insert(press)
            }
        }
        if !unhandled.isEmpty { super.pressesEnded(unhandled, with: event) }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var unhandled = Set<UIPress>()
        for press in presses {
            if ownedPresses.remove(ObjectIdentifier(press)) != nil {
                if press.type == .select { cancelSelect() }
            } else {
                unhandled.insert(press)
            }
        }
        if !unhandled.isEmpty { super.pressesCancelled(unhandled, with: event) }
    }

    private func canHandle(_ press: UIPress) -> Bool {
        guard web != nil, presentedViewController == nil else { return false }
        // Back always stays inside the browser, so it can never drop you out of Lantern.
        if press.type == .menu { return true }
        guard !toolbarVisible else { return false }
        switch press.type {
        case .select, .menu, .playPause, .upArrow, .downArrow, .leftArrow, .rightArrow:
            return true
        default:
            return false
        }
    }

    private func pressBegan(_ type: UIPress.PressType) {
        stopRestoring()
        switch type {
        case .select:
            // Fingers drift as they press; click where the pointer was a moment before.
            clickPoint = pointerPoint(before: 0.08)
            pointer.setPressed(true)
            // Holding the click opens the menu.
            startLongPress { [weak self] in
                self?.pointer.setPressed(false)
                self?.showToolbar()
            }
        case .playPause:
            // Holding Play/Pause switches full-screen video on or off.
            startLongPress { [weak self] in self?.toggleFullScreen() }
        default:
            break
        }
    }

    private func startLongPress(_ action: @escaping () -> Void) {
        longPressWork?.cancel()
        longPressFired = false
        let work = DispatchWorkItem { [weak self] in
            self?.longPressFired = true
            action()
        }
        longPressWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
    }

    /// Full screen for the page's video: Apple's player when the video has a real stream
    /// address, otherwise the page's own video stretched over the screen.
    private func toggleFullScreen() {
        if inTheater {
            run(PageScripts.call("exitTheater"))
            setTheater(false)
        } else {
            run(PageScripts.call("fullScreen")) { [weak self] result in
                if result as? Bool != true { self?.toast.show("There's no video on this page.") }
            }
        }
    }

    private func playInNativePlayer(_ body: [String: Any]) {
        guard presentedViewController == nil, let web,
              let source = body["src"] as? String, let url = URL(string: source)
        else { return }
        hideToolbar()
        hideTargetOutline()
        let request = NativePlayerViewController.Request(
            url: url,
            startTime: body["time"] as? Double ?? 0,
            isLive: body["live"] as? Bool == true,
            pageURL: (body["page"] as? String).flatMap(URL.init(string:)),
            userAgent: body["agent"] as? String,
            captions: (body["captions"] as? [String: Any]).map(NativePlayerViewController.Captions.init),
            pageTitles: (body["titles"] as? [String] ?? []) + [web.title ?? ""]
        )
        web.fetchCookies { [weak self] cookies in
            guard let self, self.presentedViewController == nil else { return }
            let player = NativePlayerViewController(request: request, cookies: cookies)
            player.onClose = { [weak self] seconds in
                self?.run(PageScripts.call("resumeAt", seconds))
                self?.showPointer()
            }
            player.onFailure = { [weak self] in
                // The stream refused to play outside the page; fill the screen with it instead.
                self?.run(PageScripts.call("theater"))
            }
            self.present(player, animated: true)
        }
    }

    private func pressEnded(_ type: UIPress.PressType) {
        hint.hide()
        switch type {
        case .select:
            longPressWork?.cancel()
            pointer.setPressed(false)
            guard !longPressFired else { return }
            if inTheater && !pointerVisible {
                run(PageScripts.call("media", "toggle"))
            } else if !pointerVisible {
                showPointer()
            } else {
                click()
            }
        case .menu:
            if toolbarVisible {
                hideToolbar()
            } else {
                goBack()
            }
        case .playPause:
            longPressWork?.cancel()
            guard !longPressFired else { return }
            if inTheater || mediaSeen {
                run(PageScripts.call("media", "toggle"))
            } else {
                // The page may still know a video it hasn't announced here, like one put back
                // where you left it after its tab reloaded.
                run(PageScripts.call("media", "toggle")) { [weak self] result in
                    guard result as? Bool != true else { return }
                    self?.toast.show("Nothing is playing. Hold the click to open the menu.", for: 3)
                }
            }
        case .upArrow:
            if !inTheater { pageScroll(-1) }
        case .downArrow:
            if !inTheater { pageScroll(1) }
        case .leftArrow:
            if inTheater { run(PageScripts.call("media", "seek", -10.0)) } else { glide(dx: -view.bounds.width * 0.25, dy: 0) }
        case .rightArrow:
            if inTheater { run(PageScripts.call("media", "seek", 10.0)) } else { glide(dx: view.bounds.width * 0.25, dy: 0) }
        default:
            break
        }
    }

    private func cancelSelect() {
        longPressWork?.cancel()
        pointer.setPressed(false)
    }

    private func goBack() {
        if let popup {
            if popup.canGoBack { popup.goBack() } else { closePopup() }
            return
        }
        if inTheater {
            run(PageScripts.call("exitTheater"))
            setTheater(false)
        } else if let web, web.canGoBack {
            goBackOnePage()
        } else {
            leavePage { [weak self] in self?.close() }
        }
    }

    private func click() {
        let point = clickPoint ?? pointerPosition
        clickPoint = nil
        setPointer(point)
        pointer.pulse()
        scheduleHide()
        guard pageIsResponsive() else { return }
        let target = pagePoint(point)
        run(PageScripts.call("click", target.x, target.y, pageWidth))
    }

    /// Test-only: scrolls down a step, as the page tour does to exercise each page.
    func tourScroll() {
        pageScroll(1)
    }

    /// Clicking the top or bottom of the clickpad scrolls about a quarter of a screen, little
    /// enough that you don't lose your place.
    private func pageScroll(_ direction: Int) {
        checkScroller { [weak self] in
            guard let self else { return }
            self.glide(dx: 0, dy: CGFloat(direction) * self.view.bounds.height * 0.25)
        }
    }

    /// Finds out whether the pointer is over a scrollable box or frame inside the page.
    private func checkScroller(then action: (() -> Void)? = nil) {
        guard pageIsResponsive() else { return }
        let target = pagePoint(pointerPosition)
        runWaiting(PageScripts.call("scroller", target.x, target.y, pageWidth)) { [weak self] result in
            self?.scrollsInnerBox = result as? String == "inner"
            action?()
        }
    }

    /// Adds a glide of about `dx`, `dy` points to the page, or to the box under the pointer.
    private func glide(dx: CGFloat, dy: CGFloat) {
        if !scrollsInnerBox, glideNatively(dx: dx, dy: dy) { return }
        glideWithScript(dx: dx, dy: dy)
    }

    /// Glides the whole page with Apple's own scrolling: no round trip to the page. Returns
    /// false when the page itself doesn't scroll that way (some sites scroll a box instead).
    private func glideNatively(dx: CGFloat, dy: CGFloat) -> Bool {
        guard let scrollView = activeWeb?.scrollView else { return false }
        let size = scrollView.contentSize
        let bounds = scrollView.bounds.size
        let scrollsVertically = size.height > bounds.height + 1
        let scrollsHorizontally = size.width > bounds.width + 1
        guard (dy != 0 && scrollsVertically) || (dx != 0 && scrollsHorizontally) else { return false }

        startGlide(on: scrollView)
        // Going the other way stops the glide first, as on a Mac.
        if glideVelocity.x * dx < 0 { glideVelocity.x = 0 }
        if glideVelocity.y * dy < 0 { glideVelocity.y = 0 }
        let limit = Self.maxGlideSpeed
        glideVelocity.x = min(max(glideVelocity.x + dx * Self.glideRate, -limit), limit)
        glideVelocity.y = min(max(glideVelocity.y + dy * Self.glideRate, -limit), limit)
        return true
    }

    private func startGlide(on scrollView: UIScrollView) {
        guard glideLink == nil || glideScrollView !== scrollView else { return }
        stopGlide()
        // The outline would hop from link to link as the page moves under the pointer; it
        // comes back when the page stops.
        hideTargetOutline()
        glideScrollView = scrollView
        glidePosition = scrollView.contentOffset
        glideLastStep = CACurrentMediaTime()
        let link = CADisplayLink(target: self, selector: #selector(stepGlide))
        link.add(to: .main, forMode: .common)
        glideLink = link
    }

    /// Moves the page (or the box under the pointer) along with the thumb, straight away.
    private func drag(dy: CGFloat) {
        if !scrollsInnerBox, let scrollView = activeWeb?.scrollView,
           scrollView.contentSize.height > scrollView.bounds.height + 1 {
            let maxY = scrollView.contentSize.height - scrollView.bounds.height
            let current = scrollView.contentOffset.y
            // Past either end the page gives way only a little, then springs back on release.
            let beyond = current < 0 || current > maxY
            let y = min(max(current + dy * (beyond ? 0.3 : 1), -150), maxY + 150)
            scrollView.setContentOffset(CGPoint(x: scrollView.contentOffset.x, y: y), animated: false)
            return
        }
        dragWithScript(dy: dy)
    }

    /// Lets the page carry on at `dy` points a second after the thumb lifts, slowing to a stop.
    private func coast(dy velocity: CGFloat) {
        let limit = Self.maxGlideSpeed
        let speed = min(max(velocity, -limit), limit)
        if !scrollsInnerBox, let scrollView = activeWeb?.scrollView,
           scrollView.contentSize.height > scrollView.bounds.height + 1 {
            // Always start, even without speed, so a page pulled past an end springs back.
            startGlide(on: scrollView)
            glideVelocity = CGPoint(x: 0, y: speed)
            return
        }
        if abs(speed) > 30 {
            glideWithScript(dx: 0, dy: speed / Self.glideRate)
        } else {
            scheduleHover(after: 0.1)
        }
    }

    /// Scrolls a box inside the page through the page script, combining moves while one is on
    /// its way so a busy page never gets a backlog.
    private func dragWithScript(dy: CGFloat) {
        pendingScriptDrag += dy
        guard !scriptDragInFlight, pendingScriptDrag != 0, pageIsResponsive() else { return }
        let amount = pendingScriptDrag
        pendingScriptDrag = 0
        scriptDragInFlight = true
        let target = pagePoint(pointerPosition)
        run(PageScripts.call("scroll", target.x, target.y, 0.0, amount, pageWidth, false)) { [weak self] _ in
            guard let self else { return }
            self.scriptDragInFlight = false
            if self.pendingScriptDrag != 0 {
                self.dragWithScript(dy: 0)
            }
        }
    }

    /// Moves the page one screen refresh along its glide, slowing it down; past either end, a
    /// spring pulls it back for a soft bounce.
    @objc private func stepGlide() {
        guard let scrollView = glideScrollView, scrollView === activeWeb?.scrollView else {
            stopGlide()
            return
        }
        let now = CACurrentMediaTime()
        let dt = CGFloat(min(now - glideLastStep, 1.0 / 20))
        glideLastStep = now
        // If the page moved itself (or was scrolled elsewhere), carry on from where it is.
        let shown = scrollView.contentOffset
        if abs(shown.x - glidePosition.x) > 2 || abs(shown.y - glidePosition.y) > 2 {
            glidePosition = shown
        }
        let maximum = CGPoint(
            x: max(0, scrollView.contentSize.width - scrollView.bounds.width),
            y: max(0, scrollView.contentSize.height - scrollView.bounds.height)
        )
        let decay = exp(-Self.glideRate * dt)
        func advance(_ position: inout CGFloat, _ velocity: inout CGFloat, upTo limit: CGFloat) -> Bool {
            let beyond = position < 0 ? position : (position > limit ? position - limit : 0)
            if beyond != 0 {
                // A critically damped spring: it eases back without wobbling.
                velocity += (-180 * beyond - 26.8 * velocity) * dt
            } else {
                velocity *= decay
            }
            position += velocity * dt
            let after = position < 0 ? position : (position > limit ? position - limit : 0)
            if abs(velocity) < 6 && abs(after) < 0.5 {
                velocity = 0
                position = min(max(position, 0), limit)
                return false
            }
            return true
        }
        let movingX = advance(&glidePosition.x, &glideVelocity.x, upTo: maximum.x)
        let movingY = advance(&glidePosition.y, &glideVelocity.y, upTo: maximum.y)
        scrollView.setContentOffset(glidePosition, animated: false)
        if !movingX && !movingY {
            stopGlide()
            // What's under the pointer has changed.
            scheduleHover(after: 0.1)
        }
    }

    private func stopGlide() {
        glideLink?.invalidate()
        glideLink = nil
        glideVelocity = .zero
        glideScrollView = nil
    }

    /// Slows a glide quickly, for when you start aiming the pointer.
    private func brakeGlide() {
        glideVelocity.x *= 0.7
        glideVelocity.y *= 0.7
    }

    /// Glides a box inside the page; the page script runs the same glide itself. Requests are
    /// combined while one is on its way, so a busy page gets one push instead of a backlog.
    private func glideWithScript(dx: CGFloat, dy: CGFloat) {
        pendingScriptScroll.x += dx
        pendingScriptScroll.y += dy
        guard !scriptScrollInFlight, pendingScriptScroll != .zero, pageIsResponsive() else { return }
        let amount = pendingScriptScroll
        pendingScriptScroll = .zero
        scriptScrollInFlight = true
        hideTargetOutline()
        let target = pagePoint(pointerPosition)
        run(PageScripts.call("glide", target.x, target.y, amount.x, amount.y, pageWidth)) { [weak self] _ in
            guard let self else { return }
            self.scriptScrollInFlight = false
            // The box glides for about a second; look at what's under the pointer after.
            self.scheduleHover(after: 1.0)
            if self.pendingScriptScroll != .zero {
                self.glideWithScript(dx: 0, dy: 0)
            }
        }
    }

    // MARK: Pointer

    @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
        guard !toolbarVisible, presentedViewController == nil else { return }
        let now = CACurrentMediaTime()
        switch gesture.state {
        case .began:
            panStart = (now, pointerPosition)
            swipeKind = .undecided
            lastTranslation = .zero
            pendingMove = .zero
            swipeSpeed = 0
            hint.hide()
            stopRestoring()
            showPointer()
            checkScroller()
        case .changed:
            let translation = gesture.translation(in: view)
            let delta = CGPoint(x: translation.x - lastTranslation.x, y: translation.y - lastTranslation.y)
            lastTranslation = translation
            let velocity = gesture.velocity(in: view)
            if swipeKind == .undecided {
                let quickVertical = abs(velocity.y) > 1200 && abs(velocity.y) > abs(velocity.x) * 2
                let quickSideways = abs(velocity.x) > 1800 && abs(velocity.x) > abs(velocity.y) * 3
                let settled = glideLink == nil && (lastSwipeSwitchedTab || now - lastSwipeEnd > 0.5)
                if quickVertical && !inTheater {
                    swipeKind = .scroll
                } else if quickSideways && settled && tabs.count > 1 && popup == nil {
                    swipeKind = .tabFlick
                    tabFlickStartVelocity = velocity
                } else {
                    swipeKind = .pointer
                }
                if swipeKind == .scroll {
                    // Touching the page while it glides catches it, as on an iPhone.
                    stopGlide()
                    hideTargetOutline()
                }
            }
            if swipeKind == .scroll {
                // The page follows the thumb: swipe up to move further down the page.
                drag(dy: -delta.y * dragGain)
                return
            }
            swipeSpeed = swipeSpeed * 0.8 + hypot(velocity.x, velocity.y) * 0.2
            // A steady speed, with a little extra reach on long, fast swipes.
            let gain = (0.17 + min(swipeSpeed / 9000, 0.13)) * pointerSpeed
            pendingMove.x += delta.x * gain
            pendingMove.y += delta.y * gain
            // While it could still be a flick to another tab the pointer waits; a swipe that
            // keeps going is moving the pointer after all.
            if swipeKind == .tabFlick {
                guard let start = panStart, now - start.time > Self.tabFlickTime else { return }
                swipeKind = .pointer
                PageHealthLog.record("flick", url: nil, detail: String(
                    format: "ignored: still going after %.2fs, start %.0f,%.0f",
                    Self.tabFlickTime, tabFlickStartVelocity.x, tabFlickStartVelocity.y))
            }
            // Ignore sub-point twitches from a resting thumb; they still count once they add up.
            if hypot(pendingMove.x, pendingMove.y) >= 1 {
                movePointer(by: pendingMove)
                pendingMove = .zero
            }
        case .ended, .cancelled:
            let velocity = gesture.velocity(in: view)
            let switchesTab = swipeKind == .tabFlick && isTabFlick(gesture, velocity: velocity, now: now)
            if swipeKind == .scroll {
                // Let go and the page coasts on at the thumb's speed; rest the thumb first and
                // it stays where it is.
                coast(dy: -velocity.y * dragGain)
            } else if switchesTab {
                // Flick left for the next tab, right for the one before.
                pendingMove = .zero
                flickToTab(velocity.x < 0 ? 1 : -1)
            } else if pendingMove != .zero {
                movePointer(by: pendingMove)
                pendingMove = .zero
            }
            lastSwipeSwitchedTab = switchesTab
            lastSwipeEnd = now
            panStart = nil
            swipeKind = .undecided
            scheduleHide()
        default:
            break
        }
    }

    /// Whether a quick sideways swipe that has just ended was a flick to another tab: short,
    /// fast to the end, and straight across a fair part of the clickpad, unlike nudging the
    /// pointer or a sideways wobble while scrolling.
    private func isTabFlick(_ gesture: UIPanGestureRecognizer, velocity: CGPoint, now: CFTimeInterval) -> Bool {
        guard let start = panStart else { return false }
        let elapsed = now - start.time
        let travel = gesture.translation(in: view)
        // Deliberate flicks on the TV ended at 4,100 to 9,900 points a second and travelled 750
        // to 1,470 points in 0.12 to 0.2 seconds.
        let flick = elapsed <= Self.tabFlickTime && abs(velocity.x) > 3500
            && abs(travel.x) > max(600, abs(travel.y) * 3)
        // Test-only for now: a record of near-flicks, to tune these numbers from real swipes.
        PageHealthLog.record("flick", url: nil, detail: String(
            format: "%@ start %.0f,%.0f end %.0f,%.0f travel %.0f,%.0f in %.2fs",
            flick ? "switched" : "ignored", tabFlickStartVelocity.x, tabFlickStartVelocity.y,
            velocity.x, velocity.y, travel.x, travel.y, elapsed))
        return flick
    }

    private func movePointer(by delta: CGPoint) {
        let bounds = view.bounds.insetBy(dx: 6, dy: 6)
        var point = CGPoint(x: pointerPosition.x + delta.x, y: pointerPosition.y + delta.y)
        var overflow = CGPoint.zero
        if point.x < bounds.minX {
            overflow.x = point.x - bounds.minX
            point.x = bounds.minX
        } else if point.x > bounds.maxX {
            overflow.x = point.x - bounds.maxX
            point.x = bounds.maxX
        }
        if point.y < bounds.minY {
            overflow.y = point.y - bounds.minY
            point.y = bounds.minY
        } else if point.y > bounds.maxY {
            overflow.y = point.y - bounds.maxY
            point.y = bounds.maxY
        }
        setPointer(point)
        // Pushing past the left or right edge glides the page sideways, speeding up as you keep
        // pushing. The top and bottom edges just stop the pointer: flicks scroll up and down,
        // following the thumb, and pushing the other way at those edges would fight them.
        // Moving the pointer anywhere else slows a glide to a stop so you can aim.
        if overflow.x != 0 && !inTheater {
            glide(dx: overflow.x * 1.6, dy: 0)
        } else if let start = panStart, CACurrentMediaTime() - start.time > 0.2 {
            brakeGlide()
        }
        scheduleHover()
    }

    private func setPointer(_ point: CGPoint) {
        pointerPosition = point
        let now = CACurrentMediaTime()
        trail.append((now, point))
        trail.removeAll { now - $0.time > 0.4 }
    }

    /// Eases the drawn pointer toward its real position, once per screen refresh.
    @objc private func stepPointer() {
        let dx = pointerPosition.x - drawnPointer.x
        let dy = pointerPosition.y - drawnPointer.y
        guard dx != 0 || dy != 0 else { return }
        if abs(dx) < 0.5 && abs(dy) < 0.5 {
            drawnPointer = pointerPosition
        } else {
            drawnPointer.x += dx * 0.45
            drawnPointer.y += dy * 0.45
        }
        pointer.center = drawnPointer
    }

    private func pointerPoint(before interval: CFTimeInterval) -> CGPoint {
        let cutoff = CACurrentMediaTime() - interval
        return trail.last(where: { $0.time <= cutoff })?.point ?? trail.first?.point ?? pointerPosition
    }

    private func scheduleHover(after delay: CFTimeInterval = 0) {
        hoverWork?.cancel()
        let wait = max(delay, 0.1 - (CACurrentMediaTime() - lastHover))
        let work = DispatchWorkItem { [weak self] in self?.hover() }
        hoverWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: work)
    }

    /// Notes how far down the page you are, so a page tvOS had to stop can come back there.
    private func rememberScrollPosition() {
        guard let tab = currentTab, !tab.restoreScrollOnLoad, let y = tab.web?.scrollView?.contentOffset.y, y > 0 else { return }
        tab.scrollY = y
    }

    private func hover() {
        rememberScrollPosition()
        // One check at a time: if the page is slow to answer, the next check simply waits.
        guard !hoverInFlight else {
            hoverAgain = true
            return
        }
        guard pageIsResponsive() else { return }
        hoverInFlight = true
        lastHover = CACurrentMediaTime()
        let target = pagePoint(pointerPosition)
        let page = activeWeb
        run(PageScripts.call("hover", target.x, target.y, pageWidth)) { [weak self] result in
            guard let self else { return }
            self.hoverInFlight = false
            if self.hoverAgain {
                self.hoverAgain = false
                self.scheduleHover()
            }
            let info = result as? [String: Any]
            self.pointer.style = (info?["kind"] as? String).flatMap(PointerView.Style.init(rawValue:)) ?? .normal
            let rect = (info?["rect"] as? [NSNumber])?.map { CGFloat($0.doubleValue) }
            if let rect, rect.count == 4, self.pointerVisible, !self.toolbarVisible, !self.inTheater {
                let pageRect = CGRect(x: rect[0], y: rect[1], width: rect[2], height: rect[3])
                self.showTargetOutline(page.map { $0.convert(pageRect, to: self.view) } ?? pageRect)
            } else {
                self.hideTargetOutline()
            }
        }
    }

    /// Outlines what a click will select, like a focused item elsewhere on tvOS.
    private func showTargetOutline(_ rect: CGRect) {
        let frame = rect.insetBy(dx: -8, dy: -6)
        if targetOutline.alpha == 0 {
            targetOutline.frame = frame
            UIView.animate(withDuration: 0.15) { self.targetOutline.alpha = 1 }
        } else {
            UIView.animate(withDuration: 0.15, delay: 0, options: [.beginFromCurrentState]) {
                self.targetOutline.frame = frame
            }
        }
    }

    private func hideTargetOutline() {
        guard targetOutline.alpha > 0 else { return }
        UIView.animate(withDuration: 0.15) { self.targetOutline.alpha = 0 }
    }

    private func showPointer() {
        guard !toolbarVisible else { return }
        pointerVisible = true
        UIView.animate(withDuration: 0.15) { self.pointer.alpha = 1 }
        scheduleHide()
    }

    private func scheduleHide() {
        hideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.hidePointer() }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (inTheater ? 2.5 : 6), execute: work)
    }

    private func hidePointer() {
        hideWork?.cancel()
        pointerVisible = false
        UIView.animate(withDuration: 0.4) { self.pointer.alpha = 0 }
        hideTargetOutline()
    }

    private func setTheater(_ on: Bool) {
        inTheater = on
        if on {
            hideToolbar()
            hidePointer()
            progressBar.alpha = 0
        } else {
            showPointer()
        }
    }

    // MARK: Menu

    private func showToolbar() {
        guard !toolbarVisible, web != nil else { return }
        captureCover()
        refreshToolbar()
        toolbarVisible = true
        canvas.focusable = false
        hidePointer()
        hint.hide()
        toolbarHost.view.alpha = 0
        toolbarHost.view.isHidden = false
        UIView.animate(withDuration: 0.2) { self.toolbarHost.view.alpha = 1 }
        toolbarModel.openCount += 1
        setNeedsFocusUpdate()
        updateFocusIfNeeded()
    }

    private func hideToolbar() {
        guard toolbarVisible else { return }
        toolbarVisible = false
        canvas.focusable = true
        UIView.animate(withDuration: 0.2, animations: {
            self.toolbarHost.view.alpha = 0
        }, completion: { _ in
            if !self.toolbarVisible { self.toolbarHost.view.isHidden = true }
        })
        setNeedsFocusUpdate()
        updateFocusIfNeeded()
        showPointer()
    }

    private func refreshToolbar() {
        guard let web else { return }
        toolbarModel.address = web.url?.absoluteString ?? ""
        toolbarModel.canGoBack = web.canGoBack
        toolbarModel.canGoForward = web.canGoForward
        toolbarModel.isLoading = web.isLoading
        toolbarModel.isFavorite = web.url.map(library.isFavorite) ?? false
        toolbarModel.isMobileSite = web.url.map(library.prefersMobileSite) ?? false
        toolbarModel.zoomText = "\(Int((zoom * 100).rounded()))%"
        toolbarModel.pointerSpeedName = pointerSpeedName
    }

    private func perform(_ action: ToolbarAction) {
        guard let web else { return }
        switch action {
        case .home:
            leavePage { [weak self] in self?.close() }
        case .back:
            hideToolbar()
            goBackOnePage()
        case .forward:
            hideToolbar()
            leavePage { web.goForward() }
        case .reload:
            hideToolbar()
            let current = web.url
            leavePage({ web.reload() }, afterStopping: { [weak self] in
                if let current { self?.load(current) }
            })
        case .stop:
            web.stopLoading()
            refreshToolbar()
        case .editAddress:
            hideToolbar()
            let current = web.url?.host ?? ""
            let entry = AddressSearchViewController(library: library, prompt: current.isEmpty ? "Search or enter website" : "Search or enter website (now \(current))") { [weak self] text in
                guard let self, let text, let url = URLInput.resolve(text) else { return }
                self.leavePage { [weak self] in self?.load(url) }
            }
            present(entry, animated: true)
        case .favorite:
            guard let url = web.url else { return }
            run(PageScripts.call("info")) { [weak self] result in
                guard let self else { return }
                let icon = ((result as? [String: Any])?["icon"] as? String).flatMap(URL.init(string:))
                self.library.toggleFavorite(url: url, title: web.title ?? "", iconURL: icon)
                self.refreshToolbar()
                self.toast.show(self.library.isFavorite(url) ? "Added to Favorites" : "Removed from Favorites", for: 2)
            }
        case .theater:
            hideToolbar()
            toggleFullScreen()
        case .siteVersion:
            guard let url = web.url else { return }
            setMobileSite(!library.prefersMobileSite(url), for: url)
        case .pointerSpeed:
            let speeds = Self.pointerSpeeds
            let index = speeds.firstIndex { $0.name == pointerSpeedName } ?? 1
            pointerSpeedName = speeds[(index + 1) % speeds.count].name
            refreshToolbar()
        case .zoomIn, .zoomOut:
            let step: CGFloat = action.isZoomIn ? 0.1 : -0.1
            guard let url = web.url else { return }
            let newZoom = max(0.5, min(2.5, ((zoom + step) * 10).rounded() / 10))
            library.setZoom(newZoom, for: url)
            web.layoutZoom = newZoom * Self.baseZoom
            refreshToolbar()
        case .selectTab(let index):
            hideToolbar()
            if index != currentTabIndex { switchToTab(at: index) }
        case .newTab:
            hideToolbar()
            startNewTab()
        case .closeTab:
            hideToolbar()
            closeTab(at: currentTabIndex)
        case .help:
            hideToolbar()
            hint.show(for: 12)
        case .dismiss:
            hideToolbar()
        }
    }

    /// Switches a site between its desktop and mobile versions and reloads it.
    private func setMobileSite(_ mobile: Bool, for url: URL) {
        library.setPrefersMobileSite(mobile, for: url)
        hideToolbar()
        toast.show(mobile ? "Showing the mobile site. Videos often play better there." : "Showing the desktop site.", for: 3)
        web?.loadURL(url)
    }

    // MARK: Screen saver

    /// Holds off the screen saver while a page is making sound. tvOS counts only the remote as
    /// using the TV, so it would cover a page you're following as it's read aloud. Apple's own
    /// player does this for full-screen video.
    private func updateScreenSaver() {
        quietWork?.cancel()
        quietWork = nil
        let app = UIApplication.shared
        if web?.isPlayingAudio == true || popup?.isPlayingAudio == true {
            app.isIdleTimerDisabled = true
            return
        }
        guard app.isIdleTimerDisabled else { return }
        let work = DispatchWorkItem { app.isIdleTimerDisabled = false }
        quietWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.quietTime, execute: work)
    }

    // MARK: Messages from the page

    private func handle(message body: [String: Any]) {
        switch body["type"] as? String {
        case "input":
            presentTextEntry(body)
        case "select":
            presentChoices(body)
        case "media":
            mediaSeen = true
            if body["playing"] as? Bool == true, !inTheater, presentedViewController == nil,
               let page = currentPageKey, fullScreenTipPage != page {
                fullScreenTipPage = page
                toast.show("Hold Play/Pause to watch full screen.", for: 4)
            }
        case "video":
            playInNativePlayer(body)
        case "theater":
            setTheater(body["on"] as? Bool == true)
        case "verification":
            if let page = currentPageKey, verificationNoticePage != page {
                verificationNoticePage = page
                toast.show("Clicks can\u{2019}t pass \u{201C}verify you\u{2019}re human\u{201D} checks; they need a real touch. Some pass on their own after a few seconds. Press Back to leave the page.", for: 8)
            }
        case "clicking":
            blockedPopup.noteClick(again: body["again"] as? Bool == true)
        case "popupBlocked":
            // Lantern shows one window at a time, so one opened by a window can't be offered.
            if popup == nil, let url = (body["url"] as? String).flatMap(URL.init(string:)), let host = url.host,
               blockedPopup.noteBlocked(url) {
                toast.show("Blocked a pop-up from \(host). Click again to open it.", for: 5)
            } else {
                toast.show("Blocked a pop-up", for: 2)
            }
        case "adBlocked":
            toast.show("Blocked a jump to an ad page", for: 2)
        case "cantOpen":
            let name = body["name"] as? String ?? ""
            toast.show(name.isEmpty ? "This file can\u{2019}t be opened here." : "\u{201C}\(name)\u{201D} can\u{2019}t be opened here.", for: 4)
        case "bigBlur":
            PageHealthLog.record("blur", url: web?.url, detail: body["detail"] as? String ?? "")
        default:
            break
        }
    }

    private func presentTextEntry(_ body: [String: Any]) {
        guard presentedViewController == nil else { return }
        let original = body["value"] as? String ?? ""
        let entry = TextEntryViewController(
            prompt: body["label"] as? String ?? "",
            text: original,
            inputType: body["inputType"] as? String ?? "text"
        ) { [weak self] text, exit in
            guard let self, exit == .done || text != original else { return }
            self.run(PageScripts.call("setText", text, exit == .done))
        }
        present(entry, animated: true)
    }

    private func presentChoices(_ body: [String: Any]) {
        guard presentedViewController == nil, let options = body["options"] as? [[String: Any]], !options.isEmpty else { return }
        let label = body["label"] as? String ?? ""
        let selected = body["selectedIndex"] as? Int ?? -1
        let sheet = UIAlertController(title: label.isEmpty ? nil : label, message: nil, preferredStyle: .actionSheet)
        for (index, option) in options.enumerated() where option["disabled"] as? Bool != true {
            let title = option["label"] as? String ?? ""
            sheet.addAction(UIAlertAction(title: index == selected ? "✓ \(title)" : title, style: .default) { [weak self] _ in
                self?.run(PageScripts.call("choose", index))
            })
        }
        sheet.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        present(sheet, animated: true)
    }
}

// MARK: Testing

extension BrowserViewController {
    /// Simulates the remote for testing in the simulator; see TestServer.
    func debug(_ command: [String: Any], reply: @escaping (Any?) -> Void) {
        if let script = command["js"] as? String {
            run(script, completion: reply)
            return
        }
        if let move = command["move"] as? [Double], move.count == 2 {
            showPointer()
            movePointer(by: CGPoint(x: move[0], y: move[1]))
            return reply("\(pointerPosition)")
        }
        let presses: [String: UIPress.PressType] = [
            "select": .select, "menu": .menu, "playPause": .playPause,
            "up": .upArrow, "down": .downArrow, "left": .leftArrow, "right": .rightArrow,
        ]
        if let name = command["press"] as? String, let type = presses[name] {
            pressBegan(type)
            let hold = command["hold"] as? Double ?? 0.05
            DispatchQueue.main.asyncAfter(deadline: .now() + hold) {
                self.pressEnded(type)
                reply(name)
            }
            return
        }
        if let mobile = command["mobile"] as? Bool, let url = web?.url {
            setMobileSite(mobile, for: url)
            return reply(mobile)
        }
        if command["engine"] != nil {
            return reply(LanternWebView.engineDiagnostics())
        }
        if command["noRules"] != nil {
            web?.removeContentRules()
            return reply("rules removed")
        }
        if let scale = command["renderScale"] as? Double {
            web?.renderScale = CGFloat(scale)
            return reply("renderScale \(web?.renderScale ?? -1)")
        }
        if let zoom = command["zoom"] as? Double {
            web?.pageZoom = 1
            web?.layoutZoom = CGFloat(zoom)
            return reply("zoom \(zoom)")
        }
        if let action = command["action"] as? String {
            switch action {
            case "editAddress":
                perform(.editAddress)
                return reply("address entry")
            case "newTab": perform(.newTab)
            case "closeTab": perform(.closeTab)
            case "nextTab": perform(.selectTab((currentTabIndex + 1) % max(1, tabs.count)))
            case "firstTab": perform(.selectTab(0))
            case "flickNext": flickToTab(1)
            case "flickPrevious": flickToTab(-1)
            case "unloadOthers": memoryIsLow()
            case "tabs":
                return reply(tabs.enumerated().map { index, tab in
                    "\(index == currentTabIndex ? "*" : " ")\(index): \(tab.web == nil ? "unloaded" : "loaded") \(tab.url?.host ?? "-") y=\(Int(tab.web?.scrollView?.contentOffset.y ?? tab.scrollY)) cover=\(tab.cover?.count ?? 0) state=\(tab.savedState?.count ?? 0) media=\(tab.mediaSeen) theater=\(tab.inTheater) back=\(tab.web?.canGoBack ?? false) video=\(tab.videoTime.map { Int($0) } ?? -1) pageMB=\(tab.web.map { $0.pageMemoryFootprint / 1_048_576 } ?? 0)"
                }.joined(separator: " | ") + " | covered=\(coverView.superview != nil) nowTheater=\(inTheater) nowMedia=\(mediaSeen)")
            case "zoomIn": perform(.zoomIn)
            case "zoomOut": perform(.zoomOut)
            default: break
            }
            return reply(toolbarModel.zoomText)
        }
        #if targetEnvironment(simulator)
        if let exit = command["endEntry"] as? String, ["done", "back"].contains(exit),
           let entry = presentedViewController as? TextEntryViewController {
            entry.simulateExit(exit == "done" ? .done : .back)
            return reply(exit)
        }
        #endif
        if let words = command["dictate"] as? String {
            (presentedViewController as? TextEntryViewController)?.simulateDictation(
                words, pieces: command["pieces"] as? Int ?? 1, quietly: command["quietly"] != nil)
            return reply(presentedViewController is TextEntryViewController ? "dictated" : "no keyboard open")
        }
        if command["captions"] != nil {
            return reply((presentedViewController as? NativePlayerViewController)?.captionStatus ?? "no player open")
        }
        if let action = command["subtitles"] as? String {
            return reply((presentedViewController as? NativePlayerViewController)?.subtitlesDebug(action) ?? "no player open")
        }
        if command["playerStats"] != nil {
            let player = presentedViewController as? NativePlayerViewController
            let stats = player?.customInfoViewControllers.first as? PlaybackStatsViewController
            if let stats, command["playerStats"] as? String == "pin" {
                stats.togglePin()
                return reply("overlay: " + (stats.overlay.isHidden ? "hidden" : stats.overlay.text))
            }
            if let stats, command["playerStats"] as? String == "image" {
                // Draw the tab as the panel shows it, to check the layout.
                stats.loadViewIfNeeded()
                stats.view.frame = CGRect(x: 0, y: 0, width: view.bounds.width, height: stats.preferredContentSize.height)
                stats.view.backgroundColor = .darkGray
                _ = stats.debugText()
                stats.view.layoutIfNeeded()
                let image = UIGraphicsImageRenderer(bounds: stats.view.bounds).image { context in
                    stats.view.layer.render(in: context.cgContext)
                }
                let file = FileManager.default.temporaryDirectory.appendingPathComponent("stats.png")
                try? image.pngData()?.write(to: file)
                return reply(file.path)
            }
            return reply(stats?.debugText() ?? "no player open")
        }
        if let distance = command["drag"] as? Double {
            // Test-only: a scroll swipe of `distance` points in ten steps, then a coast.
            for step in 0..<10 {
                DispatchQueue.main.asyncAfter(deadline: .now() + Double(step) / 60) { self.drag(dy: CGFloat(distance) / 10) }
            }
            let speed = CGFloat(command["coast"] as? Double ?? 0)
            DispatchQueue.main.asyncAfter(deadline: .now() + 10.0 / 60) { self.coast(dy: speed) }
            return reply("dragged")
        }
        if let text = command["searchText"] as? String {
            (presentedViewController as? AddressSearchViewController)?.debugSetText(text)
            return reply(presentedViewController is AddressSearchViewController ? "set" : "no address bar open")
        }
        if command["suggestions"] != nil {
            return reply((presentedViewController as? AddressSearchViewController)?.debugRows.joined(separator: " | ") ?? "no address bar open")
        }
        if let index = command["pick"] as? Int {
            (presentedViewController as? AddressSearchViewController)?.debugPick(index)
            return reply("picked \(index)")
        }
        if let letter = command["keypress"] as? String {
            (presentedViewController as? TextEntryViewController)?.simulateKeyPress(letter)
            return reply("typed \(letter)")
        }
        if command["dismiss"] != nil {
            presentedViewController?.dismiss(animated: true)
            return reply("dismissed")
        }
        if let text = command["log"] as? String {
            // Test-only: what WebKit logs in the next second that contains `text`. A page that
            // starts loading an address logs its memory ("_mb"), even on a real Apple TV.
            let start = Date()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                DispatchQueue.global().async {
                    let lines = TestServer.log(since: start, containing: text)
                    DispatchQueue.main.async { reply(lines.joined(separator: "\n")) }
                }
            }
            return
        }
        if command["layers"] != nil, let root = web?.layer {
            // Test-only: every drawn layer of the page, largest first, with roughly how many
            // megabytes its picture takes.
            var found: [(Double, String)] = []
            func visit(_ layer: CALayer, _ depth: Int, _ path: String) {
                let name = layer.name ?? String(describing: type(of: layer))
                if layer.contents != nil {
                    let scale = layer.contentsScale
                    let size = layer.bounds.size
                    let bytes = Double(size.width * size.height * scale * scale * 4) / 1_048_576
                    let spot = layer.convert(layer.bounds, to: root)
                    found.append((bytes, String(format: "%.1f MB %.0fx%.0f @%.2f at %.0f,%.0f ", bytes, size.width, size.height, scale, spot.minX, spot.minY) + path + "/" + name))
                }
                for child in layer.sublayers ?? [] { visit(child, depth + 1, String((path + "/" + name).suffix(110))) }
            }
            visit(root, 0, "")
            let total = found.reduce(0) { $0 + $1.0 }
            found.sort { $0.0 > $1.0 }
            return reply(String(format: "%d drawn layers, %.0f MB\n", found.count, total) + found.prefix(60).map(\.1).joined(separator: "\n"))
        }
        if command["toolbar"] as? String == "hide" {
            hideToolbar()
        }
        reply("pageMB \((web?.pageMemoryFootprint ?? 0) / 1_048_576) presented \(presentedViewController.map { String(describing: type(of: $0)) } ?? "none") outline \(targetOutline.alpha > 0) toolbar \(toolbarVisible) theater \(inTheater) media \(mediaSeen) sound \(web?.isPlayingAudio ?? false) screenStaysOn \(UIApplication.shared.isIdleTimerDisabled) pointer \(pointerPosition) style \(pointer.style)")
    }
}

private extension ToolbarAction {
    var isZoomIn: Bool {
        if case .zoomIn = self { return true }
        return false
    }
}

extension BrowserViewController: LanternWebViewDelegate {
    func webViewStateDidChange(_ webView: LanternWebView) {
        guard webView === web else {
            if webView === popup {
                updatePopupTitle()
            } else if let tab = tab(for: webView) {
                noteAddress(of: tab, from: webView)
                publishTabs()
            }
            return
        }
        if let tab = currentTab {
            noteAddress(of: tab, from: webView)
        }
        let loading = webView.isLoading
        progressBar.setProgress(Float(webView.estimatedProgress), animated: true)
        UIView.animate(withDuration: 0.3) {
            self.progressBar.alpha = loading && !self.inTheater ? 1 : 0
        }

        let key = webView.url.map(Library.key(for:))
        if key != currentPageKey {
            currentPageKey = key
            resetPageWork()
            if let url = webView.url { notePageVisit(url) }
            if let url = webView.url {
                webView.layoutZoom = library.zoom(for: url) * Self.baseZoom
                webView.renderScale = renderScale(for: url)
            }
            mediaSeen = false
            if inTheater { setTheater(false) }
            onPageChange?(currentSite)
            publishTabs()
            // Sites like ChatGPT, LinkedIn and YouTube change pages without loading a new one, so
            // there's no finished load to record. Save the page once its title has caught up.
            if !loading, let url = webView.url, ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self, weak webView] in
                    guard let self, let webView, webView === self.web, webView.url == url else { return }
                    self.library.recordVisit(url: url, title: webView.title ?? "", iconURL: nil)
                    self.onPageChange?(self.currentSite)
                }
            }
        }
        if toolbarVisible {
            toolbarModel.canGoBack = webView.canGoBack
            toolbarModel.canGoForward = webView.canGoForward
            toolbarModel.isLoading = loading
        }
    }

    func webViewPlayingAudioDidChange(_ webView: LanternWebView) {
        updateScreenSaver()
    }

    func webView(_ webView: LanternWebView, didFinishLoading url: URL?) {
        guard webView === web, let url else { return }
        // Lantern's own notices (like a blocked site's) aren't pages to remember.
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return }
        // A tab that was unloaded comes back where you were.
        if let tab = currentTab {
            returnToVideo(of: tab, in: webView)
            if tab.restoreScrollOnLoad { restoreScroll(of: tab, in: webView) }
        }
        publishTabs()
        run(PageScripts.call("info"), in: webView) { [weak self] result in
            guard let self else { return }
            let icon = ((result as? [String: Any])?["icon"] as? String).flatMap(URL.init(string:))
            self.library.recordVisit(url: url, title: webView.title ?? "", iconURL: icon)
            self.onPageChange?(self.currentSite)
        }
        // Give the page a moment to draw before taking the home screen snapshot.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, webView.url == url else { return }
            self.saveSnapshot()
        }
    }

    func webViewDidDrawPage(_ webView: LanternWebView) {
        // A returning tab can usually go back to where you were well before it finishes loading.
        guard webView === web, let tab = currentTab else { return }
        returnToVideo(of: tab, in: webView)
        if tab.restoreScrollOnLoad { restoreScroll(of: tab, in: webView) }
    }

    func webViewContentProcessDidTerminate(_ webView: LanternWebView) {
        if webView === popup {
            closePopup()
            return
        }
        // A background tab whose page stopped just reloads when you return to it.
        if webView !== web, let tab = tab(for: webView) {
            unload(tab)
            return
        }
        // On the TV, a page tvOS stops for lack of memory is reported as a crash. Free everything
        // else before it reloads.
        memoryIsLow()
        let reasons = [0: "too much memory", 1: "too much CPU", 2: "stopped by the app", 3: "crashed"]
        let reason = reasons[webView.lastStopReason] ?? "no reason given"
        let url = webView.url ?? currentTab?.url
        PageHealthLog.record("stopped", url: url, detail: "\(reason), drawn at \(webView.renderScale)x")
        resetPageWork()
        // Lantern shut down a frozen page on purpose; carry on with what you asked for.
        if let action = afterFrozenPageStops {
            afterFrozenPageStops = nil
            action()
            return
        }
        let now = Date()
        defer { lastPageCrash = now }
        let site = url.flatMap(Library.siteKey(for:))
        let alreadyLight = site.map(lightSites.contains) ?? false
        // The page comes back drawn lighter. One that runs out again right away even then is left
        // alone instead of looping.
        if alreadyLight, let last = lastPageCrash, now.timeIntervalSince(last) < 60 {
            toast.show("This page keeps running out of memory, so it won\u{2019}t be reloaded again. Press Back to leave it, or close other apps on the TV to free memory.", for: 9)
        } else {
            if let site { lightSites.insert(site) }
            webView.renderScale = renderScale(for: url)
            let what = webView.lastStopReason == 3 ? "This page crashed" : "This page ran out of memory"
            toast.show(alreadyLight ? "\(what) and was reloaded." : "\(what), so it was reloaded drawn a little less sharply, which takes less memory.", for: 5)
            rememberScrollPosition()
            currentTab?.restoreScrollOnLoad = true
            webView.reload()
        }
    }

    func webView(_ webView: LanternWebView, shouldOpenPopupFor url: URL) -> Bool {
        webView === web && popup == nil
            && (PopupPolicy.allows(url, openedFrom: webView.url) || blockedPopup.allows(url))
    }

    func webView(_ webView: LanternWebView, shouldBlockURL url: URL, mainFrame isMainFrame: Bool) -> Bool {
        guard let category = SiteBlocklist.category(of: url) else { return false }
        guard isMainFrame else { return true }
        // A typed address already shows as the page's address, so nothing worth staying on is
        // left; say why the page is empty. A link from another page just stays put.
        let nothingToShow = webView.url.map { SiteBlocklist.category(of: $0) != nil } ?? true
        if nothingToShow, let notice = SiteBlocklist.noticePage(for: category) {
            DispatchQueue.main.async { webView.loadURL(notice) }
        } else {
            toast.show(category.notice, for: 4)
        }
        return true
    }

    func webView(_ webView: LanternWebView, replacementFor url: URL) -> URL? {
        SiteBlocklist.safeSearchURL(for: url)
    }

    func webView(_ webView: LanternWebView, startOwnSchemeTask task: LanternSchemeTask) {
        PDFViewer.shared.start(task)
    }

    func webView(_ webView: LanternWebView, didReadPDF data: Data, fromAddress address: URL) {
        PDFViewer.shared.keep(data, for: address)
    }

    func webView(_ webView: LanternWebView, didOpenPopup newPopup: LanternWebView) {
        blockedPopup = BlockedPopup()
        showPopup(newPopup)
    }

    func webViewDidClose(_ webView: LanternWebView) {
        if webView === popup { closePopup() }
    }

    func webView(_ webView: LanternWebView, didFailWithError error: Error) {
        toast.show(error.localizedDescription, for: 5)
    }

    func webView(_ webView: LanternWebView, didReceiveMessage body: Any) {
        if let body = body as? [String: Any] { handle(message: body) }
    }

    func webView(_ webView: LanternWebView, showAlert message: String, confirm isConfirm: Bool, completion: @escaping (Bool) -> Void) {
        guard presentedViewController == nil else {
            completion(false)
            return
        }
        let alert = UIAlertController(title: webView.url?.host, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in completion(true) })
        if isConfirm {
            alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in completion(false) })
        }
        present(alert, animated: true)
    }
}
