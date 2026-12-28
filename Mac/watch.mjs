// Notices when a session needs you, finishes or fails, and has Mac/push.mjs alert the devices that want to know. A login
// agent of its own (local.sidecar.chat.push), because the helper sleeps between requests; it runs only while a device has
// alerts on. It reads Aside's state.db, never writes it, and asks SQLite every few seconds only whether anything changed.
//
// push-state.json keeps where it was: the last turn it saw, the turns still running, the requests it knows and the alerts on
// their way. IDs and times, never text.
import { createHash } from 'node:crypto';
import { closeSync, existsSync, readFileSync, realpathSync } from 'node:fs';
import { homedir } from 'node:os';
import { dirname, join } from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import { accountKey } from './aside.mjs';
import { load, update } from './devices.mjs';
import { agent, configuration, lane, message, pause, sender, signer, syncWatcher, verdict, wanted, writePrivate } from './push.mjs';

const EVERY = 4000, OLD = 10 * 60_000, SETTLE = 30_000, BATCH = 400, MOST_OPEN = 200, MOST_SEEN = 500, MOST_QUEUED = 100, HOURLY = 60;
const NEEDS = { sessions:['id','status','incognito','ephemeral','archived_at','parent_id','trigger','suspension'],
  session_turns:['id','session_id','turn_id','finished_at','aborted_at','abort_reason'] };
const hash = v => createHash('sha256').update(v).digest('hex').slice(0, 24);
const ms = v => typeof v === 'number' ? v < 1e12 ? v * 1000 : v : NaN;

/// Undefined: this Aside keeps its sessions differently, and guessing would send wrong alerts.
export function open(root) {
  const db = new DatabaseSync(join(root, 'state.db'), { readOnly:true });
  db.exec('PRAGMA busy_timeout = 1000');
  const fits = Object.entries(NEEDS).every(([table, needs]) => {
    const has = db.prepare(`SELECT name FROM pragma_table_info('${table}')`).all().map(c => c.name);
    return needs.every(n => has.includes(n));
  });
  if (fits) return db;
  db.close();
}

export const blank = account => ({ account, turn:undefined, running:[], waiting:{}, seen:[], queue:[], sent:[] });

const SESSION = `SELECT id, status, parent_id AS parent, incognito, ephemeral, archived_at AS archived, suspension,
  CASE WHEN json_valid(trigger) THEN json_extract(trigger, '$.type') END AS type FROM sessions WHERE id = ?`;
const CHILD = ['subagent', 'sidechat'];

// The session you would open for this one: a subagent's or side chat's parent. Undefined when it, or one above, is private,
// temporary or archived.
function owner(db, id) {
  const get = db.prepare(SESSION);
  for (let depth = 0, next = id; depth < 16; depth++) {
    const s = get.get(next);
    if (!s || s.incognito || s.ephemeral || s.archived != null) return;
    if (!CHILD.includes(s.type)) return s.parent && s.type !== 'routine' && !s.type?.includes('routine') ? undefined : { ...s, own:depth === 0 };
    next = s.parent;
  }
}
const isRoutine = s => typeof s.type === 'string' && s.type.includes('routine');

// The request a session waits for: its ID when Aside gives one, else a hash of the request itself, which can't be turned back.
function request(s) {
  if (s.status !== 'suspended') return;
  let raw;
  try { raw = JSON.parse(s.suspension); } catch { return; }
  if (!raw || typeof raw !== 'object' || raw.response || raw.error) return;
  const kind = { approval:'approval', 'action-confirmation':'approval', 'ask-user-question':'question', 'secure-form':'handoff' }[raw.kind];
  if (!kind) return;
  const id = [raw.id, raw.requestId, raw.toolCallId, raw.request?.id, raw.request?.toolCallId].find(v => typeof v === 'string' && v);
  return { kind, id:hash(id ? 'id ' + id : JSON.stringify([raw.kind, raw.request])) };
}

