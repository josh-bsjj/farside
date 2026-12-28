// Aside's projects, read-only: what the helper reads from a made-up state.db, and what the app makes of it.
import test from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import { connect, Problem } from '../Mac/aside.mjs';
import { projects, sessionDetails } from '../Mac/catalog.mjs';

const folder = t => { const dir = mkdtempSync(join(tmpdir(), 'sidecar-projects-')); t.after(() => rmSync(dir, { recursive:true })); return dir; };
const schema = `CREATE TABLE projects (id TEXT PRIMARY KEY, name TEXT NOT NULL, workspace_path TEXT, archived_at INTEGER);
  CREATE TABLE sessions (id TEXT PRIMARY KEY, project_id TEXT REFERENCES projects(id) ON DELETE SET NULL, incognito INTEGER DEFAULT 0, archived_at INTEGER, parent_id TEXT, model TEXT DEFAULT '{}',
    title TEXT, status TEXT, ephemeral INTEGER, trigger TEXT, created_at INTEGER, updated_at INTEGER, read_at INTEGER, pinned_at INTEGER);`;

test('projects come with their IDs, also empty, archived and same-named ones, and nothing private', async t => {
  const home = folder(t), root = join(home, '.aside/u/37');
  mkdirSync(root, { recursive:true });
  const db = new DatabaseSync(join(root, 'state.db'));
  t.after(() => db.close());
  db.exec(schema + `PRAGMA foreign_keys = ON;
    INSERT INTO projects VALUES ('p1','Trips','/Users/me/secret-folder',NULL), ('p2','Trips','/x',NULL), ('p3',' Em\npty ','/x',NULL), ('p4','Done','/x',5), ('p5','  ','/x',NULL);
    INSERT INTO sessions (id,project_id,incognito,title,updated_at) VALUES ('a','p1',0,'A',1), ('b','p2',0,'B',1), ('c',NULL,0,'C',1), ('private','p1',1,'P',1);`);
  const all = projects(root);
  assert.deepEqual(all, [{ id:'p5', name:'Untitled project' }, { id:'p3', name:'Em pty' }, { id:'p4', name:'Done', archived:true }, { id:'p1', name:'Trips' }, { id:'p2', name:'Trips' }]
    .sort((a, b) => all.findIndex(p => p.id === a.id) - all.findIndex(p => p.id === b.id)));
  assert.ok(!JSON.stringify(all).includes('secret'), 'never the folder');

  const seen = [], perform = await connect(async args => { seen.push(args.join(' ')); if (args[0] === 'account') return { account:{ id:37, createdAt:1 } }; return { sessions:[] }; }, undefined, home);
  assert.deepEqual(await perform({ action:'projects' }), all);
  const list = () => perform({ action:'sessions' }).then(rows => Object.fromEntries(rows.map(s => [s.id, [s.projectID, s.project]])));
  const details = ids => Object.fromEntries([...sessionDetails(root, ids)].map(([id, s]) => [id, [s.projectID, s.project]]));
  assert.deepEqual(details(['a', 'b', 'c', 'private']), { a:['p1', 'Trips'], b:['p2', 'Trips'], c:[undefined, undefined] });
  db.exec("UPDATE projects SET name = 'Japan' WHERE id = 'p1'");
  assert.deepEqual(details(['a']), { a:['p1', 'Japan'] }, 'renamed: the same ID');
  db.exec("DELETE FROM projects WHERE id = 'p1'");
  assert.deepEqual([details(['a']), projects(root).some(p => p.id === 'p1')], [{ a:[undefined, undefined] }, false], 'removed: in no project');
  await list();
  assert.ok(seen.every(c => /^account status|session list/.test(c)), 'only reads: ' + seen);
});

test('an Aside without projects has none, and a database that can\'t be read says so', async t => {
  const home = folder(t), root = join(home, '.aside/u/37');
  mkdirSync(root, { recursive:true });
  const perform = await connect(async () => ({ account:{ id:37, createdAt:1 } }), undefined, home);
  assert.deepEqual(await perform({ action:'projects' }), []);
  new DatabaseSync(join(root, 'state.db')).close();
  assert.deepEqual(await perform({ action:'projects' }), []);
  writeFileSync(join(root, 'state.db'), 'not a database, but long enough to be read as one. '.repeat(50));
  await assert.rejects(perform({ action:'projects' }), new Problem('Couldn’t read the projects on the Mac. Try again.'));
});

test('the phone can\'t set or change a project: Aside\'s tools have no way to', async t => {
  const home = folder(t), calls = [];
  const perform = await connect(async args => { calls.push(args); return args[0] === 'account' ? { account:{ id:37, createdAt:1 } } : { session:{ id:'new' }, answer:'x' }; }, undefined, home);
  await perform({ action:'new', prompt:'Hi', projectID:'p1', project:'Trips' });
  const run = calls.find(a => a.includes('exec'));
  assert.ok(!run.some(a => /p1|Trips|project/i.test(a)), 'no made-up option, and nothing added to the prompt');
  await assert.rejects(perform({ action:'moveToProject', id:'new', path:'p1' }), Problem);
  // Aside's storage is only ever opened to read.
  assert.match(readFileSync('Mac/catalog.mjs', 'utf8'), /new DatabaseSync\(file, \{ readOnly: true \}\)/);
});

test('the app chooses by ID: same names, empty, renamed and removed projects, older helpers', t => {
  const binary = join(folder(t), 'projects');
  execFileSync('swiftc', ['iOS/API.swift', 'iOS/Reach.swift', 'iOS/Projects.swift', 'iOS/Push.swift', 'iOS/Macs.swift', 'Tests/ProjectsClient.swift', '-o', binary], { stdio:['ignore', 'ignore', 'inherit'] });
  assert.match(execFileSync(binary, { encoding:'utf8' }), /ok/);
});
