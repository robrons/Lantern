import CoreGraphics
import Foundation

/// Shows PDFs, which the web engine on tvOS can't. A PDF opens as a page of Lantern's own
/// (lantern://pdf/?url=…): Lantern downloads the file and lists its pages, each one a one-page
/// PDF the engine draws like a picture, sharp at any zoom. Being an ordinary page, it works with
/// the pointer, scrolling, zoom, Back and tabs like any other, and the document's links click.
@MainActor
final class PDFViewer {
    static let shared = PDFViewer()

    /// Downloads this session, by address, oldest first, so finished ones can be let go.
    private var downloads: [URL: PDFDownload] = [:]
    private var order: [URL] = []
    private static let kept = 6
    private lazy var folder: URL = {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("PDFs", isDirectory: true)
        try? FileManager.default.removeItem(at: folder)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }()
    /// PDFs are read on one queue: Core Graphics documents aren't safe to share between threads.
    private let queue = DispatchQueue(label: "Lantern.PDFViewer", qos: .userInitiated, autoreleaseFrequency: .workItem)
    private let reader = PDFReader()

    func start(_ task: LanternSchemeTask) {
        guard let url = task.request.url,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let address = components.queryItems?.first(where: { $0.name == "url" })?.value,
              let source = URL(string: address)
        else {
            task.fail()
            return
        }
        let referrer = components.queryItems?.first(where: { $0.name == "from" })?.value
        let path = components.path
        Task {
            if path.hasPrefix("/page/"), let number = Int(path.dropFirst("/page/".count)) {
                // Only the viewer's own pages: a website showing these would have Lantern fetch
                // any address with your sign-ins.
                guard task.request.mainDocumentURL?.scheme == LanternOwnScheme else { return task.fail() }
                await self.sendPage(number, of: source, to: task)
            } else {
                await self.sendViewer(for: source, referrer: referrer, to: task)
            }
        }
    }

    // MARK: Serving

    /// The viewer page goes out a piece at a time: a notice straight away, how far the download
    /// has got, then the pages once the file is in. A file already here (a tab coming back) goes
    /// out in one, titled from the start.
    private func sendViewer(for source: URL, referrer: String?, to task: LanternSchemeTask) async {
        let name = Self.fileName(of: source)
        var started = false
        func start(titled title: String) {
            guard !started else { return }
            started = true
            task.respond(withMIMEType: "text/html")
            task.send(Data(ViewerPage.head(name: name, title: title).utf8))
        }
        if downloads[source]?.isDownloaded != true {
            start(titled: name)
        }
        var shown = 0
        let result = await file(for: source, referrer: referrer, task: task) { fraction in
            let percent = Int(fraction * 100)
            guard percent > shown, percent < 100 else { return }
            shown = percent
            task.send(Data("<script>progress(\(percent))</script>\n".utf8))
        }
        switch result {
        case .failure(let problem):
            start(titled: name)
            task.send(Data(ViewerPage.failure(problem.message).utf8))
        case .success(let file):
            let outline = await onQueue { [reader] in reader.outline(of: file, source: source) }
            switch outline {
            case .failure(let problem):
                start(titled: name)
                task.send(Data(ViewerPage.failure(problem.message).utf8))
            case .success(let outline):
                start(titled: outline.title ?? name)
                task.send(Data(ViewerPage.pages(outline, source: source).utf8))
            }
        }
        task.finish()
    }

    private func sendPage(_ number: Int, of source: URL, to task: LanternSchemeTask) async {
        guard case .success(let document) = await file(for: source, referrer: nil, task: task, progress: nil),
              let data = await onQueue({ [reader] in reader.onePagePDF(number, of: document) })
        else {
            task.fail()
            return
        }
        task.respond(withMIMEType: "application/pdf")
        task.send(data)
        task.finish()
    }

