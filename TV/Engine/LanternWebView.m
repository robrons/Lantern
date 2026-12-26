#import "LanternWebView.h"

#import <QuartzCore/QuartzCore.h>
#import <dlfcn.h>
#import <sys/resource.h>

// Declared in libproc.h, which the tvOS SDK doesn't ship.
extern int proc_pid_rusage(int pid, int flavor, rusage_info_t *buffer);
#import <objc/message.h>
#import <objc/runtime.h>

static NSString * const LanternMessageHandlerName = @"lantern";
static void *LanternKVOContext = &LanternKVOContext;
static NSString * const LanternPlayingAudioKey = @"_isPlayingAudio";
static NSString * const LanternContentOffsetKey = @"contentOffset";
/// How long a page must be still before its scrolling counts as over.
static const NSTimeInterval LanternScrollSettleTime = 0.3;
NSString * const LanternOwnScheme = @"lantern";

/// How long after a click a window the page opens counts as something you asked for.
static const CFTimeInterval LanternClickWindow = 2;
/// How long after a click a PDF the page shows in a frame counts as the document you opened. The
/// page may have to fetch it first.
static const CFTimeInterval LanternOpenDocumentWindow = 10;
/// How long after a click a page may still open an empty window. Nothing shows until the window
/// goes somewhere Lantern allows.
static const CFTimeInterval LanternBlankWindowDelay = 10;

// Rendering milestones the engine can report (_WKRenderingProgressEvents in WebKit's private
// headers): a page brought back from saved state has drawn most of what it showed before, and
// any page's first meaningful paint.
static const NSUInteger LanternRestoredMostOfPage = 1 << 3;
static const NSUInteger LanternFirstMeaningfulPaint = 1 << 8;

#pragma mark - Runtime helpers

static id LanternGet(id object, NSString *selectorName) {
    SEL selector = NSSelectorFromString(selectorName);
    if (object == nil || ![object respondsToSelector:selector]) {
        return nil;
    }
    return ((id (*)(id, SEL))objc_msgSend)(object, selector);
}

/// Calls a method for its effect. Methods that return nothing must go through here: reading a
/// result from them (as LanternGet does) retains whatever was left in the register and crashes.
static void LanternCall(id object, NSString *selectorName) {
    SEL selector = NSSelectorFromString(selectorName);
    if (object != nil && [object respondsToSelector:selector]) {
        ((void (*)(id, SEL))objc_msgSend)(object, selector);
    }
}

static BOOL LanternGetBool(id object, NSString *selectorName) {
    SEL selector = NSSelectorFromString(selectorName);
    if (object == nil || ![object respondsToSelector:selector]) {
        return NO;
    }
    return ((BOOL (*)(id, SEL))objc_msgSend)(object, selector);
}

static void LanternSetBool(id object, NSString *selectorName, BOOL value) {
    SEL selector = NSSelectorFromString(selectorName);
    if (object != nil && [object respondsToSelector:selector]) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(object, selector, value);
    }
}

static void LanternSetInteger(id object, NSString *selectorName, NSInteger value) {
    SEL selector = NSSelectorFromString(selectorName);
    if (object != nil && [object respondsToSelector:selector]) {
        ((void (*)(id, SEL, NSInteger))objc_msgSend)(object, selector, value);
    }
}

static void LanternSetObject(id object, NSString *selectorName, id value) {
    SEL selector = NSSelectorFromString(selectorName);
    if (object != nil && [object respondsToSelector:selector]) {
        ((void (*)(id, SEL, id))objc_msgSend)(object, selector, value);
    }
}

#pragma mark - Engine loading

static NSInteger LanternUnknownPrivacyStance(__unused id self, __unused SEL _cmd) {
    return 0;
}

/// The tvOS build of WebKit's network metrics class lacks a method its media loader calls,
/// which crashes video playback. Answer "unknown" instead.
static void LanternInstallEngineFixes(void) {
    Class metricsClass = NSClassFromString(@"WebCoreNSURLSessionTaskTransactionMetrics");
    if (metricsClass == Nil) {
        return;
    }
    for (NSString *name in @[@"privacyStance", @"_privacyStance"]) {
        SEL selector = NSSelectorFromString(name);
        if (class_getInstanceMethod(metricsClass, selector) == NULL) {
            class_addMethod(metricsClass, selector, (IMP)LanternUnknownPrivacyStance, "q@:");
        }
    }
}

/// Keeps what sites save (their storage and databases, where many keep your sign-in) in Caches.
/// The engine's own choice is a folder in Library, which tvOS doesn't let apps write to, so on
/// the TV sites lost everything but their cookies each time Lantern closed. (tvOS can still
/// clear Caches when the TV runs low on space.)
///
/// The engine looks Library up once, as it sets up its shared data store, so that one lookup is
/// answered with Caches. Using a store of Lantern's own instead would start with no cookies.
static void LanternKeepSiteDataInCaches(void) {
    SEL lookUp = @selector(URLForDirectory:inDomain:appropriateForURL:create:error:);
    Method method = class_getInstanceMethod(NSFileManager.class, lookUp);
    if (method == NULL || !NSThread.isMainThread) {
        return;
    }
    typedef NSURL *(*LookUp)(id, SEL, NSSearchPathDirectory, NSSearchPathDomainMask, NSURL *, BOOL, NSError **);
    LookUp original = (LookUp)method_getImplementation(method);
    IMP redirected = imp_implementationWithBlock(^NSURL *(id manager, NSSearchPathDirectory directory, NSSearchPathDomainMask domain,
                                                          NSURL *item, BOOL create, NSError **error) {
        if (directory == NSLibraryDirectory && NSThread.isMainThread) {
            directory = NSCachesDirectory;
        }
        return original(manager, lookUp, directory, domain, item, create, error);
    });
    method_setImplementation(method, redirected);
    LanternGet(NSClassFromString(@"WKWebsiteDataStore"), @"defaultDataStore");
    method_setImplementation(method, (IMP)original);
}

static BOOL LanternLoadEngine(void) {
    static BOOL available = NO;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        if (NSClassFromString(@"WKWebView") == Nil) {
            NSArray<NSString *> *paths = @[
                @"/System/Library/Frameworks/WebKit.framework/WebKit",
                @"/System/Library/PrivateFrameworks/WebKit.framework/WebKit",
            ];
            for (NSString *path in paths) {
                if (dlopen(path.fileSystemRepresentation, RTLD_NOW | RTLD_GLOBAL) != NULL
                    && NSClassFromString(@"WKWebView") != Nil) {
                    break;
                }
            }
        }
        available = NSClassFromString(@"WKWebView") != Nil
            && NSClassFromString(@"WKContentWorld") != Nil;
        if (available) {
            LanternInstallEngineFixes();
            LanternKeepSiteDataInCaches();
        }
    });
    return available;
}

#pragma mark - Addresses

static BOOL LanternIsWebScheme(NSString *scheme) {
    NSString *lowercase = scheme.lowercaseString;
    return [lowercase isEqualToString:@"http"] || [lowercase isEqualToString:@"https"];
}

/// `value` made safe to put in a query, with nothing left that a query gives meaning to.
static NSString *LanternQueryValue(NSString *value) {
    static NSCharacterSet *unreserved;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        unreserved = [NSCharacterSet characterSetWithCharactersInString:
            @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"];
    });
    return [value stringByAddingPercentEncodingWithAllowedCharacters:unreserved] ?: @"";
}

