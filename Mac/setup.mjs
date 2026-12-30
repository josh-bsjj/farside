import { execFileSync, spawnSync } from 'node:child_process';
import { createPrivateKey, X509Certificate } from 'node:crypto';
import { once } from 'node:events';
import { copyFileSync, existsSync, mkdirSync, readFileSync, realpathSync, renameSync, rmSync, writeFileSync } from 'node:fs';
import { homedir, networkInterfaces } from 'node:os';
import { join } from 'node:path';
import { connect as tlsConnect } from 'node:tls';
import { createInterface } from 'node:readline/promises';
import { accountKey, Problem } from './aside.mjs';
import { identity, invite, kind, onlyTailscale, revoke } from './bridge.mjs';
import { load, remove, update } from './devices.mjs';
import { agent as pushAgent, configuration, syncWatcher, writePrivate } from './push.mjs';
import { agent, stopAll, sync } from './remote.mjs';

process.umask(0o077);
const label = 'local.sidecar.chat.mac';
const domain = 'gui/' + process.getuid();
const home = homedir();
const dir = join(home, 'Library/Application Support/SidecarChat');
const config = join(dir, 'pairing.json');
const host = join(dir, 'SidecarHost');
const agents = join(home, 'Library/LaunchAgents');
const plist = join(agents, label + '.plist');
const service = domain + '/' + label;
const run = (bin, args, input) => execFileSync(bin, args, { input, stdio:['pipe','pipe','pipe'] });
const loaded = () => spawnSync('/bin/launchctl',['print', service], {stdio:'ignore'}).status === 0;

function routes() {
  const privateIPs = new Map(Object.entries(networkInterfaces()).flatMap(([name, all]) =>
    all.filter(i => !i.internal && kind(i.address)).map(i => [i.address, name])));
  // The standalone or Homebrew CLI, the App Store app's own binary, else any `tailscale` on PATH.
  let tail = '';
  for (const bin of ['/usr/local/bin/tailscale', '/opt/homebrew/bin/tailscale', '/Applications/Tailscale.app/Contents/MacOS/Tailscale', 'tailscale']) {
    const ts = spawnSync(bin, ['ip','-4'], {encoding:'utf8', timeout:3000});
    if (ts.status === 0) { tail = ts.stdout.trim(); break; }
  }
  return [...privateIPs].map(([ip, name]) => ({ip, name, tail:ip === tail}));
}

async function choose(mode) {
  const choices = routes();
  if (mode === 'both') {
    const tail = choices.find(r => r.tail);
    if (!tail) throw new Problem('Connect Tailscale and retry.');
    const wifi = run('/usr/sbin/ipconfig',['getifaddr','en0']).toString().trim();
    if (!choices.some(r => r.ip === wifi && !r.tail)) throw new Problem('Check the Wi-Fi address.');
    return [tail.ip, wifi];
  }
  if (!choices.length) throw new Problem('Connect Wi-Fi or Tailscale and retry.');
  console.log('How will your iPhone or iPad reach this Mac? Tailscale works away from home.');
  console.log('With a Wi-Fi address chosen, Farside answers on every private network this Mac joins. With only Tailscale, it answers on Tailscale alone.');
  // Docker, VPNs and virtual machines add private addresses too, so name the Wi-Fi one.
  const wifi = spawnSync('/usr/sbin/networksetup',['-listallhardwareports'],{encoding:'utf8'}).stdout?.match(/Wi-Fi\nDevice: (\w+)/)?.[1];
  choices.forEach((r,i) => console.log(i+1, r.ip, r.tail ? 'Tailscale' : r.name === wifi ? 'Wi-Fi' : `Other network (${r.name})`));
  const term = createInterface({input:process.stdin, output:process.stdout});
  try {
    const selection = await term.question('Address numbers to enable, separated by commas (Enter cancels): ');
    const ips = [...new Set(selection.split(',').map(n => choices[Number(n.trim())-1]?.ip))];
    if (ips.includes(undefined) || ips.length > 8) throw new Problem('No valid selection. Nothing changed.');
    return ips;
  } finally { term.close(); }
}

