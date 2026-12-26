// Run with node --test Tests/elevenreader-speed.js
// Runs the real page script, and the code it gives its worker, against stand-ins for the engine's
// sound and for ElevenReader's code that changes the voice's speed.
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

const file = path.join(__dirname, '../TV/Engine/lantern-page.js');
const script = new vm.Script(fs.readFileSync(file, 'utf8'), { filename: 'lantern-page.js' });
const RATE = 44100;

/// ElevenReader's processor, as it behaves here: hands sound on late, with silence until then.
const SITE_CODE = `
  registerProcessor('sonic-processor', class extends AudioWorkletProcessor {
    constructor() {
      super();
      this.kept = [];
      this.port.onmessage = ({ data }) => {
        if (data.type === 'init') { this.ready = true; this.port.postMessage({ type: 'ready' }); }
        if (data.type === 'reset') this.kept = [];
      };
    }
    process(inputs, outputs) {
      this.kept.push(...inputs[0][0]);
      if (this.kept.length < 1024) { this._outputSilence(outputs); return true; }
      outputs[0][0].set(this.kept.splice(0, 128));
      return true;
    }
    _outputSilence(outputs) { outputs[0][0].fill(0); }
  });`;

function openPage({ hostname = 'elevenreader.io', works = true } = {}) {
  const page = { tasks: [], played: [], added: [], made: [], now: 0, workers: [] };
  const later = (run) => page.tasks.push(run);

  class AudioNode {
    constructor(context) { this.context = context; this.to = new Set(); }
    connect(to) { this.to.add(to); return to; }
    disconnect() { this.to.clear(); }
  }
  class AudioBuffer {
    constructor(channels, length, sampleRate) {
      Object.assign(this, { numberOfChannels: channels, length, sampleRate, duration: length / sampleRate });
      this.data = Array.from({ length: channels }, () => new Float32Array(length));
    }
    getChannelData(c) { return this.data[c]; }
    copyToChannel(samples, c) { this.data[c].set(samples); }
  }
  class AudioBufferSourceNode extends AudioNode {
    #speed = { value: 1 };
    constructor(context) { super(context); this.buffer = null; this.onended = null; }
    /// The engine makes this afresh once nothing holds on to it, without anything added to it.
    get playbackRate() {
      const speed = this.#speed;
      return { get value() { return speed.value; }, set value(value) { speed.value = value; } };
    }
    start(when = 0, offset = 0) { page.played.push({ node: this, when, offset, buffer: this.buffer, rate: this.playbackRate.value, asked: page.now, to: [...this.to] }); }
    stop() { page.played.find((each) => each.node === this).stopped = page.now; }
  }
  class AudioWorklet { async addModule(url) { page.added.push(url); } }
  class AudioWorkletNode extends AudioNode { constructor(context, name) { super(context); page.made.push(name); } }
  class Worker {
    constructor(code) {
      page.workers.push(this);
      const inside = vm.createContext({
        Float32Array, Math, Array, importScripts: () => { if (!works) throw new Error('blocked'); vm.runInContext(SITE_CODE, inside); },
        postMessage: (data) => later(() => !this.closed && this.onmessage && this.onmessage({ data })),
      });
      inside.self = inside;
      this.inside = inside;
      later(() => vm.runInContext(code.text, inside));
    }
    postMessage(data) { later(() => !this.closed && this.inside.onmessage({ data })); }
    terminate() { this.closed = true; }
  }
  const window = { fetch: async () => 'ok' };
  const context = vm.createContext({
    window, location: { hostname, pathname: '/', href: `https://${hostname}/reader` }, navigator: {},
    WebSocket: class { get onmessage() { return null; } set onmessage(h) {} get onclose() { return null; } set onclose(h) {} get onerror() { return null; } set onerror(h) {} send() {} },
    Element: class {}, HTMLVideoElement: class {}, Document: class {}, CustomEvent: class {}, Event: class { constructor(type) { this.type = type; } },
    document: { addEventListener() {} }, TypeError, DOMException, Float32Array,
    AudioNode, AudioBufferSourceNode, AudioWorklet, AudioWorkletNode, Worker,
    Blob: class { constructor(parts) { this.text = parts.join(''); } },
    URL: Object.assign(class extends URL {}, { createObjectURL: (blob) => blob, revokeObjectURL() {} }),
    setTimeout: () => 0, clearTimeout() {},
  });
  script.runInContext(context);

  page.Node = window.AudioWorkletNode || AudioWorkletNode;
  page.audio = {
    sampleRate: RATE, audioWorklet: new AudioWorklet(), get currentTime() { return page.now; },
    createGain() { return new AudioNode(this); }, createBufferSource() { return new AudioBufferSourceNode(this); },
    createBuffer: (channels, length, rate) => new AudioBuffer(channels, length, rate),
  };
  page.settle = async () => { do { while (page.tasks.length) page.tasks.shift()(); await new Promise(setImmediate); } while (page.tasks.length); };
  /// Lets time pass, ending each sound when it's due.
  page.listen = async (seconds) => {
    for (const until = page.now + seconds; page.now < until - 1e-9;) {
      page.now = Math.min(until, page.now + 0.1);
      for (const each of page.played) {
        const end = Math.max(each.when, each.asked) + (each.buffer.duration - each.offset) / each.rate;
        if (!each.over && each.stopped === undefined && end <= page.now) { each.over = true; if (each.node.onended) each.node.onended({}); }
      }
      await page.settle();
    }
  };
  /// Loads the voice as ElevenReader does.
  page.voice = async () => {
    const added = page.audio.audioWorklet.addModule('/scripts/sonic-worklet.js');
    await page.settle();
    await added;
    const node = new page.Node(page.audio, 'sonic-processor');
    const heard = [];
    if (node.port) {
      node.port.onmessage = ({ data }) => heard.push(data.type);
      node.port.postMessage({ type: 'init', wasmBinary: null });
      await page.settle();
    }
    return Object.assign(node, { heard });
  };
  page.speech = (seconds, from = 0) => {
    const buffer = page.audio.createBuffer(1, Math.round(seconds * RATE), RATE);
    for (let i = 0; i < buffer.length; i++) buffer.data[0][i] = from + i + 1;
    return buffer;
  };
  page.source = (voice, buffer, rate) => {
    const source = page.audio.createBufferSource();
    source.buffer = buffer;
    source.connect(voice);
    source.playbackRate.value = rate;
    return source;
  };
  return page;
}
const near = (a, b, by, what) => assert.ok(Math.abs(a - b) <= by, `${what || ''} ${a} is not within ${by} of ${b}`);
/// Every sound follows the one before it, to the sample.
const follow = (played) => played.slice(1).forEach((each, i) => {
  near(Math.round(each.when * RATE), Math.round(played[i].when * RATE) + played[i].buffer.length, 0, `piece ${i + 1}`);
});

