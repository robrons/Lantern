// With Lantern installed in a booted Apple TV simulator:
// SIMCTL_CHILD_LANTERN_DEBUG=1 SIMCTL_CHILD_LANTERN_DEBUG_PORT=28765 xcrun simctl launch --terminate-running-process booted com.robinronson.lantern -LanternOpenURL about:blank
// LANTERN_DEBUG_PORT=28765 node --test Tests/scroll-memory.js
// A page that scrolls itself smoothly must not leave the engine drawing ahead for ever: each
// strip it draws takes about 8 MB on the TV.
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

const strips = async () => (await run({ layers: true })).split('\n').filter((line) => line.includes('/tile at')).length;

test('drawing ahead ends once the page has stopped scrolling', { skip: !port }, async () => {
  assert.equal(await run({ js: 'location.href' }), 'about:blank');
  await run({ js: `
    document.body.innerHTML = '<div style="height:60000px;background:repeating-linear-gradient(#fff,#ccc 40px)"></div><p style="position:fixed;top:0"></p>';
    scrollTo(0, 5000);
    // The engine only draws ahead while something on the page is changing, like a book's highlight.
    window.ticking = setInterval(() => { document.querySelector('p').textContent = Date.now(); }, 100);
  ` });
  await wait(1500);
  const before = await strips();
  assert.ok(before > 0, 'the page is drawn');
  await run({ js: "scrollTo({ behavior: 'smooth', top: scrollY + 450 })" });
  await wait(2000);
  const settled = await strips();
  await wait(9000);
  const later = await strips();
  await run({ js: 'clearInterval(window.ticking)' });
  assert.equal(await run({ js: 'Math.round(scrollY)' }), '5450');
  assert.ok(later <= settled && later <= before + 2, `strips: ${before} before, ${settled} just after, ${later} later`);
});