/// Lantern's page showing the PDF at `document`, fetched as if from `referrer`.
static NSURL *LanternPDFViewerURL(NSURL *document, NSString *referrer) {
    NSMutableString *address = [NSMutableString stringWithFormat:@"%@://pdf/?url=%@",
                                LanternOwnScheme, LanternQueryValue(document.absoluteString)];
    if (referrer.length > 0) {
        [address appendFormat:@"&from=%@", LanternQueryValue(referrer)];
    }
    return [NSURL URLWithString:address];
}

/// The address a page in Lantern's own scheme stands for, like the PDF its viewer shows.
static NSURL *LanternAddressShownBy(NSURL *url) {
    if (![url.scheme.lowercaseString isEqualToString:LanternOwnScheme]) {
        return nil;
    }
    for (NSURLQueryItem *item in [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO].queryItems) {
        if ([item.name isEqualToString:@"url"] && item.value != nil) {
            NSURL *shown = [NSURL URLWithString:item.value];
            return LanternIsWebScheme(shown.scheme) ? shown : nil;
        }
    }
    return nil;
}

static NSString *LanternWithoutFragment(NSURL *url) {
    NSURLComponents *components = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
    components.fragment = nil;
    return components.string ?: url.absoluteString;
}

/// Whether a page or download is a PDF. Servers often send PDFs as plain downloads, so a
/// download named like one counts too.
static BOOL LanternIsPDFResponse(NSURLResponse *response) {
    NSString *type = response.MIMEType.lowercaseString ?: @"";
    NSArray<NSString *> *pdfTypes = @[@"application/pdf", @"text/pdf", @"application/x-pdf",
                                      @"application/acrobat", @"application/vnd.pdf", @"text/x-pdf"];
    if ([pdfTypes containsObject:type]) {
        return YES;
    }
    NSArray<NSString *> *downloadTypes = @[@"", @"application/octet-stream", @"binary/octet-stream",
                                           @"application/download", @"application/x-download",
                                           @"application/force-download", @"application/binary"];
    NSString *name = response.suggestedFilename ?: response.URL.lastPathComponent;
    return [downloadTypes containsObject:type] && [name.pathExtension.lowercaseString isEqualToString:@"pdf"];
}

/// PDFs start with "%PDF", give or take a little junk before it.
static BOOL LanternLooksLikePDF(NSData *data) {
    NSData *marker = [@"%PDF" dataUsingEncoding:NSASCIIStringEncoding];
    NSRange start = NSMakeRange(0, MIN(data.length, (NSUInteger)1024));
    return data.length > 0 && [data rangeOfData:marker options:0 range:start].location != NSNotFound;
}

#pragma mark - Own scheme

/// Which LanternSchemeTask wraps each of the engine's requests, so a request the engine stops
/// is never answered (the engine throws if it is).
static NSMapTable *LanternSchemeTasks(void) {
    static NSMapTable *tasks;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        tasks = [NSMapTable weakToWeakObjectsMapTable];
    });
    return tasks;
}

@interface LanternSchemeTask ()
- (instancetype)initWithTask:(id)task webView:(LanternWebView *)webView NS_DESIGNATED_INITIALIZER;
- (void)markStopped;
@end

@implementation LanternSchemeTask {
    id _task;
    BOOL _responded;
    BOOL _finished;
}

- (instancetype)initWithTask:(id)task webView:(LanternWebView *)webView {
    self = [super init];
    if (self != nil) {
        _task = task;
        _webView = webView;
    }
    return self;
}

- (NSURLRequest *)request {
    return LanternGet(_task, @"request") ?: [NSURLRequest new];
}

- (void)markStopped {
    _stopped = YES;
}

- (void)respondWithMIMEType:(NSString *)mimeType {
    if (_stopped || _responded) {
        return;
    }
    _responded = YES;
    // Lantern makes these afresh whenever they're asked for, so the engine needn't keep them.
    NSString *type = [mimeType hasPrefix:@"text/"] ? [mimeType stringByAppendingString:@"; charset=utf-8"] : mimeType;
    NSURLResponse *response = [[NSHTTPURLResponse alloc] initWithURL:self.request.URL
                                                          statusCode:200
                                                         HTTPVersion:@"HTTP/1.1"
                                                        headerFields:@{@"Content-Type": type, @"Cache-Control": @"no-store"}];
    LanternSetObject(_task, @"didReceiveResponse:", response);
}

- (void)sendData:(NSData *)data {
    if (_stopped || _finished || data.length == 0) {
        return;
    }
    if (!_responded) {
        [self respondWithMIMEType:@"application/octet-stream"];
    }
    LanternSetObject(_task, @"didReceiveData:", data);
}

- (void)finish {
    if (_stopped || _finished) {
        return;
    }
    if (!_responded) {
        [self respondWithMIMEType:@"text/plain"];
    }
    _finished = YES;
    LanternCall(_task, @"didFinish");
}

- (void)fail {
    if (_stopped || _finished) {
        return;
    }
    _finished = YES;
    LanternSetObject(_task, @"didFailWithError:", [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorResourceUnavailable userInfo:nil]);
}

@end

#pragma mark - Bridge

/// Which LanternWebView hosts each engine view. Pop-up windows share their opener's script
/// handler, so messages are routed by the engine view they came from.
static NSMapTable *LanternOwnersByEngine(void) {
    static NSMapTable *owners;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        owners = [NSMapTable weakToWeakObjectsMapTable];
    });
    return owners;
}

@interface LanternWebView ()
- (void)bridgeReceivedMessage:(id)body;
- (void)bridgeDidFinishNavigation;
- (void)bridgeDidFailWithError:(NSError *)error;
- (void)bridgeLoadRequest:(NSURLRequest *)request;
- (void)bridgeContentProcessTerminated;
- (void)bridgeContentProcessTerminatedWithReason:(NSInteger)reason;
- (void)bridgeRenderingProgressDidChange:(NSUInteger)events;
- (void)bridgeDidClose;
- (UIView *)engineView;
- (instancetype)initPopupWithFrame:(CGRect)frame configuration:(id)configuration opener:(LanternWebView *)opener NS_DESIGNATED_INITIALIZER;
- (void)bridgeApplySiteModeForURL:(NSURL *)url preferences:(id)preferences;
- (void)bridgeNoteReferrer:(nullable NSString *)referrer;
- (void)bridgeShowPDF:(NSURL *)url;
- (void)bridgeCantOpen:(NSString *)name;
- (BOOL)bridgeClickedRecently;
- (BOOL)bridgeTakeOpenedDocument;
- (BOOL)bridgeIsWhatWasClicked:(NSURL *)url;
- (nullable id)bridgeOpenBlankWindowWithConfiguration:(id)configuration;
- (BOOL)bridgeSendsNavigationToOpener:(NSURLRequest *)request;
@end

/// Receives the engine's delegate callbacks. It holds the view weakly because the engine
/// keeps its message handler alive for as long as the engine exists.
@interface LanternWebViewBridge : NSObject
@property (nonatomic, weak) LanternWebView *owner;
@end

@implementation LanternWebViewBridge

+ (void)adoptEngineProtocols {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        for (NSString *name in @[@"WKScriptMessageHandler", @"WKNavigationDelegate", @"WKUIDelegate", @"WKURLSchemeHandler"]) {
            Protocol *protocol = objc_getProtocol(name.UTF8String);
            if (protocol != NULL) {
                class_addProtocol(self, protocol);
            }
        }
    });
}

- (void)userContentController:(id)controller didReceiveScriptMessage:(id)message {
    id body = LanternGet(message, @"body");
    LanternWebView *owner = [LanternOwnersByEngine() objectForKey:LanternGet(message, @"webView")] ?: self.owner;
    if (body != nil) {
        [owner bridgeReceivedMessage:body];
    }
}

