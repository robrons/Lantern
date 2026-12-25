import AVKit
import UIKit

/// The Subtitles button in the full-screen player's control bar. As soon as a video starts it
/// works out what's playing and looks for subtitles on OpenSubtitles.com, so the menu already
/// lists the best matches when it's opened: pick one and it shows straight away, lined up with
/// the dialogue by listening to the video's sound. Timing nudges them earlier or later by hand.
/// Each video remembers its pick and timing.
final class PlayerSubtitles {
    struct Video {
        var url: URL
        /// The page it came from, which identifies the video across visits.
        var pageURL: URL?
        /// Titles the page gave it, most specific first.
        var pageTitles: [String]
        var isLive: Bool
        /// How the player opens the video, for listening to its sound the same way.
        var assetOptions: [String: Any]
        /// Adds the headers and cookies the video's host expects.
        var makeRequest: (URL) -> URLRequest
    }

    /// Called when the menu needs rebuilding.
    var onChange: (() -> Void)?
    /// Shows a short message over the video.
    var onNotice: ((String) -> Void)?

    private let video: Video
    private let overlay: CaptionOverlay
    private weak var host: AVPlayerViewController?
    private var started = false
    private var guess: VideoGuess?
    private var movieHash: String?
    private var hashed = false
    private var language = SubtitleMemory.language
    /// Search results, best first.
    private var results: [OpenSubtitles.Subtitle] = []
    /// Set when searching for a title the viewer picked rather than the guess.
    private var imdbID: Int?
    private var searching = false
    private var problem: String?
    private var chosen: Int?
    private var downloading: Int?
    /// The chosen subtitle's lines.
    private var cues: [NativePlayerViewController.Captions.Cue] = []
    private var aligning = false
    private var alignTask: Task<SubtitleSync.Match?, Never>?
    private var searchTask: Task<Void, Never>?
    /// The stream's own subtitles, which Apple's player has a button for.
    private var streamSubtitles: AVMediaSelectionGroup?

    init(video: Video, overlay: CaptionOverlay, host: AVPlayerViewController) {
        self.video = video
        self.overlay = overlay
        self.host = host
    }

    private var videoKey: String {
        let url = video.pageURL ?? video.url
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        parts?.fragment = nil
        return parts?.string ?? url.absoluteString
    }

    /// Whether this video had subtitles picked before; they're back on already.
    var restored: Bool { chosen != nil }

    /// Turns back on the subtitles picked for this video last time, then looks for more.
    func start() {
        guard !started, let player = host?.player else { return }
        started = true
        Task { @MainActor [weak self] in
            guard let group = try? await player.currentItem?.asset.loadMediaSelectionGroup(for: .legible),
                  !group.options.isEmpty, let self else { return }
            self.streamSubtitles = group
            if self.chosen != nil { self.turnOffPlayerSubtitles() }
            self.onChange?()
        }
        if let choice = SubtitleMemory.choice(for: videoKey), let text = OpenSubtitles.cachedText(choice.fileID) {
            let cues = CaptionOverlay.parse(webVTT: text)
            if !cues.isEmpty {
                language = choice.language
                chosen = choice.fileID
                self.cues = cues
                overlay.offset = choice.offset
                overlay.scale = choice.scale ?? 1
                overlay.start(cues, with: player)
                turnOffPlayerSubtitles()
            }
        }
        onChange?()
        guard OpenSubtitles.isConfigured else { return }
        searchTask = Task { @MainActor [weak self] in
            await self?.identify()
            await self?.search()
        }
    }

    func stop() {
        searchTask?.cancel()
        alignTask?.cancel()
    }

    // MARK: Finding the video and its subtitles

    @MainActor
    private func identify() async {
        var metadataTitle: String?
        if let asset = host?.player?.currentItem?.asset,
           let items = try? await asset.load(.commonMetadata),
           let item = AVMetadataItem.metadataItems(from: items, filteredByIdentifier: .commonIdentifierTitle).first {
            metadataTitle = try? await item.load(.stringValue)
        }
        guess = VideoGuess.from(videoURL: video.url, metadataTitle: metadataTitle,
                                pageTitles: video.pageTitles, host: video.pageURL?.host)
        if !hashed {
            hashed = true
            movieHash = await OpenSubtitles.movieHash(of: video.url, makeRequest: video.makeRequest)
        }
    }