    private func onQueue<T>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: work()) }
        }
    }

    /// A PDF a page made itself, read out of the page, to show at its blob: or data: address.
    func keep(_ data: Data, for source: URL) {
        let file = folder.appendingPathComponent(UUID().uuidString + ".pdf")
        guard (try? data.write(to: file)) != nil else { return }
        remember(PDFDownload(finished: file), for: source)
    }

    // MARK: Downloading

    /// The PDF at `source` on disk, downloading it with the page's sign-ins if it isn't already.
    private func file(for source: URL, referrer: String?, task: LanternSchemeTask,
                      progress: ((Double) -> Void)?) async -> Result<URL, PDFProblem> {
        if let download = downloads[source], download.isUsable {
            return await download.result(progress: progress)
        }
        // A PDF a page made can't be fetched again once Lantern has let go of it.
        guard ["http", "https"].contains(source.scheme?.lowercased() ?? "") else { return .failure(.gone) }
        let download = PDFDownload(file: folder.appendingPathComponent(UUID().uuidString + ".pdf"))
        remember(download, for: source)

        var request = URLRequest(url: source, timeoutInterval: 60)
        request.setValue(task.request.value(forHTTPHeaderField: "User-Agent") ?? UserAgent.desktopSafari, forHTTPHeaderField: "User-Agent")
        request.setValue("application/pdf,*/*;q=0.8", forHTTPHeaderField: "Accept")
        if let referrer, !referrer.isEmpty {
            request.setValue(referrer, forHTTPHeaderField: "Referer")
        }
        let cookies: [HTTPCookie] = await withCheckedContinuation { continuation in
            guard let webView = task.webView else { return continuation.resume(returning: []) }
            webView.fetchCookies { continuation.resume(returning: $0) }
        }
        download.start(request, cookies: cookies)
        return await download.result(progress: progress)
    }

    private func remember(_ download: PDFDownload, for source: URL) {
        downloads[source] = download
        order.removeAll { $0 == source }
        order.append(source)
        letGoOfOldDownloads()
    }

    private func letGoOfOldDownloads() {
        while order.count > Self.kept,
              let index = order.firstIndex(where: { downloads[$0]?.isFinished ?? true }) {
            let source = order.remove(at: index)
            downloads.removeValue(forKey: source)?.discard()
        }
    }

    private static func fileName(of source: URL) -> String {
        guard ["http", "https"].contains(source.scheme?.lowercased() ?? "") else { return "PDF" }
        let last = source.lastPathComponent
        return last.isEmpty || last == "/" ? (source.host ?? "PDF") : last
    }
}

// MARK: - Problems

enum PDFProblem: Error {
    case refused(Int)
    case network(String)
    case tooBig
    case notPDF
    case locked
    case gone

    var message: String {
        switch self {
        case .refused(let status): "The site wouldn\u{2019}t send this PDF (error \(status))."
        case .network(let reason): "This PDF couldn\u{2019}t be downloaded. \(reason)"
        case .tooBig: "This PDF is too big to open on Apple TV."
        case .notPDF: "This address didn\u{2019}t send a PDF that can be read."
        case .locked: "This PDF is locked with a password."
        case .gone: "This PDF was made by the page it came from, and isn\u{2019}t here any more. Go back and open it again."
        }
    }
}

// MARK: - Download