- (void)webViewDidClose:(id)webView {
    [self.owner bridgeDidClose];
}

- (void)webView:(id)webView didFinishNavigation:(id)navigation {
    [self.owner bridgeDidFinishNavigation];
}

- (void)webView:(id)webView didFailNavigation:(id)navigation withError:(NSError *)error {
    [self.owner bridgeDidFailWithError:error];
}

- (void)webView:(id)webView didFailProvisionalNavigation:(id)navigation withError:(NSError *)error {
    [self.owner bridgeDidFailWithError:error];
}

- (void)webViewWebContentProcessDidTerminate:(id)webView {
    [self.owner bridgeContentProcessTerminated];
}

// The engine prefers this version when present, and says why the page's process stopped.
- (void)_webView:(id)webView webContentProcessDidTerminateWithReason:(NSInteger)reason {
    [self.owner bridgeContentProcessTerminatedWithReason:reason];
}

- (void)_webView:(id)webView renderingProgressDidChange:(NSUInteger)events {
    [self.owner bridgeRenderingProgressDidChange:events];
}

- (void)webView:(id)webView
    decidePolicyForNavigationAction:(id)navigationAction
                        preferences:(id)preferences
                    decisionHandler:(void (^)(NSInteger policy, id preferences))decisionHandler {
    NSURLRequest *request = LanternGet(navigationAction, @"request");
    NSString *scheme = request.URL.scheme.lowercaseString ?: @"";
    LanternWebView *owner = self.owner;
    if ([owner bridgeSendsNavigationToOpener:request]) {
        decisionHandler(0, preferences);
        return;
    }
    id targetFrame = LanternGet(navigationAction, @"targetFrame");
    BOOL isMainFrame = LanternGetBool(targetFrame, @"isMainFrame");
    // Lantern's own pages (like its PDF viewer) only ever fill the page.
    if ([scheme isEqualToString:LanternOwnScheme]) {
        decisionHandler(isMainFrame ? 1 : 0, preferences);
        return;
    }
    NSArray<NSString *> *webSchemes = @[@"http", @"https", @"about", @"data", @"blob"];
    if (![webSchemes containsObject:scheme]) {
        decisionHandler(0, preferences);
        return;
    }
    // Links that ask for a new window open in place: Lantern has one page at a time.
    if (targetFrame == nil) {
        decisionHandler(0, preferences);
        [owner bridgeLoadRequest:request];
        return;
    }
    id<LanternWebViewDelegate> delegate = owner.delegate;
    if (owner != nil && request.URL != nil) {
        if ([delegate respondsToSelector:@selector(webView:shouldBlockURL:mainFrame:)]
            && [delegate webView:owner shouldBlockURL:request.URL mainFrame:isMainFrame]) {
            decisionHandler(0, preferences);
            return;
        }
        NSURL *replacement = isMainFrame && [delegate respondsToSelector:@selector(webView:replacementForURL:)]
            ? [delegate webView:owner replacementForURL:request.URL]
            : nil;
        if (replacement != nil) {
            decisionHandler(0, preferences);
            NSMutableURLRequest *replacementRequest = [request mutableCopy];
            replacementRequest.URL = replacement;
            [owner bridgeLoadRequest:replacementRequest];
            return;
        }
    }
    // A download link (one with the `download` attribute) would save a file the TV has nowhere
    // to keep, so it does nothing. Open it like any link instead: a PDF shows, and any other file
    // says it can't be opened.
    if (LanternGetBool(navigationAction, @"shouldPerformDownload")) {
        decisionHandler(0, preferences);
        if (LanternIsWebScheme(scheme)) {
            [owner bridgeLoadRequest:request];
        } else {
            [owner bridgeCantOpen:@""];
        }
        return;
    }
    if (isMainFrame) {
        [owner bridgeApplySiteModeForURL:request.URL preferences:preferences];
        [owner bridgeNoteReferrer:[request valueForHTTPHeaderField:@"Referer"]];
    }
    decisionHandler(1, preferences);
}

- (void)webView:(id)webView
    decidePolicyForNavigationResponse:(id)navigationResponse
                      decisionHandler:(void (^)(NSInteger policy))decisionHandler {
    NSURLResponse *response = LanternGet(navigationResponse, @"response");
    LanternWebView *owner = self.owner;
    if (owner == nil || response.URL == nil) {
        decisionHandler(1);
        return;
    }
    if (!LanternGetBool(navigationResponse, @"isForMainFrame")) {
        // A PDF in a frame shows only its first page, as a picture. One that appears as you click
        // (as chat apps show attachments) is the document you opened: show all of it.
        if (LanternIsPDFResponse(response) && [owner bridgeTakeOpenedDocument]) {
            [owner bridgeShowPDF:response.URL];
        }
        decisionHandler(1);
        return;
    }
    // The engine hands PDFs to a viewer that doesn't work on tvOS and takes Lantern down with
    // it. Lantern shows them itself.
    if (LanternIsPDFResponse(response)) {
        decisionHandler(0);
        [owner bridgeShowPDF:response.URL];
        return;
    }
    // Other files the engine can't show would silently do nothing; say so.
    if ([navigationResponse respondsToSelector:NSSelectorFromString(@"canShowMIMEType")]
        && !LanternGetBool(navigationResponse, @"canShowMIMEType")) {
        decisionHandler(0);
        [owner bridgeCantOpen:response.suggestedFilename ?: @""];
        return;
    }
    decisionHandler(1);
}

- (void)webView:(id)webView startURLSchemeTask:(id)urlSchemeTask {
    LanternWebView *owner = [LanternOwnersByEngine() objectForKey:webView] ?: self.owner;
    LanternSchemeTask *task = [[LanternSchemeTask alloc] initWithTask:urlSchemeTask webView:owner];
    [LanternSchemeTasks() setObject:task forKey:urlSchemeTask];
    id<LanternWebViewDelegate> delegate = owner.delegate;
    if ([delegate respondsToSelector:@selector(webView:startOwnSchemeTask:)]) {
        [delegate webView:owner startOwnSchemeTask:task];
    } else {
        [task fail];
    }
}

- (void)webView:(id)webView stopURLSchemeTask:(id)urlSchemeTask {
    [[LanternSchemeTasks() objectForKey:urlSchemeTask] markStopped];
}

- (id)webView:(id)webView
    createWebViewWithConfiguration:(id)configuration
               forNavigationAction:(id)navigationAction
                    windowFeatures:(id)windowFeatures {
    NSURLRequest *request = LanternGet(navigationAction, @"request");
    LanternWebView *owner = self.owner;
    if (request.URL == nil || request.URL.absoluteString.length == 0
        || [request.URL.absoluteString isEqualToString:@"about:blank"]) {
        return [owner bridgeOpenBlankWindowWithConfiguration:configuration];
    }
    // A link opening in a new tab opens here instead.
    SEL typeSelector = NSSelectorFromString(@"navigationType");
    NSInteger type = [navigationAction respondsToSelector:typeSelector]
        ? ((NSInteger (*)(id, SEL))objc_msgSend)(navigationAction, typeSelector)
        : -1;
    if (type == 0) {
        [owner bridgeLoadRequest:request];
        return nil;
    }
    // Windows opened by scripts are usually ads, but sign-in windows are opened this way too,
    // and they need a real window that stays connected to the page. The delegate decides.
    id<LanternWebViewDelegate> delegate = owner.delegate;
    if (owner != nil && [delegate respondsToSelector:@selector(webView:shouldOpenPopupForURL:)]
        && [delegate webView:owner shouldOpenPopupForURL:request.URL]) {
        LanternWebView *popup = [[LanternWebView alloc] initPopupWithFrame:owner.bounds configuration:configuration opener:owner];
        if ([delegate respondsToSelector:@selector(webView:didOpenPopup:)]) {
            [delegate webView:owner didOpenPopup:popup];
        }
        return [popup engineView];
    }
    // Many pages open their links with a script, often in a new tab, and buttons open PDFs the
    // same way. A window that's the link you just clicked, or a PDF, opens in place like a link.
    if ([owner bridgeClickedRecently] && [owner bridgeIsWhatWasClicked:request.URL]) {
        [owner bridgeLoadRequest:request];
        return nil;
    }
    [owner bridgeReceivedMessage:@{@"type": @"popupBlocked", @"url": request.URL.absoluteString}];
    return nil;
}

