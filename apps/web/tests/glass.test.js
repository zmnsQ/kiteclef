import { readFile } from 'node:fs/promises';
import assert from 'node:assert/strict';
import test from 'node:test';
import { stepSpring } from '../public/assets/liquid-glass.js';

test('transplanted Liquid Glass spring overshoots, settles and returns to rest', () => {
  const spring = { x: 0, v: 0 };
  let peak = 0;
  let moving = true;
  for (let n = 0; n < 100 && moving; n++) {
    moving = stepSpring(spring, 1, 16, 0.6, 1 / 60);
    peak = Math.max(peak, spring.x);
  }
  assert.ok(peak > 1 && peak < 1.2);
  assert.equal(moving, false);
  assert.deepEqual(spring, { x: 1, v: 0 });
  moving = true;
  for (let n = 0; n < 100 && moving; n++) moving = stepSpring(spring, 0, 16, 0.6, 1 / 60);
  assert.deepEqual(spring, { x: 0, v: 0 });
});

test('the lens is shipped with the app PWA, not placed over the remote surface', async () => {
  const source = name => readFile(new URL('../public/' + name, import.meta.url), 'utf8');
  const [app, home, worker, license] = await Promise.all([
    source('app.html'), source('index.html'), source('sw.js'), source('assets/liquid-glass.LICENSE'),
  ]);
  for (const asset of ['liquid-glass.css', 'liquid-glass.js', 'liquid-glass.LICENSE']) {
    assert.match(worker, new RegExp(asset.replace('.', '\\.')));
  }
  assert.match(license, /MIT License[\s\S]+Bilal Abdullah Gürşen/);
  assert.doesNotMatch(home, /liquid-glass/);
  assert.equal((app.match(/data-liquid-lens/g) || []).length, 3);
  assert.doesNotMatch(app.split('<section id="remote"')[1], /data-liquid-lens/);
});
