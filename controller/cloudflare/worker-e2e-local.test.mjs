// Opt-in: runs e2e_local.mjs on a local workerd (Miniflare) with outbound
// network denied by a macOS sandbox profile (loopback only). Skipped unless
// both variables are set:
//   STUDIO_MINIFLARE_NODE_MODULES  a node_modules folder that holds miniflare
//   STUDIO_E2E_STATE_ROOT          an existing folder for this run's state, HOME and TMPDIR
import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { existsSync, mkdtempSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
const modules = process.env.STUDIO_MINIFLARE_NODE_MODULES, root = process.env.STUDIO_E2E_STATE_ROOT;
const ready = modules && root && existsSync(join(modules, 'miniflare/dist/src/index.js')) && existsSync(root);
test('local workerd end to end, offline: enroll, admit, pipe, refuse, owner route, budget, delete', { skip: ready ? false : 'set STUDIO_MINIFLARE_NODE_MODULES and STUDIO_E2E_STATE_ROOT' }, () => {
  const run = mkdtempSync(join(root, 'e2e-'));
  const [home, tmp, state] = ['home', 'tmp', 'state'].map(d => mkdtempSync(join(run, d + '.')));
  const profile = join(run, 'offline.sb');
  writeFileSync(profile, '(version 1)\n(allow default)\n(deny network-outbound)\n(allow network-outbound (remote ip "localhost:*"))\n' +
    '(allow network-outbound (remote unix-socket))\n(deny network-inbound)\n(allow network-inbound (local ip "localhost:*"))\n');
  const script = fileURLToPath(new URL('./e2e_local.mjs', import.meta.url));
  const sandbox = existsSync('/usr/bin/sandbox-exec');
  const command = sandbox ? '/usr/bin/sandbox-exec' : process.execPath;
  const argv = [...(sandbox ? ['-f', profile, process.execPath] : []), script, '--miniflare', modules, '--state', state];
  const result = spawnSync(command, argv, { encoding: 'utf8', timeout: 120_000,
    env: { PATH: '/usr/bin:/bin', HOME: home, TMPDIR: tmp + '/', XDG_CONFIG_HOME: join(home, '.config'), WRANGLER_SEND_METRICS: 'false' } });
  assert.equal(result.status, 0, (result.stdout ?? '') + (result.stderr ?? ''));
  const summary = JSON.parse(result.stdout.trim().split('\n').at(-1));
  assert.equal(summary.e2e, 'passed');
  assert.ok(summary.checks >= 26);
});
