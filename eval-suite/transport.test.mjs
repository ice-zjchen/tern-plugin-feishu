import assert from 'node:assert/strict';
import test from 'node:test';
import { mkdtemp, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { stageLaunch } from './bridge.mjs';
import { readEvents } from './live.mjs';

// Exercise the boundary without calling omp, using credentials or opening a socket.
test('cluster command has native isolation, explicit model, marked stdin and a private overlay', async () => {
  const root = await mkdtemp(join(tmpdir(), 'eval-stage-test-'));
  try {
    await assert.rejects(async () => stageLaunch(root, '观察协议', 'synthetic', '--no-tools  only disable built-ins'));
    const launch = await stageLaunch(root, '观察协议', 'synthetic', '--no-tools  load no MCP, LSP, extensions, custom tools or memory');
    assert.equal(launch.cwd, join(root, 'stage-runtime', 'cluster'));
    assert.equal(launch.config, join(launch.cwd, 'config.yml'));
    assert.deepEqual(launch.overlay.workspace.additionalDirectories, []);
    assert.deepEqual(launch.overlay.skills.customDirectories, []);
    for (const flag of ['--no-tools', '--no-session', '--no-extensions', '--no-context-files', '--no-rules', '--no-skills', '--no-lsp', '--no-pty', '--no-prewalk']) {
      assert.ok(launch.argv.includes(flag), flag);
    }
    assert.ok(!launch.argv.includes('--extension') && !launch.argv.includes('--resume'));
    assert.equal(launch.argv[launch.argv.indexOf('--model') + 1], 'synthetic');
    assert.equal(launch.argv[launch.argv.indexOf('--system-prompt') + 1], '观察协议');
    assert.equal(launch.prefix, '<!-- feishu-workbench:v1 stage=cluster -->\n');
  } finally { await rm(root, { recursive: true, force: true }); }
});

test('uses final assistant text, sums reported charges, and never treats a provider error as a prediction', () => {
  const turn = (content, total, extra = {}) => JSON.stringify({ type: 'turn_end', message: { content, usage: { cost: { total } }, ...extra } });
  const text = text => ({ type: 'text', text });
  assert.deepEqual(readEvents([turn([text('中间消息')], 0.25), turn([text('最'), text('后')], 0.5)].join('\n')), { text: '最后', cost: 0.75 });
  assert.equal(readEvents(turn([], undefined)).cost, null);
  assert.equal(readEvents(turn([text('部分回答')], 0, { stopReason: 'error', errorMessage: '限流' })).error, '限流');
  assert.ok(readEvents(turn([{ type: 'toolCall' }], 0)).error);
});