function pair(hosts, pin, account) {
  const invitation = invite(config, hosts, pin, account, undefined, agent);
  console.log('Scan the code with Farside on your iPhone or iPad. It expires in three minutes. Devices already paired stay paired.');
  run(join(import.meta.dirname, 'SidecarHost'), ['qr'], JSON.stringify(invitation));
}

function agentXML(hosts) {
  const plan = {
    Label:label, ProgramArguments:[host,'activate',process.argv0.startsWith('/') ? process.argv0 : process.execPath,join(dir,'bridge.mjs')],
    // One listener on every address; bridge.mjs keeps only connections that arrive on the approved addresses or the
    // iPhone's Personal Hotspot. hosts stays in pairing.json for that check and for the pairing code.
    Sockets:{Listeners:[{SockFamily:'IPv4', SockType:'stream', SockProtocol:'TCP', SockNodeName:'0.0.0.0', SockServiceName:'47518',
      Bonjour:'farside'}]}, // launchd advertises _farside._tcp itself; nothing else runs while idle
    ThrottleInterval:3, ProcessType:'Background', LimitLoadToSessionType:'Aqua',
    // launchd starts the helper without your shell's variables: keep a custom Aside CLI path.
    ...(process.env.FARSIDE_ASIDE ? { EnvironmentVariables:{ FARSIDE_ASIDE:process.env.FARSIDE_ASIDE } } : {})
  };
  return run('/usr/bin/plutil',['-convert','xml1','-o','-','-'],JSON.stringify(plan));
}

function reachable(ip, pin) {
  return new Promise(resolve => {
    // No token is sent. Require the installed certificate, including on a different private network.
    const s = tlsConnect({host:ip, port:47518, rejectUnauthorized:false});
    const finish = ok => { s.destroy(); resolve(ok); };
    s.setTimeout(4000, () => finish(false));
    s.once('error', () => finish(false));
    s.once('secureConnect', () =>
      finish(s.getPeerCertificate().fingerprint256?.replaceAll(':','').toLowerCase() === pin));
  });
}

// The addresses for the pairing code. When a saved one is gone (a new Wi-Fi address), use the Mac's private addresses
// now, plus a saved Tailscale address that is only switched off. The one listener (0.0.0.0) answers on all of them and
// the phone pins the certificate, so an address change never needs a reinstall.
export function currentHosts(saved, local) {
  if (saved.every(ip => local.includes(ip)) || onlyTailscale(saved)) return saved; // never widen a Tailscale-only install
  return [...new Set([...saved.filter(ip => local.includes(ip) || kind(ip) === 'Tailscale / private VPN'), ...local])].slice(0, 8);
}

async function ensureListeners(hosts, pin) {
  const local = routes().map(r => r.ip), now = currentHosts(hosts, local);
  const available = now.filter(ip => local.includes(ip));
  if (!available.length) throw new Problem('Connect Wi-Fi or Tailscale and retry.');
  if (now !== hosts) {
    update(config, state => { state.hosts = now; }); // keeps the pin, account and every device's access
    console.log('Updated the Mac’s addresses:', now.join(', '));
  }
  const ready = async () => (await Promise.all(available.map(ip => reachable(ip, pin)))).every(Boolean);
  if (loaded() && await ready()) return now;
  // The VPN may have come up after launchd tried to bind at login.
  if (loaded()) run('/bin/launchctl',['bootout',service]);
  run('/bin/launchctl',['bootstrap',domain,plist]);
  if (!await ready()) throw new Problem('Could not reach the selected addresses. Check the login agent and Keychain.');
  return now;
}

// SidecarTunnel is missing when Rust isn't installed: everything but Connect from anywhere works without it.
const resources = ['SidecarBrowse','SidecarVideo','catalog.mjs','devices.mjs','aside.mjs','push.mjs','watch.mjs','refresh.mjs','remote.mjs','video.mjs','SidecarTunnel','bridge.mjs']
  .filter(name => name !== 'SidecarTunnel' || existsSync(join(import.meta.dirname, name)));