/// One PDF coming down to a file. Used only on the main thread: its session reports there.
private final class PDFDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    /// More than this is more than the Apple TV has room for.
    private static let largest: Int64 = 250 * 1_048_576

    let file: URL
    private var outcome: Result<URL, PDFProblem>?
    private var output: FileHandle?
    private var received: Int64 = 0
    private var expected: Int64 = -1
    private var cookies: [HTTPCookie] = []
    private var progressWatchers: [(Double) -> Void] = []
    private var waiters: [CheckedContinuation<Result<URL, PDFProblem>, Never>] = []
    private var task: URLSessionDataTask?

    init(file: URL) {
        self.file = file
    }

    /// A PDF already on disk.
    init(finished file: URL) {
        self.file = file
        outcome = .success(file)
    }

    var isFinished: Bool { outcome != nil }

    var isDownloaded: Bool {
        guard case .success = outcome else { return false }
        return FileManager.default.fileExists(atPath: file.path)
    }

    /// Still downloading, or downloaded and still on disk. A failed download is tried again.
    var isUsable: Bool {
        switch outcome {
        case nil: true
        case .success: FileManager.default.fileExists(atPath: file.path)
        case .failure: false
        }
    }

    func start(_ request: URLRequest, cookies: [HTTPCookie]) {
        self.cookies = cookies
        let session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: .main)
        let task = session.dataTask(with: withCookies(request))
        self.task = task
        task.resume()
        session.finishTasksAndInvalidate()
    }

    func result(progress: ((Double) -> Void)?) async -> Result<URL, PDFProblem> {
        if let outcome { return outcome }
        if let progress { progressWatchers.append(progress) }
        return await withCheckedContinuation { waiters.append($0) }
    }

    func discard() {
        task?.cancel()
        finish(.failure(.network("")))
        try? FileManager.default.removeItem(at: file)
    }

    private func finish(_ result: Result<URL, PDFProblem>) {
        guard outcome == nil else { return }
        outcome = result
        try? output?.close()
        output = nil
        progressWatchers.removeAll()
        let waiting = waiters
        waiters.removeAll()
        for waiter in waiting { waiter.resume(returning: result) }
    }

    /// Requests made outside the engine don't carry its cookies, so add the page's sign-ins for
    /// this address by hand.
    private func withCookies(_ request: URLRequest) -> URLRequest {
        var request = request
        request.httpShouldHandleCookies = false
        guard let url = request.url, let host = url.host?.lowercased() else { return request }
        let path = url.path.isEmpty ? "/" : url.path
        let now = Date()
        let matching = cookies.filter { cookie in
            let domain = cookie.domain.lowercased()
            let domainMatches = domain.hasPrefix(".")
                ? host == domain.dropFirst() || host.hasSuffix(domain)
                : host == domain
            return domainMatches && path.hasPrefix(cookie.path)
                && (!cookie.isSecure || url.scheme?.lowercased() == "https")
                && (cookie.expiresDate.map { $0 > now } ?? true)
        }
        request.setValue(HTTPCookie.requestHeaderFields(with: matching)["Cookie"], forHTTPHeaderField: "Cookie")
        return request
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(withCookies(request))
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        if let status = (response as? HTTPURLResponse)?.statusCode, status >= 400 {
            finish(.failure(.refused(status)))
            return completionHandler(.cancel)
        }
        expected = response.expectedContentLength
        if expected > Self.largest {
            finish(.failure(.tooBig))
            return completionHandler(.cancel)
        }
        FileManager.default.createFile(atPath: file.path, contents: nil)
        output = try? FileHandle(forWritingTo: file)
        completionHandler(output == nil ? .cancel : .allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard outcome == nil, let output else { return }
        received += Int64(data.count)
        guard received <= Self.largest, (try? output.write(contentsOf: data)) != nil else {
            finish(.failure(received > Self.largest ? .tooBig : .network("")))
            dataTask.cancel()
            return
        }
        if expected > 0 {
            let fraction = Double(received) / Double(expected)
            for watcher in progressWatchers { watcher(fraction) }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            finish(.failure(.network(error.localizedDescription)))
        } else {
            finish(.success(file))
        }
    }
}

// MARK: - Reading

/// What the viewer lists: each page's size in points and its links.
struct PDFOutline: Sendable {
    struct Link: Sendable {
        enum Target: Sendable {
            case address(String)
            case page(Int)
        }

        /// Where on the page, as fractions of its width and height from the top left.
        var frame: CGRect
        var target: Target
    }

    struct Page: Sendable {
        var size: CGSize
        var links: [Link]
    }

    var title: String?
    var pages: [Page]
}

/// Reads PDFs with Core Graphics. Used only on PDFViewer's queue.
private final class PDFReader: @unchecked Sendable {
    /// Opened afresh each time: an open document keeps everything it has read, which for a long
    /// document read page by page ran to hundreds of megabytes.
    private func document(at file: URL) -> CGPDFDocument? {
        guard let document = CGPDFDocument(file as CFURL) else { return nil }
        // Many PDFs are encrypted only to set permissions, with no password to open them.
        if !document.isUnlocked { _ = document.unlockWithPassword("") }
        return document
    }

