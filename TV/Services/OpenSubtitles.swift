import Foundation

/// Finds and downloads subtitles from OpenSubtitles.com, the largest subtitle library.
///
/// It needs a free API key: sign in at opensubtitles.com, add an app under API Consumers, and
/// put its key in `TV/opensubtitles.json` as `{"apiKey": "..."}`. Adding `"username"` and
/// `"password"` raises the daily download allowance above the 5 allowed without signing in.
/// The file is kept out of git.
actor OpenSubtitles {
    static let shared = OpenSubtitles()

    struct Config: Decodable {
        var apiKey: String
        var username: String?
        var password: String?
    }

    /// A movie or episode the library knows.
    struct Feature: Hashable {
        var title: String
        var year: Int?
        var imdbID: Int?
        var showTitle: String?
        var season: Int?
        var episode: Int?

        /// "The Matrix (1999)" or "Breaking Bad, S2 E3: Bit by a Dead Bee".
        var displayName: String {
            if let showTitle, !showTitle.isEmpty, let season, let episode {
                let name = "\(showTitle), S\(season) E\(episode)"
                return title.isEmpty || title == showTitle ? name : "\(name): \(title)"
            }
            return year.map { "\(title) (\($0))" } ?? title
        }
    }

    struct Subtitle: Hashable {
        var fileID: Int
        var language: String
        /// The release it was timed against, which says which version of the video it fits.
        var release: String
        /// The uploaded file's name, which sometimes says more than the release.
        var fileName: String
        var downloads: Int
        var hearingImpaired: Bool
        var trusted: Bool
        var machineTranslated: Bool
        /// Made from this exact video file, so the timing is right.
        var matchesVideo: Bool
        var feature: Feature
    }

    struct Download {
        var text: String
        /// Downloads left today, when the library said.
        var remaining: Int?
    }

    enum Failure: LocalizedError {
        case noKey
        case quota(String)
        case server(String)

        var errorDescription: String? {
            switch self {
            case .noKey: "Subtitle search needs a free OpenSubtitles.com API key. See the README to add one."
            case .quota(let message): message
            case .server(let message): message
            }
        }
    }

    static let config: Config? = {
        if let key = ProcessInfo.processInfo.environment["LANTERN_OPENSUBTITLES_KEY"], !key.isEmpty {
            return Config(apiKey: key)
        }
        guard let url = Bundle.main.url(forResource: "opensubtitles", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let config = try? JSONDecoder().decode(Config.self, from: data),
              !config.apiKey.isEmpty else { return nil }
        return config
    }()

    static var isConfigured: Bool { config != nil }

    /// Tests point this at a stand-in server.
    private let base = URL(string: ProcessInfo.processInfo.environment["LANTERN_SUBTITLES_API"]
        ?? "https://api.opensubtitles.com/api/v1")!
    private var token: String?

    // MARK: Searching

    /// Subtitles for a video, best first: ones made from this exact file, then trusted and
    /// popular ones. `imdbID` narrows the search to one title.
    func search(_ guess: VideoGuess, language: String, movieHash: String?, imdbID: Int? = nil) async throws -> [Subtitle] {
        var params = ["languages": language]
        if let imdbID {
            params["imdb_id"] = String(imdbID)
        } else {
            params["query"] = guess.title
            if let season = guess.season, let episode = guess.episode {
                params["season_number"] = String(season)
                params["episode_number"] = String(episode)
                params["type"] = "episode"
            } else if let year = guess.year {
                params["year"] = String(year)
            }
        }
        if let movieHash { params["moviehash"] = movieHash }
        var results = try await subtitles(params)
        if results.isEmpty, imdbID == nil, params["year"] != nil {
            // The page's year can be off by one from the library's (release vs. festival date).
            params["year"] = nil
            results = try await subtitles(params)
        }
        return results.sorted { Self.rank($0, guess) > Self.rank($1, guess) }
    }

    private func subtitles(_ params: [String: String]) async throws -> [Subtitle] {
        let data = try await send(get("subtitles", params))
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let items = json["data"] as? [[String: Any]] else { return [] }
        return items.compactMap { item in
            guard let attributes = item["attributes"] as? [String: Any],
                  let file = (attributes["files"] as? [[String: Any]])?.first,
                  let fileID = Self.int(file["file_id"]) else { return nil }
            let details = attributes["feature_details"] as? [String: Any] ?? [:]
            let feature = Feature(
                title: details["title"] as? String ?? details["movie_name"] as? String ?? "",
                year: Self.int(details["year"]),
                imdbID: Self.int(details["imdb_id"]),
                showTitle: details["parent_title"] as? String,
                season: Self.int(details["season_number"]),
                episode: Self.int(details["episode_number"]))
            let release = (attributes["release"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                ?? file["file_name"] as? String ?? ""
            return Subtitle(
                fileID: fileID,
                language: attributes["language"] as? String ?? "",
                release: release,
                fileName: file["file_name"] as? String ?? "",
                downloads: Self.int(attributes["download_count"]) ?? 0,
                hearingImpaired: attributes["hearing_impaired"] as? Bool == true,
                trusted: attributes["from_trusted"] as? Bool == true,
                machineTranslated: attributes["machine_translated"] as? Bool == true || attributes["ai_translated"] as? Bool == true,
                matchesVideo: attributes["moviehash_match"] as? Bool == true,
                feature: feature)
        }
    }

    /// Exact file match first; then a release name like the video's own file name; then
    /// trusted uploaders, human translations and popularity.
    private static func rank(_ subtitle: Subtitle, _ guess: VideoGuess) -> Double {
        var score = log10(Double(subtitle.downloads) + 1)
        if subtitle.matchesVideo { score += 100 }
        if let release = guess.releaseName {
            let ours = Set(VideoGuess.words(release))
            let theirs = Set(VideoGuess.words(subtitle.release))
            if !ours.isEmpty { score += 10 * Double(ours.intersection(theirs).count) / Double(ours.count) }
        }
        if subtitle.trusted { score += 2 }
        if subtitle.machineTranslated { score -= 5 }
        if subtitle.hearingImpaired { score -= 0.5 }
        return score
    }

    // MARK: Downloading

    /// The subtitle file's text. Files already fetched come from the cache and don't count
    /// against the daily allowance.
    func download(_ fileID: Int) async throws -> Download {
        let cached = Self.cacheFile(fileID)
        if let data = try? Data(contentsOf: cached), let text = Self.text(data) {
            return Download(text: text, remaining: nil)
        }
        if token == nil, let config = Self.config, let username = config.username, let password = config.password {
            token = try? await logIn(username: username, password: password)
        }
        var request = try post("download", ["file_id": fileID])
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        let json = try JSONSerialization.jsonObject(with: try await send(request)) as? [String: Any] ?? [:]
        guard let link = (json["link"] as? String).flatMap(URL.init(string:)) else {
            throw Failure.server(json["message"] as? String ?? "The subtitle couldn't be downloaded.")
        }
        let (data, _) = try await URLSession.shared.data(from: link)
        guard let text = Self.text(data) else { throw Failure.server("The subtitle file couldn't be read.") }
        try? FileManager.default.createDirectory(at: cached.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: cached)
        return Download(text: text, remaining: Self.int(json["remaining"]))
    }

    /// A subtitle downloaded before, without asking the library again.
    static func cachedText(_ fileID: Int) -> String? {
        (try? Data(contentsOf: cacheFile(fileID))).flatMap(text)
    }

    private static func cacheFile(_ fileID: Int) -> URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Subtitles/\(fileID).srt")
    }

    /// Subtitle files come in whatever encoding the uploader used.
    private static func text(_ data: Data) -> String? {
        for encoding: String.Encoding in [.utf8, .utf16, .windowsCP1252, .isoLatin1] {
            if let text = String(data: data, encoding: encoding), !text.isEmpty { return text }
        }
        return nil
    }

    private func logIn(username: String, password: String) async throws -> String? {
        let data = try await send(try post("login", ["username": username, "password": password]))
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any])?["token"] as? String
    }

    // MARK: Requests

    /// The library wants its query parameters sorted and lowercase, and redirects otherwise.
    private func get(_ path: String, _ params: [String: String]) throws -> URLRequest {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=+")
        let query = params.sorted { $0.key < $1.key }.map { key, value in
            let encoded = value.lowercased().addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
            return "\(key)=\(encoded.replacingOccurrences(of: "%20", with: "+"))"
        }.joined(separator: "&")
        guard let url = URL(string: base.absoluteString + "/" + path + "?" + query) else {
            throw Failure.server("The search couldn't be made.")
        }
        return try request(url)
    }

    private func post(_ path: String, _ body: [String: Any]) throws -> URLRequest {
        var request = try request(base.appendingPathComponent(path))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    private func request(_ url: URL) throws -> URLRequest {
        guard let config = Self.config else { throw Failure.noKey }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue(config.apiKey, forHTTPHeaderField: "Api-Key")
        request.setValue("Lantern v1.0", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    private func send(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let message = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])
                .flatMap { $0["message"] as? String ?? ($0["errors"] as? [String])?.first }
            switch status {
            case 401, 403: throw Failure.server("OpenSubtitles didn't accept the API key.")
            case 406 where request.url?.lastPathComponent == "download",
                 429 where request.url?.lastPathComponent == "download":
                throw Failure.quota(message ?? "That's all the subtitle downloads for today.")
            case 429: throw Failure.server("OpenSubtitles is busy. Try again in a moment.")
            default: throw Failure.server(message ?? "OpenSubtitles didn't answer (\(status)).")
            }
        }
        return data
    }

    private static func int(_ value: Any?) -> Int? {
        switch value {
        case let number as Int: number
        case let number as Double: Int(number)
        case let text as String: Int(text)
        default: nil
        }
    }

    // MARK: Matching the exact file

    /// OpenSubtitles' fingerprint of a video file: its size plus the first and last 64 KB read
    /// as 64-bit numbers. Only plain video files have one, not streams cut into pieces.
    /// `makeRequest` adds the headers and cookies the video's host expects.
    static func movieHash(of url: URL, makeRequest: (URL) -> URLRequest) async -> String? {
        let ext = url.pathExtension.lowercased()
        guard !["m3u8", "m3u", "mpd", "ism"].contains(ext) else { return nil }
        let chunk = 65536
        func range(_ from: Int, _ to: Int) async -> (Data, HTTPURLResponse)? {
            var request = makeRequest(url)
            request.setValue("bytes=\(from)-\(to)", forHTTPHeaderField: "Range")
            request.timeoutInterval = 10
            guard let (data, response) = try? await URLSession.shared.data(for: request),
                  let http = response as? HTTPURLResponse, http.statusCode == 206, data.count == to - from + 1 else { return nil }
            return (data, http)
        }
        guard let (head, response) = await range(0, chunk - 1),
              let total = (response.value(forHTTPHeaderField: "Content-Range")?.split(separator: "/").last).flatMap({ Int($0) }),
              total >= chunk * 2,
              let (tail, _) = await range(total - chunk, total - 1) else { return nil }
        var hash = UInt64(total)
        for data in [head, tail] {
            data.withUnsafeBytes { bytes in
                for offset in stride(from: 0, to: chunk, by: 8) {
                    hash &+= UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt64.self))
                }
            }
        }
        return String(format: "%016llx", hash)
    }
}

