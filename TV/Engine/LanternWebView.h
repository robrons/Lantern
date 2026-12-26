#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@class LanternWebView;

/// Lantern's own scheme, for pages Lantern makes itself. `lantern://pdf/?url=<address>` shows the
/// PDF at that address (the engine on tvOS can't), and a page that does reports that address
/// as its own.
FOUNDATION_EXPORT NSString * const LanternOwnScheme;

/// A request for an address in Lantern's own scheme, answered a piece at a time. Every request
/// must end with `finish` or `fail`, or its page keeps loading.
NS_SWIFT_UI_ACTOR
@interface LanternSchemeTask : NSObject
@property (nonatomic, readonly) NSURLRequest *request;
/// The view whose page asked.
@property (nonatomic, readonly, weak, nullable) LanternWebView *webView;
/// The page went away; anything sent now is dropped.
@property (nonatomic, readonly, getter=isStopped) BOOL stopped;
- (void)respondWithMIMEType:(NSString *)mimeType;
- (void)sendData:(NSData *)data;
- (void)finish;
- (void)fail;
- (instancetype)init NS_UNAVAILABLE;
@end

NS_SWIFT_UI_ACTOR
@protocol LanternWebViewDelegate <NSObject>
/// Title, address, loading progress or back/forward availability changed.
- (void)webViewStateDidChange:(LanternWebView *)webView;
- (void)webView:(LanternWebView *)webView didFinishLoading:(nullable NSURL *)url;
- (void)webView:(LanternWebView *)webView didFailWithError:(NSError *)error;
/// The page started or stopped making sound (see `playingAudio`).
- (void)webViewPlayingAudioDidChange:(LanternWebView *)webView;
/// A message posted by lantern.js from any frame.
- (void)webView:(LanternWebView *)webView didReceiveMessage:(id)body;
/// A page called alert() or confirm().
- (void)webView:(LanternWebView *)webView
      showAlert:(NSString *)message
        confirm:(BOOL)isConfirm
     completion:(void (^)(BOOL accepted))completion;
@optional
/// The page's process stopped (it crashed or ran out of memory). Without this, the page reloads.
- (void)webViewContentProcessDidTerminate:(LanternWebView *)webView;
/// A script on the page wants to open a window (a sign-in window, or often an ad). Without
/// this, such windows are blocked.
- (BOOL)webView:(LanternWebView *)webView shouldOpenPopupForURL:(NSURL *)url;
/// A window was opened for the page. It stays connected to the page that opened it, which is
/// what sign-in windows need to report back.
- (void)webView:(LanternWebView *)webView didOpenPopup:(LanternWebView *)popup;
/// The page closed its own window (as sign-in windows do when they're finished).
- (void)webViewDidClose:(LanternWebView *)webView;
/// The page has drawn enough to look like itself: its first meaningful paint, or, when it came
/// back from `savedState`, most of what it showed before.
- (void)webViewDidDrawPage:(LanternWebView *)webView;
/// Asked before any page or frame loads, including redirects. Returning YES stops it.
- (BOOL)webView:(LanternWebView *)webView shouldBlockURL:(NSURL *)url mainFrame:(BOOL)isMainFrame;
/// Asked before a page loads; returning an address loads that instead (used for SafeSearch).
- (nullable NSURL *)webView:(LanternWebView *)webView replacementForURL:(NSURL *)url;
/// A PDF the page made itself (at a blob: or data: address), read out of the page because
/// nothing else can fetch it. Lantern's viewer asks for `address` next.
- (void)webView:(LanternWebView *)webView didReadPDF:(NSData *)data fromAddress:(NSURL *)address;
/// The page asked for an address in Lantern's own scheme. Without this, such requests fail.
- (void)webView:(LanternWebView *)webView startOwnSchemeTask:(LanternSchemeTask *)task
    NS_SWIFT_NAME(webView(_:startOwnSchemeTask:));
@end

/// Hosts Safari's web engine, which ships on tvOS but is not part of the public SDK.
/// Everything is resolved at runtime, so this class is the only place that touches it.
NS_SWIFT_UI_ACTOR
@interface LanternWebView : UIView

/// Whether the web engine could be loaded on this device.
+ (BOOL)isEngineAvailable;

/// Empties the engine's in-memory web cache (pages, images and scripts it keeps for reuse).
+ (void)clearEngineMemoryCaches;

/// Test-only: the engine's media-related settings and whether Lantern could change them.
+ (NSString *)engineDiagnostics;