async function install(mode) {
  // The folder alone doesn't mean installed: release.mjs --setup may have made it first, for release.json.
  if (existsSync(plist) || existsSync(config) || existsSync(host) || loaded())
    throw new Problem('Already installed. Use Pair.command or run Uninstall.command before changing the installation.');
  const {identity:account} = await accountKey(); // before the questions: without Aside there is nothing to install
  const hosts = await choose(mode);
  const pem = identity();
  const pin = new X509Certificate(pem).fingerprint256.replaceAll(':','').toLowerCase();
  const xml = agentXML(hosts);
  mkdirSync(agents, {recursive:true});
  mkdirSync(dir, {recursive:true, mode:0o700});
  try {
    for (const name of ['SidecarHost',...resources])
      copyFileSync(join(import.meta.dirname,name),join(dir,name));
    run(host,['store'],pem);
    pem.fill(0);
    update(config, state => { Object.assign(state, {hosts,pin,account}); });
    writeFileSync(plist,xml,{flag:'wx',mode:0o600});
    run('/bin/launchctl',['bootstrap',domain,plist]);
    if (!loaded()) throw new Problem('macOS did not load the login agent.');
  } catch {
    throw new Problem('Setup failed. Run Uninstall.command to remove the partial install before retrying.');
  }
  console.log(`Installed on port 47518, on ${onlyTailscale(hosts) ? 'Tailscale only' : 'the private networks this Mac joins'}. Keep the Mac awake and signed in.`);
  if (mode !== 'both') {
    await ensureListeners(hosts,pin);
    pair(hosts,pin,account);
  }
}

// The next request starts the helper again, with the new files. An old one would stay for as long as a phone keeps asking.
// Only this home folder's: the label is the same for every copy of these files.
function endHelper() {
  const job = spawnSync('/bin/launchctl', ['print', service], {encoding:'utf8'});
  if (job.status === 0 && job.stdout.includes(host + '\n')) spawnSync('/bin/launchctl', ['kill', 'SIGTERM', service], {stdio:'ignore'});
}

const single = () => !JSON.parse(readFileSync(config, 'utf8')).devices; // as an older helper wrote it
const readable = () => { try { return !!load(config); } catch { return false; } };

// Devices.command: lists the paired devices, and signs one out. The others keep their pairing.
// `node Mac/setup.mjs devices <id>` removes that one without asking.
async function devices(id) {
  const all = load(config).devices;
  if (!all.length) return console.log('No device is paired. Run Pair.command to pair one.');
  let chosen = all.find(d => d.id === id);
  if (id && !chosen) throw new Problem('No paired device has that ID. Nothing changed.');
  if (!chosen) {
    console.log('Paired with this Mac:');
    all.forEach((d, i) => console.log(i + 1, d.name, '·', d.added ? 'paired ' + new Date(d.added).toLocaleString() : 'paired before this list existed',
      ...d.remote ? ['· Connect from Anywhere'] : [], `· ${d.id}`));
    const term = createInterface({input:process.stdin, output:process.stdout});
    try {
      const closed = once(term, 'close').then(() => ''); // Control-D
      const answer = (await Promise.race([term.question('Number of the device to sign out (Enter changes nothing): '), closed])).trim();
      if (!answer) return console.log('Nothing changed.');
      chosen = /^[0-9]+$/.test(answer) ? all[Number(answer) - 1] : undefined;
      if (!chosen) throw new Problem('No valid selection. Nothing changed.');
    } finally { term.close(); }
  }
  if (!remove(config, chosen.id)) throw new Problem('That device was already signed out.');
  sync(config);
  console.log(`Signed out ${chosen.name}. The other devices stay paired.`);
}

