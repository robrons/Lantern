import UIKit

/// The address bar: Apple's keyboard along the top (so the remote's mic dictates and the
/// iPhone's keyboard works), with suggestions filling the screen below it as you type or
/// speak: your own sites first, then Google's completions. Two or three letters and a pick
/// usually replaces typing a whole address, and a misheard word still turns up the right
/// suggestion. Keep the same native editor open across pauses and repeated mic presses.
final class AddressSearchViewController: UISearchContainerViewController, UISearchBarDelegate {
    private let suggestions: SuggestionsViewController
    private let completion: (String?) -> Void
    private var finished = false

    init(library: Library, prompt: String, completion: @escaping (String?) -> Void) {
        self.completion = completion
        suggestions = SuggestionsViewController(library: library)
        let search = UISearchController(searchResultsController: suggestions)
        search.searchResultsUpdater = suggestions
        search.searchBar.placeholder = prompt
        search.searchBar.autocapitalizationType = .none
        search.searchBar.autocorrectionType = .no
        search.obscuresBackgroundDuringPresentation = false
        search.hidesNavigationBarDuringPresentation = false
        super.init(searchController: search)
        search.searchBar.delegate = self
        suggestions.onChoose = { [weak self] text in self?.finish(with: text) }
        modalPresentationStyle = .fullScreen
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        // Follows the TV's light or dark look, so Apple's keyboard letters stay readable.
        view.backgroundColor = UIColor { $0.userInterfaceStyle == .dark ? .black : .white }
        let play = UITapGestureRecognizer(target: self, action: #selector(playPressed))
        play.allowedPressTypes = [NSNumber(value: UIPress.PressType.playPause.rawValue)]
        view.addGestureRecognizer(play)
    }

    @objc private func playPressed() {
        if !suggestions.chooseFocusedRow() {
            searchBarSearchButtonClicked(searchController.searchBar)
        }
    }

    func searchBarSearchButtonClicked(_ searchBar: UISearchBar) {
        // The keyboard may still have a newer edit than the suggestions list.
        let text = (searchBar.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        finish(with: text)
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if presses.contains(where: { $0.type == .menu }) {
            finish(with: nil)
        } else {
            super.pressesEnded(presses, with: event)
        }
    }

    private func finish(with text: String?) {
        guard !finished else { return }
        finished = true
        suggestions.stop()
        PageHealthLog.record("typing", url: nil, detail: "address: \(text == nil ? "Back" : suggestions.howChosen)")
        searchController.searchBar.resignFirstResponder()
        dismiss(animated: true) { [completion] in completion(text) }
    }

    // Test-only hooks.
    func debugSetText(_ text: String) {
        searchController.searchBar.text = text
        suggestions.updateSearchResults(for: searchController)
    }

    var debugRows: [String] { suggestions.rows.map(\.title) }

    func debugPick(_ index: Int) {
        suggestions.choose(at: index)
    }
}

/// The list under the keyboard.
final class SuggestionsViewController: UIViewController, UISearchResultsUpdating, UITableViewDataSource, UITableViewDelegate {
    struct Row {
        var title: String
        var detail: String
        var text: String
        var kind: String
    }

    var onChoose: ((String) -> Void)?
    private(set) var rows: [Row] = []
    private(set) var howChosen = "submitted query"

    private let library: Library
    private let table = UITableView(frame: .zero, style: .plain)
    private var query = ""
    private var googleTask: URLSessionDataTask?
    private var googleWork: DispatchWorkItem?
    private var googleRows: [Row] = []
    private var stopped = false

    init(library: Library) {
        self.library = library
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        table.dataSource = self
        table.delegate = self
        table.backgroundColor = .clear
        table.register(UITableViewCell.self, forCellReuseIdentifier: "row")
        table.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(table)
        NSLayoutConstraint.activate([
            table.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 200),
            table.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -200),
            table.topAnchor.constraint(equalTo: view.topAnchor),
            table.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
    }

    func stop() {
        stopped = true
        googleTask?.cancel()
        googleWork?.cancel()
    }

    // MARK: Text changes

    func updateSearchResults(for searchController: UISearchController) {
        let text = (searchController.searchBar.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stopped, text != query else { return }
        query = text
        googleRows = []
        rebuild()
        fetchGoogle(for: text)
    }

    private func rebuild() {
        var list: [Row] = []
        if !query.isEmpty {
            if URLInput.looksLikeAddress(query) {
                list.append(Row(title: "Open \(query)", detail: "", text: query, kind: "typed address"))
            } else {
                list.append(Row(title: "Search for \u{201C}\(query)\u{201D}", detail: "Google", text: query, kind: "typed search"))
            }
        }
        let words = query.lowercased().split(separator: " ").map(String.init)
        if !words.isEmpty {
            // Match on the title and site name, not the whole address (which would make "fran"
            // match a page about San Francisco), and leave out old Google results pages.
            let sites = (library.favorites + library.history).filter { site in
                guard !(site.host.hasSuffix("google.com") && site.url.path == "/search") else { return false }
                let haystack = (site.title + " " + site.host).lowercased()
                return words.allSatisfy { haystack.contains($0) }
            }
            var seen = Set<String>()
            for site in sites where seen.insert(site.id).inserted {
                list.append(Row(title: site.title.isEmpty ? site.host : site.title, detail: site.host, text: site.url.absoluteString, kind: "own site"))
                if seen.count == 6 { break }
            }
        }
        list.append(contentsOf: googleRows.filter { row in !list.contains { $0.text == row.text } })
        rows = list
        table.reloadData()
    }

    private func fetchGoogle(for text: String) {
        googleWork?.cancel()
        googleTask?.cancel()
        guard !text.isEmpty, !URLInput.looksLikeAddress(text) else { return }
        let work = DispatchWorkItem { [weak self] in
            var components = URLComponents(string: "https://suggestqueries.google.com/complete/search")!
            components.queryItems = [URLQueryItem(name: "client", value: "firefox"), URLQueryItem(name: "q", value: text)]
            guard let url = components.url else { return }
            let task = URLSession.shared.dataTask(with: url) { data, _, _ in
                guard let data, let json = try? JSONSerialization.jsonObject(with: data) as? [Any],
                      json.count >= 2, let completions = json[1] as? [String] else { return }
                DispatchQueue.main.async { [weak self] in
                    guard let self, !self.stopped, self.query == text else { return }
                    self.googleRows = completions.prefix(8).map { Row(title: $0, detail: "Google", text: $0, kind: "suggestion") }
                    self.rebuild()
                }
            }
            self?.googleTask = task
            task.resume()
        }
        googleWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    // MARK: Explicit selection

    func chooseFocusedRow() -> Bool {
        guard let cell = table.visibleCells.first(where: { $0.isFocused }),
              let index = table.indexPath(for: cell) else { return false }
        choose(at: index.row)
        return true
    }

    func choose(at index: Int) {
        guard rows.indices.contains(index) else { return }
        howChosen = index == 0 ? "picked \(rows[0].kind)" : "picked \(rows[index].kind) (row \(index + 1))"
        onChoose?(rows[index].text)
    }

    // MARK: Table

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { rows.count }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .subtitle, reuseIdentifier: "row")
        let row = rows[indexPath.row]
        cell.textLabel?.text = row.title
        cell.detailTextLabel?.text = indexPath.row == 0
            ? "Hold the mic again to add more. Press Play/Pause to go."
            : row.detail
        cell.imageView?.image = UIImage(systemName: row.kind == "own site" ? "clock.arrow.circlepath" : (row.kind == "typed address" ? "globe" : "magnifyingglass"))
        return cell
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        choose(at: indexPath.row)
    }
}