- (void)webView:(id)webView
    runJavaScriptAlertPanelWithMessage:(NSString *)message
                      initiatedByFrame:(id)frame
                     completionHandler:(void (^)(void))completionHandler {
    LanternWebView *owner = self.owner;
    if (owner == nil || owner.delegate == nil) {
        completionHandler();
        return;
    }
    [owner.delegate webView:owner showAlert:message confirm:NO completion:^(__unused BOOL accepted) {
        completionHandler();
    }];
}

- (void)webView:(id)webView
    runJavaScriptConfirmPanelWithMessage:(NSString *)message
                        initiatedByFrame:(id)frame
                       completionHandler:(void (^)(BOOL result))completionHandler {
    LanternWebView *owner = self.owner;
    if (owner == nil || owner.delegate == nil) {
        completionHandler(NO);
        return;
    }
    [owner.delegate webView:owner showAlert:message confirm:YES completion:^(BOOL accepted) {
        completionHandler(accepted);
    }];
}

@end

#pragma mark - LanternWebView

@implementation LanternWebView {
    UIView *_engine;
    CFTimeInterval _lastScrollTime;
    BOOL _waitingForScrollToEnd;
    LanternWebViewBridge *_bridge;
    id _scriptWorld;
    id _userContent;
    BOOL _rulesPending;
    NSURLRequest *_pendingRequest;
    NSData *_pendingState;
    /// The referrer the page now loading was asked for with, to fetch a PDF it turns out to be.
    NSString *_loadingReferrer;
    /// When you last clicked in the page, and the link you clicked, if it was one.
    CFTimeInterval _lastClickTime;
    NSString *_lastClickedLink;
    NSURL *_lastClickedPage;
    /// An empty window the page opened as you clicked, kept out of sight until the page sends it
    /// somewhere; and, in that window, the page that opened it.
    LanternWebView *_blankWindow;
    __weak LanternWebView *_blankWindowOpener;
    /// Whether this is a window a page opened, which borrows that page's script message handler.
    BOOL _isPopup;
}

+ (NSArray<NSString *> *)observedKeys {
    return @[@"title", @"URL", @"loading", @"estimatedProgress", @"canGoBack", @"canGoForward", LanternPlayingAudioKey];
}

+ (BOOL)isEngineAvailable {
    return LanternLoadEngine();
}

+ (void)clearEngineMemoryCaches {
    if (!LanternLoadEngine()) {
        return;
    }
    id store = LanternGet(NSClassFromString(@"WKWebsiteDataStore"), @"defaultDataStore");
    SEL remove = NSSelectorFromString(@"removeDataOfTypes:modifiedSince:completionHandler:");
    if (store == nil || ![store respondsToSelector:remove]) {
        return;
    }
    void (^done)(void) = ^{};
    ((void (*)(id, SEL, id, id, id))objc_msgSend)(store, remove, [NSSet setWithObject:@"WKWebsiteDataTypeMemoryCache"], [NSDate distantPast], done);
}

+ (NSString *)engineDiagnostics {
    if (!LanternLoadEngine()) {
        return @"engine unavailable";
    }
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    id preferences = [NSClassFromString(@"WKPreferences") new];
    for (NSString *name in @[@"_setMediaSourceEnabled:", @"_setManagedMediaSourceEnabled:", @"_setEnabled:forFeature:", @"_setBoolValue:forKey:"]) {
        [lines addObject:[NSString stringWithFormat:@"%@ %@", name, [preferences respondsToSelector:NSSelectorFromString(name)] ? @"yes" : @"no"]];
    }
    id store = LanternGet(LanternGet(NSClassFromString(@"WKWebsiteDataStore"), @"defaultDataStore"), @"_configuration");
    for (NSString *name in @[@"generalStorageDirectory", @"_webStorageDirectory", @"_indexedDBDatabaseDirectory"]) {
        NSURL *folder = LanternGet(store, name);
        [lines addObject:[NSString stringWithFormat:@"%@ %@ exists %d", name, folder.path, [folder checkResourceIsReachableAndReturnError:nil]]];
    }
    id features = LanternGet(NSClassFromString(@"WKPreferences"), @"_features");
    for (id feature in features) {
        NSString *key = LanternGet(feature, @"key");
        if ([key.lowercaseString containsString:@"media"] || [key.lowercaseString containsString:@"source"]
            || [key.lowercaseString containsString:@"cache"] || [key.lowercaseString containsString:@"memory"]
            || [key.lowercaseString containsString:@"pdf"]) {
            BOOL enabled = NO;
            SEL isEnabled = NSSelectorFromString(@"_isEnabledForFeature:");
            if ([preferences respondsToSelector:isEnabled]) {
                enabled = ((BOOL (*)(id, SEL, id))objc_msgSend)(preferences, isEnabled, feature);
            }
            [lines addObject:[NSString stringWithFormat:@"feature %@ = %d", key, enabled]];
        }
    }
    return [lines componentsJoinedByString:@"\n"];
}