test('at 0.9x the voice is prepared in a worker and nothing runs on the sound thread', async () => {
  const page = openPage();
  const voice = await page.voice();
  assert.deepEqual(voice.heard, ['ready']);
  assert.deepEqual([page.added, page.made], [[], []]);

  const source = page.source(voice, page.speech(9), 0.9);
  let ended = 0;
  source.onended = () => ended++;
  source.start(0, 0);
  await page.listen(9.5);
  assert.equal(ended, 0);
  await page.listen(1);
  assert.equal(ended, 1);
  assert.ok(page.played.every((each) => each.rate === 1 && each.to.length === 1 && each.to[0] === voice));
  follow(page.played);
  const sound = page.played.flatMap((each) => [...each.buffer.data[0]]);
  assert.equal(sound.length, Math.floor(9 / 0.9 * RATE));
  // The site's moment of silence at the start is left out, so the first word isn't late...
  near(sound[0], 1, 0.01);
  // ...and all of the sound is there, up to the end, without a break.
  for (let i = 1; i < sound.length; i++) if (Math.abs(sound[i] - sound[i - 1] - 0.9) > 0.1) { near(i, sound.length, 2, 'break at'); break; }
  near(sound[sound.length - 3], 9 * RATE, 4);
});

test('the voice starts soon, and only a few seconds are prepared ahead', async () => {
  const page = openPage();
  const source = page.source(await page.voice(), page.speech(60), 0.9);
  source.start(0, 20);
  await page.settle();
  assert.ok(page.played[0].buffer.duration <= 0.26);
  assert.ok(page.played[0].when < 0.1);
  near(page.played[0].buffer.data[0][0], 20 * RATE + 1, 1);
  const ready = () => page.played.at(-1).when + page.played.at(-1).buffer.duration - page.now;
  assert.ok(ready() > 8 && ready() < 9.1, `${ready()} s ready`);
  await page.listen(10);
  assert.ok(ready() > 7.5 && ready() < 9.1, `${ready()} s ready`);
  follow(page.played);
});

