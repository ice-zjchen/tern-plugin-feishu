import assert from 'node:assert/strict';
import { readFile, rm, writeFile } from 'node:fs/promises';
import { join } from 'node:path';
import test from 'node:test';
import { listCases, prepareRun, requestHash, runExperimentCase, writeReport } from './experiment.mjs';

const readJson = async path => JSON.parse(await readFile(path, 'utf8'));

test('case selection rejects unsafe and unknown IDs, rather than replaying another fixture', async () => {
  const [only, ...others] = await listCases('readonly-thread');
  assert.equal(only.id, 'readonly-thread');
  assert.deepEqual(others, []);
  await assert.rejects(listCases('../readonly-thread'), /无效 --case/);
  await assert.rejects(listCases('no-such-case'), /没有匹配的用例/);
  await assert.rejects(runExperimentCase(only, { recording: '../perfect' }), /无效 --recording/);
});

test('live saves each turn before dispatching the next; replay checks both request fields for every turn', async t => {
  const model = 'test-model';
  const live = await prepareRun('live', { model, case: 'readonly-thread' });
  t.after(() => rm(live.out, { recursive: true, force: true }));
  const [fixture] = live.cases;
  const path = join(live.out, 'recordings', `${fixture.id}.json`);
  const builtin = await readJson(new URL('./recordings/perfect/readonly-thread.json', import.meta.url));
  const requests = [];
  const first = { text: builtin[0].text, cost: 0, latencyMs: 15 };
  const capture = await runExperimentCase(fixture, { model, outputDir: live.out, async transport(request, index) {
    requests.push(request);
    if (index === 0) return first;
    assert.deepEqual(await readJson(path), [{ promptSha256: builtin[0].promptSha256, ...first }]);
    return { text: builtin[index].text, latencyMs: 25 };
  } });
  assert.deepEqual(capture.calls.map(call => call.promptSha256), builtin.map(entry => entry.promptSha256));
  assert.deepEqual((await writeReport(live, [capture])).usage, { turns: 2, cost: null, latencyMs: 40 });
  const replay = await prepareRun('replay', { recording: live.name, case: fixture.id });
  t.after(() => rm(replay.out, { recursive: true, force: true }));
  assert.equal(replay.recordedModel, model);
  assert.equal(replay.datasetSha256, live.datasetSha256);
  assert.deepEqual(await runExperimentCase(fixture, { recording: live.name, transport: null }), capture);

  const records = await readJson(path);
  async function rejects(second, error) {
    await writeFile(path, JSON.stringify([records[0], second]));
    await assert.rejects(runExperimentCase(fixture, { recording: live.name }), error);
  }
  await t.test('refuses raw replies and omitted hashes', async () => {
    await rejects(JSON.parse(records[1].text), /批次 2 缺少有效的录制提示词指纹/);
    await rejects({ text: records[1].text }, /批次 2 缺少有效的录制提示词指纹/);
  });
  for (const field of ['system', 'prompt']) {
    await t.test(`refuses a changed batch-two ${field}`, async () => {
      const promptSha256 = requestHash({ ...requests[1], [field]: requests[1][field] + '\nchanged' });
      await rejects({ ...records[1], promptSha256 }, /批次 2 的提示词与实录不一致/);
    });
  }
});
