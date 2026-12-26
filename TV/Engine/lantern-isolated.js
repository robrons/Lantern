// Lantern's page driver. Runs in a private script world in every frame, so pages can't see
// or call it. The TV app calls window.__lantern in the top frame with pointer coordinates in
// screen points; child frames are reached with postMessage carrying a per-launch token.
(() => {
  'use strict';
  if (window.__lantern) return;

  const TOKEN = '__LANTERN_TOKEN__';
  const isTop = window === window.top;

  // "Verify you're human" checks only accept real touches, and treat scripted events as signs
  // of automation. Lantern sends nothing into them, so they can run undisturbed.
  const VERIFICATION = /(^|\.)(challenges\.cloudflare\.com|hcaptcha\.com|recaptcha\.net|arkoselabs\.com|funcaptcha\.com|perimeterx\.net|px-cdn\.net|px-cloud\.net|captcha-delivery\.com)$/;
  const isVerificationFrame = !isTop && (VERIFICATION.test(location.hostname)
    || (/(^|\.)google\.com$/.test(location.hostname) && location.pathname.startsWith('/recaptcha')));

  const post = (message) => {
    try { window.webkit.messageHandlers.lantern.postMessage(message); } catch (e) {}
  };
  const send = (win, data) => {
    try { win.postMessage(Object.assign({ __lantern: TOKEN }, data), '*'); } catch (e) {}
  };

  // The boxes these checks put on a page. Many hide their checkbox in a sealed part of the
  // page, so Lantern recognises the box itself and keeps its hands off it too.
  const VERIFICATION_BOX = [
    '.cf-turnstile', '#turnstile-wrapper', '#challenge-stage', '[id^="cf-chl-widget"]',
    '.g-recaptcha', '.h-captcha', '#px-captcha', '[data-sitekey]',
    'iframe[src*="challenges.cloudflare.com"]', 'iframe[src*="hcaptcha.com"]',
    'iframe[src*="/recaptcha/"]', 'iframe[src*="captcha-delivery.com"]',
  ].join(', ');

  function isVerificationBox(el) {
    for (let e = el, depth = 0; e && e.nodeType === 1 && depth < 12; e = parentOf(e), depth++) {
      try { if (e.matches(VERIFICATION_BOX)) return true; } catch (err) { return false; }
    }
    return false;
  }

  const parentOf = (node) => {
    if (node.parentElement) return node.parentElement;
    const root = node.getRootNode && node.getRootNode();
    return root && root.host ? root.host : null;
  };
  const isFrame = (el) => el && (el.tagName === 'IFRAME' || el.tagName === 'FRAME');
  const frames = () => Array.from(document.querySelectorAll('iframe, frame'));
  const frameFor = (win) => frames().find((frame) => frame.contentWindow === win) || null;

  function elementAt(x, y) {
    let el = document.elementFromPoint(x, y);
    while (el && el.shadowRoot) {
      const inner = el.shadowRoot.elementFromPoint(x, y);
      if (!inner || inner === el) break;
      el = inner;
    }
    return el;
  }

  function framePoint(frame, x, y) {
    const rect = frame.getBoundingClientRect();
    const style = getComputedStyle(frame);
    return {
      x: x - rect.left - frame.clientLeft - (parseFloat(style.paddingLeft) || 0),
      y: y - rect.top - frame.clientTop - (parseFloat(style.paddingTop) || 0),
    };
  }

  // ---- What's under the pointer ----

  const TEXT_TYPES = new Set(['text', 'search', 'email', 'url', 'tel', 'password', 'number',
    'date', 'datetime-local', 'month', 'week', 'time']);

  const isTextField = (e) => (e.tagName === 'TEXTAREA'
    || (e.tagName === 'INPUT' && TEXT_TYPES.has((e.type || 'text').toLowerCase()))) && !e.disabled && !e.readOnly;
  const isList = (e) => e.tagName === 'SELECT' && !e.disabled && !e.multiple;

  // A label stands for its control and nothing further up. The control is often inside the
  // label, so carrying on up from it would come back to the label, around and around forever.

  function textFieldFor(el) {
    for (let e = el; e && e.nodeType === 1; e = parentOf(e)) {
      if (isTextField(e)) return e;
      if (e.tagName === 'INPUT') return null;
      if (e.tagName === 'LABEL' && e.control) return isTextField(e.control) ? e.control : null;
      if (e.isContentEditable) {
        let host = e;
        while (parentOf(host) && parentOf(host).isContentEditable) host = parentOf(host);
        return host;
      }
      if (e === document.body) break;
    }
    return null;
  }

  function selectFor(el) {
    for (let e = el; e && e.nodeType === 1; e = parentOf(e)) {
      if (e.tagName === 'SELECT') return isList(e) ? e : null;
      if (e.tagName === 'LABEL' && e.control) return isList(e.control) ? e.control : null;
      if (e === document.body) break;
    }
    return null;
  }

  const CLICKABLE_ROLES = /^(button|link|tab|menuitem|menuitemcheckbox|menuitemradio|option|checkbox|radio|switch|treeitem|combobox)$/;

  function kindOf(el) {
    if (!el) return 'none';
    if (isFrame(el)) return 'frame';
    if (textFieldFor(el)) return 'text';
    for (let e = el; e && e.nodeType === 1; e = parentOf(e)) {
      const tag = e.tagName;
      if ((tag === 'A' && e.hasAttribute('href')) || tag === 'BUTTON' || tag === 'SELECT'
          || tag === 'SUMMARY' || tag === 'LABEL' || tag === 'INPUT') return 'link';
      const role = e.getAttribute('role');
      if (role && CLICKABLE_ROLES.test(role)) return 'link';
      if (e === document.body) break;
    }
    try { if (getComputedStyle(el).cursor === 'pointer') return 'link'; } catch (e) {}
    if (el.tagName === 'VIDEO') return 'video';
    return 'none';
  }

  // ---- Forgiving targets ----

  const CLICKABLE_TAGS = new Set(['A', 'BUTTON', 'INPUT', 'SELECT', 'TEXTAREA', 'SUMMARY', 'LABEL', 'VIDEO']);

  /// The element a click on `el` is really aimed at: a link, button, field or anything the
  /// page styles as clickable. Returns null for plain content. `memo` caches answers within
  /// one pointer check, since nearby points usually land on the same elements.
  function clickableFor(el, memo) {
    if (memo && memo.has(el)) return memo.get(el);
    const found = findClickable(el);
    if (memo) memo.set(el, found);
    return found;
  }

  function findClickable(el) {
    let depth = 0;
    for (let e = el; e && e.nodeType === 1 && e !== document.body && e !== document.documentElement && depth < 14; e = parentOf(e), depth++) {
      if (CLICKABLE_TAGS.has(e.tagName) && !(e.tagName === 'A' && !e.hasAttribute('href'))) return e;
      const role = e.getAttribute('role');
      if ((role && CLICKABLE_ROLES.test(role)) || e.isContentEditable || e.hasAttribute('onclick')) return e;
      let pointer = false;
      try { pointer = getComputedStyle(e).cursor === 'pointer'; } catch (err) {}
      if (pointer) {
        // Highlight the whole clickable thing, not just the text inside it.
        let outer = e;
        let climbed = 0;
        for (let p = parentOf(e); p && p.nodeType === 1 && p !== document.body && climbed < 8; p = parentOf(p), climbed++) {
          let parentPointer = false;
          try { parentPointer = getComputedStyle(p).cursor === 'pointer'; } catch (err) {}
          if (!parentPointer) break;
          outer = p;
        }
        return outer;
      }
    }
    return null;
  }

  // Vertical distance counts for more, so a link on the same line beats one on the next.
  function distanceToRect(x, y, r) {
    const dx = Math.max(r.left - x, 0, x - r.right);
    const dy = Math.max(r.top - y, 0, y - r.bottom);
    return Math.hypot(dx, dy * 1.8);
  }

  /// What a click at (x, y) should hit. When nothing clickable is right under the pointer,
  /// the nearest clickable thing within reach wins, so clicks don't need to be precise.
  /// The search stops after a few milliseconds so a heavy page can never be bogged down.
  function targetAt(x, y) {
    const started = performance.now();
    const memo = new Map();
    const el = elementAt(x, y);
    if (!el) return null;
    if (isFrame(el)) return { frame: el, hit: el, x, y };
    const direct = clickableFor(el, memo);
    if (direct) return { el: direct, hit: el, x, y };

    const reach = 34;
    let best = null;
    let bestDistance = Infinity;
    search:
    for (const radius of [16, reach]) {
      for (let step = 0; step < 8; step++) {
        if (performance.now() - started > 6) break search;
        const angle = step * Math.PI / 4;
        const near = elementAt(x + Math.cos(angle) * radius, y + Math.sin(angle) * radius);
        if (!near || isFrame(near)) continue;
        const candidate = clickableFor(near, memo);
        if (!candidate) continue;
        const distance = distanceToRect(x, y, candidate.getBoundingClientRect());
        if (distance < bestDistance) { best = candidate; bestDistance = distance; }
      }
    }
    if (!best || bestDistance > reach) return { el: null, hit: el, x, y };
    const r = best.getBoundingClientRect();
    const tx = Math.min(Math.max(x, r.left + 2), r.right - 2);
    const ty = Math.min(Math.max(y, r.top + 2), r.bottom - 2);
    return { el: best, hit: elementAt(tx, ty) || best, x: tx, y: ty };
  }

  // ---- Synthetic pointer events ----

  function fire(el, x, y, types, buttons) {
    for (const type of types) {
      const init = {
        bubbles: true, cancelable: true, composed: true, view: window,
        clientX: x, clientY: y, screenX: x, screenY: y,
        button: 0, buttons, detail: type.startsWith('pointer') ? 0 : 1,
        pointerId: 1, pointerType: 'mouse', isPrimary: true,
      };
      if (type.endsWith('enter') || type.endsWith('leave')) init.bubbles = false;
      let event;
      try {
        event = type.startsWith('pointer') ? new PointerEvent(type, init) : new MouseEvent(type, init);
      } catch (e) {
        event = new MouseEvent(type, init);
      }
      el.dispatchEvent(event);
    }
  }

  let hovered = null;

  function hoverAt(x, y) {
    const target = targetAt(x, y);
    if (target && isVerificationBox(target.hit)) {
      hovered = null;
      return { kind: 'none' };
    }
    const el = target ? target.hit : null;
    const px = target ? target.x : x;
    const py = target ? target.y : y;
    if (el !== hovered) {
      if (hovered && hovered.isConnected) {
        fire(hovered, px, py, ['pointerout', 'pointerleave', 'mouseout', 'mouseleave'], 0);
      }
      if (el) fire(el, px, py, ['pointerover', 'pointerenter', 'mouseover', 'mouseenter'], 0);
      hovered = el;
    }
    if (el) fire(el, px, py, ['pointermove', 'mousemove'], 0);
    if (target && target.frame) {
      const p = framePoint(target.frame, x, y);
      send(target.frame.contentWindow, { t: 'hover', x: p.x, y: p.y });
      return { kind: 'frame' };
    }
    if (!target || !target.el) return { kind: kindOf(el) === 'video' ? 'video' : 'none' };
    const r = target.el.getBoundingClientRect();
    // Outlining something nearly page-sized would just frame the screen.
    const outline = r.width < innerWidth * 0.9 && r.height < innerHeight * 0.6
      ? [r.left, r.top, r.width, r.height] : null;
    return { kind: kindOf(target.hit), rect: outline };
  }

  // Two clicks in the same spot also send a double-click, which many players use for full screen.
  let lastClick = null;

  function isDoubleClick(el, x, y) {
    const now = Date.now();
    const double = lastClick && lastClick.el === el && now - lastClick.time < 450
      && Math.abs(lastClick.x - x) < 30 && Math.abs(lastClick.y - y) < 30;
    lastClick = double ? null : { el, x, y, time: now };
    return double;
  }

  // Clicking the same thing again opens a window Lantern blocked the first time. Pages often
  // redraw a button once it's clicked, so the same spot counts too.
  let lastClicked = null;

  function isSameAsLastClick(el, x, y) {
    const again = lastClicked !== null && (lastClicked.el === el
      || (Math.abs(lastClicked.x - x) < 30 && Math.abs(lastClicked.y - y) < 30));
    lastClicked = { el, x, y };
    return again;
  }

  /// The address of the link `el` is in, if it's in one.
  function linkOf(el) {
    for (let e = el; e && e.nodeType === 1; e = parentOf(e)) {
      if (e.tagName === 'A' && typeof e.href === 'string' && e.href) return e.href;
    }
    return null;
  }

  // Where text typed on the TV, or a choice from a list, should land: an element in this
  // frame, or a child frame the last click was forwarded to.
  let focusTarget = null;

  function clickAt(pointerX, pointerY) {
    const target = targetAt(pointerX, pointerY);
    if (!target) return 'none';
    const el = target.hit;
    if (isVerificationBox(el)) {
      post({ type: 'verification' });
      return 'none';
    }
    markUserAction();
    // Lantern opens a window this click makes the page open, if it's the link you clicked or
    // you're clicking again to open one it blocked.
    post({ type: 'clicking', href: linkOf(el), again: isSameAsLastClick(el, target.x, target.y) });
    const x = target.x;
    const y = target.y;

    const stopped = parkedVideoAt(pointerX, pointerY);
    if (stopped && unpark(stopped)) {
      activeMedia = stopped;
      return 'video';
    }

    if (isFrame(el)) {
      const p = framePoint(el, x, y);
      focusTarget = { win: el.contentWindow };
      send(el.contentWindow, { t: 'click', x: p.x, y: p.y });
      return 'frame';
    }

    const field = textFieldFor(el);
    if (field) {
      focusTarget = { el: field };
      fire(el, x, y, ['pointerdown', 'mousedown'], 1);
      try { field.focus({ preventScroll: true }); } catch (e) {}
      fire(el, x, y, ['pointerup', 'mouseup', 'click'], 0);
      requestText(field);
      return 'text';
    }

    const select = selectFor(el);
    if (select) {
      focusTarget = { el: select };
      requestChoice(select);
      return 'link';
    }

    // The browser's own video controls ignore script-made clicks, so work them directly.
    if (el instanceof HTMLVideoElement && el.controls) {
      activeMedia = el;
      if (el.paused || el.ended) el.play().catch(() => {});
      else el.pause();
      return 'video';
    }

    const kind = kindOf(el);
    fire(el, x, y, ['pointerdown', 'mousedown'], 1);
    fire(el, x, y, ['pointerup', 'mouseup', 'click'], 0);
    if (isDoubleClick(el, x, y)) {
      el.dispatchEvent(new MouseEvent('dblclick', {
        bubbles: true, cancelable: true, composed: true, view: window, clientX: x, clientY: y, detail: 2,
      }));
    }
    return kind;
  }

  // ---- Text fields and lists ----

  function labelFor(field) {
    const aria = field.getAttribute('aria-label');
    if (aria) return aria.trim();
    if (field.labels && field.labels[0]) return field.labels[0].innerText.trim();
    return (field.placeholder || field.getAttribute('title') || '').trim();
  }

  function requestText(field) {
    const isInput = field.tagName === 'INPUT';
    post({
      type: 'input',
      value: field.isContentEditable ? field.innerText : (field.value || ''),
      label: labelFor(field).slice(0, 120),
      inputType: isInput ? (field.type || 'text').toLowerCase() : 'text',
      multiline: !isInput,
    });
  }

  function shouldSubmit(field) {
    if (field.tagName !== 'INPUT' || field.type === 'password') return false;
    const hints = [field.type, field.name, field.id, field.getAttribute('role'),
      field.getAttribute('aria-label'), field.placeholder, field.getAttribute('enterkeyhint')]
      .join(' ').toLowerCase();
    if (/search|query|\bq\b|combobox|\bgo\b/.test(hints)) return true;
    if (!field.form) return false;
    const fields = Array.from(field.form.elements).filter((e) => textFieldFor(e) === e);
    return fields.length === 1;
  }

  function applyText(field, value, submit) {
    try { field.focus({ preventScroll: true }); } catch (e) {}

    if (field.isContentEditable) {
      // Typing through the editing commands keeps rich editors' own state in sync.
      document.execCommand('selectAll', false);
      if (!document.execCommand('insertText', false, value)) field.textContent = value;
      return;
    }

    let typed = false;
    try {
      field.select();
      typed = value
        ? document.execCommand('insertText', false, value)
        : document.execCommand('delete', false);
    } catch (e) {}
    if (!typed || field.value !== value) {
      const proto = field.tagName === 'TEXTAREA' ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
      Object.getOwnPropertyDescriptor(proto, 'value').set.call(field, value);
      field.dispatchEvent(new InputEvent('input', { bubbles: true, composed: true, inputType: 'insertText', data: value }));
    }
    field.dispatchEvent(new Event('change', { bubbles: true }));

    // Back keeps the edit. Only an explicit submit asks lantern-page.js to send Enter.
    if (submit === true && shouldSubmit(field)) {
      field.dispatchEvent(new CustomEvent('__lanternsubmit', { bubbles: true, composed: true }));
    }
  }

  function setText(value, submit) {
    if (!focusTarget) return;
    if (focusTarget.win) send(focusTarget.win, { t: 'setText', value, submit });
    else if (focusTarget.el.isConnected) applyText(focusTarget.el, value, submit);
  }

  function requestChoice(select) {
    post({
      type: 'select',
      label: labelFor(select).slice(0, 120),
      options: Array.from(select.options).map((o) => ({ label: (o.label || o.text || '').trim(), disabled: o.disabled })),
      selectedIndex: select.selectedIndex,
    });
  }

  function choose(index) {
    if (!focusTarget) return;
    if (focusTarget.win) { send(focusTarget.win, { t: 'choose', index }); return; }
    const select = focusTarget.el;
    if (!(select instanceof HTMLSelectElement)) return;
    select.selectedIndex = index;
    select.dispatchEvent(new Event('input', { bubbles: true }));
    select.dispatchEvent(new Event('change', { bubbles: true }));
  }

  // ---- Video and audio ----

  let activeMedia = null;

  function visibleArea(el) {
    const r = el.getBoundingClientRect();
    const w = Math.max(0, Math.min(r.right, innerWidth) - Math.max(r.left, 0));
    const h = Math.max(0, Math.min(r.bottom, innerHeight) - Math.max(r.top, 0));
    return w * h;
  }

  // Muted previews that play on hover shouldn't take over the Play/Pause button.
  const matters = (media) => media.tagName === 'AUDIO' || !media.muted
    || visibleArea(media) > innerWidth * innerHeight * 0.25;

  // ---- Muted videos that start by themselves ----
  //
  // Pages often autoplay muted clips: backgrounds, previews, video ads. A paused video keeps
  // everything it loaded, so on a 4 GB TV these are stopped *and unloaded* unless they're the
  // page's main video or you just clicked. Clicking one brings it back.

  let lastUserAction = 0;
  const markUserAction = () => { lastUserAction = Date.now(); };
  const parked = new WeakMap();

  function isMainVideo(video) {
    const area = visibleArea(video);
    if (area < innerWidth * innerHeight * 0.2) return false;
    for (const other of document.querySelectorAll('video')) {
      if (other !== video && !other.paused && visibleArea(other) > area) return false;
    }
    return true;
  }

  function park(video) {
    if (parked.has(video)) {
      video.pause();
      return;
    }
    const sources = Array.from(video.querySelectorAll('source')).map((source) => [source, source.getAttribute('src')]);
    parked.set(video, { src: video.getAttribute('src'), sources });
    video.pause();
    video.removeAttribute('src');
    for (const [source] of sources) source.removeAttribute('src');
    video.load();
  }

  function unpark(video) {
    const saved = parked.get(video);
    if (!saved) return false;
    parked.delete(video);
    if (saved.src) video.setAttribute('src', saved.src);
    for (const [source, src] of saved.sources) if (src) source.setAttribute('src', src);
    video.load();
    video.play().catch(() => {});
    return true;
  }

  /// A stopped video under the point, if there is one.
  function parkedVideoAt(x, y) {
    for (const video of document.querySelectorAll('video')) {
      if (!parked.has(video)) continue;
      const r = video.getBoundingClientRect();
      if (x >= r.left && x <= r.right && y >= r.top && y <= r.bottom) return video;
    }
    return null;
  }

  document.addEventListener('play', (event) => {
    const video = event.target;
    if (!(video instanceof HTMLVideoElement) || !video.muted) return;
    if (Date.now() - lastUserAction < 3000 || isMainVideo(video)) return;
    park(video);
  }, true);

  for (const type of ['play', 'pause', 'ended']) {
    document.addEventListener(type, (event) => {
      const media = event.target;
      if (!(media instanceof HTMLMediaElement) || !matters(media)) return;
      activeMedia = media;
      post({ type: 'media', playing: !media.paused && !media.ended });
    }, true);
  }

  function controlMedia(action, value) {
    markUserAction();
    const media = activeMedia && activeMedia.isConnected ? activeMedia : null;
    if (!media) {
      for (const frame of frames()) send(frame.contentWindow, { t: 'media', action, value });
      return false;
    }
    if (action === 'toggle') {
      if (media.paused || media.ended) media.play().catch(() => {});
      else media.pause();
    } else if (action === 'pause') {
      media.pause();
    } else if (action === 'seek') {
      const end = Number.isFinite(media.duration) ? media.duration : Infinity;
      media.currentTime = Math.max(0, Math.min(end, media.currentTime + value));
    }
    return true;
  }

  // ---- Theater: one video (or player) fills the screen ----

  const STAGE_CSS = [
    'position:fixed', 'inset:0', 'left:0', 'top:0', 'right:auto', 'bottom:auto',
    'width:100vw', 'height:100vh', 'max-width:none', 'max-height:none', 'min-width:0', 'min-height:0',
    'margin:0', 'padding:0', 'border:0', 'border-radius:0', 'transform:none', 'translate:none', 'scale:none',
    'z-index:2147483647', 'background:#000', 'opacity:1', 'visibility:visible', 'clip-path:none',
    'object-fit:contain',
  ].map((rule) => rule + ' !important').join(';');

  // Anything that would make a fixed element position itself inside its ancestor.
  const ANCESTOR_CSS = [
    'transform:none', 'translate:none', 'scale:none', 'filter:none', 'backdrop-filter:none',
    'perspective:none', 'contain:none', 'will-change:auto', 'container-type:normal',
  ].map((rule) => rule + ' !important').join(';');

  function ensureStageStyle() {
    if (document.getElementById('__lantern-style')) return;
    const style = document.createElement('style');
    style.id = '__lantern-style';
    style.textContent = `
      html.__lantern-theater, html.__lantern-theater body { overflow: hidden !important; background: #000 !important; }
      html.__lantern-theater body * { visibility: hidden !important; }
      html.__lantern-theater .__lantern-stage, html.__lantern-theater .__lantern-stage * { visibility: visible !important; }
    `;
    (document.head || document.documentElement).appendChild(style);
  }

  let stage = null;

  function bestStageTarget() {
    if (activeMedia && activeMedia.isConnected && activeMedia.tagName === 'VIDEO' && visibleArea(activeMedia) > 0) {
      return activeMedia;
    }
    let best = null;
    let bestScore = 0;
    for (const video of document.querySelectorAll('video')) {
      const score = visibleArea(video) * (video.paused ? 1 : 4);
      if (score > bestScore) { best = video; bestScore = score; }
    }
    if (best) return best;
    const minimum = innerWidth * innerHeight * 0.05;
    for (const frame of document.querySelectorAll('iframe')) {
      const area = visibleArea(frame);
      const score = area * (/youtube|vimeo|player|embed|video|dailymotion|twitch|stream/i.test(frame.src) ? 3 : 1);
      if (area > minimum && score > bestScore) { best = frame; bestScore = score; }
    }
    return best;
  }

  function reportStage(on) {
    if (isTop) post({ type: 'theater', on });
    else send(window.parent, { t: 'stage', on });
  }

  function enterTheater(target, options) {
    const opts = Object.assign({ notifyParent: true, fromChild: false }, options);
    exitTheater({ notifyParent: false, cascade: false });
    const el = target || bestStageTarget();
    if (!el) return false;

    ensureStageStyle();
    const saved = [];
    const restyle = (node, css) => {
      saved.push([node, node.getAttribute('style')]);
      node.style.cssText += ';' + css;
    };

    // A bare video is lifted out of the page into its own layer: some sites' layouts keep
    // the picture drawn where the video used to be. Moving it in one step keeps it playing.
    let placeholder = null;
    let layer = null;
    if (el.tagName === 'VIDEO') {
      placeholder = document.createComment('lantern-video');
      el.before(placeholder);
      layer = document.createElement('div');
      layer.style.cssText = STAGE_CSS;
      layer.classList.add('__lantern-stage');
      layer.appendChild(el);
      document.documentElement.appendChild(layer);
    } else {
      for (let p = parentOf(el); p && p !== document.documentElement; p = parentOf(p)) {
        if (p.nodeType === 1) restyle(p, ANCESTOR_CSS);
      }
    }
    restyle(el, STAGE_CSS);
    el.classList.add('__lantern-stage');
    document.documentElement.classList.add('__lantern-theater');
    stage = { el, saved, placeholder, layer };

    el.dispatchEvent(new CustomEvent('__lanternfsstate', { bubbles: true, composed: true }));
    if (opts.notifyParent) reportStage(true);

    if (isFrame(el)) {
      if (!opts.fromChild) send(el.contentWindow, { t: 'stageInside' });
    } else {
      const video = el.tagName === 'VIDEO' ? el : el.querySelector('video');
      if (video) {
        activeMedia = video;
        if (video.paused) video.play().catch(() => {});
      }
    }
    return true;
  }

  function exitTheater(options) {
    const opts = Object.assign({ notifyParent: true, cascade: true }, options);
    if (!stage) return false;
    const { el, saved, placeholder, layer } = stage;
    stage = null;
    for (const [node, style] of saved.reverse()) {
      if (style === null) node.removeAttribute('style');
      else node.setAttribute('style', style);
    }
    el.classList.remove('__lantern-stage');
    if (placeholder) {
      if (placeholder.isConnected) placeholder.replaceWith(el);
      else document.body.appendChild(el);
      layer.remove();
    }
    document.documentElement.classList.remove('__lantern-theater');
    document.dispatchEvent(new CustomEvent('__lanternfsstate'));
    if (opts.cascade && isFrame(el)) send(el.contentWindow, { t: 'exitStage' });
    if (opts.notifyParent) reportStage(false);
    return true;
  }

  // ---- Full screen in Apple's own player ----

  // The video last handed to the TV's player, so its position can be restored afterwards.
  let nativeVideo = null;

  const videoIn = (el) => (el instanceof HTMLVideoElement ? el : (el && el.querySelector ? el.querySelector('video') : null));

  /// Sends a video's stream to the TV's own player. Only works for streams with a real web
  /// address; videos fed to the page piece by piece (blob: addresses) stay in the page.
  function handOff(video) {
    const src = video && (video.currentSrc || video.src);
    if (!src || !/^https?:/i.test(src)) return false;
    nativeVideo = video;
    post({
      type: 'video',
      src,
      time: video.currentTime || 0,
      live: !Number.isFinite(video.duration),
      page: location.href,
      agent: navigator.userAgent,
      captions: captionsOf(video),
      titles: titlesOf(video),
    });
    video.pause();
    return true;
  }

  /// What this frame calls the video, most specific first, for finding subtitles for it.
  function titlesOf(video) {
    const meta = (name) => {
      const el = document.querySelector(`meta[property="${name}"], meta[name="${name}"]`);
      return el ? el.getAttribute('content') || '' : '';
    };
    return [video.getAttribute('title'), meta('og:title'), meta('twitter:title'), document.title]
      .map((t) => (t || '').trim())
      .filter((t, i, all) => t && all.indexOf(t) === i)
      .slice(0, 4);
  }

  /// The captions on screen for this video, so Apple's player can keep showing them: the
  /// track that's showing, or one a site's own player is drawing from (hidden, with a line up).
  function captionsOf(video) {
    const tracks = Array.from(video.textTracks || []).filter((t) => t.kind === 'subtitles' || t.kind === 'captions');
    const track = tracks.find((t) => t.mode === 'showing')
      || tracks.find((t) => t.mode === 'hidden' && t.activeCues && t.activeCues.length > 0);
    if (!track) return null;
    const element = Array.from(video.querySelectorAll('track')).find((el) => el.track === track);
    const cues = Array.from(track.cues || []).slice(0, 5000).map((cue) => [cue.startTime, cue.endTime, cue.text || '']);
    return { language: track.language || '', label: track.label || '', src: element ? element.src : '', cues };
  }

  /// Full screen for whatever is playing: Apple's player if possible, otherwise the page's
  /// video stretched over the whole screen.
  function fullScreen(target) {
    markUserAction();
    const el = target || (activeMedia && activeMedia.isConnected ? activeMedia : null) || bestStageTarget();
    if (!el) return false;
    if (isFrame(el)) {
      send(el.contentWindow, { t: 'fullScreen' });
      return true;
    }
    const video = videoIn(el);
    if (video && handOff(video)) return true;
    return enterTheater(el);
  }

  function resumeAt(seconds) {
    if (nativeVideo && nativeVideo.isConnected) {
      if (Number.isFinite(nativeVideo.duration)) nativeVideo.currentTime = seconds;
      nativeVideo = null;
      return;
    }
    for (const frame of frames()) send(frame.contentWindow, { t: 'resumeAt', seconds });
  }

  // ---- Leaving a tab, and coming back after it was unloaded ----

  /// Pauses everything playing and returns how far into the video you were, so a tab that
  /// gets unloaded can come back there. Live streams and videos barely started aren't worth it.
  function leaveTab() {
    // The video you were watching; sites like YouTube start it muted and small, which
    // doesn't count as activeMedia, so the biggest video will do.
    const video = activeMedia instanceof HTMLVideoElement && activeMedia.isConnected ? activeMedia : largestVideo();
    controlMedia('pause', 0);
    for (const media of document.querySelectorAll('video, audio')) media.pause();
    if (!video || !Number.isFinite(video.duration) || video.currentTime < 5) return null;
    return video.currentTime;
  }

  function largestVideo() {
    let best = null;
    let bestArea = innerWidth * innerHeight * 0.1;
    for (const video of document.querySelectorAll('video')) {
      const area = visibleArea(video);
      if (area > bestArea) { best = video; bestArea = area; }
    }
    return best;
  }

  /// Puts a tab's video back where you were, paused as you left it. Players are often
  /// built a while after the page loads, so this keeps looking for a while, and gives up as
  /// soon as you do something yourself.
  function returnToVideo(seconds) {
    const started = Date.now();
    const attempt = () => {
      if (lastUserAction > started || Date.now() - started > 15000) return;
      const video = largestVideo();
      if (!video || video.readyState < 1 || !Number.isFinite(video.duration) || video.duration < seconds) {
        setTimeout(attempt, 300);
        return;
      }
      // A page still loaded may have kept its place; only a video started over is moved.
      if (Math.abs(video.currentTime - seconds) > 2) video.currentTime = seconds;
      video.pause();
      // So Play/Pause on the remote picks up from here.
      activeMedia = video;
      post({ type: 'media', playing: false });
      // Players that start themselves once they're ready are stopped again for a moment.
      const hold = () => { if (lastUserAction <= started) video.pause(); };
      video.addEventListener('play', hold);
      setTimeout(() => video.removeEventListener('play', hold), 3000);
    };
    attempt();
  }

  // Fullscreen requests from the page itself (see lantern-page.js).
  document.addEventListener('__lanternfs', (event) => {
    const el = event.composedPath()[0];
    fullScreen(el instanceof Element ? el : null);
  }, true);
  document.addEventListener('__lanternfsexit', () => exitTheater(), true);

  // ---- Scrolling ----

  // Set when this frame's <iframe scrolling="no"> forbids moving its page.
  let rootLocked = false;

  /// How far a box scrolls each way. Usually from 0 to the overflow, but a box that starts at
  /// its end, like a chat laid out bottom-up (column-reverse) or a right-to-left row, scrolls
  /// from minus the overflow to 0.
  function scrollRange(el, style = getComputedStyle(el)) {
    const overflowX = Math.max(0, el.scrollWidth - el.clientWidth);
    const overflowY = Math.max(0, el.scrollHeight - el.clientHeight);
    const flex = /flex/.test(style.display);
    const reversedY = flex && style.flexDirection === 'column-reverse';
    const reversedX = (style.direction === 'rtl') !== (flex && style.flexDirection === 'row-reverse');
    return {
      minX: reversedX ? -overflowX : 0, maxX: reversedX ? 0 : overflowX,
      minY: reversedY ? -overflowY : 0, maxY: reversedY ? 0 : overflowY,
    };
  }

  function canScroll(el, dx, dy) {
    const style = getComputedStyle(el);
    const scrollsY = el === document.body || /(auto|scroll|overlay)/.test(style.overflowY);
    const scrollsX = el === document.body || /(auto|scroll|overlay)/.test(style.overflowX);
    const range = scrollRange(el, style);
    if (dy && scrollsY && (dy > 0 ? el.scrollTop < range.maxY - 1 : el.scrollTop > range.minY)) return true;
    if (dx && scrollsX && (dx > 0 ? el.scrollLeft < range.maxX - 1 : el.scrollLeft > range.minX)) return true;
    return false;
  }

  /// Whether this frame's whole page can move that way. The page or its frame can forbid it.
  function rootCanScroll(dx, dy) {
    if (rootLocked) return false;
    const root = document.scrollingElement || document.documentElement;
    const clipped = (axis) => {
      const own = getComputedStyle(document.documentElement)[axis];
      if (own !== 'visible') return /(hidden|clip)/.test(own);
      return !!document.body && /(hidden|clip)/.test(getComputedStyle(document.body)[axis]);
    };
    const { minX, maxX, minY, maxY } = scrollRange(root);
    if (dy && !clipped('overflowY') && (dy > 0 ? root.scrollTop < maxY - 1 : root.scrollTop > minY)) return true;
    if (dx && !clipped('overflowX') && (dx > 0 ? root.scrollLeft < maxX - 1 : root.scrollLeft > minX)) return true;
    return false;
  }

  /// A message for the frame under the pointer, with the pointer in the frame's own coordinates.
  function sendToFrame(frame, x, y, data) {
    const p = framePoint(frame, x, y);
    const locked = frame.getAttribute('scrolling') === 'no';
    send(frame.contentWindow, Object.assign({ x: p.x, y: p.y, locked }, data));
  }

  /// What's scrollable from `start` up: 'inner' for a box inside the page, 'page' for the page
  /// itself, and 'none' if nothing here scrolls.
  function scrollerFrom(start) {
    let depth = 0;
    for (let e = start; e && e.nodeType === 1 && e !== document.documentElement && depth < 25; e = parentOf(e), depth++) {
      if (e === document.body) break;
      const style = getComputedStyle(e);
      const scrollsY = /(auto|scroll|overlay)/.test(style.overflowY) && e.scrollHeight > e.clientHeight + 1;
      const scrollsX = /(auto|scroll|overlay)/.test(style.overflowX) && e.scrollWidth > e.clientWidth + 1;
      if (scrollsY || scrollsX) return 'inner';
    }
    const root = document.scrollingElement || document.documentElement;
    if (root.scrollHeight <= root.clientHeight + 1) return 'none';
    return isTop || rootCanScroll(0, 1) || rootCanScroll(0, -1) ? 'page' : 'none';
  }

  // A frame answers by message. One that doesn't answer soon, such as a verification check that
  // Lantern leaves alone, is taken to have nothing to scroll.
  const FRAME_ANSWER_TIME = 150;
  const frameAnswers = new Map();
  let nextFrameAnswer = 1;

  function askFrame(frame, x, y) {
    return new Promise((resolve) => {
      const id = nextFrameAnswer++;
      const timer = setTimeout(() => {
        frameAnswers.delete(id);
        resolve('none');
      }, FRAME_ANSWER_TIME);
      frameAnswers.set(id, (result) => {
        clearTimeout(timer);
        frameAnswers.delete(id);
        resolve(result);
      });
      sendToFrame(frame, x, y, { t: 'scroller', id });
    });
  }

  /// What a swipe at this point would scroll, or a promise of that if a frame has to be asked.
  /// A frame with something to scroll counts as inside the page, whichever part of it would move.
  function scrollerAt(x, y) {
    const el = elementAt(x, y);
    if (!isFrame(el)) return scrollerFrom(el);
    return askFrame(el, x, y).then((result) => (result === 'none' ? scrollerFrom(parentOf(el)) : 'inner'));
  }

  function scrollAt(x, y, dx, dy, smooth) {
    const el = elementAt(x, y);
    if (isFrame(el)) {
      sendToFrame(el, x, y, { t: 'scroll', dx, dy, smooth });
      return 'frame';
    }
    return scrollFrom(el, dx, dy, smooth);
  }

  function scrollFrom(start, dx, dy, smooth) {
    const behavior = smooth ? 'smooth' : 'auto';
    for (let e = start; e && e.nodeType === 1 && e !== document.documentElement; e = parentOf(e)) {
      if (e === document.body && document.scrollingElement === document.documentElement) break;
      if (canScroll(e, dx, dy)) {
        e.scrollBy({ left: dx, top: dy, behavior });
        return 'inner';
      }
    }
    // A frame that can't go any further passes the swipe on to the page around it.
    if (!isTop && !rootCanScroll(dx, dy)) {
      send(window.parent, { t: 'scroll', dx, dy, smooth });
      return 'parent';
    }
    const root = document.scrollingElement || document.documentElement;
    if (dy < 0 && !dx && root.scrollTop <= 0) return 'top';
    window.scrollBy({ left: dx, top: dy, behavior });
    return 'page';
  }

  // Gliding, to match Lantern's native scrolling for boxes inside the page: each request adds
  // speed, and the box slows to a stop by itself, one animation frame at a time.
  const GLIDE_RATE = 4.5;
  let glide = null;
  // The engine holds a frame from another site to about 30 animation frames and timers a second,
  // so a frame glides in step with the top frame, which isn't held back.
  let waitingGlideStep = null;
  function nextGlideStep(step) {
    if (isTop) {
      requestAnimationFrame(step);
    } else {
      waitingGlideStep = step;
      send(window.top, { t: 'glideStepPlease' });
    }
  }

  function glideAt(x, y, dx, dy, maxSpeed) {
    const el = elementAt(x, y);
    if (isFrame(el)) {
      sendToFrame(el, x, y, { t: 'glide', dx, dy, maxSpeed });
      return 'frame';
    }
    return glideFrom(el, dx, dy, maxSpeed);
  }

  function glideFrom(start, dx, dy, maxSpeed) {
    const root = document.scrollingElement || document.documentElement;
    let target = root;
    for (let e = start; e && e.nodeType === 1 && e !== document.documentElement; e = parentOf(e)) {
      if (e === document.body && document.scrollingElement === document.documentElement) break;
      if (canScroll(e, dx, dy)) {
        target = e;
        break;
      }
    }
    if (target === root && !isTop && !rootCanScroll(dx, dy)) {
      send(window.parent, { t: 'glide', dx, dy, maxSpeed });
      return 'parent';
    }
    if (!glide || glide.el !== target) {
      glide = { el: target, vx: 0, vy: 0, x: target.scrollLeft, y: target.scrollTop, last: 0, running: false };
    }
    // Going the other way stops the glide first.
    if (glide.vx * dx < 0) glide.vx = 0;
    if (glide.vy * dy < 0) glide.vy = 0;
    glide.vx = Math.max(-maxSpeed, Math.min(maxSpeed, glide.vx + dx * GLIDE_RATE));
    glide.vy = Math.max(-maxSpeed, Math.min(maxSpeed, glide.vy + dy * GLIDE_RATE));
    if (!glide.running) {
      glide.running = true;
      glide.x = target.scrollLeft;
      glide.y = target.scrollTop;
      glide.last = performance.now();
      nextGlideStep(stepGlide);
    }
    return target === root ? 'page' : 'inner';
  }

  function stepGlide(now) {
    const g = glide;
    if (!g || !g.el.isConnected) {
      glide = null;
      return;
    }
    const dt = Math.max(0, Math.min(0.05, (now - g.last) / 1000));
    g.last = now;
    // If the box moved by itself, carry on from where it is.
    if (Math.abs(g.el.scrollTop - g.y) > 2) g.y = g.el.scrollTop;
    if (Math.abs(g.el.scrollLeft - g.x) > 2) g.x = g.el.scrollLeft;
    const { minX, maxX, minY, maxY } = scrollRange(g.el);
    g.x += g.vx * dt;
    g.y += g.vy * dt;
    // Reaching an end stops the glide that way.
    if ((g.x <= minX && g.vx < 0) || (g.x >= maxX && g.vx > 0)) g.vx = 0;
    if ((g.y <= minY && g.vy < 0) || (g.y >= maxY && g.vy > 0)) g.vy = 0;
    g.x = Math.max(minX, Math.min(maxX, g.x));
    g.y = Math.max(minY, Math.min(maxY, g.y));
    const decay = Math.exp(-GLIDE_RATE * dt);
    g.vx *= decay;
    g.vy *= decay;
    try {
      g.el.scrollTo({ left: g.x, top: g.y, behavior: 'instant' });
    } catch {
      g.el.scrollLeft = g.x;
      g.el.scrollTop = g.y;
    }
    if (Math.hypot(g.vx, g.vy) < 6) {
      g.running = false;
      return;
    }
    nextGlideStep(stepGlide);
  }

  // ---- Huge blurred backgrounds ----
  //
  // Pages often put a blurred copy of a poster behind everything, scaled up so the blur's soft
  // edges fall off screen. On the TV the engine draws such a blur into several huge images at
  // once, sized by the element, its scaling and the blur's reach; two or three of them take a
  // page past the TV's memory limit within a second, and tvOS stops it. So for a blur bigger
  // than the screen, the scaling is dropped (it's bigger than the screen anyway) and the blur
  // is softened less, which still looks blurred but costs a fraction of the memory.

  const MAX_BIG_BLUR = 30;

  const blurRadius = (filter) => {
    const match = /blur\(([\d.]+)px\)/.exec(filter);
    return match ? parseFloat(match[1]) : 0;
  };

  // The transform without its scaling: only its shift is kept. Null for anything else.
  function unscaled(transform) {
    const m = /^matrix(3d)?\((.+)\)$/.exec(transform);
    if (!m) return null;
    const v = m[2].split(',').map(parseFloat);
    if (m[1]) {
      if (v[1] || v[2] || v[4] || v[6] || v[8] || v[9]) return null;
      return Math.max(v[0], v[5]) > 1.01 ? `translate(${v[12]}px, ${v[13]}px)` : null;
    }
    if (v[1] || v[2]) return null;
    return Math.max(v[0], v[3]) > 1.01 ? `translate(${v[4]}px, ${v[5]}px)` : null;
  }

  // Each huge blur is noted once in the TV's page log, so pages that still run out of memory
  // can be looked into.
  const notedBlurs = new WeakSet();

  function tameBlur(el) {
    const style = getComputedStyle(el);
    if (style.filter === 'none' || blurRadius(style.filter) < 20) return;
    const r = el.getBoundingClientRect();
    if (r.width * r.height < innerWidth * innerHeight * 1.5) return;
    const original = `${style.filter}, transform ${style.transform}`;
    const transform = style.transform === 'none' ? null : unscaled(style.transform);
    if (transform) el.style.setProperty('transform', transform, 'important');
    const capped = blurRadius(style.filter) > MAX_BIG_BLUR;
    if (capped) el.style.setProperty('filter', style.filter.replace(/blur\([\d.]+px\)/, `blur(${MAX_BIG_BLUR}px)`), 'important');
    if (!notedBlurs.has(el)) {
      notedBlurs.add(el);
      post({
        type: 'bigBlur',
        detail: `${el.tagName.toLowerCase()} ${Math.round(r.width)}x${Math.round(r.height)} in ${innerWidth}x${innerHeight} `
          + `at ${Math.round(performance.now())}ms, ${original}${transform ? ', scaling dropped' : ''}${capped ? ', blur softened less' : ''}`,
      });
    }
  }

  function tameBlurIn(node) {
    if (node.nodeType !== 1) return;
    tameBlur(node);
    for (const el of node.getElementsByTagName('*')) tameBlur(el);
  }

  // Checked as elements arrive or change, which is before they're first drawn, and again once
  // the page's style sheets have loaded.
  if (!isVerificationFrame) {
    new MutationObserver((records) => {
      for (const record of records) {
        if (record.type === 'attributes') tameBlur(record.target);
        else for (const node of record.addedNodes) tameBlurIn(node);
      }
    }).observe(document, { childList: true, subtree: true, attributes: true, attributeFilter: ['class', 'style'] });
    for (const type of ['DOMContentLoaded', 'load']) {
      window.addEventListener(type, () => { if (document.documentElement) tameBlurIn(document.documentElement); });
    }
  }

  // ---- Page details for the library ----

  function bestIcon() {
    let best = null;
    let bestSize = -1;
    const links = document.querySelectorAll('link[rel~="icon"], link[rel="apple-touch-icon"], link[rel="apple-touch-icon-precomposed"]');
    for (const link of links) {
      if (!link.href || /\.svg(\?|#|$)/i.test(link.href) || /svg/.test(link.type)) continue;
      const declared = (link.getAttribute('sizes') || '').match(/(\d+)x\d+/);
      const size = declared ? Number(declared[1]) : (link.rel.includes('apple') ? 180 : 32);
      if (size > bestSize) { best = link.href; bestSize = size; }
    }
    return best;
  }

  // ---- Messages from parent and child frames ----

  window.addEventListener('message', (event) => {
    const data = event.data;
    if (!data || data.__lantern !== TOKEN) return;
    event.stopImmediatePropagation();

    if (data.t === 'glideStepPlease') {
      const asker = event.source;
      requestAnimationFrame(() => send(asker, { t: 'glideStep' }));
      return;
    }
    if (data.t === 'glideStep') {
      const step = waitingGlideStep;
      waitingGlideStep = null;
      if (step) step(performance.now());
      return;
    }

    if (!isTop && event.source === window.parent) {
      if (isVerificationFrame) {
        if (data.t === 'click') post({ type: 'verification' });
        return;
      }
      switch (data.t) {
        case 'click': clickAt(data.x, data.y); break;
        case 'hover': hoverAt(data.x, data.y); break;
        case 'setText': setText(data.value, data.submit); break;
        case 'choose': choose(data.index); break;
        case 'media': controlMedia(data.action, data.value); break;
        case 'stageInside': enterTheater(null, { notifyParent: false }); break;
        case 'fullScreen': fullScreen(null); break;
        case 'resumeAt': resumeAt(data.seconds); break;
        case 'exitStage': exitTheater({ notifyParent: false }); break;
        case 'scroller':
          rootLocked = data.locked;
          Promise.resolve(scrollerAt(data.x, data.y)).then((result) => {
            send(window.parent, { t: 'scrollerAnswer', id: data.id, result });
          });
          break;
        case 'scroll':
          rootLocked = data.locked;
          scrollAt(data.x, data.y, data.dx, data.dy, data.smooth);
          break;
        case 'glide':
          rootLocked = data.locked;
          glideAt(data.x, data.y, data.dx, data.dy, data.maxSpeed);
          break;
      }
      return;
    }

    if (data.t === 'scrollerAnswer') {
      const answer = frameAnswers.get(data.id);
      if (answer) answer(data.result);
      return;
    }
    if (data.t === 'scroll' || data.t === 'glide') {
      const frame = frameFor(event.source);
      if (!frame) return;
      if (data.t === 'scroll') scrollFrom(parentOf(frame), data.dx, data.dy, data.smooth);
      else glideFrom(parentOf(frame), data.dx, data.dy, data.maxSpeed);
      return;
    }

    if (data.t === 'stage') {
      const frame = frameFor(event.source);
      if (!frame) return;
      if (data.on) enterTheater(frame, { fromChild: true });
      else if (stage && stage.el === frame) exitTheater({ cascade: false });
    }
  }, true);

  // ---- Called by the TV app (top frame only) ----

  if (isTop) {
    const scale = (viewWidth) => window.innerWidth / viewWidth;
    // A document the page made itself (a blob: or data: address, as chat apps use for
    // attachments), as base64, so Lantern can show it. Only the page that made it can read it.
    const readDocument = async (address) => {
      const response = await fetch(address);
      const bytes = new Uint8Array(await response.arrayBuffer());
      if (bytes.length > 100 * 1048576) return null;
      let binary = '';
      for (let i = 0; i < bytes.length; i += 0x8000) {
        binary += String.fromCharCode.apply(null, bytes.subarray(i, i + 0x8000));
      }
      return btoa(binary);
    };
    window.__lantern = {
      hover: (x, y, vw) => {
        const s = scale(vw);
        const result = hoverAt(x * s, y * s);
        if (result.rect) result.rect = result.rect.map((n) => n / s);
        return result;
      },
      click: (x, y, vw) => { const s = scale(vw); return clickAt(x * s, y * s); },
      scroll: (x, y, dx, dy, vw, smooth) => {
        const s = scale(vw);
        return scrollAt(x * s, y * s, dx * s, dy * s, smooth);
      },
      scroller: async (x, y, vw) => {
        const s = scale(vw);
        const result = await scrollerAt(x * s, y * s);
        return result === 'page' ? 'page' : 'inner';
      },
      glide: (x, y, dx, dy, vw) => {
        const s = scale(vw);
        return glideAt(x * s, y * s, dx * s, dy * s, 6000 * s);
      },
      page: (x, y, direction, vw) => {
        const s = scale(vw);
        return scrollAt(x * s, y * s, 0, direction * innerHeight * 0.8, true);
      },
      setText,
      choose,
      media: (action, value) => controlMedia(action, value || 0),
      theater: () => enterTheater(null),
      fullScreen: () => fullScreen(null),
      resumeAt,
      leaveTab,
      returnToVideo,
      exitTheater: () => exitTheater(),
      info: () => ({ icon: bestIcon(), theater: !!stage }),
      readDocument,
    };
  } else {
    window.__lantern = {};
  }
})();
