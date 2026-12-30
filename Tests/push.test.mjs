// Optional alerts: what the watcher makes of a made-up state.db, and what a stand-in for Apple's server on loopback gets to
// see. No real key, token, login agent, Keychain or Aside data.
import test from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync, spawn } from 'node:child_process';
import { generateKeyPairSync, randomBytes, randomUUID, verify } from 'node:crypto';
import { createServer } from 'node:http2';
import { closeSync, constants, openSync } from 'node:fs';
import { copyFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, statSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import { identity, invite, serve } from '../Mac/bridge.mjs';
import { add, load, remove, removeAll, update } from '../Mac/devices.mjs';
import { askTest, conversation, EVENTS, info, message, pause, resolve, sender, signer, subscribe, syncWatcher, unsubscribe, verdict, wanted } from '../Mac/push.mjs';
import { blank, dispatch, enqueue, look, observe, open, run, stands } from '../Mac/watch.mjs';

const hex = n => randomBytes(n).toString('hex'), TOPIC = 'com.example.farside';
const { privateKey, publicKey } = generateKeyPairSync('ec', { namedCurve:'prime256v1' });
const PEM = privateKey.export({ type:'pkcs8', format:'pem' });
const jobs = () => { const j = { on:false, starts:0, start:() => { j.on = true; j.starts++; return true; }, stop:() => { j.on = false; }, installed:() => j.on }; return j; };
const wish = more => ({ token:hex(32), topic:TOPIC, environment:'sandbox', route:hex(16), secret:hex(32), events:{}, ...more });

// A Mac with devices and, unless told otherwise, alerts set up.
function mac(t, names = ['phone'], topics = { [TOPIC]:['sandbox'] }) {
  const dir = mkdtempSync(join(tmpdir(), 'sidecar-push-')), file = join(dir, 'pairing.json'), root = join(dir, 'aside');
  t.after(() => rmSync(dir, { recursive:true, force:true }));
  mkdirSync(root);
  writeFileSync(file, JSON.stringify({ hosts:[], pin:'p', account:'me', devices:[] }));
  for (const name of names) update(file, s => { add(s, 'token ' + name, name, randomUUID()); });
  if (topics) { writeFileSync(join(dir, 'push.json'), JSON.stringify({ team:'TEAM000001', key:'KEY0000001', topics })); writeFileSync(join(dir, 'SidecarPush'), ''); }
  const id = name => load(file).devices.find(d => d.name === name)?.id;
  return { dir, file, root, id };
}

// Aside's tables, as far as the watcher reads them.
function aside(t, root) {
  const db = new DatabaseSync(join(root, 'state.db'));
  t.after(() => { try { db.close(); } catch { /* closed */ } });
  db.exec(`PRAGMA journal_mode = WAL; CREATE TABLE sessions (id TEXT PRIMARY KEY, title TEXT, status TEXT DEFAULT 'idle', incognito INTEGER DEFAULT 0, ephemeral INTEGER DEFAULT 0,
      archived_at INTEGER, parent_id TEXT, trigger TEXT, suspension TEXT);
    CREATE TABLE session_turns (id INTEGER PRIMARY KEY AUTOINCREMENT, session_id TEXT, turn_id TEXT, user_message TEXT DEFAULT 'SECRET PROMPT', finished_at INTEGER, aborted_at INTEGER, abort_reason TEXT);`);
  const api = {
    db,
    session:(id, more = {}) => { const s = { title:'SECRET TITLE', status:'idle', type:'user', ...more };
      db.prepare('INSERT INTO sessions (id,title,status,incognito,ephemeral,archived_at,parent_id,trigger) VALUES (?,?,?,?,?,?,?,?)')
        .run(id, s.title, s.status, s.incognito ?? 0, s.ephemeral ?? 0, s.archived ?? null, s.parent ?? null, JSON.stringify({ type:s.type })); },
    status:(id, status) => db.prepare('UPDATE sessions SET status = ? WHERE id = ?').run(status, id),
    start:session => { api.status(session, 'running'); return Number(db.prepare('INSERT INTO session_turns (session_id,turn_id) VALUES (?,?)').run(session, randomUUID()).lastInsertRowid); },
    end:(turn, how = 'done', at = Date.now()) => {
      const sec = Math.floor(at / 1000), { session_id } = db.prepare('SELECT session_id FROM session_turns WHERE id = ?').get(turn);
      if (how === 'done') db.prepare('UPDATE session_turns SET finished_at = ? WHERE id = ?').run(sec, turn);
      else db.prepare('UPDATE session_turns SET finished_at = ?, aborted_at = ?, abort_reason = ? WHERE id = ?').run(sec, sec, JSON.stringify({ kind:how, error:'SECRET ERROR' }), turn);
      api.status(session_id, how === 'done' ? 'idle' : how === 'error' ? 'errored' : 'interrupted');
    },
    turn:(session, how, at) => { const t = api.start(session); api.end(t, how, at); return t; },
    ask:(id, kind, request = { questions:[{ question:'SECRET QUESTION' }] }, more = {}) =>
      db.prepare("UPDATE sessions SET status = 'suspended', suspension = ? WHERE id = ?").run(JSON.stringify({ kind, request, ...more }), id),
    answer:id => db.prepare("UPDATE sessions SET status = 'running', suspension = NULL WHERE id = ?").run(id),
  };
  return api;
}

// Apple's stand-in. `reply(request)` picks the answer.
async function apple(t, reply = () => ({ status:200 })) {
  const got = [], server = createServer();
  server.on('stream', (stream, headers) => {
    let body = '';
    stream.setEncoding('utf8').on('data', d => { body += d; }).on('end', () => {
      const r = { headers, body:JSON.parse(body), raw:body, token:headers[':path'].split('/').at(-1) };
      got.push(r);
      const { status, reason, timestamp, wait } = reply(r, got.length);
      stream.respond({ ':status':status, ...wait && { 'retry-after':String(wait) } });
      stream.end(reason ? JSON.stringify({ reason, ...timestamp && { timestamp } }) : '');
    });
  });
  await new Promise(r => server.listen(0, '127.0.0.1', r));
  const url = 'http://127.0.0.1:' + server.address().port, token = signer(PEM, 'TEAM000001', 'KEY0000001'), apns = sender(token, { sandbox:url, production:url });
  t.after(() => { apns.close(); server.close(); });
  return { got, apns, url, server };
}
const told = got => got.map(g => g.body.aps.alert.body);
const TEXT = Object.fromEntries(Object.entries(EVENTS).map(([k, v]) => [k, v[1]]));

// Looks and sends, as the watcher does.
function watcher(m) {
  const w = { state:blank('me'), again:{}, look:now => look(m.file, m.root, w.state, w.again, now), send:(apns, now) => dispatch(m.file, w.state, w.again.db, apns, now),
    both:async (apns, now) => { w.look(now); await w.send(apns, now); } };
  return w;
}

test('each kind of end and request gets its one alert, and nothing else does', async t => {
  const m = mac(t), a = aside(t, m.root), { got, apns } = await apple(t), w = watcher(m), device = m.id('phone');
  subscribe(m.file, device, wish({ events:{ routineDone:true } }), jobs(), Date.now() - 60_000);
  for (const id of ['done', 'fail', 'stop', 'ask', 'approve', 'confirm', 'form', 'quiet', 'odd']) a.session(id);
  a.session('temp', { ephemeral:1 }); a.session('private', { incognito:1 }); a.session('old', { archived:5 }); a.session('chat', { type:'channel' });
  a.session('routine', { type:'standalone-routine' }); a.session('run', { type:'routine', parent:'routine' }); a.session('badrun', { type:'routine', parent:'routine' });
  a.session('kid', { type:'subagent', parent:'done' }); a.session('side', { type:'sidechat', parent:'done' });
  a.turn('done'); // history
  w.look();
  assert.deepEqual([w.state.queue, w.state.turn], [[], 1], 'what was there before says nothing');

  a.turn('done'); a.turn('fail', 'error'); a.turn('stop', 'aborted-by-user'); a.turn('run'); a.turn('badrun', 'error');
  for (const id of ['temp', 'private', 'old', 'kid', 'side', 'chat']) { a.turn(id); a.turn(id, 'error'); }
  a.ask('ask', 'ask-user-question'); a.ask('approve', 'approval'); a.ask('confirm', 'action-confirmation'); a.ask('form', 'secure-form', { fields:['SECRET FIELD'] });
  a.ask('odd', 'something-new');
  a.db.exec("UPDATE sessions SET title = 'SECRET RENAMED' WHERE id = 'quiet'");
  await w.both(apns);
  assert.deepEqual(told(got).sort(), [TEXT.done, TEXT.failed, TEXT.routineDone, TEXT.routineFailed, TEXT.question, TEXT.approval, TEXT.approval, TEXT.handoff].sort());
  got.length = 0;
  await w.both(apns); a.db.exec("UPDATE sessions SET title = 'x' WHERE id = 'quiet'"); await w.both(apns);
  assert.deepEqual(got, [], 'each once');
});

test('Apple sees fixed words and random-looking values, never a title, name, prompt, path or ID', async t => {
  const m = mac(t), a = aside(t, m.root), { got, apns } = await apple(t), w = watcher(m), mine = wish(), device = m.id('phone');
  subscribe(m.file, device, mine, jobs(), Date.now() - 60_000);
  a.session('session-id-1'); w.look(); a.turn('session-id-1'); a.ask('session-id-1', 'ask-user-question'); a.answer('session-id-1'); a.status('session-id-1', 'idle');
  await w.both(apns);
  const [{ headers, body, raw }] = got;
  assert.deepEqual(body, { aps:{ alert:{ title:'Farside', body:TEXT.done }, sound:'default', 'thread-id':conversation(mine.secret, 'session-id-1') },
    farside:{ route:mine.route, conversation:conversation(mine.secret, 'session-id-1') } });
  const { authorization, ...open } = headers;
  assert.deepEqual([open['apns-topic'], open['apns-push-type'], open['apns-priority'], open[':path']], [TOPIC, 'alert', '10', '/3/device/' + mine.token]);
  const left = Number(open['apns-expiration']) - Date.now() / 1000;
  assert.ok(left > 0 && left <= 3601 && Buffer.byteLength(open['apns-collapse-id']) <= 64);
  for (const secret of ['SECRET', 'session-id-1', mine.secret, 'phone', device]) assert.ok(!raw.includes(secret) && !JSON.stringify(open).includes(secret), secret);
  // Another device's values for the same session can't be matched with these.
  assert.notEqual(conversation(hex(32), 'session-id-1'), body.farside.conversation);
  // Nor does what stays on this Mac hold any words of a session, and only you can read it.
  assert.ok(!JSON.stringify(w.state).includes('SECRET'));
  for (const f of ['pairing.json', 'pairing.json.lock']) assert.equal(statSync(join(m.dir, f)).mode & 0o077, 0);
  // The provider token is what Apple asks for, and is made again only when it is old.
  const [head, claims, signature] = authorization.replace('bearer ', '').split('.'), read = s => JSON.parse(Buffer.from(s, 'base64url'));
  assert.deepEqual([read(head), read(claims).iss], [{ alg:'ES256', kid:'KEY0000001' }, 'TEAM000001']);
  assert.ok(verify('sha256', Buffer.from(head + '.' + claims), { key:publicKey, dsaEncoding:'ieee-p1363' }, Buffer.from(signature, 'base64url')));
  const sign = signer(PEM, 'TEAM000001', 'KEY0000001'), at = 1e12, first = sign(at);
  assert.deepEqual([sign(at + 49 * 60_000) === first, sign(at + 51 * 60_000) === first, signer(PEM, 'T', 'K')(at) === signer(PEM, 'T', 'K')(at + 1, true)], [true, false, false]);
  assert.throws(() => signer(generateKeyPairSync('rsa', { modulusLength:2048 }).privateKey.export({ type:'pkcs8', format:'pem' }), 'T', 'K'));
});

test('two devices each get what they chose, from when they turned it on', async t => {
  const m = mac(t, ['phone', 'pad']), a = aside(t, m.root), { got, apns } = await apple(t), w = watcher(m), [p, q] = [wish({ events:{ done:false } }), wish({ events:{ question:false } })], j = jobs();
  const start = Date.now() - 5000;
  subscribe(m.file, m.id('phone'), p, j, start);
  a.session('s'); a.session('r'); w.look();
  a.turn('s', 'done', start - 60_000); a.ask('r', 'ask-user-question');
  await w.both(apns);
  assert.deepEqual(got.map(g => [g.token, g.body.aps.alert.body]), [[p.token, TEXT.question]]);
  got.length = 0;
  // An end just before the pad turned it on, noticed just after.
  a.session('t'); a.turn('t', 'error', Date.now() - 4000);
  subscribe(m.file, m.id('pad'), q, j, Date.now() - 1500);
  await w.both(apns);
  assert.deepEqual(got.map(g => g.token), [p.token], 'turning it on tells nothing old');
  got.length = 0;
  a.answer('r'); a.status('r', 'idle'); a.turn('s'); a.turn('r', 'error'); await w.both(apns);
  assert.deepEqual(got.map(g => [g.token, g.body.aps.alert.body]).sort(), [[p.token, TEXT.failed], [q.token, TEXT.failed], [q.token, TEXT.done]].sort());
  assert.equal(j.starts, 1);
  // Only its own: turning one off, or signing it out, leaves the other.
  unsubscribe(m.file, m.id('phone'), j);
  assert.deepEqual([info(m.file, m.id('phone')).on, info(m.file, m.id('pad')).on, j.on], [false, true, true]);
  remove(m.file, m.id('pad'));
  syncWatcher(m.file, j);
  assert.equal(j.on, false, 'nobody left: no watcher');
});

test('a device signed out, turned off or changed takes back what is on its way', async t => {
  for (const [what, change] of Object.entries({
    'signed out':(m, id) => remove(m.file, id), 'all signed out':m => removeAll(m.file), 'turned off':(m, id) => unsubscribe(m.file, id, jobs()),
    'another account':m => update(m.file, s => { s.account = 'someone else'; s.devices = []; }), 'account only':m => update(m.file, s => { s.account = 'someone else'; }),
    'paired again':m => update(m.file, s => { add(s, 'new', 'phone', s.devices[0].phone); }), 'that kind off':(m, id) => subscribe(m.file, id, { ...m.wish, events:{ done:false } }, jobs()),
    'a new secret':(m, id) => subscribe(m.file, id, wish(), jobs()) })) {
    const m = mac(t), a = aside(t, m.root), { got, apns } = await apple(t), w = watcher(m), id = m.id('phone');
    m.wish = wish(); subscribe(m.file, id, m.wish, jobs(), Date.now() - 60_000);
    a.session('s'); w.look(); a.turn('s'); w.look();
    assert.equal(w.state.queue.length, 1, what);
    change(m, id);
    await w.send(apns);
    assert.deepEqual([got.length, w.state.queue.length], [0, 0], what);
  }
});

test('questions: again after an answer, by their own ID, for the parent, and never once answered', async t => {
  const m = mac(t), a = aside(t, m.root), { got, apns } = await apple(t), w = watcher(m), mine = wish();
  subscribe(m.file, m.id('phone'), mine, jobs(), Date.now() - 60_000);
  a.session('s'); a.session('kid', { type:'subagent', parent:'s' }); a.session('grandkid', { type:'subagent', parent:'kid' }); w.look();
  const q = { questions:[{ question:'SECRET' }] }, tick = async () => { got.length = 0; await w.both(apns); return told(got); };
  a.ask('s', 'ask-user-question', q); assert.deepEqual(await tick(), [TEXT.question]);
  a.db.exec("UPDATE sessions SET title = 'again' WHERE id = 's'"); assert.deepEqual(await tick(), [], 'still the same one');
  // Another request while the status never changed.
  a.ask('s', 'ask-user-question', q, { id:'req-1' }); assert.deepEqual(await tick(), [TEXT.question]);
  a.ask('s', 'ask-user-question', q, { id:'req-2' }); assert.deepEqual(await tick(), [TEXT.question], 'a new ID is a new question');
  a.ask('s', 'ask-user-question', q, { id:'req-2', response:{} }); assert.deepEqual(await tick(), [], 'answered');
  // The same words after an answer.
  a.answer('s'); await tick(); a.ask('s', 'ask-user-question', q, { id:'req-2' }); assert.deepEqual(await tick(), [TEXT.question]);
  // Answered on the Mac before the alert went out.
  a.answer('s'); w.look(); a.ask('s', 'approval', q); w.look(); a.answer('s'); got.length = 0; await w.send(apns);
  assert.deepEqual([got.length, w.state.queue.length], [0, 0], 'stale');
  // A subagent of a subagent asks: you are led to the session you know, once, and its own request comes first.
  a.ask('grandkid', 'secure-form'); a.ask('kid', 'approval'); await tick();
  assert.deepEqual([got.length, got[0].body.farside.conversation], [1, conversation(mine.secret, 's')]);
  a.ask('s', 'ask-user-question', q, { id:'own' }); assert.deepEqual(await tick(), [TEXT.question]);
  a.db.exec("UPDATE sessions SET incognito = 1 WHERE id = 's'"); a.answer('kid'); a.ask('kid', 'approval', { x:1 }); assert.deepEqual(await tick(), [], 'a private parent');
});

test('fast, long, continued and late turns; sleep, restart and a restored database', async t => {
  const m = mac(t), a = aside(t, m.root), { got, apns } = await apple(t), mine = wish();
  let w = watcher(m);
  subscribe(m.file, m.id('phone'), mine, jobs(), Date.now() - 3600_000);
  const tick = async now => { got.length = 0; await w.both(apns, now); return told(got); };
  a.session('s'); a.session('long'); a.session('other');
  const long = a.start('long'); w.look();
  // Three sessions' turns start and end between two looks; one session goes straight on.
  a.turn('s'); a.turn('other', 'error'); a.turn('s'); assert.deepEqual((await tick()).sort(), [TEXT.done, TEXT.failed].sort(), 'two ends of one session are one alert');
  // A queued message starts the next turn at once: not finished.
  a.turn('s'); const next = a.start('s'); assert.deepEqual(await tick(), []); a.end(next); assert.deepEqual(await tick(), [TEXT.done]);
  // The turn's row is written a moment before the session's status.
  const soon = a.start('s'); a.end(soon); a.status('s', 'running'); assert.deepEqual(await tick(), []); assert.equal(w.state.queue.length, 1); a.status('s', 'idle'); assert.deepEqual(await tick(), [TEXT.done]);
  // Restarted in between: the state goes on, nothing is told twice.
  a.turn('other'); w.look(); w = { ...watcher(m), state:JSON.parse(JSON.stringify(w.state)) };
  w.look = now => look(m.file, m.root, w.state, w.again, now); w.send = (x, now) => dispatch(m.file, w.state, w.again.db, x, now); w.both = async (x, now) => { w.look(now); await w.send(x, now); };
  assert.deepEqual(await tick(), [TEXT.done]); assert.deepEqual(await tick(), []);
  // One that ran for a long time, past many others.
  for (let i = 0; i < 30; i++) a.turn('s'); await tick(); a.end(long); assert.deepEqual(await tick(), [TEXT.done]);
  // The Mac slept: what ended hours ago isn't news. A question still open is.
  a.turn('s', 'done', Date.now() - 3 * 3600_000); a.ask('other', 'approval'); assert.deepEqual(await tick(), [TEXT.approval]);
  // Hundreds at once.
  for (let i = 0; i < 700; i++) a.turn('s'); assert.ok((await tick()).length <= 1); assert.ok(w.state.seen.length <= 500 && w.state.queue.length <= 100);
  // An older copy of the database came back.
  a.db.exec('DELETE FROM session_turns WHERE id > 5'); a.db.exec("DELETE FROM sqlite_sequence"); assert.deepEqual(await tick(), []); a.turn('s'); assert.deepEqual(await tick(), [TEXT.done]);
  // Out of order: an earlier turn's end arrives after a later one's.
  const one = a.start('s'), two = a.start('s'); a.end(two); assert.deepEqual(await tick(), [TEXT.done]); a.end(one); assert.deepEqual(await tick(), []);
});

test('Apple\'s answers: a dead token goes, a wrong key is said, the rest is tried again', async t => {
  assert.deepEqual([[200], [410, 'Unregistered'], [400, 'BadDeviceToken'], [400, 'PayloadEmpty'], [403, 'InvalidProviderToken'], [429], [500], [503], [0], [413]]
    .map(([status, reason]) => verdict({ status, reason })), ['sent', 'gone', 'gone', 'drop', 'setup', 'later', 'later', 'later', 'later', 'drop']);
  assert.ok([0, 1, 5, 50].every(n => pause(n) >= 4000 && pause(n) <= 18 * 60_000) && pause(0, 120, 0.5) === 120_000, 'Apple\'s own wait counts');

  const m = mac(t, ['phone', 'pad']), a = aside(t, m.root), answers = {}, { got, apns } = await apple(t, r => answers[r.token] ?? { status:200 }), w = watcher(m), p = wish(), q = wish(), at = Date.now() - 60_000;
  subscribe(m.file, m.id('phone'), p, jobs(), at); subscribe(m.file, m.id('pad'), q, jobs(), at);
  a.session('s'); w.look();
  const tick = async now => { got.length = 0; await w.both(apns, now); return got.map(g => g.token === p.token ? 'phone' : 'pad').sort(); };
  // Throttled: that device waits, the other doesn't.
  answers[p.token] = { status:429, reason:'TooManyRequests', wait:30 }; a.turn('s');
  assert.deepEqual([await tick(), await tick()], [['pad', 'phone'], []]);
  delete answers[p.token]; assert.deepEqual(await tick(Date.now() + 40_000), ['phone'], 'later, once');
  // A server error, then the alert is out of date before it works again.
  answers[q.token] = answers[p.token] = { status:500 }; a.turn('s'); await tick(); delete answers[q.token]; delete answers[p.token];
  assert.deepEqual([await tick(Date.now() + 11 * 60_000), w.state.queue.length], [[], 0], 'never old news');
  // A token Apple calls dead goes. One registered since stays.
  answers[p.token] = { status:410, reason:'Unregistered', timestamp:at - 1000 }; a.turn('s'); await tick();
  assert.ok(info(m.file, m.id('phone')).on, 'registered after Apple saw it die');
  answers[p.token] = { status:410, reason:'Unregistered', timestamp:Date.now() }; a.turn('s'); await tick();
  assert.deepEqual([info(m.file, m.id('phone')).on, info(m.file, m.id('pad')).on], [false, true]);
  // The key is wrong: said, and Apple is left alone.
  answers[q.token] = { status:403, reason:'InvalidProviderToken' }; a.turn('s'); await tick(); a.turn('s'); assert.deepEqual([await tick(), Object.keys(w.state.refused)], [[], [TOPIC + ' sandbox']]);
  delete answers[q.token]; a.turn('s', 'done', Date.now() + 16 * 60_000); await tick(Date.now() + 16 * 60_000); assert.deepEqual(w.state.refused, {});
});

test('a slow answer never touches a registration made meanwhile', async t => {
  const m = mac(t), a = aside(t, m.root), id = m.id('phone'), old = wish(), fresh = { ...old, token:hex(32) }, w = watcher(m);
  subscribe(m.file, id, old, jobs(), Date.now() - 60_000);
  const before = load(m.file).devices[0].push.since;
  a.session('s'); w.look(); a.turn('s'); w.look();
  await w.send({ send:async () => { subscribe(m.file, id, fresh, jobs()); return { status:410, reason:'Unregistered', since:Date.now() + 1000 }; } });
  assert.equal(load(m.file).devices[0].push.token, fresh.token);
  assert.equal(load(m.file).devices[0].push.since, before, 'a new token keeps where it was');
});

test('sandbox and production are Apple\'s two servers, one connection each, and time out on their own', async t => {
  const one = await apple(t), two = await apple(t), apns = sender(signer(PEM, 'T', 'K'), { sandbox:one.url, production:two.url });
  t.after(apns.close);
  const push = wish(), event = { id:'e', kind:'done', session:'s', expires:Date.now() + 60_000 };
  await apns.send('sandbox', message(push, event)); await apns.send('production', message(push, event)); await apns.send('production', message(push, event));
  assert.deepEqual([one.got.length, two.got.length], [1, 2]);
  const text = readFileSync('Mac/push.mjs', 'utf8');
  assert.deepEqual(text.match(/https:\/\/[\w.]+/g), ['https://api.sandbox.push.apple.com', 'https://api.push.apple.com'], 'no other server');
  assert.deepEqual(await sender(signer(PEM, 'T', 'K'), { sandbox:'http://127.0.0.1:9' }).send('sandbox', message(push, event)), { status:0 });
  // Said once more with a new provider token when Apple calls the old one expired.
  let n = 0;
  const late = await apple(t, () => n++ ? { status:200 } : { status:403, reason:'ExpiredProviderToken' });
  assert.equal((await late.apns.send('sandbox', message(push, event))).status, 200);
});

test('a phone sets only its own, for the builds this Mac is set up for, and a Mac without a key says so', async t => {
  const bare = mac(t, ['phone'], null), j = jobs();
  assert.deepEqual(info(bare.file, bare.id('phone')), { configured:false, topics:{}, on:false, events:undefined, environment:undefined, at:undefined, problem:undefined, last:undefined });
  assert.throws(() => subscribe(bare.file, bare.id('phone'), wish(), j), /Notifications\.command/);
  assert.equal(j.starts, 0);
  const m = mac(t), id = m.id('phone');
  for (const bad of [undefined, {}, wish({ token:'xyz' }), wish({ token:'a'.repeat(63) }), wish({ route:'../x' }), wish({ secret:'' }), wish({ topic:'com.other.app' }), wish({ topic:'__proto__' }),
      wish({ environment:'production' }), wish({ events:{ everything:true } }), wish({ events:{ done:'yes' } }), wish({ events:null })]) assert.throws(() => subscribe(m.file, id, bad, j));
  assert.equal(j.starts, 0);
  assert.throws(() => subscribe(m.file, 'nobody', wish(), j), /no longer paired/);
  const on = subscribe(m.file, id, wish(), j);
  assert.deepEqual(on.events, { approval:true, question:true, handoff:true, done:true, failed:true, routineFailed:true, routineDone:false });
  assert.ok(!/token|secret|route/.test(JSON.stringify(on)), 'an answer never repeats them');
  assert.throws(() => subscribe(m.file, id, wish(), { ...jobs(), start:() => false }) , /didn’t start/);
  assert.equal(info(m.file, id, Date.now() + 200_000).problem, 'stopped');
  writeFileSync(join(m.dir, 'push-state.json'), JSON.stringify({ alive:Date.now(), problem:'schema' }));
  assert.equal(info(m.file, id).problem, 'schema');
});

test('a start that failed leaves nothing behind, so the next try starts again', t => {
  const m = mac(t), id = m.id('phone'), j = { on:false, starts:0, ok:false, start:() => { j.on = true; j.starts++; return j.ok; }, stop:() => { j.on = false; }, installed:() => j.on };
  assert.throws(() => subscribe(m.file, id, wish(), j), /didn’t start/);
  assert.equal(j.on, false, 'the plist of a job that never ran is taken away');
  j.ok = true; assert.equal(subscribe(m.file, id, wish(), j).on, true);
  assert.deepEqual([j.starts, j.on], [2, true], 'asked again, and now it runs');
});

test('over the helper: signed in, one device each, with a nonce, and a tapped alert finds only an open session', async t => {
  const m = mac(t, []), pem = identity(['127.0.0.1']), j = jobs(), hosts = ['127.0.0.1'];
  const { request } = await import('node:https');
  const server = await serve(pem, [{ host:hosts[0], port:0 }], m.file, async ({ action }) => { assert.equal(action, 'openable'); return [{ id:'s', routine:false }, { id:'run', routine:true }]; }, 5000, undefined, j);
  t.after(server.close);
  const call = (path, secret, input) => new Promise((ok, no) => { const r = request({ host:hosts[0], port:server.servers[0].address().port, method:'POST', path, ca:pem, agent:false,
    headers:{ 'Content-Type':'application/json', Authorization:'Bearer ' + secret } }, async res => ok({ status:res.statusCode, data:JSON.parse(Buffer.concat(await res.toArray())) })); r.on('error', no).end(JSON.stringify(input)); });
  const pair = async () => (await call('/pair', invite(m.file, hosts, 'p', 'me').code, {})).data.access, one = await pair(), two = await pair(), mine = wish();
  const act = (token, action, more = {}) => call('/chat', token, { action, nonce:randomUUID(), ...more });
  assert.equal((await call('/chat', 'wrong', { action:'pushInfo' })).status, 401);
  assert.equal((await call('/chat', one, { action:'pushSet', push:mine })).status, 400, 'a change needs a nonce');
  assert.equal((await act(one, 'pushSet', { push:mine, id:load(m.file).devices[1].id })).data.on, true);
  assert.deepEqual(load(m.file).devices.map(d => !!d.push), [true, false], 'never for another device');
  assert.deepEqual([(await act(two, 'pushInfo')).data.on, (await act(two, 'pushTest')).status], [false, 422]);
  assert.deepEqual((await act(one, 'pushOpen', { path:conversation(mine.secret, 'run') })).data, { id:'run', routine:true });
  for (const [token, path] of [[one, conversation(mine.secret, 'deleted')], [one, 'https://evil.example/'], [one, undefined], [two, conversation(mine.secret, 's')]])
    assert.equal((await act(token, 'pushOpen', { path })).status, 422);
  assert.equal((await act(one, 'openable')).status, 400, 'only a tapped alert may ask which sessions are open');
  assert.equal((await act(two, 'pushOff')).data.on, false);
  assert.equal(load(m.file).devices.filter(d => d.push).length, 1, 'turning off what is off changes nobody else');
  assert.deepEqual([(await act(one, 'pushOff')).data.on, j.on], [false, false]);
  assert.throws(() => resolve(m.file, load(m.file).devices[0].id, conversation(mine.secret, 's'), [{ id:'s' }]), /no longer available/);
});

test('a test alert says what Apple said, and never that it arrived', async t => {
  const m = mac(t), a = aside(t, m.root), id = m.id('phone'), answers = [{ status:200 }, { status:403, reason:'InvalidProviderToken' }], { got, apns } = await apple(t, () => answers.shift()), w = watcher(m);
  assert.throws(() => askTest(m.file, id), /first/);
  const mine = wish(); subscribe(m.file, id, mine, jobs()); a.session('s'); w.look();
  askTest(m.file, id); assert.throws(() => askTest(m.file, id), /half a minute/);
  await w.both(apns); await w.both(apns);
  assert.deepEqual([got.length, got[0].body.aps.alert.body, got[0].body.farside.conversation, info(m.file, id).last.status], [1, 'This is a test from your Mac.', undefined, 'accepted']);
  assert.throws(() => askTest(m.file, id), /half a minute/, 'also once it was sent');
  subscribe(m.file, id, mine, jobs()); assert.throws(() => askTest(m.file, id), /half a minute/, 'and after signing up again');
  unsubscribe(m.file, id, jobs()); subscribe(m.file, id, mine, jobs()); assert.throws(() => askTest(m.file, id), /half a minute/, 'and after turning alerts off and on');
  askTest(m.file, id, Date.now() + 31_000); update(m.file, s => { s.devices[0].push.test.at = Date.now(); }); await w.both(apns);
  writeFileSync(join(m.dir, 'push-state.json'), JSON.stringify({ ...w.state, alive:Date.now() }));
  assert.deepEqual([info(m.file, id).last.status, info(m.file, id).problem], ['refused', 'key']);
});

test('the watcher runs only while it is wanted, waits out trouble, and stops for another account', async t => {
  const m = mac(t), a = aside(t, m.root), { got, apns } = await apple(t), id = m.id('phone');
  const go = (rounds, more = {}) => run(m.file, { apns, rootOf:() => m.root, account:async () => ({ id:0, identity:'me' }), wait:async () => {}, rounds, ...more });
  const state = () => JSON.parse(readFileSync(join(m.dir, 'push-state.json'), 'utf8'));
  await go(5);
  assert.ok(!existsSync(join(m.dir, 'push-state.json')), 'nobody asked: it ends at once');
  subscribe(m.file, id, wish(), jobs(), Date.now() - 60_000);
  a.session('s'); a.turn('s'); await go(1);
  assert.equal(statSync(join(m.dir, 'push-state.json')).mode & 0o777, 0o600);
  a.turn('s'); await go(2); await go(2);
  assert.deepEqual(told(got), [TEXT.done], 'over restarts, once');
  // The database is locked for a moment.
  a.turn('s'); a.db.exec('PRAGMA locking_mode = EXCLUSIVE; BEGIN EXCLUSIVE'); await go(1); a.db.exec('COMMIT; PRAGMA locking_mode = NORMAL'); a.db.exec('SELECT 1 FROM sessions'); await go(1);
  assert.equal(got.length, 2);
  await go(1, { account:async () => { throw new Error('SECRET'); } });
  assert.deepEqual([state().problem, JSON.stringify(state()).includes('SECRET')], ['aside', false]);
  // Aside is back: nothing left to say. While it was away it wasn't asked at every look.
  await go(1); assert.equal(state().problem, undefined);
  // Started again, as after a new key: an old refusal doesn't count.
  writeFileSync(join(m.dir, 'push-state.json'), JSON.stringify({ ...state(), refused:{ x:Date.now() + 60_000 } })); await go(1); assert.equal(state().refused, undefined);
  let asked = 0; await go(5, { account:async () => { asked++; throw new Error(); } }); assert.equal(asked, 1);
  await go(1);
  // Someone else signed in to Aside.
  a.turn('s'); await go(1, { account:async () => ({ id:1, identity:'someone else' }) });
  assert.deepEqual([got.length, state().problem, state().queue], [2, 'account', []]);
  await go(1); assert.equal(got.length, 2, 'back: what happened meanwhile stays quiet'); assert.equal(state().problem, undefined);
});

test('an Aside that keeps its sessions differently gets no guesses', async t => {
  const m = mac(t); subscribe(m.file, m.id('phone'), wish(), jobs());
  const db = new DatabaseSync(join(m.root, 'state.db')); db.exec('CREATE TABLE sessions (id TEXT, status TEXT); CREATE TABLE session_turns (id INTEGER)'); db.close();
  assert.equal(open(m.root), undefined);
  const w = watcher(m); w.look();
  assert.deepEqual([w.state.problem, w.state.queue], ['schema', []]);
});

test('the app: whose alert it is, when it is quiet, what each Mac knows, and what the signature allows', t => {
  const dir = mkdtempSync(join(tmpdir(), 'sidecar-pushapp-')), binary = join(dir, 'push');
  t.after(() => rmSync(dir, { recursive:true }));
  execFileSync('swiftc', ['iOS/API.swift', 'iOS/Macs.swift', 'iOS/Reach.swift', 'iOS/Projects.swift', 'iOS/Push.swift', 'Tests/PushClient.swift', '-o', binary], { stdio:['ignore', 'ignore', 'inherit'] });
  // Small programs, signed here without an identity.
  const signed = (name, value, arch = ['-target', 'arm64-apple-macos14']) => {
    const program = join(dir, name), rights = join(dir, name + '.plist');
    writeFileSync(join(dir, 'main.swift'), 'print(1)'); execFileSync('swiftc', [...arch, join(dir, 'main.swift'), '-o', program]);
    writeFileSync(rights, `<?xml version="1.0"?><plist version="1.0"><dict>${value ? `<key>aps-environment</key><string>${value}</string>` : '<key>get-task-allow</key><true/>'}</dict></plist>`);
    execFileSync('codesign', ['-f', '-s', '-', '--entitlements', rights, program], { stdio:'ignore' });
    return program;
  };
  const sandbox = signed('sandbox', 'development'), production = signed('production', 'production'), without = signed('without'), intel = signed('intel', 'production', ['-target', 'x86_64-apple-macos14']);
  const bare = join(dir, 'bare'), both = join(dir, 'both');
  writeFileSync(bare, readFileSync(without)); execFileSync('codesign', ['--remove-signature', bare]);
  execFileSync('lipo', ['-create', intel, sandbox, '-output', both]);
  const secret = hex(32);
  assert.match(execFileSync(binary, [secret, 'session-é-1', conversation(secret, 'session-é-1'), sandbox, production, without, bare, both], { encoding:'utf8' }), /ok/);
});

test('the default build has no right to push; only the Push configuration asks for it', () => {
  const project = JSON.parse(execFileSync('plutil', ['-convert', 'json', '-o', '-', 'Farside.xcodeproj/project.pbxproj'], { encoding:'utf8', maxBuffer:1e8 }));
  const configs = Object.values(project.objects).filter(o => o.isa === 'XCBuildConfiguration');
  assert.deepEqual(configs.filter(c => c.buildSettings.CODE_SIGN_ENTITLEMENTS).map(c => [c.name, c.buildSettings.CODE_SIGN_ENTITLEMENTS]), [['Push', 'iOS/Push.entitlements']]);
  assert.ok(!JSON.stringify(configs).match(/DEVELOPMENT_TEAM":"[A-Z0-9]{10}"/), 'nobody\'s team');
  assert.ok(!/remote-notification|UIBackgroundModes/.test(readFileSync('iOS/Info.plist', 'utf8')), 'visible alerts only');
  for (const f of ['Mac/refresh.mjs', 'Mac/release.mjs']) assert.ok(readFileSync(f, 'utf8').includes("'Release'"), f + ' keeps building the default');
});

test('Notifications.command keeps the key out of files and words, and "off" removes everything', { timeout:30_000 }, async t => {
  const home = mkdtempSync(join(tmpdir(), 'sidecar-setup-')), pkg = join(home, 'package'), dir = join(home, 'Library/Application Support/SidecarChat'), file = join(dir, 'pairing.json');
  t.after(() => rmSync(home, { recursive:true }));
  mkdirSync(pkg); mkdirSync(dir, { recursive:true });
  for (const f of ['aside', 'bridge', 'catalog', 'devices', 'push', 'watch', 'refresh', 'remote', 'video', 'setup']) copyFileSync(join('Mac', f + '.mjs'), join(pkg, f + '.mjs'));
  // In place of the program that uses the Keychain: it only notes that it was asked.
  writeFileSync(join(pkg, 'SidecarPush'), '#!/bin/sh\necho "$1 $(/usr/bin/wc -c | /usr/bin/tr -d \' \')" >> "$HOME/asked"\n', { mode:0o700 });
  writeFileSync(file, JSON.stringify({ hosts:['10.0.0.2'], pin:'p', account:'a', devices:[{ id:'1'.repeat(16), name:'iPhone', access:'h', seen:[] }] }));
  const key = join(home, 'AuthKey_KEY0000001.p8');
  writeFileSync(key, PEM); writeFileSync(join(home, 'rsa.p8'), generateKeyPairSync('rsa', { modulusLength:2048 }).privateKey.export({ type:'pkcs8', format:'pem' }));
  const go = (...answers) => new Promise(done => {
    const child = spawn(process.execPath, [join(pkg, 'setup.mjs'), 'notifications', ...go.mode ? [go.mode] : []], { env:{ HOME:home } });
    let out = '', seen = 0;
    const hear = d => { out += d; if (out.endsWith(': ') && out.length > seen) { seen = out.length; child.stdin.write((answers.shift() ?? '') + '\n'); } };
    child.stdout.on('data', hear); child.stderr.on('data', d => { out += d; });
    t.after(() => child.kill());
    child.on('close', code => done({ out, code }));
  });
  const settings = join(dir, 'push.json');
  assert.match((await go('')).out, /Nothing changed/);
  assert.match((await go(join(home, 'rsa.p8'))).out, /no APNs key/);
  assert.equal((await go(key, '', 'TEAM', 'com.example.farside', '')).code, 1);
  assert.ok(!existsSync(settings) && !existsSync(join(home, 'asked')));
  const { out } = await go(key, '', 'TEAM000001', 'com.example.farside', '');
  assert.match(out, /Set up\./);
  assert.deepEqual(JSON.parse(readFileSync(settings, 'utf8')), { team:'TEAM000001', key:'KEY0000001', topics:{ 'com.example.farside':['sandbox'] } });
  assert.equal(statSync(settings).mode & 0o777, 0o600);
  assert.equal(readFileSync(join(home, 'asked'), 'utf8'), `store ${PEM.length}\n`, 'through a pipe');
  const body = PEM.split('\n')[1];
  assert.ok(!out.includes(body) && !readFileSync(settings, 'utf8').includes(body));
  subscribe(file, '1'.repeat(16), wish({ topic:'com.example.farside' }), jobs());
  assert.match((await go('off')).out, /off for all devices/);
  assert.deepEqual([existsSync(settings), existsSync(join(dir, 'SidecarPush')), load(file).devices[0].push, load(file).devices.length], [false, false, undefined, 1], 'the pairing stays');
  assert.match(readFileSync(join(home, 'asked'), 'utf8'), /remove/);
  // The installed copy is gone but the key may not be: the bundled one removes it, and nothing says so unless it ran.
  assert.match((await go(key, '', 'TEAM000001', 'com.example.farside', '')).out, /Set up\./);
  rmSync(join(dir, 'SidecarPush')); rmSync(join(home, 'asked')); go.mode = 'off';
  assert.match((await go()).out, /key is gone from this Mac’s Keychain/);
  assert.equal(readFileSync(join(home, 'asked'), 'utf8'), 'remove 0\n', 'the bundled program was asked');
  rmSync(join(pkg, 'SidecarPush')); rmSync(join(home, 'asked'), { force:true });
  const none = (await go()).out;
  assert.ok(!existsSync(join(home, 'asked')) && !/is gone from/.test(none) && /Keychain/.test(none), 'no program, so no claim: ' + none);
});

test('the login agent never touches launchd, or writes its file, unless HOME is the account\'s real home', t => {
  // launchctl ignores HOME, so a fake HOME alone would reach the live job. Here launchctl is a stand-in that notes its calls.
  const home = mkdtempSync(join(tmpdir(), 'sidecar-agent-')), calls = join(home, 'calls'), stub = join(home, 'launchctl'), plist = join(home, 'Library/LaunchAgents/local.sidecar.chat.push.plist');
  t.after(() => rmSync(home, { recursive:true, force:true }));
  writeFileSync(stub, `#!/bin/sh\necho "$@" >> "${calls}"\n`, { mode:0o700 });
  mkdirSync(join(home, 'Library/LaunchAgents'), { recursive:true }); writeFileSync(plist, 'old');
  const out = execFileSync(process.execPath, ['--input-type=module', '-e', `import { agent } from ${JSON.stringify(join(process.cwd(), 'Mac/push.mjs'))};
    console.log(JSON.stringify([agent.start('/bin/sh', '/x/watch.mjs'), agent.stop() ?? null]));`], { env:{ HOME:home, PATH:process.env.PATH, FARSIDE_LAUNCHCTL:stub }, encoding:'utf8' });
  assert.deepEqual([JSON.parse(out), existsSync(calls), readFileSync(plist, 'utf8')], [[false, null], false, 'old'], 'no launchctl call, and the file was neither written nor removed');
});

test('Aside asking for an app, or for your mouse and keyboard, is a plain approval that names neither', async t => {
  const m = mac(t), a = aside(t, m.root), { got, apns } = await apple(t), w = watcher(m);
  subscribe(m.file, m.id('phone'), wish(), jobs(), Date.now() - 60_000);
  a.session('s'); w.look();
  const ask = foreground => ({ scope:{ type:'computer', actions:['click'], app:{ name:'SecretApp', bundleId:'com.example.secretapp' }, ...foreground && { foreground:true } } });
  a.ask('s', 'approval', ask(false)); await w.both(apns); await w.both(apns);
  a.ask('s', 'approval', ask(true)); await w.both(apns);
  assert.deepEqual(told(got), [TEXT.approval, TEXT.approval], 'one for each request');
  assert.ok(!/secretapp/i.test(JSON.stringify(got) + JSON.stringify(w.state)), 'neither to Apple nor in what the watcher keeps');
  a.answer('s'); got.length = 0; await w.both(apns);
  assert.deepEqual(got, [], 'control itself is no alert');
});

test('the watcher that starts is the installed one, whoever starts it, and it ends only when nobody wants it', async t => {
  const m = mac(t), id = m.id('phone'), started = [], j = { on:false, start:(program, script) => { started.push([program, script]); j.on = true; return true; }, installed:() => j.on,
    stop:() => {
      // Under the lock: a device that turns alerts on now waits, then finds the watcher gone and starts it.
      assert.throws(() => closeSync(openSync(m.file + '.lock', constants.O_RDWR | constants.O_NONBLOCK | 0x20)), { code:'EAGAIN' });
      j.on = false;
    } };
  subscribe(m.file, id, wish(), j); syncWatcher(m.file, j, true);
  // These functions run from the source folder here, as they do for Update.command and Notifications.command.
  assert.deepEqual(started, Array(2).fill([join(m.dir, 'SidecarPush'), join(m.dir, 'watch.mjs')]));
  assert.equal(wanted(m.file), true);
  unsubscribe(m.file, id, j);
  assert.deepEqual([wanted(m.file), j.on], [false, false]);
  subscribe(m.file, id, wish(), j); assert.deepEqual([j.on, started.length], [true, 3]);
  // The real program in an installed folder: it finds its files, and a clean end means launchd leaves it stopped.
  for (const f of ['aside', 'catalog', 'devices', 'push', 'video', 'watch']) copyFileSync(join('Mac', f + '.mjs'), join(m.dir, f + '.mjs'));
  const go = () => new Promise(done => {
    const child = spawn(process.execPath, [join(m.dir, 'watch.mjs'), '3'], { env:{ HOME:m.dir }, stdio:['ignore', 'pipe', 'pipe', 'pipe'] });
    let out = ''; child.stdout.on('data', d => { out += d; }); child.stderr.on('data', d => { out += d; });
    child.stdio[3].on('error', () => {}); child.stdio[3].end(PEM);
    const late = setTimeout(() => child.kill(), 5000); t.after(() => child.kill());
    child.on('close', (code, signal) => { clearTimeout(late); done([code ?? signal, out]); });
  });
  assert.deepEqual(await go(), ['SIGTERM', ''], 'it goes on while a device wants alerts');
  assert.equal(JSON.parse(readFileSync(join(m.dir, 'push-state.json'), 'utf8')).problem, 'aside', 'it runs: there is no Aside in this home');
  unsubscribe(m.file, id, j);
  assert.deepEqual(await go(), [0, '']);
  // A device turns alerts on just as it ends. The lock holds it at its last step; its login agent is still there.
  mkdirSync(join(m.dir, 'Library/LaunchAgents'), { recursive:true }); writeFileSync(join(m.dir, 'Library/LaunchAgents/local.sidecar.chat.push.plist'), '');
  const lock = openSync(m.file + '.lock', constants.O_RDWR | constants.O_NONBLOCK | 0x20), end = go();
  await new Promise(done => setTimeout(done, 1500));
  const s = JSON.parse(readFileSync(m.file, 'utf8')); s.devices[0].push = {}; writeFileSync(m.file, JSON.stringify(s)); closeSync(lock);
  assert.deepEqual(await end, [1, ''], 'not a clean end, so launchd starts it again');
  // No pairing at all: nothing is left behind.
  writeFileSync(join(m.dir, 'push-state.json'), '{}'); j.on = true; j.stop = () => { assert.ok(!existsSync(join(m.dir, 'push-state.json')), 'gone before it stops itself'); j.on = false; };
  rmSync(m.file); syncWatcher(m.file, j);
  assert.deepEqual([j.on, existsSync(join(m.dir, 'push-state.json'))], [false, false]);
});

test('trouble with one build or one device is not the others\' trouble', async t => {
  const other = 'com.example.other', m = mac(t, ['phone', 'pad'], { [TOPIC]:['sandbox'], [other]:['sandbox'] }), a = aside(t, m.root), w = watcher(m), p = wish(), q = wish({ topic:other }), at = Date.now() - 60_000;
  const { got, apns } = await apple(t, r => r.token === p.token ? { status:403, reason:'InvalidProviderToken' } : { status:200 });
  subscribe(m.file, m.id('phone'), p, jobs(), at); subscribe(m.file, m.id('pad'), q, jobs(), at);
  a.session('s'); w.look(); a.turn('s'); await w.both(apns); a.turn('s'); await w.both(apns);
  assert.deepEqual(got.map(g => g.token === p.token ? 'phone' : 'pad').sort(), ['pad', 'pad', 'phone'], 'the refused build waits, the other goes on');
  writeFileSync(join(m.dir, 'push-state.json'), JSON.stringify({ ...w.state, alive:Date.now() }));
  assert.deepEqual([info(m.file, m.id('phone')).problem, info(m.file, m.id('pad')).problem], ['key', undefined]);
  // The key is set up for another kind of the first build now: the other's registration goes, nothing is sent for it, and its device can tell.
  writeFileSync(join(m.dir, 'push.json'), JSON.stringify({ team:'TEAM000001', key:'KEY0000001', topics:{ [TOPIC]:['production'], [other]:['sandbox'] } }));
  w.state.refused = {}; got.length = 0; a.turn('s'); await w.both(apns);
  assert.deepEqual([got.map(g => g.token), info(m.file, m.id('phone')).on, info(m.file, m.id('pad')).on], [[q.token], false, true]);
  // Apple doesn't answer for one device: the other's alert is out long before that is over.
  const n = mac(t, ['phone', 'pad']), b = aside(t, n.root), x = watcher(n), one = wish(), two = wish(), order = [];
  subscribe(n.file, n.id('phone'), one, jobs(), at); subscribe(n.file, n.id('pad'), two, jobs(), at);
  b.session('s'); b.session('r'); x.look(); b.turn('s'); b.turn('r'); x.look();
  await x.send({ send:async (_, { headers }) => { const slow = headers[':path'].endsWith(one.token); if (slow) await new Promise(r => setTimeout(r, 200)); order.push(slow ? 'slow' : 'quick'); return { status:slow ? 0 : 200 }; } });
  assert.deepEqual([order, x.state.queue.length], [['quick', 'quick', 'slow'], 2], 'and only one try for the device that has to wait');
});
