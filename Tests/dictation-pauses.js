// With Lantern installed in a booted Apple TV simulator:
// SIMCTL_CHILD_LANTERN_DEBUG=1 SIMCTL_CHILD_LANTERN_DEBUG_PORT=28765 xcrun simctl launch --terminate-running-process booted com.robinronson.lantern -LanternOpenURL about:blank
// LANTERN_DEBUG_PORT=28765 node --test Tests/dictation-pauses.js
// Exercises the native editors with simulated text. Siri itself needs a real remote.
const test = require('node:test');
const assert = require('node:assert/strict');
const { setTimeout: wait } = require('node:timers/promises');

const port = process.env.LANTERN_DEBUG_PORT;
async function run(command) {
  const response = await fetch(`http://127.0.0.1:${Number(port)}/debug`, {
    method: 'POST', headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify(command), signal: AbortSignal.timeout(5000),
  });
  assert.equal(response.status, 200);
  return (await response.json()).result;
}

test('the address bar waits for an explicit choice', { skip: !port }, async () => {
  assert.equal(await run({ js: 'location.href' }), 'about:blank');
  await run({ action: 'editAddress' });
  await wait(800);
  try {
    assert.equal(await run({ searchText: 'first.test' }), 'set');
    await wait(5000);
    assert.match(await run({ suggestions: true }), /^Open first\.test/);
    await run({ searchText: 'first.test/next' });
    assert.match(await run({ suggestions: true }), /^Open first\.test\/next/);
    await run({ searchText: '' });
    assert.equal(await run({ suggestions: true }), '');
  } finally {
    await run({ dismiss: true });
    await wait(800);
  }
});

test('pausing, saving a draft, continuing and submitting once', { skip: !port }, async () => {
  assert.equal(await run({ js: 'location.href' }), 'about:blank');
  await run({ js: `
    document.body.innerHTML = '<form><input type="search" style="position:fixed;inset:0;width:100vw;height:100vh"></form>';
    window.attempts = 0;
    document.forms[0].onsubmit = e => { e.preventDefault(); ++window.attempts; };
  ` });
  async function openField() {
    await run({ move: [0, 0] });
    await run({ press: 'select' });
    await wait(900);
    assert.match(await run({}), /presented TextEntryViewController/);
  }
  const state = async () => JSON.parse(await run({
    js: "JSON.stringify([document.querySelector('input').value, window.attempts])",
  }));

  await openField();
  assert.equal(await run({ dictate: 'dark chocolate', pieces: 2 }), 'dictated');
  await wait(5700);
  assert.deepEqual(await state(), ['', 0]);
  assert.equal(await run({ dictate: ' ice cream', quietly: true }), 'dictated');
  await wait(5000);
  assert.deepEqual(await state(), ['', 0]);
  assert.equal(await run({ endEntry: 'back' }), 'back');
  await wait(1000);
  assert.deepEqual(await state(), ['dark chocolate ice cream', 0]);

  await openField();
  await run({ dictate: ' recipe' });
  await wait(300);
  assert.equal(await run({ endEntry: 'done' }), 'done');
  await wait(1000);
  assert.deepEqual(await state(), ['dark chocolate ice cream recipe', 1]);
});
