// Several Macs on one device (iOS/Macs.swift, iOS/API.swift): migration and storage in memory, then two helpers on loopback.
import test from 'node:test';
import assert from 'node:assert/strict';
import { execFile, execFileSync } from 'node:child_process';
import { X509Certificate } from 'node:crypto';
import { mkdtempSync, rmSync } from 'node:fs';
import { request } from 'node:https';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { identity, invite, serve } from '../Mac/bridge.mjs';

test('one device, two Macs: migration in place, and nothing of one ever reaches the other', async t => {
  const dir = mkdtempSync(join(tmpdir(), 'sidecar-macs-')), hosts = ['127.0.0.1'], got = { A:[], B:[] }, setups = [];
  t.after(() => rmSync(dir, { recursive:true }));
  const binary = join(dir, 'macs');
  execFileSync('swiftc', ['iOS/API.swift', 'iOS/Macs.swift', 'iOS/Projects.swift', 'iOS/Push.swift', 'iOS/Reach.swift', 'Tests/MacsClient.swift', '-o', binary], { stdio:['ignore', 'ignore', 'inherit'] });
  for (const name of ['A', 'B']) {
    const pem = identity(hosts), file = join(dir, name + '.json'), pin = new X509Certificate(pem).fingerprint256.replaceAll(':', '').toLowerCase();
    const { code } = invite(file, hosts, pin, name);
    const bridge = await serve(pem, [{ host:hosts[0], port:0 }], file, async ({ action, prompt }) => {
      got[name].push(prompt ?? action);
      if (action === 'sessions') return [{ id:'same-id', title:name, status:'idle', updatedAt:'2026-09-01T00:00:00Z' }];
      if (/^slow/.test(prompt ?? '')) await new Promise(r => setTimeout(r, 1500));
      if (prompt === 'lost') bridge.servers[0].closeAllConnections();
      return { id:'same-id', answer:`${name}: ${prompt}` };
    }, 60_000);
    t.after(bridge.close);
    const { port } = bridge.servers[0].address();
    // The helper answers macInfo itself, with the name of the Mac these tests run on: give each its own.
    const [handler] = bridge.servers[0].listeners('request');
    bridge.servers[0].removeListener('request', handler).on('request', (req, res) => {
      const end = res.end.bind(res);
      res.end = body => end(/^\{"name":/.test(body) ? JSON.stringify({ name }) : body);
      handler(req, res);
    });
    const access = await new Promise((resolve, reject) => {
      const req = request({ host:hosts[0], port, method:'POST', path:'/pair', ca:pem, agent:false,
        headers:{ 'Content-Type':'application/json', Authorization:'Bearer ' + code } }, async res => resolve(JSON.parse(Buffer.concat(await res.toArray())).access));
      req.on('error', reject).end('{}');
    });
    setups.push({ hosts, port, pin, code:access });
  }
  const out = await new Promise((resolve, reject) => {
    const child = execFile(binary, [], { timeout:60_000 }, (error, stdout) => error ? reject(new Error(stdout || error.message)) : resolve(stdout));
    child.stdin.end(setups.map(s => JSON.stringify(s)).join('\n') + '\n');
  });
  assert.match(out, /ok/);
  for (const once of ['slow', 'lost']) assert.equal(got.A.filter(x => x === once).length, 1, once + ': sent once');
  assert.deepEqual([...got.A, ...got.B].filter(x => /^leak/.test(x)), [], 'nothing went over a way that was shut out');
  assert.ok(!got.B.includes('slow') && !got.B.includes('for A') && !got.A.includes('quick'));
});
