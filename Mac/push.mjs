// Optional alerts through Apple's push service (APNs), straight from this Mac to Apple. Off until a signing key is set up
// (Notifications.command) and a device turns it on. The app then sends its APNs token, and that device's entry in
// pairing.json holds it: {token, topic, environment, route, secret, events, at}. So a device that is signed out, or whose
// account changed, takes its registration with it. Mac/watch.mjs, a login agent of its own, sends the alerts.
//
// An alert says one of a few fixed sentences. It carries `route`, a random value the app made for this Mac, and
// `conversation`, an HMAC of the session's ID with `secret`: only that app, or this Mac when it asks, can tell what they mean.
import { spawnSync, execFileSync } from 'node:child_process';
import { createHmac, createPrivateKey, randomUUID, sign } from 'node:crypto';
import { existsSync, mkdirSync, readFileSync, realpathSync, renameSync, rmSync, writeFileSync } from 'node:fs';
import { connect } from 'node:http2';
import { homedir, userInfo } from 'node:os';
import { dirname, join } from 'node:path';
import { Problem } from './aside.mjs';
import { load, update } from './devices.mjs';

/// The kinds of alert, whether each is on at first, and its words. Nothing else is ever sent.
export const EVENTS = {
  approval: [true, 'Approval needed on your Mac.'],
  question: [true, 'Aside has a question for you.'],
  handoff: [true, 'Continue on your Mac.'],
  done: [true, 'Your task is complete.'],
  failed: [true, 'A task failed.'],
  routineFailed: [true, 'A routine failed.'],
  routineDone: [false, 'A routine finished.'],
};
const TEST = 'This is a test from your Mac.';
const HOSTS = { sandbox:'https://api.sandbox.push.apple.com', production:'https://api.push.apple.com' };
const files = file => ({ config:join(dirname(file), 'push.json'), state:join(dirname(file), 'push-state.json'), program:join(dirname(file), 'SidecarPush') });
const readJSON = path => { try { return JSON.parse(readFileSync(path, 'utf8')); } catch { return undefined; } };
export function writePrivate(path, value) {
  writeFileSync(path + '.next', JSON.stringify(value), { mode:0o600 });
  renameSync(path + '.next', path);
}

/// {team, key, topics:{bundle ID: ["sandbox"|"production"]}}: which key signs, and for which apps. Never the key itself: that is
/// in the login Keychain.
export function configuration(file) {
  const c = readJSON(files(file).config);
  return /^[A-Z0-9]{10}$/.test(c?.team) && /^[A-Z0-9]{10}$/.test(c?.key) && c.topics && typeof c.topics === 'object' && existsSync(files(file).program) ? c : undefined;
}

// launchd's side, which tests replace.
const label = 'local.sidecar.chat.push', domain = 'gui/' + process.getuid();
const plist = join(homedir(), 'Library/LaunchAgents', label + '.plist');
const LAUNCHCTL = process.env.FARSIDE_LAUNCHCTL || '/bin/launchctl'; // the tests point this at a stand-in
const launchctl = (...args) => spawnSync(LAUNCHCTL, args, { stdio:'ignore', timeout:5000 }).status === 0;
// launchctl ignores HOME, so a process with another HOME (a test, a stray environment) would still reach the real job.
const ownHome = () => { try { return realpathSync(homedir()) === realpathSync(userInfo().homedir); } catch { return false; } };
export const agent = {
  start(program, script) {
    if (!ownHome()) return false;
    mkdirSync(dirname(plist), { recursive:true });
    const node = process.argv0.startsWith('/') ? process.argv0 : process.execPath;
    const job = { Label:label, ProgramArguments:[program, 'run', node, script], RunAtLoad:true, KeepAlive:{ SuccessfulExit:false }, ThrottleInterval:30,
      ProcessType:'Background', LimitLoadToSessionType:'Aqua', ...process.env.FARSIDE_ASIDE && { EnvironmentVariables:{ FARSIDE_ASIDE:process.env.FARSIDE_ASIDE } } };
    writeFileSync(plist, execFileSync('/usr/bin/plutil', ['-convert','xml1','-o','-','-'], { input:JSON.stringify(job) }), { mode:0o600 });
    launchctl('bootout', `${domain}/${label}`);
    return launchctl('bootstrap', domain, plist);
  },
  stop() {
    if (!ownHome()) return;
    if (!existsSync(plist)) return;
    rmSync(plist, { force:true }); // first: the watcher may be the one asking, and the next line ends it
    launchctl('bootout', `${domain}/${label}`);
  },
  installed: () => existsSync(plist),
};

export const wanted = file => !!configuration(file) && existsSync(file) && load(file).devices.some(d => d.push);