    @MainActor
    private func search() async {
        guard let guess else {
            problem = "Couldn't tell what this video is."
            onChange?()
            return
        }
        searching = true
        problem = nil
        onChange?()
        do {
            let found = try await OpenSubtitles.shared.search(guess, language: language, movieHash: movieHash, imdbID: imdbID)
            guard !Task.isCancelled else { return }
            results = found
            if found.isEmpty { problem = "No \(SubtitleMemory.name(of: language)) subtitles found." }
        } catch {
            results = []
            problem = error.localizedDescription
        }
        searching = false
        onChange?()
    }

    private func searchAgain() {
        searchTask?.cancel()
        results = []
        searchTask = Task { @MainActor [weak self] in await self?.search() }
    }

    // MARK: Choosing

    @MainActor
    private func choose(_ subtitle: OpenSubtitles.Subtitle) async {
        guard let player = host?.player else { return }
        downloading = subtitle.fileID
        onChange?()
        defer {
            downloading = nil
            onChange?()
        }
        do {
            let download = try await OpenSubtitles.shared.download(subtitle.fileID)
            let cues = CaptionOverlay.parse(webVTT: download.text)
            guard !cues.isEmpty else {
                onNotice?("That subtitle file was empty. Try another.")
                return
            }
            if chosen != subtitle.fileID {
                overlay.offset = 0
                overlay.scale = 1
            }
            alignTask?.cancel()
            chosen = subtitle.fileID
            self.cues = cues
            overlay.start(cues, with: player)
            turnOffPlayerSubtitles()
            save()
            var notice = "\(SubtitleMemory.name(of: subtitle.language)) subtitles on"
            if subtitle.matchesVideo {
                notice += ", made for this video"
            } else if !video.isLive {
                notice += ". Lining them up with the dialogue…"
            }
            if let remaining = download.remaining, remaining <= 2 {
                notice += "\n\(remaining) subtitle download\(remaining == 1 ? "" : "s") left today."
            }
            onNotice?(notice)
            if !subtitle.matchesVideo {
                Task { @MainActor in await self.lineUp() }
            }
        } catch {
            onNotice?(error.localizedDescription)
        }
    }

    /// Listens to the video around where it's playing and moves the subtitles to fit the dialogue.
    @MainActor
    private func lineUp() async {
        guard !video.isLive, let player = host?.player, let fileID = chosen, !cues.isEmpty else { return }
        alignTask?.cancel()
        aligning = true
        onChange?()
        let cues = cues
        let video = video
        let position = player.currentTime().seconds
        let duration = player.currentItem?.duration.seconds
        let task = Task.detached(priority: .utility) {
            await SubtitleSync.align(cues, video: video.url, around: position, duration: duration,
                                     assetOptions: video.assetOptions, makeRequest: video.makeRequest)
        }
        alignTask = task
        let match = await task.value
        guard !task.isCancelled, chosen == fileID else { return }
        aligning = false
        if let match {
            overlay.offset = match.offset
            overlay.scale = match.scale
            save()
            if abs(match.offset) < 0.15, match.scale == 1 {
                onNotice?("The subtitles were already in step with the dialogue.")
            } else {
                let speed = match.scale == 1 ? "" : ", and their speed corrected"
                onNotice?("Subtitles lined up with the dialogue: \(Self.timingText(match.offset))\(speed).")
            }
        } else {
            onNotice?("Couldn't line the subtitles up by ear here. If they're out of step, choose Adjust Timing in Subtitles.")
        }
        onChange?()
    }

    private func turnOff() {
        alignTask?.cancel()
        aligning = false
        chosen = nil
        cues = []
        overlay.stop()
        overlay.scale = 1
        overlay.offset = 0
        SubtitleMemory.save(nil, for: videoKey)
        onChange?()
    }

    /// Two sets of subtitles at once would be unreadable.
    private func turnOffPlayerSubtitles() {
        guard let item = host?.player?.currentItem, let group = streamSubtitles else { return }
        item.select(nil, in: group)
    }

    private func save() {
        guard let chosen else { return }
        SubtitleMemory.save(.init(fileID: chosen, language: language, offset: overlay.offset,
                                  scale: overlay.scale == 1 ? nil : overlay.scale), for: videoKey)
    }

