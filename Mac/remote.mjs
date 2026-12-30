// Connect from anywhere: the switch in the app's Settings, one for each paired device. While it is on for a device, launchd
// keeps a SidecarTunnel (Resign/Tunnel) of its own running, which lets that one device reach the helper over iroh, with no
// VPN and no open port. tunnels/<device id>.json holds {access:"on", remote:{key, phone}}: this Mac's secret key for that
// device, and the device's public key. pairing.json keeps only the public halves, {id, phone}. The key only finds this
// Mac: the device still checks the helper's certificate, and the helper still wants the device's access token.
import { execFileSync, spawnSync } from 'node:child_process';
import { generateKeyPairSync } from 'node:crypto';
import { existsSync, mkdirSync, readdirSync, readFileSync, realpathSync, renameSync, rmSync, writeFileSync } from 'node:fs';
import { homedir, userInfo } from 'node:os';
import { dirname, join } from 'node:path';
import { Problem } from './aside.mjs';
import { load, trimOlder, update } from './devices.mjs';

const single = 'local.sidecar.chat.remote', domain = 'gui/' + process.getuid(); // the one tunnel of an older helper
const agents = join(homedir(), 'Library/LaunchAgents');
const label = device => `${single}.${device}`, plist = name => join(agents, name + '.plist');
const launchctl = (...args) => spawnSync(process.env.FARSIDE_LAUNCHCTL || '/bin/launchctl', args, { stdio:'ignore', timeout:5000 }).status === 0;
// launchctl ignores HOME, so a script run with another HOME would still start, restart and stop the account's real agents.
const real = () => { try { return realpathSync(homedir()) === realpathSync(userInfo().homedir); } catch { return false; } };
const isID = device => /^[0-9a-f]{16}$/.test(device);
const folder = file => join(dirname(file), 'tunnels'), keys = (file, device) => join(folder(file), device + '.json');

function write(path, text) {
  writeFileSync(path + '.next', text, { mode:0o600 });
  renameSync(path + '.next', path);
}

// launchd's side of it, which tests replace: they must never touch the real login agents.
export const agent = {
  start(name, tunnel, config) {
    if (!real()) return false;
    mkdirSync(agents, { recursive:true });
    // A clean exit means "off": launchd starts it again only after a crash, or when it asks for a fresh start.
    const job = { Label:name, ProgramArguments:[tunnel, config], RunAtLoad:true, KeepAlive:{ SuccessfulExit:false },
      ProcessType:'Background', LimitLoadToSessionType:'Aqua' };
    writeFileSync(plist(name), execFileSync('/usr/bin/plutil', ['-convert','xml1','-o','-','-'], { input:JSON.stringify(job) }), { mode:0o600 });
    launchctl('bootout', `${domain}/${name}`);
    return launchctl('bootstrap', domain, plist(name));
  },
  restart: name => real() && (launchctl('kickstart', '-k', `${domain}/${name}`) || launchctl('bootstrap', domain, plist(name))),
  stop(name) {
    if (!real() || !existsSync(plist(name))) return;
    launchctl('bootout', `${domain}/${name}`);
    rmSync(plist(name), { force:true });
  },
  all: () => existsSync(agents) ? readdirSync(agents).filter(f => f === single + '.plist' || /^local\.sidecar\.chat\.remote\.[0-9a-f]{16}\.plist$/.test(f)).map(f => f.slice(0, -6)) : [],
};

function end(file, device, jobs) {
  // "Off" first: the tunnel itself stops within seconds, even if launchd doesn't answer.
  if (existsSync(keys(file, device))) write(keys(file, device), '{}');
  jobs.stop(label(device));
  rmSync(keys(file, device), { force:true });
}

export function turnOn(file, device, phone, jobs = agent) {
  if (typeof phone !== 'string' || !/^[0-9a-f]{64}$/.test(phone)) throw new Problem('Update Farside on this device, then try again.');
  const tunnel = join(import.meta.dirname, 'SidecarTunnel');
  if (!existsSync(tunnel)) throw new Problem('This Mac’s helper was built without Rust. Install Rust (see the README), then run Update.command on the Mac.');
  if (!isID(device)) throw new Problem('Pair this device again, then try again.');
  const { d, x } = generateKeyPairSync('ed25519').privateKey.export({ format:'jwk' });
  const [key, id] = [d, x].map(part => Buffer.from(part, 'base64url').toString('hex'));
  mkdirSync(folder(file), { recursive:true, mode:0o700 });
  const on = update(file, state => {
    const me = state.devices.find(one => one.id === device);
    if (!me) return false; // removed meanwhile
    me.remote = { id, phone };
    write(keys(file, device), JSON.stringify({ access:'on', remote:{ key, phone } }));
    return true;
  });
  if (!on) throw new Problem('This device is no longer paired with your Mac.');
  trimOlder(file, device);
  if (!jobs.start(label(device), tunnel, keys(file, device))) {
    turnOff(file, device, jobs);
    throw new Problem('macOS didn’t start the connection on your Mac. Try again.');
  }
  return { mac:id };
}

export function turnOff(file, device, jobs = agent) {
  if (!isID(device)) return;
  update(file, state => {
    const me = state.devices.find(one => one.id === device);
    if (!me?.remote) return false;
    delete me.remote;
  });
  end(file, device, jobs);
  trimOlder(file, device);
}

/// Makes the tunnels match the paired devices: ends those of removed devices, and moves an older helper's one tunnel, whose
/// key was in pairing.json, to its device without changing the key. After Update.command, Unpair.command and Devices.command.
/// `fresh`: also restarts the ones that stay, to use a new SidecarTunnel.
export function sync(file, fresh = false, jobs = agent) {
  const old = [];
  update(file, state => {
    for (const { id, remote } of state.devices) if (remote?.key) {
      mkdirSync(folder(file), { recursive:true, mode:0o700 });
      write(keys(file, id), JSON.stringify({ access:'on', remote:{ key:remote.key, phone:remote.phone } }));
      old.push(id);
      delete remote.key;
    }
    return old.length > 0;
  });
  // The jobs first, then the devices: turning it on saves the device before its job starts, so a job in this list without a
  // device after it is really a leftover, not one that is just being made.
  const jobsNow = jobs.all();
  const on = load(file).devices.filter(d => d.remote && existsSync(keys(file, d.id))).map(d => d.id), tunnel = join(dirname(file), 'SidecarTunnel');
  for (const name of jobsNow) if (!on.some(id => label(id) === name)) name === single ? jobs.stop(name) : end(file, name.slice(single.length + 1), jobs);
  // Key files of no device: a stop that was cut short. Under the lock, where turning it on writes its key, and by the devices
  // of that moment.
  if (existsSync(folder(file))) update(file, state => {
    const mine = state.devices.filter(d => d.remote).map(d => d.id);
    for (const name of readdirSync(folder(file))) if (!mine.includes(name.replace(/\.json(\.next)?$/, ''))) rmSync(join(folder(file), name), { force:true });
    return false;
  });
  const running = jobs.all();
  for (const id of on) {
    if (old.includes(id) || !running.includes(label(id))) jobs.start(label(id), tunnel, keys(file, id));
    else if (fresh) jobs.restart(label(id));
  }
}

/// Uninstall.command.
export function stopAll(jobs = agent) { for (const name of jobs.all()) jobs.stop(name); }