/// What a video probably is, worked out from its file name, its own tags and the page's title.
struct VideoGuess: Equatable {
    var title: String
    var year: Int?
    var season: Int?
    var episode: Int?
    /// The video's file name when it looks like a release ("The.Matrix.1999.1080p.BluRay"),
    /// to prefer subtitles timed against the same release.
    var releaseName: String?

    var displayName: String {
        if let season, let episode { return "\(title), S\(season) E\(episode)" }
        return year.map { "\(title) (\($0))" } ?? title
    }

    /// The best guess from, in order of trust: the file name if it reads like a release, the
    /// video's own title tag, then the page titles (frame's social title, frame title, page title).
    static func from(videoURL: URL, metadataTitle: String?, pageTitles: [String], host: String?) -> VideoGuess? {
        let file = videoURL.deletingPathExtension().lastPathComponent.removingPercentEncoding ?? ""
        let fromFile = looksLikeRelease(file) ? parse(file, siteName: nil) : nil
        var candidates = [fromFile]
        candidates.append(metadataTitle.flatMap { parse($0, siteName: host) })
        candidates += pageTitles.map { parse($0, siteName: host) }
        let found = candidates.compactMap { $0 }
        guard var guess = found.first else { return nil }
        if fromFile != nil { guess.releaseName = file }
        // A page title often has the year or episode that the file name left out.
        for other in found.dropFirst() where other.title.lowercased().contains(guess.title.lowercased()) {
            if guess.year == nil { guess.year = other.year }
            if guess.season == nil, guess.episode == nil {
                guess.season = other.season
                guess.episode = other.episode
            }
        }
        return guess
    }