- (instancetype)initWithFrame:(CGRect)frame isolatedScript:(NSString *)isolatedScript pageScript:(NSString *)pageScript {
    self = [super initWithFrame:frame];
    if (self == nil) {
        return nil;
    }
    self.backgroundColor = UIColor.blackColor;
    if (!LanternLoadEngine()) {
        return self;
    }

    [LanternWebViewBridge adoptEngineProtocols];
    _bridge = [LanternWebViewBridge new];
    _bridge.owner = self;

    id configuration = [NSClassFromString(@"WKWebViewConfiguration") new];
    LanternSetBool(configuration, @"setAllowsInlineMediaPlayback:", YES);
    // Clicks from the remote are synthesized in JavaScript and never count as a user
    // gesture, so let pages start playback without one.
    LanternSetInteger(configuration, @"setMediaTypesRequiringUserActionForPlayback:", 0);
    LanternSetBool(configuration, @"setAllowsPictureInPictureMediaPlayback:", NO);

    id preferences = LanternGet(configuration, @"preferences");
    LanternSetBool(preferences, @"setJavaScriptCanOpenWindowsAutomatically:", YES);
    // Streaming sites need Media Source Extensions, which tvOS leaves switched off.
    for (NSString *name in @[@"_setMediaSourceEnabled:",
                             @"_setManagedMediaSourceEnabled:",
                             @"_setMediaCapabilityGrantsEnabled:",
                             @"_setVideoQualityIncludesDisplayCompositingEnabled:"]) {
        LanternSetBool(preferences, name, YES);
    }
    // The setters above don't stick on tvOS; switching the features on by name does.
    NSSet<NSString *> *wantedFeatures = [NSSet setWithArray:@[@"MediaSourceEnabled",
                                                             @"ManagedMediaSourceEnabled",
                                                             @"MediaSourceInWorkerEnabled"]];
    SEL setFeature = NSSelectorFromString(@"_setEnabled:forFeature:");
    if ([preferences respondsToSelector:setFeature]) {
        for (id feature in LanternGet(NSClassFromString(@"WKPreferences"), @"_features")) {
            NSString *key = LanternGet(feature, @"key");
            if ([wantedFeatures containsObject:key]) {
                ((void (*)(id, SEL, BOOL, id))objc_msgSend)(preferences, setFeature, YES, feature);
            } else if ([key isEqualToString:@"UsesBackForwardCache"]) {
                // Keeping previous pages alive for an instant Back makes each page process keep
                // growing as you browse, and tvOS kills a page process at about 900 MB. Back
                // reloads the page instead.
                ((void (*)(id, SEL, BOOL, id))objc_msgSend)(preferences, setFeature, NO, feature);
            } else if ([key hasPrefix:@"WebAuthentication"] || [key hasPrefix:@"DigitalCredentials"]) {
                // Passkey requests reach tvOS's "sign in with iPhone" service, which crashes
                // the app on Apple TV. Sites fall back to passwords when passkeys are off.
                ((void (*)(id, SEL, BOOL, id))objc_msgSend)(preferences, setFeature, NO, feature);
            }
        }
    }

    // Pages lay out to the screen's real width so zoom behaves like Safari's (see
    // bridgeApplySiteModeForURL:preferences:).
    id webpagePreferences = LanternGet(configuration, @"defaultWebpagePreferences");
    LanternSetInteger(webpagePreferences, @"setPreferredContentMode:", 1);

    Class worldClass = NSClassFromString(@"WKContentWorld");
    _scriptWorld = ((id (*)(id, SEL, id))objc_msgSend)(worldClass, NSSelectorFromString(@"worldWithName:"), @"lantern");

    id userContent = LanternGet(configuration, @"userContentController");
    _userContent = userContent;
    Class scriptClass = NSClassFromString(@"WKUserScript");
    id isolated = ((id (*)(id, SEL, id, NSInteger, BOOL, id))objc_msgSend)(
        [scriptClass alloc],
        NSSelectorFromString(@"initWithSource:injectionTime:forMainFrameOnly:inContentWorld:"),
        isolatedScript, 0, NO, _scriptWorld);
    id page = ((id (*)(id, SEL, id, NSInteger, BOOL))objc_msgSend)(
        [scriptClass alloc],
        NSSelectorFromString(@"initWithSource:injectionTime:forMainFrameOnly:"),
        pageScript, 0, NO);
    LanternSetObject(userContent, @"addUserScript:", page);
    LanternSetObject(userContent, @"addUserScript:", isolated);
    ((void (*)(id, SEL, id, id, id))objc_msgSend)(
        userContent,
        NSSelectorFromString(@"addScriptMessageHandler:contentWorld:name:"),
        _bridge, _scriptWorld, LanternMessageHandlerName);

    // Windows a page opens get a copy of this configuration, scheme handler included, so their
    // requests come here too and are routed by the engine view that made them.
    SEL setSchemeHandler = NSSelectorFromString(@"setURLSchemeHandler:forURLScheme:");
    if ([configuration respondsToSelector:setSchemeHandler]) {
        ((void (*)(id, SEL, id, id))objc_msgSend)(configuration, setSchemeHandler, _bridge, LanternOwnScheme);
    }

    [self attachEngineWithConfiguration:configuration];
    return self;
}

/// A window a page opened. It shares the opener's scripts, blocking rules and settings, and
/// uses the configuration the engine supplied so the two pages stay connected.
- (instancetype)initPopupWithFrame:(CGRect)frame configuration:(id)configuration opener:(LanternWebView *)opener {
    self = [super initWithFrame:frame];
    if (self == nil) {
        return nil;
    }
    self.backgroundColor = UIColor.blackColor;
    _bridge = [LanternWebViewBridge new];
    _bridge.owner = self;
    _isPopup = YES;
    _scriptWorld = opener->_scriptWorld;
    _userContent = opener->_userContent;
    self.desktopUserAgent = opener.desktopUserAgent;
    self.mobileUserAgent = opener.mobileUserAgent;
    self.prefersMobileSite = opener.prefersMobileSite;
    [self attachEngineWithConfiguration:configuration];
    return self;
}

- (void)attachEngineWithConfiguration:(id)configuration {
    UIView *engine = ((id (*)(id, SEL, CGRect, id))objc_msgSend)(
        [NSClassFromString(@"WKWebView") alloc],
        NSSelectorFromString(@"initWithFrame:configuration:"),
        self.bounds, configuration);
    engine.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    // The remote never touches the page directly. Lantern drives it with scripts, which also
    // keeps the page from taking focus away from Lantern's own controls.
    engine.userInteractionEnabled = NO;
    engine.backgroundColor = UIColor.blackColor;
    LanternSetObject(engine, @"setNavigationDelegate:", _bridge);
    LanternSetObject(engine, @"setUIDelegate:", _bridge);
    LanternSetBool(engine, @"setInspectable:", YES);
    LanternSetInteger(engine, @"_setObservedRenderingProgressEvents:",
                      (NSInteger)(LanternRestoredMostOfPage | LanternFirstMeaningfulPaint));

    UIScrollView *scrollView = LanternGet(engine, @"scrollView");
    scrollView.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;

    // Lay every page out to the screen's width, whatever width the page asks for, the way a
    // desktop browser does. Then page zoom decides how wide the layout is, so zooming in makes
    // text bigger and the page rewraps. Without this, pages that ask for a fixed width (or
    // none) are stretched to fit the screen, which cancels zoom out.
    _layoutZoom = 1;
    _lastStopReason = -1;
    [self applyLayoutZoom];

    [self addSubview:engine];
    _engine = engine;
    [LanternOwnersByEngine() setObject:self forKey:engine];

    for (NSString *key in [LanternWebView observedKeys]) {
        [engine addObserver:self forKeyPath:key options:0 context:LanternKVOContext];
    }
    [scrollView addObserver:self forKeyPath:LanternContentOffsetKey options:0 context:LanternKVOContext];
}

/// Tells WebKit once a page has stopped scrolling.
///
/// WebKit draws ahead of a moving page, further ahead the longer it has been moving. When a page
/// scrolls itself smoothly, tvOS never sends the update that says it stopped, so WebKit goes on
/// drawing an 8 MB strip every second, dozens of screens past the text, until tvOS kills the page
/// for using too much memory. Books in ElevenReader do this each time they scroll to follow the
/// voice. Sending the update again once the page is still ends the drawing and frees the strips.
- (void)pageScrolled {
    _lastScrollTime = CACurrentMediaTime();
    if (!_waitingForScrollToEnd) {
        _waitingForScrollToEnd = YES;
        [self checkScrollEndedAfter:LanternScrollSettleTime];
    }
}

- (void)checkScrollEndedAfter:(NSTimeInterval)delay {
    __weak LanternWebView *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        LanternWebView *view = weakSelf;
        if (view == nil) {
            return;
        }
        NSTimeInterval left = view->_lastScrollTime + LanternScrollSettleTime - CACurrentMediaTime();
        if (left > 0) {
            [view checkScrollEndedAfter:left];
            return;
        }
        view->_waitingForScrollToEnd = NO;
        SEL update = NSSelectorFromString(@"_scheduleVisibleContentRectUpdate");
        if ([view->_engine respondsToSelector:update]) {
            ((void (*)(id, SEL))objc_msgSend)(view->_engine, update);
        }
    });
}

- (UIView *)engineView {
    return _engine;
}