/// Runs the watcher only while a device wants alerts. After every change of devices or registrations. `fresh`: new files.
/// Always the installed watcher, next to pairing.json, also when a command calls this from the source folder.
export function syncWatcher(file, jobs = agent, fresh = false) {
  // Stopped under the lock, so a device that turns alerts on at that moment comes before, and keeps it, or after, and starts it.
  // What it kept goes first: when the watcher itself asks, stopping ends it right there. And again after, if it still wrote.
  const stop = () => { const kept = files(file).state; rmSync(kept, { force:true }); jobs.stop(); rmSync(kept, { force:true }); };
  if (!existsSync(file)) stop();
  else update(file, state => {
    if (!configuration(file) || !state.devices.some(d => d.push)) stop();
    return false;
  });
  if (wanted(file) && (fresh || !jobs.installed())) {
    if (jobs.start(files(file).program, join(dirname(file), 'watch.mjs'))) return true;
    jobs.stop(); // a plist without a running job would make the next try think it runs
    return false;
  }
  return true;
}

/// Everything one kind of build shares: when Apple refuses the key for it, that says nothing about another.
export const lane = push => push.topic + ' ' + push.environment;

// MARK: what a device may ask for itself. `device`: the signed-in one, never a name from the request.

const HEX = (v, least, most = least) => typeof v === 'string' && v.length >= least && v.length <= most && /^[0-9a-f]+$/.test(v);

export function info(file, device, now = Date.now()) {
  const c = configuration(file), { push } = load(file).devices.find(d => d.id === device) ?? {}, state = readJSON(files(file).state);
  return { configured:!!c, topics:c?.topics ?? {}, on:!!push, events:push?.events, environment:push?.environment, at:push?.at,
    // The watcher says every minute that it runs, and what is wrong.
    problem:!push ? undefined : !c ? 'setup' : state?.problem ?? (state?.refused?.[lane(push)] ? 'key' : undefined) ?? (now - (state?.alive ?? push.at) > 180_000 ? 'stopped' : undefined),
    last:push?.last };
}

export function subscribe(file, device, wish, jobs = agent, now = Date.now()) {
  const c = configuration(file);
  if (!c) throw new Problem('Alerts aren’t set up on this Mac. Run Notifications.command there.');
  const { token, topic, environment, route, secret, events } = wish ?? {};
  if (!HEX(token, 64, 200) || !HEX(route, 32) || !HEX(secret, 64)) throw new Problem('Update Farside on this device, then try again.');
  if (!Object.hasOwn(c.topics, topic) || !c.topics[topic]?.includes?.(environment))
    throw new Problem('This Mac’s push key isn’t set up for this build of Farside. Run Notifications.command there.');
  if (!events || typeof events !== 'object' || Object.entries(events).some(([k, v]) => !Object.hasOwn(EVENTS, k) || typeof v !== 'boolean'))
    throw new Problem('Update Farside on your Mac, then try again.');
  const saved = update(file, state => {
    const me = state.devices.find(d => d.id === device);
    if (!me) return false;
    const old = me.push;
    // The same device and secret: it keeps what it was already told. `since`: nothing from before you turned it on.
    me.push = { token, topic, environment, route, secret, at:now, since:old?.secret === secret ? old.since : now,
      events:Object.fromEntries(Object.entries(EVENTS).map(([k, [on]]) => [k, events[k] ?? on])), ...old?.secret === secret && old.last && { last:old.last } };
  });
  if (saved === false) throw new Problem('This device is no longer paired with your Mac.');
  if (!syncWatcher(file, jobs)) throw new Problem('macOS didn’t start the alerts on your Mac. Try again.');
  return info(file, device, now);
}

export function unsubscribe(file, device, jobs = agent) {
  update(file, state => { const me = state.devices.find(d => d.id === device); if (!me?.push) return false; delete me.push; });
  syncWatcher(file, jobs);
  return info(file, device);
}

export function askTest(file, device, now = Date.now()) {
  const asked = update(file, state => {
    const me = state.devices.find(d => d.id === device);
    if (!me?.push) return false;
    if (now - (me.pushTested ?? 0) < 30_000) throw new Problem('A test just went out. Wait half a minute.');
    me.pushTested = now; // on the device, not in `push`: turning alerts off and on, or a dead token, must not clear it
    me.push.test = { id:randomUUID(), at:now };
  });
  if (asked === false) throw new Problem('Turn alerts on for this Mac first.');
  return info(file, device, now);
}

export const opaque = (secret, text) => createHmac('sha256', Buffer.from(secret, 'hex')).update(text).digest('hex').slice(0, 32);
export const conversation = (secret, session) => opaque(secret, 'conversation ' + session);