    /// A title cleaned of site names, "Watch ... Online Free" and release tags.
    static func parse(_ raw: String, siteName host: String?) -> VideoGuess? {
        var text = raw
        if !text.contains(" ") { text = text.replacingOccurrences(of: "[._]", with: " ", options: .regularExpression) }
        text = text.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)

        // The episode can sit anywhere ("The Office - Season 3, Episode 5 - Initiation"); the
        // show's name is what comes before it.
        var season: Int?, episode: Int?
        let episodePatterns = [
            "(?i)\\bS(\\d{1,2}) ?E(\\d{1,3})\\b",
            "(?i)\\bseason (\\d{1,2}),? episode (\\d{1,3})\\b",
            "\\b(\\d{1,2})x(\\d{2})\\b",
        ]
        for pattern in episodePatterns {
            if let match = firstMatch(pattern, in: text) {
                season = Int(match.groups[0])
                episode = Int(match.groups[1])
                let before = String(text[..<match.range.lowerBound])
                text = clean(before).count >= 2 ? before : text.replacingCharacters(in: match.range, with: " ")
                break
            }
        }

        // Pages put the site name before or after the title; keep the part that isn't it.
        let site = host.map(siteLabel) ?? ""
        let parts = text.components(separatedBy: CharacterSet(charactersIn: "|–—·»"))
            .flatMap { $0.components(separatedBy: " - ") }
            .flatMap { $0.components(separatedBy: " :: ") }
            .map { clean($0) }
            .filter { part in
                let lower = part.lowercased()
                return part.count >= 2 && !generic.contains(lower)
                    && (site.isEmpty || !lower.replacingOccurrences(of: " ", with: "").contains(site))
            }
        guard var title = parts.first else { return nil }