    func outline(of file: URL, source: URL) -> Result<PDFOutline, PDFProblem> {
        guard let document = document(at: file), document.numberOfPages > 0 else { return .failure(.notPDF) }
        guard document.isUnlocked else { return .failure(.locked) }
        var pageNumbers: [CGPDFDictionaryRef: Int] = [:]
        for number in 1...document.numberOfPages {
            if let dictionary = document.page(at: number)?.dictionary { pageNumbers[dictionary] = number }
        }
        let destinations = NamedDestinations(document: document, pageNumbers: pageNumbers)
        var pages: [PDFOutline.Page] = []
        for number in 1...document.numberOfPages {
            guard let page = document.page(at: number) else {
                pages.append(PDFOutline.Page(size: CGSize(width: 612, height: 792), links: []))
                continue
            }
            let (size, transform) = Self.geometry(of: page)
            pages.append(PDFOutline.Page(size: size, links: links(on: page, size: size, transform: transform,
                                                                  source: source, destinations: destinations)))
        }
        return .success(PDFOutline(title: Self.title(of: document), pages: pages))
    }

    /// Page `number` alone, as a PDF of its own, turned the right way up.
    func onePagePDF(_ number: Int, of file: URL) -> Data? {
        guard let page = document(at: file)?.page(at: number) else { return nil }
        let (size, transform) = Self.geometry(of: page)
        var mediaBox = CGRect(origin: .zero, size: size)
        let data = NSMutableData()
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let context = CGContext(consumer: consumer, mediaBox: &mediaBox, nil)
        else { return nil }
        context.beginPDFPage(nil)
        context.concatenate(transform)
        context.clip(to: page.getBoxRect(.cropBox))
        context.drawPDFPage(page)
        context.endPDFPage()
        context.closePDF()
        return data as Data
    }

    /// The page's size as shown (turned as the page asks), and how its own space maps onto that.
    private static func geometry(of page: CGPDFPage) -> (CGSize, CGAffineTransform) {
        let box = page.getBoxRect(.cropBox)
        let angle = (Int(page.rotationAngle) % 360 + 360) % 360
        let turned = angle == 90 || angle == 270
        let size = turned ? CGSize(width: box.height, height: box.width) : box.size
        let transform = page.getDrawingTransform(.cropBox, rect: CGRect(origin: .zero, size: size), rotate: 0, preserveAspectRatio: true)
        return (size, transform)
    }

    private static func title(of document: CGPDFDocument) -> String? {
        guard let info = document.info, let title = PDFObjects.text(info, "Title")?
            .trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty
        else { return nil }
        // Titles left behind by the app that made the file say nothing about it.
        let lowercased = title.lowercased()
        if lowercased.hasPrefix("microsoft ") || lowercased == "untitled" || lowercased.contains(".doc") {
            return nil
        }
        return title
    }

    private func links(on page: CGPDFPage, size: CGSize, transform: CGAffineTransform, source: URL,
                       destinations: NamedDestinations) -> [PDFOutline.Link] {
        guard let pageDictionary = page.dictionary, let annotations = PDFObjects.array(pageDictionary, "Annots") else { return [] }
        var links: [PDFOutline.Link] = []
        for index in 0..<CGPDFArrayGetCount(annotations) {
            var annotation: CGPDFDictionaryRef?
            guard CGPDFArrayGetDictionary(annotations, index, &annotation), let annotation,
                  PDFObjects.name(annotation, "Subtype") == "Link",
                  let rect = PDFObjects.rect(annotation, "Rect")
            else { continue }
            var target: PDFOutline.Link.Target?
            if let action = PDFObjects.dictionary(annotation, "A") {
                switch PDFObjects.name(action, "S") {
                case "URI":
                    if let address = PDFObjects.text(action, "URI")?.trimmingCharacters(in: .whitespaces),
                       let url = URL(string: address, relativeTo: source)?.absoluteURL,
                       ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
                        target = .address(url.absoluteString)
                    }
                case "GoTo":
                    target = PDFObjects.object(action, "D").flatMap(destinations.page(of:)).map { .page($0) }
                default:
                    break
                }
            } else if let destination = PDFObjects.object(annotation, "Dest") {
                target = destinations.page(of: destination).map { .page($0) }
            }
            guard let target else { continue }
            let shown = rect.applying(transform)
            let frame = CGRect(x: shown.minX / size.width, y: (size.height - shown.maxY) / size.height,
                               width: shown.width / size.width, height: shown.height / size.height)
                .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
            if !frame.isEmpty { links.append(PDFOutline.Link(frame: frame, target: target)) }
        }
        return links
    }
}

