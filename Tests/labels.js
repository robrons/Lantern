// Run with node --test Tests/labels.js
//
// Pointing at or clicking a label whose control is inside it used to go around forever between
// the two, freezing the page. (In the TV's engine it never ends; here it overflows the stack.)
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

const script = new vm.Script(
  fs.readFileSync(path.join(__dirname, '../TV/Engine/lantern-isolated.js'), 'utf8'), { filename: 'lantern-isolated.js' });

// A page with one label around `control`, with the pointer over the label's text or the control.
function page(control, { over = 'text' } = {}) {
  const posts = [];
  const element = (tagName, more) => ({
    tagName, nodeType: 1, isConnected: true, events: [], matches: () => false, focus() {}, select() {},
    getAttribute: () => null, hasAttribute: () => false,
    getBoundingClientRect: () => ({ left: 0, top: 0, right: 300, bottom: 80, width: 300, height: 80 }),
    dispatchEvent(event) { this.events.push(event.type); return true; }, ...more,
  });
  const body = element('BODY');
  const label = element('LABEL', { parentElement: body });
  const text = element('SPAN', { parentElement: label });
  label.control = element(control.tagName, { parentElement: label, options: [], ...control });
  const hit = { text, label, control: label.control }[over];
  const window = {
    innerWidth: 800, innerHeight: 600, addEventListener() {},
    webkit: { messageHandlers: { lantern: { postMessage: (message) => posts.push(message) } } },
  };
  window.top = window.parent = window;
  class Event { constructor(type, options) { this.type = type; Object.assign(this, options); } }
  script.runInContext(vm.createContext({
    window, innerWidth: 800, innerHeight: 600, location: { hostname: 'example.org', pathname: '/' }, performance,
    document: { body, documentElement: {}, addEventListener() {}, elementFromPoint: () => hit, querySelectorAll: () => [] },
    Element: class {}, HTMLVideoElement: class {}, MutationObserver: class { observe() {} },
    getComputedStyle: () => ({ cursor: 'auto' }), Event, MouseEvent: Event, PointerEvent: Event, CustomEvent: Event,
  }));
  return {
    hit, hover: () => window.__lantern.hover(40, 20, 800).kind, click: () => window.__lantern.click(40, 20, 800),
    asked: () => posts.map((message) => message.type).filter((type) => type === 'input' || type === 'select'),
  };
}

const plain = {
  'a switch': { tagName: 'BUTTON' },
  'a checkbox': { tagName: 'INPUT', type: 'checkbox' },
  'a text box that is turned off': { tagName: 'TEXTAREA', disabled: true },
  'a list that is turned off': { tagName: 'SELECT', disabled: true },
};

for (const [name, control] of Object.entries(plain)) {
  for (const over of ['text', 'label', 'control']) {
    test(`${name} in its label can be pointed at and clicked (over the ${over})`, () => {
      const { hit, hover, click, asked } = page(control, { over });
      assert.equal(hover(), 'link');
      click();
      assert.ok(hit.events.includes('click'));
      assert.deepEqual(asked(), []);
    });
  }
}

test('clicking the label of a text box types into it', () => {
  const { hover, click, asked } = page({ tagName: 'INPUT', type: 'email', value: '' });
  assert.equal(hover(), 'text');
  assert.equal(click(), 'text');
  assert.deepEqual(asked(), ['input']);
});

test('clicking the label of a list opens it', () => {
  const { click, asked } = page({ tagName: 'SELECT' });
  assert.equal(click(), 'link');
  assert.deepEqual(asked(), ['select']);
});