/// `isolatedScript` runs in a private script world in every frame; pages cannot see it.
/// `pageScript` runs alongside the page's own scripts in every frame.
- (instancetype)initWithFrame:(CGRect)frame
               isolatedScript:(NSString *)isolatedScript
                   pageScript:(NSString *)pageScript NS_DESIGNATED_INITIALIZER;
- (instancetype)initWithFrame:(CGRect)frame NS_UNAVAILABLE;
- (instancetype)initWithCoder:(NSCoder *)coder NS_UNAVAILABLE;

@property (nonatomic, weak, nullable) id<LanternWebViewDelegate> delegate;
@property (nonatomic, readonly, nullable) NSURL *URL;
@property (nonatomic, readonly, nullable) NSString *title;
@property (nonatomic, readonly, getter=isLoading) BOOL loading;
@property (nonatomic, readonly) double estimatedProgress;
/// Whether the page is making sound you can hear, from a video, an audio player or a script.
@property (nonatomic, readonly, getter=isPlayingAudio) BOOL playingAudio;
@property (nonatomic, readonly) BOOL canGoBack;
@property (nonatomic, readonly) BOOL canGoForward;
@property (nonatomic) CGFloat pageZoom;
/// Pixels the page is drawn with per point, in place of the screen's own (0 follows the
/// screen). Pages see it as `devicePixelRatio`, so they also pick images for it.
@property (nonatomic) CGFloat renderScale;
/// How much memory the page's process is using, in bytes. The simulator reports it; on a real
/// Apple TV tvOS doesn't, and this is 0.
@property (nonatomic, readonly) uint64_t pageMemoryFootprint;
/// Why the page's process last stopped: 0 too much memory, 1 too much CPU, 2 stopped by
/// Lantern, 3 crashed, or -1 if the engine didn't say.
@property (nonatomic, readonly) NSInteger lastStopReason;
/// Zoom by giving the page a narrower screen to lay out to, which the engine then scales up to
/// fill the view (how phones zoom). Unlike `pageZoom`, every size the page measures agrees.
@property (nonatomic) CGFloat layoutZoom;
/// The page's own scroll view, for smooth native scrolling of the whole page.
@property (nonatomic, readonly, nullable) UIScrollView *scrollView;
/// Identities to give sites; which one a page gets is decided by `prefersMobileSite`.
@property (nonatomic, copy, nullable) NSString *desktopUserAgent;
@property (nonatomic, copy, nullable) NSString *mobileUserAgent;
/// Asked as each page starts loading: whether to request the site's mobile version.
@property (nonatomic, copy, nullable) BOOL (^prefersMobileSite)(NSURL *url);

/// Blocks requests matching WebKit content-blocker rules (JSON). Pages asked for while the
/// rules compile wait for them, so the first page is covered too.
- (void)installContentRules:(NSString *)encodedRules;
/// Test-only: stops blocking, to measure what blocking saves.
- (void)removeContentRules;

/// Shuts down a page that has frozen, so you can leave it. The delegate is told the page's
/// process stopped, and the view is ready to load something else.
- (void)stopFrozenPage;

/// The page's history with each page's scroll position, form contents and script state, to
/// bring the page back after its view is thrown away. nil if the engine can't save it.
@property (nonatomic, readonly, nullable) NSData *savedState;

/// Brings back a page from `savedState`: its history, then the page itself, loaded the way Back
/// loads one (from the disk cache where it can). Returns NO, loading nothing, if it can't.
- (BOOL)restoreSavedState:(NSData *)state;

- (void)loadURL:(NSURL *)url;
- (void)goBack;
- (void)goForward;
- (void)reload;
- (void)stopLoading;

/// Runs JavaScript in the top frame's private script world (where lantern.js lives).
- (void)evaluateJavaScript:(NSString *)script
                completion:(nullable void (^)(id _Nullable result, NSError * _Nullable error))completion;

/// The same for a script body that returns a promise: `completion` gets what it resolves to.
- (void)evaluateAsyncJavaScript:(NSString *)body
                     completion:(nullable void (^)(id _Nullable result, NSError * _Nullable error))completion;

/// The cookies the page has, so a video it plays can be fetched the same way.
- (void)fetchCookies:(void (^)(NSArray<NSHTTPCookie *> *cookies))completion;

- (void)takeSnapshotWithWidth:(CGFloat)width completion:(void (^)(UIImage * _Nullable image))completion;

@end

NS_ASSUME_NONNULL_END