    private func adjustTiming() {
        guard let host, overlay.isShowing else { return }
        let timing = SubtitleTimingViewController(overlay: overlay, player: host.player)
        timing.onDone = { [weak self] in
            self?.save()
            self?.onChange?()
        }
        present(timing)
    }

    /// Opens a screen over the player once the Subtitles menu has finished closing; the TV
    /// ignores screens opened while the menu is still on its way out.
    private func present(_ screen: UIViewController, tries: Int = 20) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self, let host = self.host else { return }
            if host.presentedViewController == nil, host.transitionCoordinator == nil {
                host.present(screen, animated: true)
            } else if tries > 0 {
                self.present(screen, tries: tries - 1)
            }
        }
    }

    private func searchByName() {
        let entry = TextEntryViewController(prompt: "Movie or Show", text: guess?.title ?? "", inputType: "text") { [weak self] value, exit in
            let text = value.trimmingCharacters(in: .whitespaces)
            guard let self, exit == .done, !text.isEmpty else { return }
            // The viewer's words win, with "S2E3" or a year picked out as usual.
            self.guess = VideoGuess.parse(text, siteName: nil) ?? VideoGuess(title: text)
            self.imdbID = nil
            self.searchAgain()
        }
        present(entry)
    }

    // MARK: The menu

    /// The control bar button and its menu.
    func menu() -> UIMenu {
        var sections: [UIMenuElement] = []
        var choices: [UIMenuElement] = []
        let off = UIAction(title: "Off", state: overlay.isShowing ? .off : .on) { [weak self] _ in self?.turnOff() }
        choices.append(off)
        if !OpenSubtitles.isConfigured {
            choices.append(UIAction(title: "Add an OpenSubtitles API key to find subtitles",
                                    subtitle: "See \"Subtitles\" in the README", attributes: .disabled) { _ in })
        } else if searching || (!started && results.isEmpty) || (problem == nil && results.isEmpty) {
            choices.append(UIAction(title: "Looking for subtitles…", attributes: .disabled) { _ in })
        } else if let problem {
            choices.append(UIAction(title: problem, attributes: .disabled) { _ in })
            choices.append(UIAction(title: "Try Again", image: UIImage(systemName: "arrow.clockwise")) { [weak self] _ in
                self?.searchAgain()
            })
        }
        let best = mainFeature
        let shown = results.filter { $0.feature == best || best == nil }
        choices += shown.prefix(6).map(action)
        if shown.count > 6 {
            choices.append(UIMenu(title: "More Subtitles", image: UIImage(systemName: "ellipsis"),
                                  children: shown.dropFirst(6).prefix(30).map(action)))
        }
        sections.append(UIMenu(title: best?.displayName ?? guess?.displayName ?? "", options: .displayInline, children: choices))

        var settings: [UIMenuElement] = []
        if overlay.isShowing {
            settings.append(UIAction(title: "Adjust Timing…", subtitle: "Now: \(Self.timingText(overlay.offset).lowercased())",
                                     image: UIImage(systemName: "timer")) { [weak self] _ in self?.adjustTiming() })
        }
        if chosen != nil, !video.isLive {
            if aligning {
                settings.append(UIAction(title: "Lining Up with Dialogue…", image: UIImage(systemName: "waveform"),
                                         attributes: .disabled) { _ in })
            } else {
                settings.append(UIAction(title: "Line Up with Dialogue", subtitle: "Listens to the next few minutes",
                                         image: UIImage(systemName: "waveform")) { [weak self] _ in
                    guard let self else { return }
                    self.onNotice?("Lining the subtitles up with the dialogue…")
                    Task { @MainActor in await self.lineUp() }
                })
            }
        }
        if OpenSubtitles.isConfigured {
            let languages = SubtitleMemory.languages.map { entry in
                UIAction(title: entry.name, state: entry.code == language ? .on : .off) { [weak self] _ in
                    guard let self, self.language != entry.code else { return }
                    self.language = entry.code
                    SubtitleMemory.language = entry.code
                    self.searchAgain()
                }
            }
            settings.append(UIMenu(title: "Language", subtitle: SubtitleMemory.name(of: language),
                                   image: UIImage(systemName: "globe"), children: languages))
            var others: [UIMenuElement] = otherFeatures.map { feature in
                UIAction(title: feature.displayName) { [weak self] _ in
                    guard let self else { return }
                    self.imdbID = feature.imdbID
                    self.searchAgain()
                }
            }
            others.append(UIAction(title: "Search by Name…", image: UIImage(systemName: "magnifyingglass")) { [weak self] _ in
                self?.searchByName()
            })
            settings.append(UIMenu(title: "Different Movie or Show", image: UIImage(systemName: "film"), children: others))
        }
        if !settings.isEmpty {
            sections.append(UIMenu(title: "", options: .displayInline, children: settings))
        }

        let streamHasOwn = streamSubtitles != nil
        // Apple's player has its own Subtitles button for streams that carry subtitles.
        return UIMenu(title: streamHasOwn ? "Find Subtitles" : "Subtitles",
                      image: UIImage(systemName: streamHasOwn ? "text.magnifyingglass" : "captions.bubble"),
                      children: sections)
    }

    private func action(_ subtitle: OpenSubtitles.Subtitle) -> UIAction {
        var notes: [String] = []
        if downloading == subtitle.fileID { notes.append("Downloading…") }
        if subtitle.matchesVideo { notes.append("Made for this video") }
        if subtitle.downloads > 0 { notes.append("\(Self.count(subtitle.downloads)) downloads") }
        if subtitle.trusted { notes.append("Trusted") }
        if subtitle.hearingImpaired { notes.append("SDH") }
        if subtitle.machineTranslated { notes.append("Machine translated") }
        let isOn = chosen == subtitle.fileID && overlay.isShowing
        return UIAction(title: releaseLabel(subtitle), subtitle: notes.joined(separator: " · "),
                        image: subtitle.matchesVideo ? UIImage(systemName: "checkmark.seal") : nil,
                        state: isOn ? .on : .off) { [weak self] _ in
            Task { @MainActor in await self?.choose(subtitle) }
        }
    }

    /// The title the results are mostly for; the search can bring in sequels and namesakes.
    private var mainFeature: OpenSubtitles.Feature? {
        if let match = results.first(where: \.matchesVideo) { return match.feature }
        var counts: [OpenSubtitles.Feature: Int] = [:]
        for result in results.prefix(20) { counts[result.feature, default: 0] += 1 }
        return results.first.map { first in counts.max { $0.value < $1.value }?.key ?? first.feature }
    }

    private var otherFeatures: [OpenSubtitles.Feature] {
        var seen = Set<OpenSubtitles.Feature>()
        if let main = mainFeature { seen.insert(main) }
        return results.map(\.feature).filter { $0.imdbID != nil && seen.insert($0).inserted }.prefix(5).map { $0 }
    }

    /// "The.Matrix.1999.1080p.BluRay.x264-AMIABLE" → "1080p BluRay x264-AMIABLE": the title
    /// is in the menu's heading already; what's left says which version it was timed to.
    private func releaseLabel(_ subtitle: OpenSubtitles.Subtitle) -> String {
        for name in [subtitle.release, subtitle.fileName] {
            let label = versionLabel(name, feature: subtitle.feature)
            if !label.isEmpty { return label.count > 60 ? String(label.prefix(58)) + "…" : label }
        }
        return "\(SubtitleMemory.name(of: subtitle.language)) subtitles"
    }

    /// What's left of a release name once the title and year are taken out.
    private func versionLabel(_ name: String, feature: OpenSubtitles.Feature) -> String {
        var text = name
        if let dot = text.range(of: "\\.(srt|sub|vtt|ass|ssa)$", options: [.regularExpression, .caseInsensitive]) {
            text.removeSubrange(dot)
        }
        text = text.replacingOccurrences(of: "[._]", with: " ", options: .regularExpression)
        let titleWords = Set(VideoGuess.words(feature.title) + (feature.year.map { [String($0)] } ?? []))
        let words = text.split(separator: " ").map(String.init)
        guard let first = words.firstIndex(where: { !VideoGuess.words($0).allSatisfy(titleWords.contains) }) else { return "" }
        text = words[first...].joined(separator: " ")
        return text.trimmingCharacters(in: CharacterSet(charactersIn: " -()[]."))
    }

    static func timingText(_ offset: Double) -> String {
        if abs(offset) < 0.05 { return "On time" }
        let amount = String(format: abs(offset) < 10 ? "%.2g s" : "%.0f s", abs(offset))
        return offset > 0 ? "\(amount) later" : "\(amount) earlier"
    }

    private static func count(_ number: Int) -> String {
        switch number {
        case 1_000_000...: String(format: "%.1fM", Double(number) / 1_000_000)
        case 10_000...: "\(number / 1000)K"
        default: "\(number)"
        }
    }

    // MARK: Testing

    /// Test-only: what the menu would show, or picks the nth result.
    func debug(_ action: String) -> String {
        if action.hasPrefix("pick:"), let index = Int(action.dropFirst(5)), results.indices.contains(index) {
            let subtitle = results[index]
            Task { @MainActor in await self.choose(subtitle) }
            return "picking \(subtitle.release)"
        }
        if action == "later" { overlay.offset += 0.5; save() }
        if action == "earlier" { overlay.offset -= 0.5; save() }
        if action == "off" { turnOff() }
        if action == "menu" { return Self.describe(menu(), depth: 0) }
        if action == "timing" { adjustTiming(); return "timing open" }
        if action == "focus" {
            let focused = host?.view.window?.windowScene?.focusSystem?.focusedItem
            return "focused: \(focused.map { String(describing: type(of: $0)) } ?? "nothing") presented: \(host?.presentedViewController.map { String(describing: type(of: $0)) } ?? "nothing")"
        }
        if action == "lineup" { Task { @MainActor in await self.lineUp() }; return "lining up" }
        if action.hasPrefix("shift:"), let seconds = Double(action.dropFirst(6)) { overlay.offset = seconds; overlay.scale = 1 }
        if action.hasPrefix("name:") {
            guess = VideoGuess.parse(String(action.dropFirst(5)), siteName: nil)
            imdbID = nil
            searchAgain()
        }
        let lines = results.prefix(8).enumerated().map { index, result in
            "\(index): \(releaseLabel(result)) [\(result.feature.displayName)] dl=\(result.downloads)\(result.matchesVideo ? " HASH" : "")\(chosen == result.fileID ? " ON" : "")"
        }
        return (["guess: \(guess?.displayName ?? "-") release=\(guess?.releaseName ?? "-") hash=\(movieHash ?? "-")",
                 "searching=\(searching) problem=\(problem ?? "-") language=\(language) timing=\(Self.timingText(overlay.offset)) offset=\(overlay.offset) scale=\(overlay.scale) aligning=\(aligning)",
                 "showing: \(overlay.currentText)"] + lines).joined(separator: "\n")
    }

    private static func describe(_ element: UIMenuElement, depth: Int) -> String {
        let pad = String(repeating: "  ", count: depth)
        if let menu = element as? UIMenu {
            let head = "\(pad)[\(menu.title)]\(menu.subtitle.map { " (\($0))" } ?? "")"
            return ([head] + menu.children.map { describe($0, depth: depth + 1) }).joined(separator: "\n")
        }
        guard let action = element as? UIAction else { return pad + "?" }
        let mark = action.state == .on ? "✓ " : ""
        let off = action.attributes.contains(.disabled) ? " (disabled)" : ""
        return "\(pad)\(mark)\(action.title)\(action.subtitle.map { " — \($0)" } ?? "")\(off)"
    }
}

