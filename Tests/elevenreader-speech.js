// Run with node --test Tests/elevenreader-speech.js
// Runs the real page script against stand-ins for ElevenReader's speech stream.
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

const file = path.join(__dirname, '../TV/Engine/lantern-page.js');
const script = new vm.Script(fs.readFileSync(file, 'utf8'), { filename: 'lantern-page.js' });

const STREAM = 'wss://api.elevenlabs.io/v1/reader/reads/stream/v2/u:book?voice_id=v';

function openPage(hostname = 'elevenreader.io') {
  class FakeSocket {
    constructor(url) { this.url = url; this.readyState = 1; this.sent = []; this.handlers = {}; }
    send(data) { this.sent.push(data); }
    close() { this.readyState = 3; this.arrive('onclose', {}); }
    arrive(type, event) { if (this.handlers[type]) this.handlers[type].call(this, event); }
    message(data) { this.arrive('onmessage', { data: typeof data === 'string' ? data : JSON.stringify(data) }); }
  }
  for (const type of ['onmessage', 'onclose', 'onerror']) {
    Object.defineProperty(FakeSocket.prototype, type, {
      configurable: true, enumerable: true,
      get() { return this.handlers[type] || null; }, set(handler) { this.handlers[type] = handler; },
    });
  }
  const timers = [];
  const fetched = [];
  class Media {}
  const window = { fetch: async (url) => { fetched.push(url); return 'ok'; } };
  const context = vm.createContext({
    window, location: { hostname, pathname: '/' }, navigator: {}, WebSocket: FakeSocket,
    Element: class {}, HTMLVideoElement: Media, Document: class {}, CustomEvent: class {}, Event: class {},
    document: { addEventListener() {} }, TypeError, DOMException,
    setTimeout: (run, delay) => { const timer = { run, delay }; timers.push(timer); return timer; },
    clearTimeout: (timer) => { const at = timers.indexOf(timer); if (at >= 0) timers.splice(at, 1); },
  });
  script.runInContext(context);
  const run = (upTo) => {
    for (let at; (at = timers.findIndex((t) => t.delay <= upTo)) >= 0;) timers.splice(at, 1)[0].run();
  };
  return { window, fetched, run, settle: () => run(0), open: (url = STREAM) => new FakeSocket(url) };
}

/// A reader that, like ElevenReader, asks for more only while it has less than a minute ready.
function read(socket) {
  const reader = { got: [], events: [], ready: 0, waiting: false };
  reader.ask = () => { reader.waiting = false; socket.send(JSON.stringify({ listening_position: reader.got.length, stream_id: 's' })); };
  reader.listen = (seconds) => { reader.ready -= seconds; if (reader.waiting && reader.ready <= 60) reader.ask(); };
  socket.onmessage = (event) => {
    const message = JSON.parse(event.data);
    if (message.type === 'soundscape' || message.type === 'config') { reader.events.push(message.type); return; }
    if (message.isFinal) reader.events.push('final');
    if (!message.audio) return;
    reader.got.push(message.audio);
    reader.ready += 50;
    if (reader.ready > 60) reader.waiting = true;
    else reader.ask();
  };
  socket.onclose = () => reader.events.push('close');
  socket.onerror = () => reader.events.push('error');
  return reader;
}
const piece = (n) => ({ streamId: 's', type: 'audio', isFinal: false, alignment: { chars: ['a'] }, audio: `piece${n}` });
const pieces = (from, to) => Array.from({ length: to - from + 1 }, (_, i) => `piece${from + i}`);

test('speech is handed over only as the reader asks for it, in order', () => {
  const page = openPage();
  const socket = page.open();
  const reader = read(socket);
  socket.message({ type: 'config', isFinal: false, audio: null });
  for (let n = 1; n <= 20; n++) socket.message(piece(n));
  page.settle();
  assert.deepEqual(reader.events, ['config']);
  assert.deepEqual(reader.got, pieces(1, 2));
  page.run(60000); // Paused: nothing more, however long it takes.
  assert.deepEqual(reader.got, pieces(1, 2));
  for (let n = 0; n < 40; n++) { reader.listen(25); page.settle(); }
  assert.deepEqual(reader.got, pieces(1, 20));
});

