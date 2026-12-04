import assert from 'node:assert/strict';
import test from 'node:test';
import { readFile } from 'node:fs/promises';
import { runCase } from './bridge.mjs';

const load = async path => JSON.parse(await readFile(new URL(path, import.meta.url), 'utf8'));

test('the next prompt sees committed predictions, not labels; rejected readonly citation cannot update the topic', async () => {
  const fixture = await load('./cases/readonly-thread.json');
  const replies = (await load('./recordings/flawed/readonly-thread.json')).map(entry => JSON.parse(entry.text));
  fixture.gold.topics.retention.milestones[0].summary = '仅供评分的隐藏文字';
  replies[0].routes[0].title = '仅由模型给出的状态标记';
  const trace = await runCase(fixture, ({ system, prompt }, i) => {
    assert.ok(!system.includes('仅供评分的隐藏文字') && !prompt.includes('仅供评分的隐藏文字'));
    assert.equal(prompt.includes('仅由模型给出的状态标记'), i === 1);
    return JSON.stringify(replies[i]);
  });
  assert.deepEqual(trace.turns[1].units[0].readonly, ['readonly_1', 'readonly_2']);
  assert.deepEqual(trace.turns[1].units[0].visible, ['readonly_3']);
  assert.deepEqual(trace.turns[1].failed, ['oc_retention:readonly_1']);
  assert.deepEqual(trace.topics[0].ids, ['readonly_1', 'readonly_2']);
  assert.deepEqual(trace.topics[0].progress.map(p => p.summary), [replies[0].routes[0].progress.summary]);
});