        var guess = VideoGuess(title: title, season: season, episode: episode)
        if let match = firstMatch("\\(?\\b(19[2-9]\\d|20[0-4]\\d)\\b\\)?", in: title), match.range.lowerBound > title.startIndex {
            guess.year = Int(match.groups[0])
            title = String(title[..<match.range.lowerBound])
        }
        if let match = firstMatch(releaseTags, in: title), match.range.lowerBound > title.startIndex {
            title = String(title[..<match.range.lowerBound])
        }
        title = clean(title)
        guard title.count >= 2, !generic.contains(title.lowercased()) else { return nil }
        guess.title = title
        return guess
    }

    static func words(_ text: String) -> [String] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    private static let releaseTags = "(?i)\\b(2160p|1080p|720p|576p|480p|4k|uhd|hdr10?|dv|bluray|blu-ray|brrip|bdrip|web-?dl|webrip|hdtv|dvdrip|hdrip|x264|x265|h ?26[45]|hevc|avc|aac|ac3|ddp?5 1|atmos|remux|proper|repack|extended|unrated|imax|multi|dubbed)\\b"

    private static let generic: Set<String> = [
        "video", "videos", "player", "embed", "untitled", "home", "watch", "movie", "movies",
        "loading", "stream", "index", "master", "playlist", "media", "content", "tv", "film",
    ]

    /// "Watch The Matrix Online Free in HD" → "The Matrix".
    private static func clean(_ text: String) -> String {
        var text = text
        let noise = [
            "(?i)\\bwatch(ing)?\\b", "(?i)\\bfull (movie|episode|film)\\b", "(?i)\\b(movie|episode|film) online\\b",
            "(?i)\\bonline\\b", "(?i)\\b(for )?free\\b", "(?i)\\bin (full )?hd\\b", "(?i)\\bfull hd\\b",
            "(?i)\\bstreaming\\b", "(?i)\\bwith (english )?subtitles\\b", "(?i)\\beng(lish)? sub(s|bed|titles)?\\b",
            "(?i)\\bnow playing:?", "^\\s*▶\\s*",
        ]
        for pattern in noise {
            text = text.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
        }
        return text.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "-:,|·•()[]")))
    }

    /// File names that read like "The.Matrix.1999.1080p" rather than "index" or "a8f3e2".
    private static func looksLikeRelease(_ name: String) -> Bool {
        let spaced = name.replacingOccurrences(of: "[._]", with: " ", options: .regularExpression)
        guard words(spaced).filter({ $0.count > 1 && $0.allSatisfy(\.isLetter) }).count >= 1 else { return false }
        return firstMatch("\\b(19[2-9]\\d|20[0-4]\\d)\\b", in: spaced) != nil
            || firstMatch("(?i)\\bS\\d{1,2} ?E\\d{1,3}\\b", in: spaced) != nil
            || firstMatch(releaseTags, in: spaced) != nil
    }

    /// "www.netflix.com" → "netflix".
    private static func siteLabel(_ host: String) -> String {
        let labels = host.lowercased().split(separator: ".").filter { !["www", "m", "com", "net", "org", "tv", "co", "io", "to"].contains($0) }
        return labels.max { $0.count < $1.count }.map(String.init) ?? ""
    }

    private static func firstMatch(_ pattern: String, in text: String) -> (range: Range<String.Index>, groups: [String])? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range, in: text) else { return nil }
        let groups = (1..<match.numberOfRanges).map { index in
            Range(match.range(at: index), in: text).map { String(text[$0]) } ?? ""
        }
        return (range, groups)
    }
}