test('speech that arrives after the reader asked goes straight through', () => {
  const page = openPage();
  const socket = page.open();
  const reader = read(socket);
  socket.message(piece(1));
  page.settle();
  socket.message(piece(2));
  assert.deepEqual(reader.got, pieces(1, 2));
});

test('soundscapes do not wait behind speech, and the end of the book is heard', () => {
  const page = openPage();
  const socket = page.open();
  const reader = read(socket);
  for (let n = 1; n <= 3; n++) socket.message(piece(n));
  page.settle();
  socket.message('{"type": "soundscape", "audio": "rain"}');
  assert.deepEqual(reader.events, ['soundscape']);
  socket.message({ type: 'audio', isFinal: true, audio: null });
  assert.deepEqual(reader.events, ['soundscape']);
  reader.listen(60);
  page.settle();
  assert.deepEqual(reader.got, pieces(1, 3));
  assert.deepEqual(reader.events, ['soundscape', 'final']);
});

test('a connection that drops is only noticed once what it sent has been used', () => {
  const page = openPage();
  const socket = page.open();
  const reader = read(socket);
  for (let n = 1; n <= 4; n++) socket.message(piece(n));
  page.settle();
  socket.arrive('onerror', {});
  socket.readyState = 3;
  socket.arrive('onclose', {});
  assert.deepEqual(reader.events, []);
  for (let n = 0; n < 2; n++) { reader.listen(50); page.settle(); }
  assert.deepEqual(reader.got, pieces(1, 4));
  assert.deepEqual(reader.events, []);
  reader.listen(50);
  page.settle();
  assert.deepEqual(reader.events, ['close']);
});

test('a connection that fails before sending anything is reported at once', () => {
  const page = openPage();
  const socket = page.open();
  const reader = read(socket);
  socket.arrive('onerror', {});
  socket.arrive('onclose', {});
  assert.deepEqual(reader.events, ['error', 'close']);
});

test('the connection closes once enough speech is held', () => {
  const page = openPage();
  const socket = page.open();
  const reader = read(socket);
  const big = 'x'.repeat(1e6);
  let sent = 0;
  while (socket.readyState === 1 && sent < 100) { socket.message({ ...piece(0), audio: big }); sent++; page.settle(); }
  assert.ok(sent > 16 && sent < 21, `${sent} pieces`);
  assert.deepEqual(reader.events, []);
  for (let n = 0; n < 40; n++) { reader.listen(50); page.settle(); }
  assert.equal(reader.got.length, sent);
  assert.deepEqual(reader.events, ['close']);
});

test('a reader that starts over drops what was held and closes the stream', () => {
  const page = openPage();
  const socket = page.open();
  const reader = read(socket);
  for (let n = 1; n <= 5; n++) socket.message(piece(n));
  page.settle();
  let closed = 0;
  socket.onclose = () => { closed++; };
  socket.onmessage = null;
  socket.onerror = null;
  socket.close();
  page.run(60000);
  assert.equal(closed, 1);
  assert.deepEqual(reader.got, pieces(1, 2));
});

test('nothing is held back if the reader never asks', () => {
  const page = openPage();
  const socket = page.open();
  const got = [];
  socket.onmessage = (event) => got.push(JSON.parse(event.data).audio);
  for (let n = 1; n <= 3; n++) socket.message(piece(n));
  page.settle();
  assert.deepEqual(got, pieces(1, 1));
  page.run(15000);
  assert.deepEqual(got, pieces(1, 3));
  socket.message(piece(4));
  assert.deepEqual(got, pieces(1, 4));
});

test('only the decoder is refused, and other sockets and sites are left alone', async () => {
  const page = openPage();
  await assert.rejects(page.window.fetch('/third-party/minimp3.wasm'), /Not available/);
  assert.equal(await page.window.fetch('/third-party/sonic.wasm'), 'ok');
  const other = page.open('wss://elevenreader.io/other');
  const handler = () => {};
  other.onmessage = handler;
  assert.equal(other.handlers.onmessage, handler);

  const elsewhere = openPage('example.com');
  assert.equal(await elsewhere.window.fetch('/third-party/minimp3.wasm'), 'ok');
  const socket = elsewhere.open();
  socket.onmessage = handler;
  assert.equal(socket.handlers.onmessage, handler);
});