// Notifications.command: alerts through Apple's push service, for people with an Apple Developer membership. It asks for the
// key's file and what it is for, puts the key in the login Keychain, and keeps the rest in push.json. Each device then turns
// alerts on for itself. `off` removes all of it.
async function notifications(mode) {
  const program = join(dir, 'SidecarPush'), settings = join(dir, 'push.json');
  const off = () => {
    // Every device's registration goes too, so nothing starts again by itself after another setup.
    update(config, state => { for (const d of state.devices) delete d.push; });
    pushAgent.stop();
    // The installed copy may be gone while the key is not: the one in the package removes it just the same.
    const remover = [program, join(import.meta.dirname, 'SidecarPush')].find(existsSync);
    if (remover) run(remover,['remove']);
    for (const f of [program, settings, join(dir, 'push-state.json')]) rmSync(f, {force:true});
    console.log('Alerts are off for all devices,', remover ? 'and the key is gone from this Mac’s Keychain.' : 'but SidecarPush is missing, so the key may still be in this Mac’s Keychain: open Keychain Access and delete “local.sidecar.chat.push”.',
      'The key itself still works: revoke it at developer.apple.com if you no longer use it.');
  };
  if (mode === 'off') return off();
  const now = configuration(config), term = createInterface({input:process.stdin, output:process.stdout});
  const closed = once(term, 'close').then(() => ''), ask = async text => (await Promise.race([term.question(text), closed])).trim();
  try {
    if (now) {
      console.log('Alerts are set up with key', now.key, 'for', Object.entries(now.topics).map(([id, e]) => `${id} (${e.join(', ')})`).join(', '));
      const answer = await ask('Type "off" to remove them, "new" to set up another key (Enter changes nothing): ');
      if (answer === 'off') return off();
      if (answer !== 'new') return console.log('Nothing changed.');
    }
    console.log('You need an APNs key (.p8) from developer.apple.com > Keys, best limited to this one app and environment, and Farside built with it (see the README).');
    const path = (await ask('Path of the .p8 file (drag it here; Enter cancels): ')).replace(/^'(.*)'$/, '$1').replace(/\\(.)/g, '$1');
    if (!path) return console.log('Nothing changed.');
    let pem;
    try { pem = readFileSync(path); signerOf(pem); } catch { throw new Problem('That file is no APNs key. Nothing changed.'); }
    const guess = path.match(/AuthKey_([A-Z0-9]{10})\.p8$/)?.[1];
    const key = (await ask(`Key ID${guess ? ` (Enter for ${guess})` : ''}: `)) || guess, team = await ask('Team ID: '), topic = await ask('Farside’s bundle ID: ');
    const environment = (await ask('Environment, sandbox for a build from Xcode, else production (Enter for sandbox): ')) || 'sandbox';
    if (![key, team].every(v => /^[A-Z0-9]{10}$/.test(v ?? '')) || !/^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$/.test(topic) || !['sandbox','production'].includes(environment))
      throw new Problem('The key and team IDs have 10 letters and digits, and the bundle ID looks like com.example.farside. Nothing changed.');
    copyFileSync(join(import.meta.dirname, 'SidecarPush'), program);
    run(program, ['store'], pem);
    pem.fill(0);
    writePrivate(settings, { team, key, topics:{ [topic]:[environment] } });
    syncWatcher(config, pushAgent, true);
    console.log('Set up. In Farside, turn alerts on under Settings > Notifications. You can delete the .p8 file here once you keep a copy somewhere safe.');
  } finally { term.close(); }
}
const signerOf = pem => { const k = createPrivateKey(pem); if (k.asymmetricKeyType !== 'ec' || k.asymmetricKeyDetails?.namedCurve !== 'prime256v1') throw new Error(); };

