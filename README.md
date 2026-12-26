<p align="center"><img src="docs/icon.png" width="320" alt="Web app icon"></p>

# Web

A web browser for Apple TV, built to be used from the couch with the Siri Remote.

tvOS ships Safari's web engine but doesn't let apps use it. Web loads it anyway and builds a TV-first browser around it: a pointer you steer with the clickpad, a home screen of your sites, and full-screen video in Apple's own player.

![Web's home screen](docs/home.png)

## Features

- **Pointer for the Siri Remote.** Swipe to move a smooth, steady pointer. A tvOS-style outline shows what a click will select, and clicks land on the nearest link or button, so you don't need pinpoint aim. Choose Slow, Normal or Fast pointer speed.
- **Full-screen video in Apple's player.** Hold Play/Pause (or use a site's own full-screen button) and the video opens in AVKit's player: true full screen, audio in sync, click to pause, swipe to scrub.
- **Works with embedded players.** Clicks, typing and full screen reach video players inside frames from other sites. Scrolling reaches frames too, so pages that show everything in one, like Claude docs, scroll as usual; at the end of a frame, or over one with nothing to scroll, the page around it moves instead.
- **Subtitles for any video.** In full screen, the Subtitles button in the player's controls lists subtitles from OpenSubtitles.com for whatever is playing, worked out from the video's file name, its tags and the page title. Ones made from the exact same video file come first and are already in step. Pick one and it shows straight away; Timing nudges it earlier or later while the video plays. Each video remembers its subtitles and timing. Needs a free API key (see [Subtitles](#subtitles)).
- **Address bar with suggestions.** Type or dictate with Apple's keyboard. Suggestions show your own sites first, then Google's completions. Pause as long as you like. Hold the mic again to keep speaking, then press Play/Pause or select a result to go.
- **Typing on pages.** Click a field and dictate in as many phrases as you need. Choose Done or Search to finish. Back puts the draft in the field without pressing Enter. Click the field again to continue.
- **Tabs.** Up to five tabs; flick left or right to switch. Only the tab on screen is loaded, so tabs never add up in memory. Coming back to a tab shows how you left it at once while it reloads underneath, with its Back history, scroll position, typed text and video position restored.
- **PDFs.** Links to PDFs open as a page of their own, every page sharp at any zoom, with the document's links working and a page count as you scroll. A PDF a site shows in a little window as you click it (as chat apps do with attachments) opens full screen the same way. Downloads of other kinds of file say they can't be opened instead of doing nothing.
- **Sign-in windows, without ad pop-ups.** "Sign in with Google" and similar windows open over the page and stay connected to it, so sign-ins complete and the window closes itself. A window a script opens as you click a link (or a PDF) opens in place like the link; other windows opened by scripts are blocked, but clicking the same thing again opens them. Requests to common ad and pop-under networks are always blocked by WebKit content rules, including redirects that try to jump to an ad page. Links that wait for blocked analytics to count the click still go.
- **Home screen.** Favorites, recently visited sites with page snapshots, a Continue tile, and full history.
- **Per-site settings.** Each site remembers its zoom and whether to show the desktop or mobile version. YouTube and LinkedIn default to mobile, which the TV handles better.
- **Screen stays on while you listen.** While a page plays sound, such as an audiobook you're reading along with, the screen saver stays away. It comes back as usual once the page has been quiet for a minute.
- **Stays responsive.** Web never queues work onto a slow page. If a page freezes, Back, Home and Reload shut it down and carry on.

![The menu](docs/menu.png)

## Using it

| Remote | What it does |
| --- | --- |
| Swipe | Move the pointer |
| Flick up or down | Scroll; the page follows your thumb, as on an iPhone, and glides to a stop |
| Flick left or right | Next or previous tab; a video playing in the tab you leave is paused, and is waiting where you left it when you come back |
| Click | Select what's outlined |
| Hold the click | Open the menu: tabs, address bar, back/forward, favorite, full screen, site version, zoom, pointer speed |
| Click the top or bottom of the clickpad | Scroll a quarter of a screen |
| Back | Keep edits in a page field or cancel the address bar. While browsing, return to the previous page, then home. At home, press twice to leave. |
| Play/Pause | Open the current address or highlighted suggestion in the address bar. While browsing, play or pause the video. |
| Hold Play/Pause | Full screen |

## Building

Requirements: Xcode 26 or later, and an Apple TV on tvOS 26 or later paired with your Mac.

1. Open `Lantern.xcodeproj`.
2. In the Lantern target's Signing & Capabilities (the project and target keep the original name), choose your own team and a unique bundle identifier.
3. Choose your Apple TV as the run destination and press Run.

With a free Apple developer account, apps you install yourself stop opening after 7 days; run it from Xcode again to renew.

### Subtitles

Finding subtitles uses the [OpenSubtitles.com API](https://www.opensubtitles.com/en/consumers), which needs a free key:

1. Sign in at opensubtitles.com, open API Consumers and add one. Any name works.
2. Create `TV/opensubtitles.json` (git leaves it out) with the key:

   ```json
   { "apiKey": "your key" }
   ```

   Without signing in, OpenSubtitles allows about 5 subtitle downloads a day per internet connection. Add `"username"` and `"password"` for your OpenSubtitles account to raise that to your account's allowance (more for a free account, up to 1,000 for VIP). Searching doesn't count, only downloads, and subtitles you've downloaded before don't count again. The player says when you're down to your last two.
3. Build and run as usual.

## How it works

- `TV/Engine/LanternWebView` loads WebKit at runtime and hosts a `WKWebView` through the Objective-C runtime. It's the only place that touches the engine. It has the engine keep what sites save, such as sign-ins, in Caches, because tvOS doesn't let apps write to the engine's usual folder. It also tells the engine when a page has stopped scrolling: after a page scrolls itself smoothly the engine otherwise keeps drawing further and further ahead until the page runs out of memory.
- `TV/Engine/lantern-isolated.js` runs in a private script world in every frame. It turns pointer positions into mouse events and clicks, finds what's clickable near the pointer, handles text fields and lists, and hands videos to the native player. Frames talk to each other with `postMessage` and a per-launch token.
- `TV/Engine/lantern-page.js` runs in the page's own world and turns the page's fullscreen requests into the app's full screen. It also has ElevenReader play its speech with the engine's own decoder and hands it over a little at a time: page code runs about ten times slower on the TV than on a Mac, and ElevenReader otherwise unpacks far more speech than fits in memory. For the same reason it prepares ElevenReader's voice a few seconds ahead at speeds other than 1x, so it doesn't crackle.
- `TV/Browser` holds the browser screen, the pointer, the menu and the native player; `TV/Home` holds the home screen.
- The engine's own PDF viewer doesn't work on tvOS (it took the app down with it), so `TV/Browser/PDFViewer.swift` shows PDFs as a page in Lantern's own `lantern:` scheme: it downloads the file with the page's sign-ins and lists its pages, each split out as a one-page PDF that the engine draws like a picture.

The web engine on tvOS doesn't include Media Source Extensions, so videos that sites feed to the page in pieces won't play. Videos with a normal or HLS stream address do, which is what most sites send to iPhones.

"Verify you're human" checks that need a click or a press-and-hold can't be completed: they only accept physical touches and mouse presses, and tvOS gives apps no way to pass those to the web engine. Web leaves those check frames untouched, so checks that pass on their own still can.

## Notes

Web uses APIs Apple doesn't publish, so it can't go on the App Store and a future tvOS update could break it. It's meant for building and installing on your own Apple TV.

The idea of loading WebKit on tvOS at runtime comes from [tvOSBrowser](https://github.com/jvanakker/tvOSBrowser), originally by Steven Troughton-Smith. Web is a separate implementation and shares no code with it.