/// The subtitle chosen for each video, and its timing, so coming back to it brings them back.
enum SubtitleMemory {
    struct Choice: Codable {
        var fileID: Int
        var language: String
        var offset: Double
        /// Set when the subtitles were made for a faster or slower release.
        var scale: Double?
    }

    private static let key = "subtitleChoices"

    static func choice(for video: String) -> Choice? {
        all()[video]
    }

    static func save(_ choice: Choice?, for video: String) {
        var choices = all()
        choices[video] = choice
        // Old choices are dropped once there are many.
        if choices.count > 300, let oldest = choices.keys.first(where: { $0 != video }) { choices[oldest] = nil }
        UserDefaults.standard.set(try? JSONEncoder().encode(choices), forKey: key)
    }

    private static func all() -> [String: Choice] {
        (UserDefaults.standard.data(forKey: key)).flatMap { try? JSONDecoder().decode([String: Choice].self, from: $0) } ?? [:]
    }

    /// The language to search in: the last one picked, or the TV's own.
    static var language: String {
        get { UserDefaults.standard.string(forKey: "subtitleLanguage") ?? languages.first?.code ?? "en" }
        set { UserDefaults.standard.set(newValue, forKey: "subtitleLanguage") }
    }

    /// The TV's languages first, then the most common subtitle languages, in OpenSubtitles' codes.
    static var languages: [(code: String, name: String)] {
        let common = ["en", "es", "fr", "de", "it", "pt-br", "pt-pt", "nl", "sv", "da", "no", "fi", "pl", "ru",
                      "tr", "ar", "he", "hi", "zh-cn", "zh-tw", "ja", "ko", "el", "cs", "hu", "ro", "vi", "id", "th"]
        let preferred = Locale.preferredLanguages.map { tag -> String in
            let lower = tag.lowercased()
            if lower.hasPrefix("pt-br") { return "pt-br" }
            if lower.hasPrefix("pt") { return "pt-pt" }
            if lower.hasPrefix("zh-hant") || lower.hasPrefix("zh-tw") || lower.hasPrefix("zh-hk") { return "zh-tw" }
            if lower.hasPrefix("zh") { return "zh-cn" }
            if lower.hasPrefix("nb") || lower.hasPrefix("nn") { return "no" }
            return String(lower.prefix { $0 != "-" })
        }
        var seen = Set<String>()
        return (preferred + common).filter { seen.insert($0).inserted }.map { ($0, name(of: $0)) }
    }

    static func name(of code: String) -> String {
        switch code {
        case "pt-br": return "Portuguese (Brazil)"
        case "pt-pt": return "Portuguese"
        case "zh-cn": return "Chinese (Simplified)"
        case "zh-tw": return "Chinese (Traditional)"
        default: return Locale.current.localizedString(forLanguageCode: code) ?? code
        }
    }
}