async function main(action,mode) {
  if (action === 'install') return install(mode);
  if (action === 'autorenew') return (await import('./refresh.mjs')).install(join(import.meta.dirname, '..'));
  if (action === 'update') {
    if (!existsSync(config) || !existsSync(host) || !existsSync(plist)) throw new Problem('Run Install.command first.');
    // Stage complete files before replacing any. Keep the launch agent, TLS identity and pairing intact.
    for (const name of resources) copyFileSync(join(import.meta.dirname,name),join(dir,name + '.next'));
    for (const name of resources) renameSync(join(dir,name + '.next'),join(dir,name));
    endHelper();
    // Connect from anywhere, where it is on: use the new SidecarTunnel. An older helper's pairing.json stays as it is here:
    // the new helper takes it over when it starts (Mac/devices.mjs), so no old one still running ever meets the new shape.
    if (readable() && !single()) sync(config, true);
    if (readable()) syncWatcher(config, pushAgent, true); // alerts, where a device has them on: with the new files
    // Older installs listen only on the addresses chosen at install. Move them to the single listener, so the iPhone's
    // Personal Hotspot works too. Only a real launchd file with per-address listeners is rewritten.
    const agent = readFileSync(plist,'utf8');
    if (agent.includes('<key>SockNodeName</key>') && (!agent.includes('<string>0.0.0.0</string>') || !agent.includes('<key>Bonjour</key>'))) {
      const {hosts} = load(config);
      writeFileSync(plist,agentXML(hosts),{mode:0o600});
      if (loaded()) run('/bin/launchctl',['bootout',service]);
      run('/bin/launchctl',['bootstrap',domain,plist]);
      console.log('The helper now also answers on any Wi-Fi it shares with your iPhone, and on its Personal Hotspot.');
    }
    console.log('Updated. Close Farside on the phone for 15 seconds, then reconnect. Pairing is unchanged.');
    return;
  }
  if (action === 'unpair') {
    if (!existsSync(config)) throw new Problem('No Farside installation found.');
    const count = load(config).devices.length;
    revoke(config);
    sync(config); // Connect from anywhere was theirs
    return console.log(count ? `Signed out ${count === 1 ? 'the paired device' : `all ${count} paired devices`}. Run Pair.command to pair again.` : 'No device was paired.');
  }
  if (action === 'notifications') {
    if (!existsSync(config)) throw new Problem('Run Install.command first.');
    return notifications(mode);
  }
  if (action === 'devices') {
    if (!existsSync(config)) throw new Problem('No Farside installation found.');
    return devices(mode);
  }
  if (action === 'pair' || action === 'repair') {
    if (!existsSync(config) || !existsSync(plist)) throw new Problem('Run Install.command first.');
    const {hosts,pin} = load(config);
    const live = await ensureListeners(hosts,pin);
    if (action === 'repair') return console.log('Farside is reachable. Existing pairings kept.');
    const account = await accountKey();
    return pair(live,pin,account.identity);
  }
  if (action !== 'uninstall' || !(existsSync(dir) || existsSync(plist) || loaded())) throw new Problem('No Farside installation found.');
  if (loaded()) run('/bin/launchctl',['bootout',service]);
  (await import('./refresh.mjs')).uninstall(); // the auto-renew agent runs a script inside the folder removed below
  if (readable()) { revoke(config); sync(config); } // no token or key goes to the Trash
  stopAll(); // the tunnels of Connect from anywhere
  pushAgent.stop(); // alerts, and their key
  if (existsSync(join(dir, 'SidecarPush'))) run(join(dir, 'SidecarPush'),['remove']);
  const remover = existsSync(host) ? host : join(import.meta.dirname, 'SidecarHost');
  if (existsSync(remover)) run(remover,['remove']);
  const paths = [dir,plist].filter(p=>existsSync(p));
  if (paths.length) run('/usr/bin/trash',paths);
  console.log('Removed the Farside listener, login agent and Keychain identity.');
}

if (process.argv[1] && import.meta.filename === realpathSync(process.argv[1])) {
  try { await main(...process.argv.slice(2)); }
  catch (e) {
    console.error(e instanceof Problem ? e.message : 'Farside setup stopped. Check Aside, Node.js, Keychain and your private connection.');
    process.exitCode=1;
  }
}