/// What happened since `state`, which it moves on. The first time, everything there already counts as seen.
export function observe(db, state, now = Date.now()) {
  const events = [], first = state.turn === undefined, seen = new Set(state.seen);
  const note = event => { if (seen.has(event.id)) return; seen.add(event.id); if (!first) events.push(event); };

  // Turns: Aside adds a row when one starts, and dates it when it ends. So one that starts and ends between two looks is here too.
  const top = db.prepare('SELECT max(id) AS id FROM session_turns').get().id ?? 0;
  const columns = `id, session_id AS session, turn_id AS turn, finished_at AS finished, aborted_at AS aborted,
    CASE WHEN json_valid(abort_reason) THEN json_extract(abort_reason, '$.kind') END AS reason`;
  if (first) {
    state.running = db.prepare('SELECT id FROM session_turns WHERE id > ? AND finished_at IS NULL AND aborted_at IS NULL').all(top - 2000).map(r => r.id);
    state.turn = top;
  } else {
    if (top < state.turn) state.turn = top; // the database was replaced or restored: go on from here
    // After a long sleep only the newest: older ones would be too old to tell anyway.
    const from = Math.max(state.turn, top - BATCH);
    const rows = [...db.prepare(`SELECT ${columns} FROM session_turns WHERE id > ? ORDER BY id`).all(from),
      ...db.prepare(`SELECT ${columns} FROM session_turns WHERE id IN (SELECT value FROM json_each(?))`).all(JSON.stringify(state.running.filter(id => id <= from)))];
    state.running = [];
    for (const r of rows) {
      if (r.finished == null && r.aborted == null) { state.running.push(r.id); continue; }
      const at = ms(r.aborted ?? r.finished), failed = r.aborted != null;
      if (failed && r.reason !== 'error') continue; // you stopped it
      const s = db.prepare(SESSION).get(r.session), top = s && !CHILD.includes(s.type) && owner(db, r.session);
      if (!top || s.type === 'channel') continue; // answers to a chat channel go there
      note({ id:'turn ' + hash(r.session + ' ' + (r.turn ?? r.id)), row:r.id, session:r.session, at,
        kind:isRoutine(s) ? failed ? 'routineFailed' : 'routineDone' : failed ? 'failed' : 'done' });
    }
    state.running = state.running.slice(-MOST_OPEN);
    state.turn = top;
  }

  // Requests: one alert for each, for the session you would open, also when a subagent asks. Its own comes before a child's.
  const waiting = {};
  const asking = db.prepare("SELECT id, status, suspension FROM sessions WHERE status = 'suspended' AND incognito = 0 LIMIT 200").all()
    .flatMap(s => { const r = request(s), top = r && owner(db, s.id); return top ? [{ ...r, asker:s.id, top }] : []; })
    .sort((a, b) => b.top.own - a.top.own);
  for (const { kind, id, asker, top } of asking) {
    if (waiting[top.id]) continue;
    const known = state.waiting[top.id];
    // The same words again, after the first were answered, are a new question.
    const same = known?.id === id && known.asker === asker;
    waiting[top.id] = same ? known : { id, asker, at:now };
    if (!same) note({ id:'request ' + hash([top.id, asker, id, state.asked = (state.asked ?? 0) + 1, now].join(' ')), request:id, asker, session:top.id, at:now, kind });
  }
  state.waiting = waiting;
  state.seen = [...seen].slice(-MOST_SEEN);
  return events;
}

/// Is an alert still true? 'yes', 'no', or 'wait' for a session that hasn't settled yet.
export function stands(db, event, now = Date.now()) {
  const s = owner(db, event.session);
  if (!s) return 'no'; // archived, deleted or private by now
  if (event.request) {
    const asker = db.prepare(SESSION).get(event.asker), r = asker && request(asker);
    return r?.id === event.request ? 'yes' : 'no'; // answered
  }
  if (now - event.at > OLD) return 'no';
  const last = db.prepare('SELECT max(id) AS id FROM session_turns WHERE session_id = ?').get(event.session).id;
  if (last !== event.row) return 'no'; // it went on: that turn's end counts
  if (['running', 'suspended'].includes(s.status)) return now - event.at > SETTLE ? 'no' : 'wait';
  if (event.kind === 'done' || event.kind === 'routineDone') return s.status === 'idle' ? 'yes' : 'no';
  return 'yes';
}