/// Where a document's links within itself lead: to a page given directly, or by a name looked up
/// in the document's table of names.
private struct NamedDestinations {
    private let pageNumbers: [CGPDFDictionaryRef: Int]
    private let names: [String: Int]

    init(document: CGPDFDocument, pageNumbers: [CGPDFDictionaryRef: Int]) {
        self.pageNumbers = pageNumbers
        var names: [String: Int] = [:]
        if let catalog = document.catalog {
            // Older documents keep a plain table; newer ones a tree of them.
            if let table = PDFObjects.dictionary(catalog, "Dests") {
                CGPDFDictionaryApplyBlock(table, { key, value, _ in
                    if let page = Self.explicitPage(of: value, in: pageNumbers) { names[String(cString: key)] = page }
                    return true
                }, nil)
            }
            if let tree = PDFObjects.dictionary(catalog, "Names").flatMap({ PDFObjects.dictionary($0, "Dests") }) {
                Self.collect(tree, depth: 0, pageNumbers: pageNumbers, into: &names)
            }
        }
        self.names = names
    }

    private static func collect(_ node: CGPDFDictionaryRef, depth: Int, pageNumbers: [CGPDFDictionaryRef: Int],
                                into names: inout [String: Int]) {
        guard depth < 32 else { return }
        if let entries = PDFObjects.array(node, "Names") {
            var index = 0
            while index + 1 < CGPDFArrayGetCount(entries) {
                var key: CGPDFStringRef?
                var value: CGPDFObjectRef?
                if CGPDFArrayGetString(entries, index, &key), let key, let name = CGPDFStringCopyTextString(key) as String?,
                   CGPDFArrayGetObject(entries, index + 1, &value), let value,
                   let page = explicitPage(of: value, in: pageNumbers) {
                    names[name] = page
                }
                index += 2
            }
        }
        if let kids = PDFObjects.array(node, "Kids") {
            for index in 0..<CGPDFArrayGetCount(kids) {
                var kid: CGPDFDictionaryRef?
                if CGPDFArrayGetDictionary(kids, index, &kid), let kid {
                    collect(kid, depth: depth + 1, pageNumbers: pageNumbers, into: &names)
                }
            }
        }
    }

    func page(of destination: CGPDFObjectRef) -> Int? {
        switch CGPDFObjectGetType(destination) {
        case .name:
            var name: UnsafePointer<CChar>?
            guard CGPDFObjectGetValue(destination, .name, &name), let name else { return nil }
            return names[String(cString: name)]
        case .string:
            var string: CGPDFStringRef?
            guard CGPDFObjectGetValue(destination, .string, &string), let string,
                  let name = CGPDFStringCopyTextString(string) as String? else { return nil }
            return names[name]
        default:
            return Self.explicitPage(of: destination, in: pageNumbers)
        }
    }

