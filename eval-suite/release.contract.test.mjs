import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import test from 'node:test';
import { runCase } from './bridge.mjs';
import { requestHash } from './experiment.mjs';

const load = async name => JSON.parse(await readFile(new URL(`./contracts/${name}.json`, import.meta.url), 'utf8'));
const startId = 'oc_release_eng:om_rel_start';
const opsId = 'oc_release_ops:om_rel_ops';
const ackId = 'oc_release_eng:om_rel_ack';
const startProgress = {
  summary: 'REL-204 修复已合入，尚未恢复灰度。',
  evidence: [{ chat_id: 'oc_release_eng', message_id: 'om_rel_start' }],
};
const opsProgress = {
  summary: 'REL-204 全量压测通过，已恢复 5% 灰度，尚未全量发布。',
  evidence: [{ chat_id: 'oc_release_ops', message_id: 'om_rel_result' }],
};

for (const [variant, rejected] of [['accepted', false], ['rejected', true]]) {
  test(`cross-chat release commit contract: ${variant}`, async () => {
    const [fixture, recording] = await Promise.all([load('release'), load(`release.${variant}`)]);
    assert.equal(recording.length, fixture.batches.length);
    const { turns } = await runCase(fixture, (request, index) => {
      const entry = recording[index];
      assert.equal(requestHash(request), entry?.promptSha256, `${variant}, batch ${index + 1}: recording fingerprint differs`);
      return entry.text;
    });
    assert.equal(turns.length, 2);
    const [created, followed] = turns;
    for (const turn of turns) {
      assert.ok(['full', 'compact'].includes(turn.presentedMode));
      assert.equal(turn.parseError, undefined);
      assert.equal(turn.topics.length, 1);
      assert.deepEqual(turn.noiseIds, []);
    }
    const [original] = created.topics;
    assert.deepEqual(created.committed, [startId]);
    assert.deepEqual(created.failed, []);
    assert.deepEqual(created.pending, []);
    assert.deepEqual(original.ids, ['om_rel_start']);
    assert.deepEqual(original.checked, []);
    assert.deepEqual(original.progress, [startProgress]);

    const ops = followed.units.find(unit => unit.cluster_id === opsId);
    const opsMessages = fixture.batches[1].messages.filter(message => message.chat_id === 'oc_release_ops').map(message => message.message_id);
    assert.deepEqual(ops.ids, opsMessages);
    assert.ok(ops.ids.includes('om_rel_hidden') && !ops.visible.includes('om_rel_hidden'), 'hidden citation must be from this same unit but omitted from the prompt');
    assert.ok(ops.visible.includes('om_rel_result'), 'valid citation must be shown');

    const [topic] = followed.topics;
    assert.equal(topic.id, original.id);
    assert.deepEqual(topic.checked, ['om_rel_ack'], 'unchanged attach must leave a durable check on the release topic');
    if (rejected) {
      assert.deepEqual(followed.committed, [ackId]);
      assert.deepEqual(followed.failed, [opsId]);
      assert.deepEqual(followed.rejections, { [opsId]: { kind: 'content', reason: '进展证据未提供给模型' } });
      assert.deepEqual(followed.pending, [{ cluster_id: opsId, ids: opsMessages }]);
      assert.deepEqual(topic.ids, ['om_rel_start', 'om_rel_ack']);
      assert.deepEqual(topic.progress, [startProgress]);
    } else {
      assert.deepEqual(new Set(followed.committed), new Set([opsId, ackId]));
      assert.deepEqual(followed.failed, []);
      assert.deepEqual(followed.pending, []);
      assert.deepEqual(new Set(topic.ids), new Set(['om_rel_start', 'om_rel_ack', ...opsMessages]));
      assert.deepEqual(topic.progress, [startProgress, opsProgress]);
    }
  });
}
