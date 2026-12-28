// Synthetic Aside session logs and screenshots only. Run: node --test Tests/proofs.test.mjs
import test from 'node:test';
import assert from 'node:assert/strict';
import { DatabaseSync } from 'node:sqlite';
import { linkSync, mkdirSync, mkdtempSync, rmSync, symlinkSync, truncateSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { connect } from '../Mac/aside.mjs';
import { history, historyImage } from '../Mac/catalog.mjs';

const png = Buffer.from('89504e470d0a1a0a0000', 'hex'), jpg = Buffer.from('ffd8ffe000', 'hex');
const say = content => ({ kind: 'message', message: { role: 'assistant', content } });
function fixture(t) {
  const home = mkdtempSync(join(tmpdir(), 'farside-proofs-')), root = join(home, '.aside/u/37');
  const dir = join(root, 'sessions/2026-01-01_demo/.internal');
  mkdirSync(dir, { recursive: true });
  const db = new DatabaseSync(join(root, 'bayside.sqlite'));
  t.after(() => { db.close(); rmSync(home, { recursive: true, force: true }); });
  db.exec('CREATE TABLE bayside_events (session TEXT, seq INTEGER, kind TEXT, body TEXT)');
  const log = (id, ...events) => events.forEach((e, i) => db.prepare('INSERT INTO bayside_events VALUES (?,?,?,?)')
    .run(id, i + 1, e.kind, JSON.stringify(e)));
  return { home, root, dir, log };
}

test('proofs preserve the reply, exact spans and duplicates; image requests can retry missing files', async t => {
  const { home, dir, log } = fixture(t);
  const a = `![Saved](${dir}/saved.jpg)`, b = '![](.internal/view.png)', c = '![More](./.internal/next.jpeg)';
  const text = `Done \u{1F4F7}. Example: \`${a}\`\n${a} ${b} ${c} ${b}`;
  log('demo', say([{ type: 'text', text }]));
  writeFileSync(join(dir, 'saved.jpg'), jpg);
  writeFileSync(join(dir, 'view.png'), png);
  const perform = await connect(async args => {
    if (args[0] === 'account') return { account: { id: 37, createdAt: 1 } };
    if (args[3] === 'list') return { sessions: [{ id: 'demo' }] };
    assert.fail('Unexpected CLI call');
  }, undefined, home);
  const [message] = await perform({ action: 'history', id: 'demo' });
  assert.equal(message.text, text);
  assert.deepEqual(message.images, ['.internal/saved.jpg', '.internal/view.png', '.internal/next.jpeg', '.internal/view.png']);
  assert.deepEqual(message.proofs, [a, b, c, b].map((markdown, i) => ({ markdown, ref: message.images[i],
    alt: ['Saved', '', 'More', ''][i], offset: i === 1 ? text.indexOf(b) : text.lastIndexOf(markdown) })));
  const image = path => perform({ action: 'image', id: 'demo', path });
  assert.deepEqual(await image(message.images[0]), { data: jpg.toString('base64') });
  assert.deepEqual(await image(message.images[1]), { data: png.toString('base64') });
  await assert.rejects(image(message.images[2]), /no longer available/);
  writeFileSync(join(dir, 'next.jpeg'), jpg);
  assert.deepEqual(await image(message.images[2]), { data: jpg.toString('base64') });
  rmSync(join(dir, 'next.jpeg'));
  await assert.rejects(image(message.images[2]), /no longer available/);
});

test('only explicitly linked screenshots from this session’s visible assistant messages qualify', t => {
  const { root, dir, log } = fixture(t);
  const ref = '.internal/secret.png', link = `![shot](${ref})`;
  writeFileSync(join(dir, 'secret.png'), png);
  const bad = ['https://example.org/' + ref, 'file://' + dir + '/secret.png', '/tmp/' + ref,
    dir.replace('_demo', '_other') + '/secret.png', '../' + ref, '.internal/../' + ref,
    '.internal/%2e%2e%2fsecret.png', '.internal/dir/secret.png', '.internal/..\\secret.png',
    'artifacts/secret.png', 'attachments/secret.png', '.internal/secret.svg', ref + '?url=foo.jpg'];
  log('parent', say(link));
  log('demo', { kind: 'fork', from: 'parent', upTo: 1 },
    { kind: 'input', requestId: 'u', message: { role: 'user', content: link } }, { kind: 'turnStart', requestId: 'u' },
    { kind: 'message', message: { role: 'toolResult', content: link } },
    say(bad.map(p => `![bad](${p})`).join('\n')), say(`\\${link}\n[ordinary](${ref})\n\`\`\`md\n${link}\n\`\`\``),
    say('x'.repeat(16000) + link), say(link), { kind: 'rewind', to: 7 });
  const rows = history(root, 'demo');
  assert.equal(rows.length, 5);
  assert.ok(rows.every(m => !m.images && !m.proofs));
  for (const path of [ref, ...bad]) assert.equal(historyImage(root, { id: 'demo' }, path), undefined, path);
});

test('proof reads reject links, stale absolute folders, invalid bytes and oversized images', t => {
  const { root, dir, log } = fixture(t);
  const outside = join(root, 'outside.png');
  writeFileSync(outside, png);
  linkSync(outside, join(dir, 'hard.png'));
  symlinkSync(outside, join(dir, 'link.png'));
  writeFileSync(join(dir, 'fake.png'), 'GIF89a');
  writeFileSync(join(dir, 'stale.png'), png);
  writeFileSync(join(dir, 'big.png'), png);
  truncateSync(join(dir, 'big.png'), 8 * 1024 * 1024 + 1);
  const names = ['link', 'hard', 'fake', 'big', 'missing'];
  log('demo', say(names.map(n => `![](.internal/${n}.png)`).join(' ') + ` ![](${dir.replace('2026-', '2025-')}/stale.png)`),
    say('![](.internal/outside.png)'.repeat(33)));
  const rows = history(root, 'demo');
  assert.equal(rows[0].images.length, 6);
  assert.equal(rows[1].images.length, 32);
  for (const ref of rows[0].images) assert.equal(historyImage(root, { id: 'demo' }, ref), undefined, ref);
  rmSync(dir, { recursive: true });
  symlinkSync(root, dir);
  assert.equal(historyImage(root, { id: 'demo' }, '.internal/outside.png'), undefined);
});