/// Which session an alert was about, for the device that got it. `sessions`: the ones it may open, [{id, routine}].
export function resolve(file, device, handle, sessions) {
  const { push } = load(file).devices.find(d => d.id === device) ?? {};
  const found = push && HEX(handle, 32) && sessions.find(s => conversation(push.secret, s.id) === handle);
  if (!found) throw new Problem('This session is no longer available. It may have been archived or deleted on your Mac.');
  return found;
}

// MARK: APNs

/// What Apple gets to see, all of it.
export function message(push, event, now = Date.now()) {
  const text = event.kind === 'test' ? TEST : EVENTS[event.kind][1], talk = event.session && conversation(push.secret, event.session);
  return {
    headers:{ ':method':'POST', ':path':'/3/device/' + push.token, 'apns-topic':push.topic, 'apns-push-type':'alert', 'apns-priority':'10',
      'apns-expiration':String(Math.floor(Math.min(event.expires, now + 3600_000) / 1000)), 'apns-collapse-id':opaque(push.secret, 'event ' + event.id) },
    // No badge: two Macs would overwrite each other's number. The app counts unread sessions itself.
    body:{ aps:{ alert:{ title:'Farside', body:text }, sound:'default', ...talk && { 'thread-id':talk } }, farside:{ route:push.route, ...talk && { conversation:talk } } },
  };
}

/// Apple's provider token: signed again after 50 minutes (it lives 60, and Apple refuses new ones more often than every 20).
export function signer(pem, team, key) {
  const secret = createPrivateKey(pem);
  if (secret.asymmetricKeyType !== 'ec') throw new Error('not an APNs key');
  const part = v => Buffer.from(JSON.stringify(v)).toString('base64url');
  let made;
  return (now = Date.now(), again = false) => {
    if (!made || now - made.at > 50 * 60_000 || again && now - made.at > 20 * 60_000) {
      const text = part({ alg:'ES256', kid:key }) + '.' + part({ iss:team, iat:Math.floor(now / 1000) });
      made = { at:now, token:text + '.' + sign('sha256', Buffer.from(text), { key:secret, dsaEncoding:'ieee-p1363' }).toString('base64url') };
    }
    return made.token;
  };
}

/// One connection for each of Apple's two servers, as Apple asks. `hosts` is for the tests' stand-in.
export function sender(token, hosts = HOSTS, options = {}) {
  const open = new Map();
  function session(environment) {
    const old = open.get(environment);
    if (old && !old.closed && !old.destroyed) return old;
    const next = connect(hosts[environment], options);
    next.on('error', () => {}).on('goaway', () => next.close());
    next.setTimeout(10 * 60_000, () => next.close());
    next.unref();
    open.set(environment, next);
    return next;
  }
  const once = (environment, { headers, body }, again) => new Promise(done => {
    let status = 0, wait, text = '', stream;
    const end = result => { clearTimeout(late); done(result); };
    const late = setTimeout(() => { stream?.close(); end({ status:0 }); }, 10_000);
    try { stream = session(environment).request({ ...headers, authorization:'bearer ' + token(Date.now(), again), 'content-type':'application/json' }); }
    catch { return end({ status:0 }); }
    stream.on('response', h => { status = h[':status']; wait = Number(h['retry-after']) || undefined; });
    stream.setEncoding('utf8').on('data', d => { if (text.length < 4096) text += d; });
    stream.on('error', () => end({ status:0 })).on('close', () => end({ status:0 })).on('end', () => {
      let reply = {};
      try { reply = JSON.parse(text || '{}'); } catch { /* not Apple's JSON */ }
      end({ status, wait, reason:typeof reply.reason === 'string' && /^\w{1,60}$/.test(reply.reason) ? reply.reason : undefined, since:Number(reply.timestamp) || undefined });
    });
    stream.end(JSON.stringify(body));
  });
  const send = async (environment, request) => {
    const first = await once(environment, request, false);
    return first.status === 403 && first.reason === 'ExpiredProviderToken' ? once(environment, request, true) : first;
  };
  return { send, close:() => { for (const s of open.values()) s.destroy(); open.clear(); } };
}

/// What to do about Apple's answer. `gone`: this token is dead. `setup`: the key or app is wrong, so nothing can go out.
export function verdict({ status, reason }) {
  if (status === 200) return 'sent';
  if (status === 410 || status === 400 && ['BadDeviceToken', 'DeviceTokenNotForTopic'].includes(reason)) return 'gone';
  if (status === 403 || status === 400 && ['TopicDisallowed', 'BadTopic', 'MissingTopic', 'BadCertificateEnvironment', 'BadEnvironmentKeyIdInToken'].includes(reason)) return 'setup';
  if (status === 0 || status === 429 || status >= 500) return 'later';
  return 'drop';
}
export const pause = (tries, wait, random = Math.random()) => Math.min(15 * 60_000, Math.max((wait ?? 0) * 1000, 5000 * 2 ** Math.min(tries, 8))) * (0.8 + 0.4 * random);