/// Nudges subtitles earlier or later while the video keeps playing: click the left or right
/// edge of the clickpad (hold to keep going), or swipe. Click the middle or press Back when done.
final class SubtitleTimingViewController: UIViewController {
    var onDone: (() -> Void)?

    private let overlay: CaptionOverlay
    private weak var player: AVPlayer?
    private let valueLabel = UILabel()
    private var repeatTimer: Timer?
    private var heldSince = Date()

    init(overlay: CaptionOverlay, player: AVPlayer?) {
        self.overlay = overlay
        self.player = player
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .overFullScreen
        modalTransitionStyle = .crossDissolve
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// The remote's clicks and swipes go to whatever has focus; without something to focus here
    /// they'd go to the player underneath.
    private final class Pad: UIView {
        override var canBecomeFocused: Bool { true }
    }

    override func loadView() {
        view = Pad()
    }

    override var preferredFocusEnvironments: [UIFocusEnvironment] { [view] }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear

        let blur = UIVisualEffectView(effect: UIBlurEffect(style: .dark))
        blur.layer.cornerRadius = 40
        blur.clipsToBounds = true
        blur.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(blur)

        let heading = UILabel()
        heading.text = "Subtitle Timing"
        heading.font = .preferredFont(forTextStyle: .headline)
        heading.textColor = UIColor.white.withAlphaComponent(0.7)

        let earlier = Self.arrow("chevron.left")
        let later = Self.arrow("chevron.right")
        valueLabel.font = .systemFont(ofSize: 52, weight: .semibold)
        valueLabel.textColor = .white
        valueLabel.textAlignment = .center
        valueLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 380).isActive = true
        let row = UIStackView(arrangedSubviews: [earlier, valueLabel, later])
        row.spacing = 30
        row.alignment = .center