    /// A destination given as [page /Fit …], or a dictionary holding one under D.
    private static func explicitPage(of destination: CGPDFObjectRef, in pageNumbers: [CGPDFDictionaryRef: Int]) -> Int? {
        var array: CGPDFArrayRef?
        if CGPDFObjectGetType(destination) == .dictionary {
            var dictionary: CGPDFDictionaryRef?
            guard CGPDFObjectGetValue(destination, .dictionary, &dictionary), let dictionary,
                  CGPDFDictionaryGetArray(dictionary, "D", &array) else { return nil }
        } else if !CGPDFObjectGetValue(destination, .array, &array) {
            return nil
        }
        guard let array else { return nil }
        var page: CGPDFDictionaryRef?
        if CGPDFArrayGetDictionary(array, 0, &page), let page {
            return pageNumbers[page]
        }
        var index: CGPDFInteger = 0
        if CGPDFArrayGetInteger(array, 0, &index) {
            return Int(index) + 1
        }
        return nil
    }
}

/// Reading values out of a PDF's dictionaries.
private enum PDFObjects {
    static func dictionary(_ dictionary: CGPDFDictionaryRef, _ key: String) -> CGPDFDictionaryRef? {
        var value: CGPDFDictionaryRef?
        return CGPDFDictionaryGetDictionary(dictionary, key, &value) ? value : nil
    }

    static func array(_ dictionary: CGPDFDictionaryRef, _ key: String) -> CGPDFArrayRef? {
        var value: CGPDFArrayRef?
        return CGPDFDictionaryGetArray(dictionary, key, &value) ? value : nil
    }

    static func object(_ dictionary: CGPDFDictionaryRef, _ key: String) -> CGPDFObjectRef? {
        var value: CGPDFObjectRef?
        return CGPDFDictionaryGetObject(dictionary, key, &value) ? value : nil
    }

    static func name(_ dictionary: CGPDFDictionaryRef, _ key: String) -> String? {
        var value: UnsafePointer<CChar>?
        guard CGPDFDictionaryGetName(dictionary, key, &value), let value else { return nil }
        return String(cString: value)
    }

    static func text(_ dictionary: CGPDFDictionaryRef, _ key: String) -> String? {
        var value: CGPDFStringRef?
        guard CGPDFDictionaryGetString(dictionary, key, &value), let value else { return nil }
        return CGPDFStringCopyTextString(value) as String?
    }

    static func rect(_ dictionary: CGPDFDictionaryRef, _ key: String) -> CGRect? {
        guard let array = array(dictionary, key), CGPDFArrayGetCount(array) == 4 else { return nil }
        var numbers = [CGPDFReal](repeating: 0, count: 4)
        for index in 0..<4 {
            var number: CGPDFReal = 0
            guard CGPDFArrayGetNumber(array, index, &number) else { return nil }
            numbers[index] = number
        }
        return CGRect(x: min(numbers[0], numbers[2]), y: min(numbers[1], numbers[3]),
                      width: abs(numbers[2] - numbers[0]), height: abs(numbers[3] - numbers[1]))
    }
}

// MARK: - Page

