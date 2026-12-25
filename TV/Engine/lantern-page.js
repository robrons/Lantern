// Runs in the page's own world in every frame. It turns the page's fullscreen requests into
// Lantern's theater mode (handled by lantern-isolated.js), presses Enter for it in a way
// keyCode-based handlers can see, and keeps links working that wait on blocked analytics.
(() => {
  'use strict';

  // "Verify you're human" checks look for pages that have been modified; leave them untouched.
  const VERIFICATION = /(^|\.)(challenges\.cloudflare\.com|hcaptcha\.com|recaptcha\.net|arkoselabs\.com|funcaptcha\.com|perimeterx\.net|px-cdn\.net|px-cloud\.net|captcha-delivery\.com)$/;
  if (VERIFICATION.test(location.hostname) || (/(^|\.)google\.com$/.test(location.hostname) && location.pathname.startsWith('/recaptcha'))) return;

  // Passkeys: a passkey request crashes Lantern on Apple TV (inside tvOS's sign-in service),
  // so pages are told passkeys aren't available and offer their password sign-in instead.
  try {
    Object.defineProperty(window, 'PublicKeyCredential', { value: undefined, configurable: true, writable: true });
    const credentials = navigator.credentials;
    if (credentials) {
      const refuse = () => Promise.reject(new DOMException('Passkeys are not available on this device.', 'NotAllowedError'));
      const get = credentials.get.bind(credentials);
      const create = credentials.create.bind(credentials);
      credentials.get = (options) => (options && (options.publicKey || options.digital) ? refuse() : get(options));
      credentials.create = (options) => (options && options.publicKey ? refuse() : create(options));
    }
  } catch (e) {}

  const define = (proto, name, value) => {
    try { Object.defineProperty(proto, name, { value, configurable: true, writable: true }); } catch (e) {}
  };

  // ElevenReader decodes the speech it plays with a decoder of its own, on the page itself. Page
  // code runs about ten times slower on the TV than in Safari on a Mac (tvOS doesn't let it be
  // compiled), so each 50 seconds of speech froze the page for about two. Its server also sends
  // speech far faster than you listen, whether or not the page wants more, and the page unpacked
  // all of it: hundreds of megabytes within two minutes, until tvOS stopped the page.
  if (/(^|\.)elevenreader\.io$/.test(location.hostname)) {
    // Without its decoder, ElevenReader uses the engine's, which is fast and doesn't hold up the page.
    const fetchNow = window.fetch;
    window.fetch = function (resource) {
      if (String((resource && resource.url) || resource).includes('/third-party/minimp3.wasm')) {
        return Promise.reject(new TypeError('Not available on this device.'));
      }
      return Reflect.apply(fetchNow, this, arguments);
    };
    paceSpeech();
  }

  /// Hands ElevenReader its speech one piece at a time, as it asks for it, and holds the rest as it
  /// arrived, about a tenth of the size. ElevenReader sends its listening position after each piece
  /// if it has less than a minute of speech ready, and otherwise once that's the case.
  function paceSpeech() {
    // About ten minutes of speech. Past that the connection is closed, and ElevenReader opens a
    // new one, from where it got to, once it has used what's held.
    const HELD_LIMIT = 16e6;
    // ElevenReader asks for more straight after a stream's first piece. If it never does, it no
    // longer works this way, so nothing is held back.
    const FIRST_ASK_TIME = 15000;

    const streams = new WeakMap();
    const proto = WebSocket.prototype;
    const setters = {};
    const sendNow = proto.send;
    const call = (stream, type, event) => {
      if (typeof stream[type] === 'function') stream[type].call(stream.socket, event);
    };

    const handOver = (stream) => {
      while (stream.held.length) {
        const { event, waits } = stream.held[0];
        if (waits && !stream.wantsMore) return;
        stream.held.shift();
        stream.size -= event.data.length;
        if (waits && !stream.unpaced) {
          stream.wantsMore = false;
          if (!stream.hasAsked && !stream.firstAsk) {
            stream.firstAsk = setTimeout(() => {
              if (stream.hasAsked) return;
              stream.unpaced = stream.wantsMore = true;
              handOver(stream);
            }, FIRST_ASK_TIME);
          }
        }
        call(stream, 'onmessage', event);
      }
      if (stream.closed && stream.wantsMore) {
        const event = stream.closed;
        stream.closed = null;
        call(stream, 'onclose', event);
      }
    };

    const receive = {
      onmessage: (stream, event) => {
        if (!stream.onmessage) return;
        const text = typeof event.data === 'string' ? event.data : '';
        // What a message is comes before its (long) speech.
        const start = text.slice(0, 500);
        if (!text || /"type"\s*:\s*"soundscape"/.test(start)) {
          call(stream, 'onmessage', event);
          return;
        }
        const waits = /"audio"\s*:\s*"[^"]/.test(text) && !/"isFinal"\s*:\s*true/.test(start);
        stream.held.push({ event, waits });
        stream.size += text.length;
        handOver(stream);
        if (stream.size > HELD_LIMIT) stream.socket.close();
      },
      onclose: (stream, event) => {
        stream.closed = event;
        handOver(stream);
      },
      // A connection lost while there's speech in hand isn't a problem yet. It closes next, and
      // ElevenReader hears about that when it wants more.
      onerror: (stream, event) => {
        if (!stream.held.length && stream.wantsMore) call(stream, 'onerror', event);
      },
    };

    for (const type of Object.keys(receive)) {
      const native = Object.getOwnPropertyDescriptor(proto, type);
      setters[type] = native.set;
      Object.defineProperty(proto, type, {
        configurable: true,
        enumerable: native.enumerable,
        get() {
          const stream = streams.get(this);
          return stream ? stream[type] || null : native.get.call(this);
        },
        set(handler) {
          if (!/\/reader\/reads\/stream\//.test(this.url)) {
            native.set.call(this, handler);
            return;
          }
          let stream = streams.get(this);
          if (!stream) {
            stream = { socket: this, held: [], size: 0, wantsMore: true };
            streams.set(this, stream);
            for (const each of Object.keys(receive)) {
              setters[each].call(this, (event) => receive[each](stream, event));
            }
          }
          stream[type] = handler;
          // ElevenReader is done with this stream.
          if (type === 'onmessage' && !handler) {
            stream.held = [];
            stream.size = 0;
            stream.wantsMore = true;
            clearTimeout(stream.firstAsk);
          }
        },
      });
    }

    define(proto, 'send', function (data) {
      const stream = streams.get(this);
      if (stream && typeof data === 'string' && data.includes('"listening_position"')) {
        stream.hasAsked = true;
        stream.wantsMore = true;
        // Once the page has finished with what it's doing now.
        setTimeout(() => handOver(stream), 0);
      }
      return Reflect.apply(sendNow, this, arguments);
    });
  }

  let fullscreenElement = null;

  const getter = (proto, name, get) => {
    try { Object.defineProperty(proto, name, { get, configurable: true }); } catch (e) {}
  };

  // Many sites follow a link only once Google Analytics confirms it counted the click (its
  // hitCallback, eventCallback or event_callback). Lantern blocks analytics, so nothing would
  // ever confirm and the link would do nothing. Confirm it shortly instead, once.
  const confirmSoon = (callback) => {
    if (typeof callback !== 'function') return callback;
    let called = false;
    const once = function () {
      if (called) return undefined;
      called = true;
      return callback.apply(this, arguments);
    };
    setTimeout(once, 250);
    return once;
  };
  const confirmCallbacks = (item) => {
    if (!item || typeof item !== 'object') return;
    if (typeof item.eventCallback === 'function') item.eventCallback = confirmSoon(item.eventCallback);
    if (typeof item.hitCallback === 'function') item.hitCallback = confirmSoon(item.hitCallback);
    // gtag('event', name, { event_callback }) arrives as gtag's arguments.
    const options = item.length >= 3 ? item[2] : null;
    if (item[0] === 'event' && options && typeof options.event_callback === 'function') {
      options.event_callback = confirmSoon(options.event_callback);
    }
  };
  // The variable is only watched once the page makes it, so pages without analytics see no
  // difference.
  const watchGlobal = (name, adopt) => {
    try {
      let value;
      Object.defineProperty(window, name, {
        configurable: true,
        enumerable: true,
        get: () => value,
        set: (next) => { value = adopt(next); },
      });
    } catch (e) {}
  };
  // Google Tag Manager and gtag.js queue everything on window.dataLayer.
  watchGlobal('dataLayer', (layer) => {
    if (Array.isArray(layer) && !layer.__lanternWatched) {
      const push = layer.push;
      define(layer, '__lanternWatched', true);
      define(layer, 'push', function () {
        for (const item of arguments) confirmCallbacks(item);
        return push.apply(this, arguments);
      });
    }
    return layer;
  });
  // The older analytics.js is called as ga(), or __gaTracker() on many WordPress sites. The
  // function keeps its own properties (a site hosting analytics.js itself uses ga.getAll()).
  const watchedFunctions = new WeakSet();
  for (const name of ['ga', '__gaTracker']) {
    watchGlobal(name, (fn) => {
      if (typeof fn !== 'function' || watchedFunctions.has(fn)) return fn;
      const watched = new Proxy(fn, {
        apply(target, self, args) {
          for (const item of args) confirmCallbacks(item);
          return Reflect.apply(target, self, args);
        },
      });
      watchedFunctions.add(watched);
      return watched;
    });
  }

  const request = function () {
    this.dispatchEvent(new CustomEvent('__lanternfs', { bubbles: true, composed: true }));
    return Promise.resolve();
  };
  const exit = function () {
    document.dispatchEvent(new CustomEvent('__lanternfsexit'));
    return Promise.resolve();
  };

  for (const name of ['requestFullscreen', 'webkitRequestFullscreen', 'webkitRequestFullScreen']) {
    define(Element.prototype, name, request);
  }
  for (const name of ['webkitEnterFullscreen', 'webkitEnterFullScreen']) {
    define(HTMLVideoElement.prototype, name, request);
  }
  for (const name of ['exitFullscreen', 'webkitExitFullscreen', 'webkitCancelFullScreen']) {
    define(Document.prototype, name, exit);
  }
  for (const name of ['fullscreenElement', 'webkitFullscreenElement', 'webkitCurrentFullScreenElement']) {
    getter(Document.prototype, name, () => fullscreenElement);
  }
  for (const name of ['fullscreenEnabled', 'webkitFullscreenEnabled']) {
    getter(Document.prototype, name, () => true);
  }
  getter(Document.prototype, 'fullscreen', () => fullscreenElement !== null);
  getter(Document.prototype, 'webkitIsFullScreen', () => fullscreenElement !== null);
  getter(HTMLVideoElement.prototype, 'webkitSupportsFullscreen', () => true);
  getter(HTMLVideoElement.prototype, 'webkitDisplayingFullscreen', function () {
    return fullscreenElement === this;
  });

  document.addEventListener('__lanternfsstate', (event) => {
    const target = event.target === document ? null : event.composedPath()[0];
    if (target === fullscreenElement) return;
    const previous = fullscreenElement;
    fullscreenElement = target;
    const notified = target || previous || document;
    for (const type of ['fullscreenchange', 'webkitfullscreenchange']) {
      (notified.isConnected ? notified : document).dispatchEvent(new Event(type, { bubbles: true, composed: true }));
    }
  }, true);

  document.addEventListener('__lanternsubmit', (event) => {
    const field = event.composedPath()[0];
    const key = (type) => {
      const keyEvent = new KeyboardEvent(type, { key: 'Enter', code: 'Enter', bubbles: true, cancelable: true, composed: true });
      Object.defineProperty(keyEvent, 'keyCode', { get: () => 13 });
      Object.defineProperty(keyEvent, 'which', { get: () => 13 });
      Object.defineProperty(keyEvent, 'charCode', { get: () => (type === 'keypress' ? 13 : 0) });
      return keyEvent;
    };
    // A site can handle Enter itself on either event. Don't submit a second time.
    const handled = !field.dispatchEvent(key('keydown')) || !field.dispatchEvent(key('keypress'));
    field.dispatchEvent(key('keyup'));
    if (!handled && field.form) {
      try { field.form.requestSubmit(); } catch (e) { field.form.submit(); }
    }
  }, true);
})();