        let hint = UILabel()
        hint.text = "Click left for earlier, right for later. Hold to go faster.\nClick the middle when the words match."
        hint.font = .preferredFont(forTextStyle: .callout)
        hint.textColor = UIColor.white.withAlphaComponent(0.7)
        hint.textAlignment = .center
        hint.numberOfLines = 2

        let stack = UIStackView(arrangedSubviews: [heading, row, hint])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 18
        stack.translatesAutoresizingMaskIntoConstraints = false
        blur.contentView.addSubview(stack)

        // At the top, so the subtitles at the bottom stay in view while you match them up.
        NSLayoutConstraint.activate([
            blur.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            blur.topAnchor.constraint(equalTo: view.topAnchor, constant: 70),
            stack.leadingAnchor.constraint(equalTo: blur.contentView.leadingAnchor, constant: 60),
            stack.trailingAnchor.constraint(equalTo: blur.contentView.trailingAnchor, constant: -60),
            stack.topAnchor.constraint(equalTo: blur.contentView.topAnchor, constant: 30),
            stack.bottomAnchor.constraint(equalTo: blur.contentView.bottomAnchor, constant: -30),
        ])

        for direction in [UISwipeGestureRecognizer.Direction.left, .right] {
            let swipe = UISwipeGestureRecognizer(target: self, action: #selector(swiped(_:)))
            swipe.direction = direction
            view.addGestureRecognizer(swipe)
        }
        update()
    }