- (void)dealloc {
    if (_engine == nil) {
        return;
    }
    for (NSString *key in [LanternWebView observedKeys]) {
        [_engine removeObserver:self forKeyPath:key context:LanternKVOContext];
    }
    [self.scrollView removeObserver:self forKeyPath:LanternContentOffsetKey context:LanternKVOContext];
    LanternSetObject(_engine, @"setNavigationDelegate:", nil);
    LanternSetObject(_engine, @"setUIDelegate:", nil);
    // The page that opened this window still needs the handler: without it Lantern stops hearing
    // about that page's clicks and text fields.
    if (_isPopup) {
        return;
    }
    id configuration = LanternGet(_engine, @"configuration");
    id userContent = LanternGet(configuration, @"userContentController");
    if ([userContent respondsToSelector:NSSelectorFromString(@"removeAllScriptMessageHandlers")]) {
        ((void (*)(id, SEL))objc_msgSend)(userContent, NSSelectorFromString(@"removeAllScriptMessageHandlers"));
    }
}

- (void)observeValueForKeyPath:(NSString *)keyPath
                      ofObject:(id)object
                        change:(NSDictionary<NSKeyValueChangeKey, id> *)change
                       context:(void *)context {
    if (context != LanternKVOContext) {
        [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
        return;
    }
    if ([keyPath isEqualToString:LanternContentOffsetKey]) {
        [self pageScrolled];
        return;
    }
    if ([keyPath isEqualToString:LanternPlayingAudioKey]) {
        [self.delegate webViewPlayingAudioDidChange:self];
        return;
    }
    [self.delegate webViewStateDidChange:self];
}

#pragma mark State

- (NSURL *)URL {
    NSURL *url = LanternGet(_engine, @"URL");
    return LanternAddressShownBy(url) ?: url;
}

- (NSString *)title {
    return LanternGet(_engine, @"title");
}

- (BOOL)isLoading {
    return LanternGetBool(_engine, @"isLoading");
}

- (BOOL)isPlayingAudio {
    return LanternGetBool(_engine, LanternPlayingAudioKey);
}

- (double)estimatedProgress {
    SEL selector = NSSelectorFromString(@"estimatedProgress");
    if (![_engine respondsToSelector:selector]) {
        return 0;
    }
    return ((double (*)(id, SEL))objc_msgSend)(_engine, selector);
}

- (BOOL)canGoBack {
    return LanternGetBool(_engine, @"canGoBack");
}

- (BOOL)canGoForward {
    return LanternGetBool(_engine, @"canGoForward");
}

- (void)setLayoutZoom:(CGFloat)layoutZoom {
    _layoutZoom = MAX(0.25, layoutZoom);
    [self applyLayoutZoom];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    [self applyLayoutZoom];
}

/// Tells the engine to lay pages out as if the screen were narrower by the zoom factor, at a
/// fixed scale that fills the view, whatever the page itself asks for.
- (void)applyLayoutZoom {
    SEL overrideViewport = NSSelectorFromString(@"_overrideViewportWithArguments:");
    CGFloat viewWidth = self.bounds.size.width;
    if (_engine == nil || viewWidth <= 0 || ![_engine respondsToSelector:overrideViewport]) {
        return;
    }
    NSString *width = [NSString stringWithFormat:@"%ld", (long)lround(viewWidth / _layoutZoom)];
    NSString *scale = [NSString stringWithFormat:@"%.4f", viewWidth / lround(viewWidth / _layoutZoom)];
    NSDictionary *arguments = @{
        @"width": width,
        @"initial-scale": scale,
        @"minimum-scale": scale,
        @"maximum-scale": scale,
        @"user-scalable": @"no",
    };
    ((void (*)(id, SEL, id))objc_msgSend)(_engine, overrideViewport, arguments);
}

- (CGFloat)renderScale {
    SEL selector = NSSelectorFromString(@"_overrideDeviceScaleFactor");
    if (![_engine respondsToSelector:selector]) {
        return 0;
    }
    return ((CGFloat (*)(id, SEL))objc_msgSend)(_engine, selector);
}

- (void)setRenderScale:(CGFloat)renderScale {
    SEL selector = NSSelectorFromString(@"_setOverrideDeviceScaleFactor:");
    if ([_engine respondsToSelector:selector]) {
        ((void (*)(id, SEL, CGFloat))objc_msgSend)(_engine, selector, renderScale);
    }
}

- (CGFloat)pageZoom {
    SEL selector = NSSelectorFromString(@"pageZoom");
    if (![_engine respondsToSelector:selector]) {
        return 1;
    }
    return ((CGFloat (*)(id, SEL))objc_msgSend)(_engine, selector);
}

- (void)setPageZoom:(CGFloat)pageZoom {
    SEL selector = NSSelectorFromString(@"setPageZoom:");
    if ([_engine respondsToSelector:selector]) {
        ((void (*)(id, SEL, CGFloat))objc_msgSend)(_engine, selector, pageZoom);
    }
}


#pragma mark Navigation

/// The last rules compiled, kept so later pages (like an unloaded tab coming back) get them
/// straight away instead of waiting for them to compile again.
static id LanternCompiledRules;
static NSString *LanternCompiledRulesSource;

/// Where compiled rules are kept. The engine's default folder is one tvOS doesn't let apps
/// write to, so compiling there always failed on the TV and nothing was blocked; Caches is
/// writable (and the rules are compiled again at each launch if tvOS clears it).
static id LanternRuleListStore(void) {
    Class storeClass = NSClassFromString(@"WKContentRuleListStore");
    NSURL *caches = [NSFileManager.defaultManager URLsForDirectory:NSCachesDirectory inDomains:NSUserDomainMask].firstObject;
    NSURL *folder = [caches URLByAppendingPathComponent:@"ContentRuleLists" isDirectory:YES];
    SEL withURL = NSSelectorFromString(@"storeWithURL:");
    if (folder != nil && [storeClass respondsToSelector:withURL]
        && [NSFileManager.defaultManager createDirectoryAtURL:folder withIntermediateDirectories:YES attributes:nil error:nil]) {
        return ((id (*)(id, SEL, id))objc_msgSend)(storeClass, withURL, folder);
    }
    return LanternGet(storeClass, @"defaultStore");
}

- (void)installContentRules:(NSString *)encodedRules {
    if (LanternCompiledRules != nil && [LanternCompiledRulesSource isEqualToString:encodedRules] && _userContent != nil) {
        LanternSetObject(_userContent, @"addContentRuleList:", LanternCompiledRules);
        return;
    }
    id store = LanternRuleListStore();
    SEL compile = NSSelectorFromString(@"compileContentRuleListForIdentifier:encodedContentRuleList:completionHandler:");
    if (store == nil || ![store respondsToSelector:compile] || _userContent == nil) {
        return;
    }
    _rulesPending = YES;
    __weak LanternWebView *weakSelf = self;
    NSString *source = [encodedRules copy];
    void (^handler)(id, NSError *) = ^(id list, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (list != nil) {
                LanternCompiledRules = list;
                LanternCompiledRulesSource = source;
            }
            [weakSelf finishInstallingRules:list error:error];
        });
    };
    ((void (*)(id, SEL, id, id, id))objc_msgSend)(store, compile, @"LanternBlockedDomains", encodedRules, handler);
    // Don't hold pages back for long if compiling stalls.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        [weakSelf finishInstallingRules:nil error:nil];
    });
}

- (void)removeContentRules {
    LanternCall(_userContent, @"removeAllContentRuleLists");
}

