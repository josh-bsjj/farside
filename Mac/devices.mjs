// The devices paired with this Mac: pairing.json, {hosts, pin, account, code, until, devices:[{id, name, added, access,
// seen, phone?, remote?}]}. Each device has its own access token (only its hash is here), its own list of used nonces and
// its own way in from outside (remote), so removing one leaves the others as they are. `id` is this Mac's name for the
// device; `phone` is the app's own random ID, which only tells a device that pairs again from a new one.
import { createHash, randomBytes } from 'node:crypto';
import { chmodSync, closeSync, constants, copyFileSync, existsSync, openSync, readFileSync, renameSync, rmSync, writeFileSync } from 'node:fs';
import { Problem } from './aside.mjs';

export const MOST = 8; // devices
const digest = s => createHash('sha256').update(s).digest('hex');
const older = file => file + '.single'; // the file as an older helper wrote it, for going back to that helper

// A helper before several devices kept one phone at the top level: {access, seen, remote}. It becomes the first device,
// with the same token, nonces and keys, so it stays signed in. Its id comes from the token's hash, so it is the same
// each time until the first change writes the new shape.
export function normal(state) {
  if (Array.isArray(state.devices)) return state;
  const { access, seen, remote, ...rest } = state;
  return { ...rest, devices:access ? [{ id:digest('device ' + access).slice(0, 16), name:'iPhone', access, seen:seen ?? [], ...remote && { remote } }] : [] };
}
export const load = file => normal(JSON.parse(readFileSync(file, 'utf8')));

function save(file, state) {
  const temp = file + '.' + process.pid;
  writeFileSync(temp, JSON.stringify(state), { mode:0o600 });
  renameSync(temp, file);
}

const pause = ms => Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, ms);
// One change at a time, over all processes: the helper, a second one that starts while the first closes, and the
// commands. Without it, a request that marks its nonce could write back a device that was just removed. The lock is
// macOS's own, on the open file, so it ends with the process that holds it, however that ends. The file itself stays.
const O_EXLOCK = 0x20; // <fcntl.h>; Node has no name for it
function locked(file, work) {
  const { O_RDWR, O_CREAT, O_NONBLOCK } = constants;
  let lock;
  for (const end = Date.now() + 10_000; lock === undefined;) {
    try { lock = openSync(file + '.lock', O_RDWR | O_CREAT | O_NONBLOCK | O_EXLOCK, 0o600); }
    catch (error) {
      if (error.code !== 'EAGAIN') throw error;
      if (Date.now() > end) throw new Problem('Farside is busy on the Mac. Try again.');
      pause(5);
    }
  }
  try { return work(); } finally { closeSync(lock); }
}

/// Reads the newest state, lets `change` edit it, and writes it. Returns what `change` returns. When that is `false`,
/// nothing is written.
export function update(file, change) {
  return locked(file, () => {
    const raw = existsSync(file) ? JSON.parse(readFileSync(file, 'utf8')) : {}, state = normal(raw);
    const result = change(state);
    if (result === false) return false;
    if (raw.access && !raw.devices && state.devices.some(d => d.access === raw.access)) {
      copyFileSync(file, older(file));
      chmodSync(older(file), 0o600);
    }
    save(file, state);
    return result;
  });
}

// What a device calls itself, from a request header. It is shown in Terminal: printable characters only.
export function label(raw) {
  let name = '';
  try { name = decodeURIComponent(String(raw ?? '')); } catch { /* not a name */ }
  return name.normalize('NFC').replace(/[^\p{L}\p{M}\p{N}\p{P}\p{Zs}]/gu, '').replace(/\s+/g, ' ').trim().slice(0, 40) || 'iPhone';
}
export const phoneID = raw => typeof raw === 'string' && /^[0-9a-f-]{36}$/i.test(raw) ? raw.toLowerCase() : undefined;

/// Adds a device to `state`. The same phone pairing again takes its old place, with a new token, no nonces and no way in
/// from outside. Returns the replaced device, if any.
export function add(state, access, name, phone) {
  const old = phone && state.devices.find(d => d.phone === phone);
  const rest = state.devices.filter(d => d !== old);
  if (rest.length >= MOST) throw new Problem(`${MOST} devices are paired with this Mac. Remove one with Devices.command first.`);
  state.devices = [...rest, { id:randomBytes(8).toString('hex'), name, added:new Date().toISOString(), access:digest(access), seen:[], ...phone && { phone } }];
  return old;
}

/// The kept older file without its key for Connect from anywhere, which has ended or has another one now. The rest of it still
/// takes you back to the older helper. Only for the device that file is about. Without `device`: the whole file, when it belongs
/// to another account.
export function trimOlder(file, device) {
  if (!device) return rmSync(older(file), { force:true });
  let state;
  try { state = JSON.parse(readFileSync(older(file), 'utf8')); } catch { return; } // none
  if (!state.remote || load(file).devices.find(d => d.id === device)?.access !== state.access) return;
  delete state.remote;
  save(older(file), state);
}

/// The kept older file, when it is about the device with this access hash, which has just been replaced: it would bring the
/// replaced token back.
export function dropOlder(file, access) {
  try { if (JSON.parse(readFileSync(older(file), 'utf8')).access === access) rmSync(older(file), { force:true }); } catch { /* none */ }
}

/// Signs one device out. Its token stops working at the next request. Returns it, or undefined when there is none.
export function remove(file, id) {
  let gone;
  update(file, state => {
    gone = state.devices.find(d => d.id === id);
    if (!gone) return false;
    state.devices = state.devices.filter(d => d !== gone);
  });
  if (gone) rmSync(older(file), { force:true }); // it may hold the removed device
  return gone;
}

/// Unpair.command: signs every device out, and ends any open pairing code. Returns the devices.
export function removeAll(file) {
  let gone = [];
  update(file, state => { gone = state.devices; Object.assign(state, { devices:[], code:null, until:0 }); });
  rmSync(older(file), { force:true });
  return gone;
}