    private static func arrow(_ symbol: String) -> UIImageView {
        let image = UIImageView(image: UIImage(systemName: symbol))
        image.tintColor = .white
        image.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 40, weight: .semibold)
        return image
    }

    @objc private func swiped(_ gesture: UISwipeGestureRecognizer) {
        nudge(gesture.direction == .left ? -0.25 : 0.25)
    }

    private func nudge(_ seconds: Double) {
        overlay.offset = (overlay.offset + seconds).rounded(toPlaces: 2)
        update()
    }

    private func update() {
        valueLabel.text = PlayerSubtitles.timingText(overlay.offset)
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        guard let type = presses.first?.type else { return super.pressesBegan(presses, with: event) }
        switch type {
        case .leftArrow, .rightArrow:
            let direction = type == .leftArrow ? -1.0 : 1.0
            nudge(0.25 * direction)
            heldSince = Date()
            repeatTimer?.invalidate()
            // Held down, it keeps going, in bigger steps after a moment.
            repeatTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
                guard let self, Date().timeIntervalSince(self.heldSince) > 0.4 else { return }
                self.nudge((Date().timeIntervalSince(self.heldSince) > 2 ? 1 : 0.25) * direction)
            }
        case .playPause:
            guard let player else { return }
            if player.timeControlStatus == .paused { player.play() } else { player.pause() }
        case .select, .menu:
            break
        default:
            super.pressesBegan(presses, with: event)
        }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        guard let type = presses.first?.type else { return super.pressesEnded(presses, with: event) }
        switch type {
        case .leftArrow, .rightArrow:
            repeatTimer?.invalidate()
            repeatTimer = nil
        case .select, .menu:
            finish()
        case .playPause:
            break
        default:
            super.pressesEnded(presses, with: event)
        }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        repeatTimer?.invalidate()
        repeatTimer = nil
        super.pressesCancelled(presses, with: event)
    }

    private func finish() {
        repeatTimer?.invalidate()
        let done = onDone
        dismiss(animated: true) { done?() }
    }
}

private extension Double {
    func rounded(toPlaces places: Int) -> Double {
        let scale = pow(10, Double(places))
        return (self * scale).rounded() / scale
    }
}
