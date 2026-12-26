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
    stretchAhead();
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

  /// ElevenReader keeps its voice's pitch at other speeds by reshaping the sound as it plays, with
  /// page code on the engine's sound thread. That thread has under 3 ms for each bit of sound, and
  /// on the TV the work often takes 10, so at any speed but 1x the voice crackled: 2 to 5% of it
  /// was lost. Here the same code runs in a worker, seconds ahead of the voice, and the engine
  /// plays the result by itself.
  function stretchAhead() {
    if (typeof AudioWorkletNode === 'undefined' || typeof Worker === 'undefined') return;
    // How the sound is prepared: a short piece first so the voice starts soon, then longer ones.
    const FIRST_PIECE = 0.25;
    const LONGEST_PIECE = 1;
    const AHEAD = 8;
    // Time for a piece to reach the engine before it's due.
    const MARGIN = 0.03;

    // A worker that's ready for the sound its page is about to set up.
    let spare = null;
    const voices = new WeakMap();
    const native = AudioBufferSourceNode.prototype;
    const connectNow = native.connect;
    const addNow = AudioWorklet.prototype.addModule;

    // ElevenReader loads its code into the sound thread, then makes a node that runs it. It gets a
    // plain node with the same controls instead. If the worker can't start, nothing changes.
    define(AudioWorklet.prototype, 'addModule', async function (url) {
      if (/\/scripts\/sonic-worklet\.js$/.test(String(url))) {
        try {
          const worker = await openStretcher(new URL(url, location.href).href);
          if (spare) spare.worker.terminate();
          spare = { worker, worklet: this };
          return undefined;
        } catch (e) {}
      }
      return Reflect.apply(addNow, this, arguments);
    });
    window.AudioWorkletNode = new Proxy(AudioWorkletNode, {
      construct(target, args, newTarget) {
        if (args[1] !== 'sonic-processor' || !spare || spare.worklet !== args[0].audioWorklet) {
          return Reflect.construct(target, args, newTarget);
        }
        const { worker } = spare;
        spare = null;
        return openVoice(args[0], worker);
      },
    });
    define(native, 'connect', function (destination) {
      if (voices.has(destination)) follow(this, voices.get(destination));
      return Reflect.apply(connectNow, this, arguments);
    });

    function openStretcher(url) {
      return new Promise((resolve, reject) => {
        const code = URL.createObjectURL(new Blob([`(${stretcher})(${JSON.stringify(url)})`], { type: 'text/javascript' }));
        const worker = new Worker(code);
        const fail = () => { worker.terminate(); reject(new Error('No stretcher')); };
        const timer = setTimeout(fail, 5000);
        worker.onerror = fail;
        worker.onmessage = (event) => {
          clearTimeout(timer);
          URL.revokeObjectURL(code);
          worker.onerror = null;
          if (event.data.loaded) resolve(worker);
          else fail();
        };
      });
    }

    /// Runs in the worker: stands in for the sound thread, around ElevenReader's own code.
    function stretcher(url) {
      const CHUNK = 128;
      let Processor = null;
      let processor = null;
      let short = false;
      let made = 0;
      self.AudioWorkletProcessor = class {
        constructor() { this.port = { onmessage: null, postMessage: (reply) => self.postMessage({ reply }) }; }
      };
      self.registerProcessor = (name, type) => { Processor = type; };
      try { importScripts(url); } catch (e) {}
      self.postMessage({ loaded: !!Processor });

      self.onmessage = ({ data }) => {
        if (data.control) {
          if (!processor) {
            self.sampleRate = data.sampleRate;
            processor = new Processor();
            // It plays a moment of silence when it hasn't enough sound yet. There's no hurry here,
            // so that's left out instead.
            if (processor._outputSilence) processor._outputSilence = () => { short = true; };
          }
          processor.port.onmessage({ data: data.control });
          return;
        }
        const { channels, start, step, pitch, count, total, first, last } = data;
        if (first) {
          processor.port.onmessage({ data: { type: 'reset' } });
          made = 0;
        }
        const pieces = channels.map(() => new Float32Array(Math.min(total - made, last ? total : count + CHUNK * 64)));
        const parameters = { pitch: new Float32Array([pitch]) };
        const input = channels.map(() => new Float32Array(CHUNK));
        const output = channels.map(() => new Float32Array(CHUNK));
        let size = 0;
        // The end of the sound comes out once a little silence has gone in after it.
        for (let done = 0; size < pieces[0].length && done < count + (last ? CHUNK * 64 : 0); done += CHUNK) {
          channels.forEach((samples, c) => {
            for (let i = 0; i < CHUNK; i++) {
              const at = start + (done + i) * step;
              const before = Math.floor(at);
              const a = samples[before] || 0;
              input[c][i] = a + ((samples[before + 1] || 0) - a) * (at - before);
            }
          });
          short = false;
          processor.process([input], [output], parameters);
          if (short) continue;
          const room = Math.min(CHUNK, pieces[0].length - size);
          pieces.forEach((piece, c) => piece.set(room < CHUNK ? output[c].subarray(0, room) : output[c], size));
          size += room;
        }
        if (last) size = pieces[0].length;
        made += size;
        const ready = pieces.map((piece) => piece.slice(0, size));
        self.postMessage({ ready }, ready.map((piece) => piece.buffer));
      };
    }

    /// The node ElevenReader connects its voice to, in place of the one that reshaped it.
    function openVoice(context, worker) {
      const node = context.createGain();
      const voice = { context, worker, node, runs: [], waiting: null };
      const port = {
        onmessage: null,
        postMessage(control, transfer) {
          // Every run starts afresh anyway.
          if (control.type !== 'reset') worker.postMessage({ control, sampleRate: context.sampleRate }, transfer || []);
        },
      };
      const pitch = { value: 1 };
      define(node, 'port', port);
      define(node, 'parameters', { get: (name) => (name === 'pitch' ? pitch : undefined) });
      define(node, 'disconnect', function () {
        worker.terminate();
        return Reflect.apply(AudioNode.prototype.disconnect, this, arguments);
      });
      worker.onmessage = ({ data }) => {
        if (data.reply) {
          if (port.onmessage) port.onmessage({ data: data.reply });
          return;
        }
        const run = voice.waiting;
        voice.waiting = null;
        if (!run.stopped && data.ready[0].length) {
          const buffer = context.createBuffer(data.ready.length, data.ready[0].length, context.sampleRate);
          data.ready.forEach((samples, c) => buffer.copyToChannel(samples, c));
          schedule(voice, run, buffer, 0, buffer.length);
          run.made += buffer.length;
        }
        if (run.made >= run.total) run.complete = true;
        prepare(voice);
      };
      voices.set(node, voice);
      return node;
    }

    /// Gives a source that plays into the voice the same controls, over sound that's prepared here.
    function follow(source, voice) {
      if (Object.hasOwn(source, 'start')) return;
      let rate = source.playbackRate.value;
      let run = null;
      let ended = null;
      const play = (when, from, at = voice.runs.length) => {
        const step = rate * source.buffer.sampleRate / voice.context.sampleRate;
        run = {
          buffer: source.buffer, when, from, rate, step, start: null, end: null, made: 0, given: 0,
          total: Math.max(0, Math.floor((source.buffer.duration - from) * voice.context.sampleRate / rate)),
          playing: new Set(), complete: false, stopped: false,
          finish: () => { if (ended) ended.call(source, new Event('ended')); },
        };
        voice.runs.splice(at, 0, run);
        prepare(voice);
      };
      const stop = () => {
        if (!run || run.stopped) return;
        run.stopped = true;
        voice.runs = voice.runs.filter((each) => each !== run);
        for (const playing of run.playing) {
          playing.onended = null;
          playing.stop();
          playing.disconnect();
        }
      };
      define(source, 'start', (when = 0, offset = 0) => play(when, offset));
      define(source, 'stop', () => { stop(); prepare(voice); });
      Object.defineProperty(source, 'onended', { configurable: true, get: () => ended, set: (handler) => { ended = handler; } });
      // On the source itself: the engine makes its own speed control afresh whenever it likes.
      define(source, 'playbackRate', {
        get value() { return rate; },
        set value(value) {
          const old = run;
          const was = rate;
          rate = value;
          if (!old || old.stopped || was === value) return;
          // Carry on from the word being spoken.
          const now = voice.context.currentTime;
          const began = old.start !== null && now > old.start;
          const at = voice.runs.indexOf(old);
          stop();
          play(began ? 0 : old.when, began ? Math.min(old.buffer.duration, old.from + (now - old.start) * was) : old.from, at < 0 ? undefined : at);
        },
      });
    }

    function schedule(voice, run, buffer, offset, length) {
      const { context } = voice;
      const at = voice.runs.indexOf(run);
      const soonest = Math.ceil((context.currentTime + MARGIN) * context.sampleRate);
      // Counted in samples, so that one piece follows the last exactly.
      let start = run.end;
      if (start === null) start = Math.max(Math.round(run.when * context.sampleRate), at > 0 ? voice.runs[at - 1].end : 0);
      const late = Math.max(0, soonest - start);
      start += late;
      run.start = (run.start === null ? start : run.start * context.sampleRate + late) / context.sampleRate;
      run.end = start + length;
      const playing = context.createBufferSource();
      playing.buffer = buffer;
      connectNow.call(playing, voice.node);
      playing.onended = () => {
        run.playing.delete(playing);
        playing.disconnect();
        if (run.complete && !run.playing.size) {
          voice.runs = voice.runs.filter((each) => each !== run);
          run.finish();
        }
        prepare(voice);
      };
      run.playing.add(playing);
      playing.start(start / context.sampleRate, offset);
    }

    /// Prepares the next piece of the voice, unless there's enough of it ready.
    function prepare(voice) {
      if (voice.waiting) return;
      const { context } = voice;
      const at = voice.runs.findIndex((each) => !each.complete);
      if (at < 0) return;
      const run = voice.runs[at];
      if (run.rate === 1 || !run.total) {
        // Nothing to reshape: the engine plays it as it is.
        run.complete = true;
        schedule(voice, run, run.buffer, run.from, run.total);
        prepare(voice);
        return;
      }
      const end = run.end !== null ? run.end : at > 0 ? voice.runs[at - 1].end : 0;
      if (end / context.sampleRate - context.currentTime > AHEAD) return;

      const longest = Math.min(LONGEST_PIECE, FIRST_PIECE + run.given / context.sampleRate);
      const count = Math.ceil(longest * context.sampleRate / 128) * 128;
      const from = run.from * run.buffer.sampleRate + run.given * run.step;
      const first = Math.floor(from);
      const channels = [];
      for (let c = 0; c < run.buffer.numberOfChannels; c++) {
        channels.push(run.buffer.getChannelData(c).slice(first, Math.ceil(from + count * run.step) + 2));
      }
      voice.waiting = run;
      voice.worker.postMessage({
        channels, start: from - first, step: run.step, pitch: 1 / run.rate, count, total: run.total,
        first: !run.given, last: run.given + count >= run.total,
      }, channels.map((samples) => samples.buffer));
      run.given += count;
    }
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
