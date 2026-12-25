// Run with node --test Tests/lantern-text-entry.js
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

const scripts = ['lantern-page.js', 'lantern-isolated.js'].map(name =>
  new vm.Script(fs.readFileSync(path.join(__dirname, '../TV/Engine', name), 'utf8'), { filename: name }));

// Run the real click, frame forwarding and Enter handlers against a tiny page.
// Each frame has a single target, either the next iframe or the input.
function openField(type, depth = 0, prevent = null) {
  const events = [];
  const field = {
    tagName: 'INPUT', nodeType: 1, isConnected: true, type, value: 'old text',
    matches: () => false, getAttribute: () => null, focus() {}, select() {},
    form: { requestSubmit() { events.push('submit'); } },
  };
  field.form.elements = [field];

  function frame(parent, remaining) {
    const handlers = {};
    const window = {
      parent, innerWidth: 800,
      addEventListener(type, handler) { handlers[type] = handler; },
      postMessage(data) { handlers.message({ data, source: parent, stopImmediatePropagation() {} }); },
    };
    window.top = parent ? parent.top : window;
    const hit = remaining ? {
      tagName: 'IFRAME', nodeType: 1, matches: () => false,
      contentWindow: frame(window, remaining - 1),
      getBoundingClientRect: () => ({ left: 0, top: 0 }), clientLeft: 0, clientTop: 0,
    } : field;
    const document = {
      addEventListener(type, handler) { handlers[type] = handler; },
      elementFromPoint: () => hit, querySelectorAll: () => [],
      execCommand(command, _, value) {
        field.value = command === 'delete' ? '' : value;
        events.push('input');
        return true;
      },
    };
    hit.dispatchEvent = event => {
      events.push(event.key ? `${event.type} ${event.key}` : event.type);
      if (event.type === '__lanternsubmit') handlers[event.type]({ composedPath: () => [hit] });
      return event.type !== prevent;
    };
    class Event {
      constructor(type, options) { this.type = type; Object.assign(this, options); }
    }
    const context = vm.createContext({
      window, document, location: { hostname: 'example.org' }, performance,
      Element: class {}, Document: class {}, HTMLVideoElement: class {},
      MutationObserver: class { observe() {} }, getComputedStyle: () => ({}),
      Event, MouseEvent: Event, PointerEvent: Event, KeyboardEvent: Event, CustomEvent: Event,
    });
    for (const script of scripts) script.runInContext(context);
    return window;
  }

  const driver = frame(null, depth).__lantern;
  driver.click(40, 20, 800);
  events.length = 0;
  return { field, events, setText: driver.setText };
}

for (const depth of [0, 2]) {
  const where = depth ? 'nested iframe' : 'top page';
  test(`Back keeps a search draft without pressing Enter in the ${where}`, () => {
    const { field, events, setText } = openField('search', depth);
    setText('new draft', false);
    assert.equal(field.value, 'new draft');
    assert.deepEqual(events, ['input', 'change']);
  });

  test(`explicit search presses Enter and submits once in the ${where}`, () => {
    const { field, events, setText } = openField('search', depth);
    setText('new search', true);
    assert.equal(field.value, 'new search');
    assert.deepEqual(events, [
      'input', 'change', '__lanternsubmit', 'keydown Enter', 'keypress Enter', 'keyup Enter', 'submit',
    ]);
  });
}

test('missing or non-boolean submit flags keep a single-field form as a draft', () => {
  for (const args of [[], ['true'], [1]]) {
    const { field, events, setText } = openField('text');
    setText('', ...args);
    assert.equal(field.value, '');
    assert.deepEqual(events, ['input', 'change']);
  }
});

test('explicit completion still respects the password exception', () => {
  const { events, setText } = openField('password');
  setText('draft', true);
  assert.deepEqual(events, ['input', 'change']);
});

for (const prevent of ['keydown', 'keypress']) {
  test(`a page handling Enter on ${prevent} gets no extra form submission`, () => {
    const { events, setText } = openField('search', 0, prevent);
    setText('new search', true);
    assert.ok(events.includes(`${prevent} Enter`));
    assert.equal(events.at(-1), 'keyup Enter');
    assert.ok(!events.includes('submit'));
    if (prevent === 'keydown') assert.ok(!events.includes('keypress Enter'));
  });
}