test('the next piece of speech follows the last exactly', async () => {
  const page = openPage();
  const voice = await page.voice();
  const order = [];
  const [a, b] = [page.source(voice, page.speech(3), 0.9), page.source(voice, page.speech(2, 1e6), 0.9)];
  a.onended = () => order.push('a');
  b.onended = () => order.push('b');
  a.start(0, 0);
  b.start(3 / 0.9);
  await page.listen(6);
  assert.deepEqual(order, ['a', 'b']);
  follow(page.played);
});

test('at 1x the engine plays the speech as it is', async () => {
  const page = openPage();
  const buffer = page.speech(5);
  const source = page.source(await page.voice(), buffer, 1);
  let ended = 0;
  source.onended = () => ended++;
  source.start(0, 2);
  await page.listen(4);
  assert.equal(page.played.length, 1);
  assert.equal(page.played[0].buffer, buffer);
  assert.equal(page.played[0].offset, 2);
  assert.equal(ended, 1);
});

test('changing the speed carries on from the word being spoken', async () => {
  const page = openPage();
  const voice = await page.voice();
  const [source, next] = [page.source(voice, page.speech(20), 0.9), page.source(voice, page.speech(20), 0.9)];
  source.start(0, 0);
  next.start(20 / 0.9);
  await page.listen(4);
  const before = page.played.length;
  source.playbackRate.value = 1.5;
  next.onended = null;
  next.stop();
  assert.equal(source.playbackRate.value, 1.5);
  assert.equal(next.playbackRate.value, 0.9);
  await page.settle();
  assert.ok(page.played.slice(0, before).every((each) => each.over || each.stopped !== undefined));
  const word = (4 - page.played[0].when) * 0.9;
  near(page.played[before].buffer.data[0][0], word * RATE, 0.01 * RATE);
  source.playbackRate.value = 1;
  await page.settle();
  assert.equal(page.played.at(-1).buffer, source.buffer);
  near(page.played.at(-1).offset, word, 0.01);
});

test('a source that is stopped plays nothing more and does not say it ended', async () => {
  const page = openPage();
  const source = page.source(await page.voice(), page.speech(20), 1.2);
  let ended = 0;
  source.onended = () => ended++;
  source.start(0, 0);
  while (page.tasks.length > 1) page.tasks.shift()();
  source.stop();
  await page.settle();
  const { length } = page.played;
  await page.listen(3);
  assert.equal(page.played.length, length);
  assert.ok(page.played.every((each) => each.stopped !== undefined));
  assert.equal(ended, 0);
});

test('closing the voice closes its worker', async () => {
  const page = openPage();
  (await page.voice()).disconnect();
  assert.ok(page.workers[0].closed);
});

test('a worker that ElevenReader ends up not using is closed', async () => {
  const page = openPage();
  const load = async () => { const added = page.audio.audioWorklet.addModule('/scripts/sonic-worklet.js'); await page.settle(); await added; };
  await load();
  await page.voice();
  await load();
  assert.deepEqual(page.workers.map((worker) => !!worker.closed), [true, false, false]);
});

test('if the worker cannot start, ElevenReader works as before', async () => {
  const page = openPage({ works: false });
  await page.voice();
  assert.deepEqual([page.added, page.made], [['/scripts/sonic-worklet.js'], ['sonic-processor']]);
});

test('other sites are left alone', async () => {
  const page = openPage({ hostname: 'example.com' });
  await page.voice();
  assert.deepEqual([page.added, page.made, page.workers.length], [['/scripts/sonic-worklet.js'], ['sonic-processor'], 0]);
});