/// The viewer page's markup.
private enum ViewerPage {
    static func head(name: String, title: String) -> String {
        """
        <!doctype html>
        <html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width">
        <title>\(escape(title))</title>
        <style>
        :root { color-scheme: dark; }
        body { margin: 0; padding: 24px 0 48px; background: #1c1c1e; color: #fff; font: 500 30px -apple-system, sans-serif; }
        #status { position: fixed; inset: 0; display: flex; flex-direction: column; align-items: center; justify-content: center; gap: 20px; text-align: center; padding: 0 15%; }
        #status svg { width: 96px; height: 120px; }
        #detail { font-size: 24px; font-weight: 400; opacity: .6; min-height: 1.2em; }
        .page { position: relative; width: min(1240px, calc(100vw - 32px)); margin: 0 auto 24px; background: #fff; box-shadow: 0 6px 30px rgba(0,0,0,.5); }
        .page img { display: block; width: 100%; height: 100%; }
        .page a { position: absolute; }
        #counter { position: fixed; z-index: 1; right: 32px; bottom: 32px; padding: 8px 18px; border-radius: 99px; background: rgba(0,0,0,.7); font-size: 22px; opacity: 0; transition: opacity .3s; }
        #counter.shown { opacity: 1; }
        </style></head><body>
        <div id="status">
        <svg viewBox="0 0 96 120"><path d="M8 4h56l28 28v80a4 4 0 0 1-4 4H8a4 4 0 0 1-4-4V8a4 4 0 0 1 4-4z" fill="#3a3a3c"/><path d="M64 4v24a4 4 0 0 0 4 4h24" fill="#636366"/><text x="48" y="88" text-anchor="middle" font-size="22" font-weight="700" fill="#fff" font-family="-apple-system, sans-serif">PDF</text></svg>
        <div id="message">Opening \u{201C}\(escape(name))\u{201D}\u{2026}</div><div id="detail"></div>
        </div>
        <div id="counter"></div>
        <script>
        function progress(percent) { document.getElementById('detail').textContent = percent + '%'; }
        function failed(message) {
          document.getElementById('message').textContent = message;
          document.getElementById('detail').textContent = 'Press Back to return.';
        }
        function ready(title, total) {
          document.getElementById('status').remove();
          if (title) document.title = title;
          // The engine keeps every page it has drawn, about 20 MB each, so only pages near the
          // screen have their picture; the rest give theirs up.
          const near = new IntersectionObserver((entries) => {
            for (const entry of entries) {
              const image = entry.target.querySelector('img');
              if (entry.isIntersecting) image.src = image.dataset.src;
              else image.removeAttribute('src');
            }
          }, { rootMargin: '100% 0px' });
          for (const page of document.querySelectorAll('.page')) near.observe(page);
          const counter = document.getElementById('counter');
          let hide = 0;
          addEventListener('scroll', () => {
            const at = document.elementFromPoint(innerWidth / 2, innerHeight / 2);
            const page = at && at.closest('.page');
            if (!page) return;
            counter.textContent = page.dataset.n + ' of ' + total;
            counter.classList.add('shown');
            clearTimeout(hide);
            hide = setTimeout(() => counter.classList.remove('shown'), 1500);
          }, { passive: true });
        }
        </script>

        """
    }

    static func failure(_ message: String) -> String {
        "<script>failed(\(script(message)))</script>\n"
    }

    static func pages(_ outline: PDFOutline, source: URL) -> String {
        let address = query(source.absoluteString)
        var html = "<main>\n"
        for (index, page) in outline.pages.enumerated() {
            let number = index + 1
            html += "<div class=\"page\" id=\"page-\(number)\" data-n=\"\(number)\" style=\"aspect-ratio: \(Int(page.size.width.rounded())) / \(Int(page.size.height.rounded()))\">"
            html += "<img data-src=\"\(LanternOwnScheme)://pdf/page/\(number)?url=\(address)\" alt=\"\">"
            for link in page.links {
                let href = switch link.target {
                case .address(let address): escape(address)
                case .page(let page): "#page-\(page)"
                }
                let frame = link.frame
                html += String(format: "<a href=\"%@\" style=\"left:%.3f%%;top:%.3f%%;width:%.3f%%;height:%.3f%%\"></a>",
                               href, frame.minX * 100, frame.minY * 100, frame.width * 100, frame.height * 100)
            }
            html += "</div>\n"
        }
        html += "</main>\n<script>ready(\(outline.title.map(script) ?? "null"), \(outline.pages.count))</script>\n"
        return html
    }

    private static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    /// `text` as a JavaScript string that can't end the script it's in.
    private static func script(_ text: String) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: text, options: .fragmentsAllowed)) ?? Data("\"\"".utf8)
        return String(decoding: data, as: UTF8.self).replacingOccurrences(of: "</", with: "<\\/")
    }

    private static func query(_ text: String) -> String {
        var unreserved = CharacterSet(charactersIn: "-._~")
        unreserved.insert(charactersIn: "a"..."z")
        unreserved.insert(charactersIn: "A"..."Z")
        unreserved.insert(charactersIn: "0"..."9")
        return text.addingPercentEncoding(withAllowedCharacters: unreserved) ?? ""
    }
}