/// Puts each event in line for the devices that want it.
export function enqueue(state, devices, events, now = Date.now()) {
  for (const { id, push } of devices) if (push) {
    for (const event of events) {
      // Aside notes whole seconds, so an end in the second you turned it on still counts.
      if (!push.events[event.kind] || event.at + 1000 <= push.since || now - event.at > OLD) continue;
      if (state.queue.some(q => q.device === id && q.event.id === event.id)) continue;
      state.queue.push({ device:id, secret:hash(push.secret), event:{ ...event, expires:now + (event.request ? 60 : 30) * 60_000 }, tries:0, next:now });
    }
    if (push.test && !state.sent.includes(push.test.id) && !state.queue.some(q => q.event.id === push.test.id) && now - push.test.at < 60_000)
      state.queue.push({ device:id, secret:hash(push.secret), event:{ id:push.test.id, kind:'test', at:push.test.at, expires:now + 120_000 }, tries:0, next:now });
  }
  state.queue = state.queue.slice(-MOST_QUEUED);
}

/// Sends what is due. Everything is checked again first: the device, its choice, its token, and whether the alert still stands.
/// Each device's alerts go in order, all devices at the same time: one that has to wait doesn't hold up another.
export async function dispatch(file, state, db, apns, now = Date.now()) {
  if (state.hold > now) return;
  state.hold = undefined;
  const mine = {};
  for (const item of state.queue) if (item.next <= now) (mine[item.device] ??= []).push(item);
  const done = await Promise.allSettled(Object.values(mine).map(async items => { for (const item of items) if (!await one(file, state, db, apns, item, now)) return; }));
  const failed = done.find(d => d.status === 'rejected');
  if (failed) throw failed.reason;
}

// Returns whether this device's next alert may go now.
async function one(file, state, db, apns, item, now) {
  const drop = () => { state.queue = state.queue.filter(q => q !== item); return true; };
  const paired = load(file), device = paired.account === state.account && paired.devices.find(d => d.id === item.device), push = device?.push;
  if (!push || hash(push.secret) !== item.secret || item.event.expires <= now || item.event.kind !== 'test' && !push.events[item.event.kind]) return drop();
  const change = edit => update(file, s => {
    const me = s.devices.find(d => d.id === item.device);
    if (me?.push?.token !== push.token || me.push.topic !== push.topic || me.push.environment !== push.environment) return false; // registered again meanwhile
    return edit(me);
  });
  // The key was set up for another build since: this registration can't work any more. The app sees that it is gone, and why.
  if (!configuration(file)?.topics[push.topic]?.includes?.(push.environment)) { change(me => { delete me.push; }); return drop(); }
  if (state.refused?.[lane(push)] > now) return false;
  if (item.event.kind !== 'test') {
    const still = stands(db, item.event, now);
    if (still === 'no') return drop();
    if (still === 'wait') return true;
    const hour = state.sent.filter(s => s?.device === item.device && now - s.at < 3600_000).length;
    if (hour >= HOURLY) return drop(); // something is wrong: never a flood
  }
  const answer = await apns.send(push.environment, message(push, item.event, now)), what = verdict(answer);
  const tell = status => item.event.kind === 'test' && change(me => { me.push.last = { at:now, status }; delete me.push.test; });
  if (what === 'sent') {
    state.sent = [...state.sent, item.event.kind === 'test' ? item.event.id : { device:item.device, at:now }].slice(-300);
    if (state.refused) delete state.refused[lane(push)];
    tell('accepted');
    return drop();
  }
  if (what === 'gone') {
    // Apple names the time since when the token is dead. A registration newer than that stays.
    change(me => { if (answer.since && me.push.at > answer.since) return false; delete me.push; });
    return drop();
  }
  if (what === 'setup') {
    // The key or team is wrong for every device with this build: say so, and don't keep knocking. Other builds go on.
    state.refused = { ...state.refused, [lane(push)]:now + 15 * 60_000 };
    tell('refused');
    if (item.event.kind === 'test') drop();
    return false;
  }
  if (what === 'later' && item.tries < 8) {
    item.next = now + pause(item.tries++, answer.wait);
    // Only this device waits, unless Apple's server itself asks for quiet.
    if (answer.status === 503 || answer.reason === 'TooManyProviderTokenUpdates') state.hold = Math.min(item.next, now + 5 * 60_000);
    return false;
  }
  tell('failed');
  return drop();
}

