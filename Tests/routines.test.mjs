import { test } from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

test('routines: schedules in words, grouped by when they run next, and filtered', t => {
  const dir = mkdtempSync(join(tmpdir(), 'farside-routines-'));
  t.after(() => rmSync(dir, { recursive:true }));
  const binary = join(dir, 'routines');
  execFileSync('swiftc', ['iOS/API.swift', 'iOS/Reach.swift', 'iOS/Projects.swift', 'iOS/Push.swift', 'iOS/Macs.swift', 'iOS/Schedule.swift', 'Tests/ScheduleClient.swift', '-o', binary], { stdio:['ignore', 'ignore', 'inherit'] });
  assert.match(execFileSync(binary, { encoding:'utf8' }), /^ok/);
  // The screen has only the words, never the rule.
  const screen = readFileSync('iOS/Extras.swift', 'utf8');
  assert.deepEqual(screen.match(/routine\.schedule\b.*/g), ['routine.schedule)']);
});
