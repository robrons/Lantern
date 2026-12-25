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

  let fullscreenElement = null;

  const define = (proto, name, value) => {
    try { Object.defineProperty(proto, name, { value, configurable: true, writable: true }); } catch (e) {}
  };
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