- (void)finishInstallingRules:(id)list error:(NSError *)error {
    if (list != nil) {
        LanternSetObject(_userContent, @"addContentRuleList:", list);
    }
    if (error != nil) {
        NSLog(@"Lantern: blocking rules failed to compile: %@", error);
    }
    if (!_rulesPending) {
        return;
    }
    _rulesPending = NO;
    if (_pendingState != nil) {
        NSData *state = _pendingState;
        _pendingState = nil;
        [self applySavedState:state];
    } else if (_pendingRequest != nil) {
        NSURLRequest *request = _pendingRequest;
        _pendingRequest = nil;
        [self bridgeLoadRequest:request];
    }
}

- (NSData *)savedState {
    id state = LanternGet(_engine, @"interactionState") ?: LanternGet(_engine, @"_sessionStateData");
    return [state isKindOfClass:NSData.class] ? state : nil;
}

- (BOOL)restoreSavedState:(NSData *)state {
    BOOL canRestore = [_engine respondsToSelector:NSSelectorFromString(@"setInteractionState:")]
        || [_engine respondsToSelector:NSSelectorFromString(@"_restoreFromSessionStateData:")];
    if (!canRestore || state.length == 0) {
        return NO;
    }
    if (_rulesPending) {
        _pendingState = state;
        _pendingRequest = nil;
        return YES;
    }
    [self applySavedState:state];
    return YES;
}

- (void)applySavedState:(NSData *)state {
    for (NSString *name in @[@"setInteractionState:", @"_restoreFromSessionStateData:"]) {
        if ([_engine respondsToSelector:NSSelectorFromString(name)]) {
            LanternSetObject(_engine, name, state);
            return;
        }
    }
}

- (void)stopFrozenPage {
    for (NSString *name in @[@"_killWebContentProcess", @"_killWebContentProcessAndResetState"]) {
        SEL selector = NSSelectorFromString(name);
        if ([_engine respondsToSelector:selector]) {
            ((void (*)(id, SEL))objc_msgSend)(_engine, selector);
            return;
        }
    }
}

- (void)loadURL:(NSURL *)url {
    [self bridgeLoadRequest:[NSURLRequest requestWithURL:url]];
}

- (void)goBack {
    LanternCall(_engine, @"goBack");
}

- (void)goForward {
    LanternCall(_engine, @"goForward");
}

- (void)reload {
    LanternCall(_engine, @"reload");
}

- (void)stopLoading {
    LanternCall(_engine, @"stopLoading");
}

- (void)evaluateJavaScript:(NSString *)script completion:(void (^)(id, NSError *))completion {
    SEL selector = NSSelectorFromString(@"evaluateJavaScript:inFrame:inContentWorld:completionHandler:");
    if (![_engine respondsToSelector:selector]) {
        if (completion != nil) {
            completion(nil, nil);
        }
        return;
    }
    void (^handler)(id, NSError *) = ^(id result, NSError *error) {
        if (completion != nil) {
            completion(result, error);
        }
    };
    ((void (*)(id, SEL, id, id, id, id))objc_msgSend)(_engine, selector, script, nil, _scriptWorld, handler);
}

- (void)evaluateAsyncJavaScript:(NSString *)body completion:(void (^)(id, NSError *))completion {
    SEL selector = NSSelectorFromString(@"callAsyncJavaScript:arguments:inFrame:inContentWorld:completionHandler:");
    if (![_engine respondsToSelector:selector]) {
        if (completion != nil) {
            completion(nil, nil);
        }
        return;
    }
    void (^handler)(id, NSError *) = ^(id result, NSError *error) {
        if (completion != nil) {
            completion(result, error);
        }
    };
    ((void (*)(id, SEL, id, id, id, id, id))objc_msgSend)(_engine, selector, body, @{}, nil, _scriptWorld, handler);
}

- (void)fetchCookies:(void (^)(NSArray<NSHTTPCookie *> *))completion {
    id configuration = LanternGet(_engine, @"configuration");
    id store = LanternGet(LanternGet(configuration, @"websiteDataStore"), @"httpCookieStore");
    SEL selector = NSSelectorFromString(@"getAllCookies:");
    if (store == nil || ![store respondsToSelector:selector]) {
        completion(@[]);
        return;
    }
    void (^handler)(NSArray *) = ^(NSArray *cookies) {
        completion(cookies ?: @[]);
    };
    ((void (*)(id, SEL, id))objc_msgSend)(store, selector, handler);
}

- (void)takeSnapshotWithWidth:(CGFloat)width completion:(void (^)(UIImage *))completion {
    SEL selector = NSSelectorFromString(@"takeSnapshotWithConfiguration:completionHandler:");
    if (![_engine respondsToSelector:selector]) {
        completion(nil);
        return;
    }
    id configuration = [NSClassFromString(@"WKSnapshotConfiguration") new];
    LanternSetObject(configuration, @"setSnapshotWidth:", @(width));
    void (^handler)(UIImage *, NSError *) = ^(UIImage *image, __unused NSError *error) {
        completion(image);
    };
    ((void (*)(id, SEL, id, id))objc_msgSend)(_engine, selector, configuration, handler);
}

#pragma mark Bridge callbacks

- (void)bridgeReceivedMessage:(id)body {
    // lantern.js says what each click is on just before it clicks, so a window the click opens
    // can be recognised.
    if ([body isKindOfClass:NSDictionary.class] && [body[@"type"] isEqual:@"clicking"]) {
        _lastClickTime = CACurrentMediaTime();
        _lastClickedPage = LanternGet(_engine, @"URL");
        id link = body[@"href"];
        _lastClickedLink = [link isKindOfClass:NSString.class] ? link : nil;
    }
    [self.delegate webView:self didReceiveMessage:body];
}

- (void)bridgeNoteReferrer:(NSString *)referrer {
    _loadingReferrer = [referrer copy];
}

- (void)bridgeShowPDF:(NSURL *)url {
    if (LanternIsWebScheme(url.scheme)) {
        [self bridgeLoadRequest:[NSURLRequest requestWithURL:LanternPDFViewerURL(url, _loadingReferrer)]];
        return;
    }
    // A PDF the page made itself can only be read by the page.
    NSString *scheme = url.scheme.lowercaseString;
    SEL call = NSSelectorFromString(@"callAsyncJavaScript:arguments:inFrame:inContentWorld:completionHandler:");
    if (!([scheme isEqualToString:@"blob"] || [scheme isEqualToString:@"data"]) || ![_engine respondsToSelector:call]) {
        [self bridgeCantOpen:@""];
        return;
    }
    // A blob: address names the document without its #fragment (which arrives as %23).
    NSString *address = url.absoluteString;
    if ([scheme isEqualToString:@"blob"]) {
        NSRange fragment = [address rangeOfString:@"#"];
        if (fragment.location == NSNotFound) {
            fragment = [address rangeOfString:@"%23"];
        }
        if (fragment.location != NSNotFound) {
            address = [address substringToIndex:fragment.location];
        }
    }
    NSURL *document = [NSURL URLWithString:address] ?: url;
    __weak LanternWebView *weakSelf = self;
    void (^handler)(id, NSError *) = ^(id result, __unused NSError *error) {
        LanternWebView *view = weakSelf;
        NSData *data = [result isKindOfClass:NSString.class] ? [[NSData alloc] initWithBase64EncodedString:result options:0] : nil;
        id<LanternWebViewDelegate> delegate = view.delegate;
        if (view == nil || !LanternLooksLikePDF(data) || ![delegate respondsToSelector:@selector(webView:didReadPDF:fromAddress:)]) {
            [view bridgeCantOpen:@""];
            return;
        }
        [delegate webView:view didReadPDF:data fromAddress:document];
        [view bridgeLoadRequest:[NSURLRequest requestWithURL:LanternPDFViewerURL(document, nil)]];
    };
    ((void (*)(id, SEL, id, id, id, id, id))objc_msgSend)(
        _engine, call, @"return await window.__lantern.readDocument(address)",
        @{@"address": address}, nil, _scriptWorld, handler);
}