/// One look: what is new, and for whom. `again` (kept between looks) holds the open database.
export function look(file, root, state, again, now = Date.now()) {
  try {
    if (!again.db) {
      again.db = open(root);
      if (!again.db) { state.problem = 'schema'; return; }
      if (state.problem === 'schema') state.problem = undefined;
    }
    const version = again.db.prepare('PRAGMA data_version').get().data_version;
    const events = version !== again.version || state.turn === undefined ? observe(again.db, state, now) : [];
    again.version = version;
    enqueue(state, load(file).devices, events, now);
  } catch (error) {
    // Busy, or replaced under us: start clean next time. The state is only moved on by a look that worked.
    try { again.db?.close(); } catch { /* closed */ }
    again.db = again.version = undefined;
    throw error;
  }
}

export async function run(file, { apns, account = accountKey, rootOf = id => join(homedir(), '.aside/u', String(id)), wait = t => new Promise(r => setTimeout(r, t)), rounds = Infinity } = {}) {
  const place = join(dirname(file), 'push-state.json');
  let state, saved, asked = 0, retry = 0, root, again = {}, alive = 0;
  try { state = JSON.parse(readFileSync(place, 'utf8')); } catch { /* the first time */ }
  delete state?.refused; // it starts again after a new key too: that one gets its own try
  const shut = () => { again.db?.close(); again = {}; };
  try { for (let i = 0; i < rounds; i++) {
    if (i) await wait(EVERY);
    const now = Date.now(), c = configuration(file);
    const paired = existsSync(file) ? load(file) : undefined;
    if (!c || !paired?.devices.some(d => d.push)) return; // nobody wants alerts: end, and stay ended
    try {
      if ((!root || now - asked > 60_000) && now >= retry) {
        const { id, identity } = await account();
        asked = now;
        // Signed in as someone else: that person's sessions are none of these devices' business.
        if (identity !== paired.account) { root = undefined; shut(); state = { ...blank(paired.account), problem:'account' }; }
        else {
          root = rootOf(id);
          if (state?.account !== identity) state = blank(identity);
          if (['account', 'aside'].includes(state.problem)) state.problem = undefined;
        }
      }
      if (root) {
        const copy = structuredClone(state);
        try { look(file, root, copy, again, now); state = copy; } catch { /* busy: the next look */ }
        // On its own: what was sent stays sent, whatever fails after it. If this Mac stops right after sending, the same alert can
        // go out again; its collapse ID makes it replace the first one.
        if (again.db && state?.queue.length) try { await dispatch(file, state, again.db, apns, now); } catch { /* the next look */ }
      }
    } catch {
      // Aside's tool didn't answer. Without knowing who is signed in, nothing is read or sent. What was seen so far stays.
      root = undefined; shut(); retry = now + 15_000;
      state = { ...state ?? blank(paired.account), problem:'aside' };
    }
    const text = JSON.stringify({ ...state, alive:0 });
    if (text !== saved || now - alive > 60_000) { writePrivate(place, { ...state, alive:now }); saved = text; alive = now; }
  } } finally { shut(); }
}

if (process.argv[1] && import.meta.filename === realpathSync(process.argv[1])) {
  const file = join(import.meta.dirname, 'pairing.json'), c = configuration(file);
  try {
    // The key comes through a pipe from the Keychain (SidecarPush), never as an argument or a file.
    const key = readFileSync(Number(process.argv[2]));
    closeSync(Number(process.argv[2]));
    if (!c) process.exit(0);
    const token = signer(key, c.team, c.key);
    key.fill(0);
    await run(file, { apns:sender(token) });
    syncWatcher(file, agent);
    // A device turned alerts on just as this one was ending: not a clean end, so launchd starts it again.
    process.exit(wanted(file) ? 1 : 0);
  } catch { console.error('Farside alerts stopped. Run Notifications.command to check the key.'); process.exit(1); } // never what went wrong inside: it could name a session
}