- (void)bridgeCantOpen:(NSString *)name {
    [self bridgeReceivedMessage:@{@"type": @"cantOpen", @"name": name ?: @""}];
}

- (BOOL)bridgeClickedRecently {
    return CACurrentMediaTime() - _lastClickTime < LanternClickWindow;
}

/// Whether you clicked on this page a moment ago, and it hasn't opened anything since.
- (BOOL)bridgeTakeOpenedDocument {
    NSURL *page = LanternGet(_engine, @"URL");
    if (CACurrentMediaTime() - _lastClickTime > LanternOpenDocumentWindow || ![page isEqual:_lastClickedPage]) {
        return NO;
    }
    _lastClickTime = 0;
    return YES;
}

- (BOOL)bridgeIsWhatWasClicked:(NSURL *)url {
    if (!LanternIsWebScheme(url.scheme)) {
        return NO;
    }
    if ([url.path.pathExtension.lowercaseString isEqualToString:@"pdf"]) {
        return YES;
    }
    NSURL *link = _lastClickedLink != nil ? [NSURL URLWithString:_lastClickedLink] : nil;
    return link != nil && [LanternWithoutFragment(link) isEqualToString:LanternWithoutFragment(url)];
}

/// Pages often open an empty window as you click and send it on once they know where (to a PDF
/// they make, or a sign-in page). The window waits out of sight to see where it goes. The page may
/// ask its server something before it even opens the window, so allow it some time.
- (id)bridgeOpenBlankWindowWithConfiguration:(id)configuration {
    if (CACurrentMediaTime() - _lastClickTime > LanternBlankWindowDelay) {
        return nil;
    }
    LanternWebView *window = [[LanternWebView alloc] initPopupWithFrame:self.bounds configuration:configuration opener:self];
    window->_blankWindowOpener = self;
    _blankWindow = window;
    __weak LanternWebView *weakSelf = self;
    __weak LanternWebView *weakWindow = window;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        LanternWebView *opener = weakSelf;
        if (opener != nil && opener->_blankWindow == weakWindow) {
            opener->_blankWindow = nil;
        }
    });
    return [window engineView];
}

/// In a window waiting out of sight: where the page first sends it decides what happens. A
/// sign-in window shows as a window; the link you clicked, or a PDF, opens in place of the page
/// that opened it; anything else is blocked like any other pop-up.
- (BOOL)bridgeSendsNavigationToOpener:(NSURLRequest *)request {
    LanternWebView *opener = _blankWindowOpener;
    NSString *address = request.URL.absoluteString ?: @"";
    if (opener == nil || address.length == 0 || [address isEqualToString:@"about:blank"]) {
        return NO;
    }
    _blankWindowOpener = nil;
    if (opener->_blankWindow == self) {
        opener->_blankWindow = nil;
    }
    id<LanternWebViewDelegate> delegate = opener.delegate;
    if ([delegate respondsToSelector:@selector(webView:shouldOpenPopupForURL:)]
        && [delegate webView:opener shouldOpenPopupForURL:request.URL]) {
        if ([delegate respondsToSelector:@selector(webView:didOpenPopup:)]) {
            [delegate webView:opener didOpenPopup:self];
        }
        return NO;
    }
    // The engine is still telling this window about the navigation; let it go afterwards.
    LanternWebView *window = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        (void)window;
    });
    if ([opener bridgeIsWhatWasClicked:request.URL]) {
        [opener bridgeLoadRequest:request];
    } else if (LanternIsWebScheme(request.URL.scheme)) {
        [opener bridgeReceivedMessage:@{@"type": @"popupBlocked", @"url": address}];
    } else {
        // A document the page made itself (a blob: or data: address), often a PDF it built.
        [opener bridgeShowPDF:request.URL];
    }
    return YES;
}

- (void)bridgeDidFinishNavigation {
    [self.delegate webView:self didFinishLoading:self.URL];
}

- (void)bridgeDidFailWithError:(NSError *)error {
    // Cancelled loads and loads replaced by a new navigation are not failures.
    BOOL cancelled = [error.domain isEqualToString:NSURLErrorDomain] && error.code == NSURLErrorCancelled;
    BOOL interrupted = [error.domain isEqualToString:@"WebKitErrorDomain"] && error.code == 102;
    // A page trying to send you to a blocked ad network stays where it was.
    if ([error.domain isEqualToString:@"WebKitErrorDomain"] && error.code == 104) {
        [self bridgeReceivedMessage:@{@"type": @"adBlocked"}];
        return;
    }
    if (!cancelled && !interrupted) {
        [self.delegate webView:self didFailWithError:error];
    }
}

- (void)bridgeLoadRequest:(NSURLRequest *)request {
    if (_rulesPending) {
        _pendingRequest = request;
        _pendingState = nil;
        return;
    }
    LanternSetObject(_engine, @"loadRequest:", request);
}

- (void)bridgeDidClose {
    if ([self.delegate respondsToSelector:@selector(webViewDidClose:)]) {
        [self.delegate webViewDidClose:self];
    }
}

- (void)bridgeContentProcessTerminatedWithReason:(NSInteger)reason {
    _lastStopReason = reason;
    [self bridgeContentProcessTerminated];
    _lastStopReason = -1;
}

- (void)bridgeRenderingProgressDidChange:(NSUInteger)events {
    if ((events & (LanternRestoredMostOfPage | LanternFirstMeaningfulPaint)) != 0
        && [self.delegate respondsToSelector:@selector(webViewDidDrawPage:)]) {
        [self.delegate webViewDidDrawPage:self];
    }
}

- (uint64_t)pageMemoryFootprint {
    SEL selector = NSSelectorFromString(@"_webProcessIdentifier");
    if (![_engine respondsToSelector:selector]) {
        return 0;
    }
    pid_t pid = ((pid_t (*)(id, SEL))objc_msgSend)(_engine, selector);
    struct rusage_info_v4 info;
    if (pid <= 0 || proc_pid_rusage(pid, RUSAGE_INFO_V4, (rusage_info_t *)&info) != 0) {
        return 0;
    }
    return info.ri_phys_footprint;
}

- (void)bridgeContentProcessTerminated {
    if ([self.delegate respondsToSelector:@selector(webViewContentProcessDidTerminate:)]) {
        [self.delegate webViewContentProcessDidTerminate:self];
    } else {
        [self reload];
    }
}

- (UIScrollView *)scrollView {
    return LanternGet(_engine, @"scrollView");
}

- (void)bridgeApplySiteModeForURL:(NSURL *)url preferences:(id)preferences {
    BOOL mobile = url != nil && self.prefersMobileSite != nil && self.prefersMobileSite(url);
    NSString *agent = mobile ? self.mobileUserAgent : self.desktopUserAgent;
    // Lay every page out to the screen's real width (1 is WKContentModeMobile). The engine's
    // desktop mode refits pages to the screen with its own scaling, which cancels out zoom;
    // sites still get the desktop version from the desktop identity below.
    LanternSetInteger(preferences, @"setPreferredContentMode:", 1);
    LanternSetObject(preferences, @"_setCustomUserAgent:", agent);
    LanternSetObject(_engine, @"setCustomUserAgent:", agent);
}

@end
