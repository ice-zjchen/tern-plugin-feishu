import assert from 'node:assert/strict';
import test from 'node:test';
import { aggregate, scoreCase } from './score.mjs';

const message = (message_id, chat_id = 'group') => ({ message_id, chat_id });
const unit = (cluster_id, ids, chat_id = 'group', readonly = [], visible = ids) => ({ cluster_id, chat_id, ids, readonly, visible });
const ref = (message_id, chat_id = 'group') => ({ message_id, chat_id });
const raw = (cluster_id, action, progress = 'unchanged') => ({ cluster_id, action, progress });
const milestone = (evidence, summary = '记录状态变化') => ({ summary, evidence });
const topic = (category, milestones = []) => ({ category, milestones });
const prediction = (id, category, ids, progress = []) => ({ id, category, ids, progress });
function check(score, metrics) {
  assert.deepEqual(Object.fromEntries(Object.keys(metrics).map(key => [key, score.metrics[key]])), metrics);
}

const perfectFixture = {
  id: 'perfect',
  seeds: [{ key: 'release', id: 'seed', category: 'delivery', messages: [message('seed-old', 'test')] }],
  batches: [{ messages: [message('result'), message('ack'), message('decision')] }, { messages: [message('dm', 'dm')] }],
  gold: {
    assignments: { 'seed-old': 'release', result: 'release', ack: 'noise', decision: 'owner', dm: 'release' },
    topics: { release: topic('delivery', [milestone(['result'])]), owner: topic('decision', [milestone(['decision'])]) },
    negatives: [{ message_id: 'dm' }, { message_id: 'ack' }],
  },
};
const perfectTrace = {
  turns: [{
    units: [unit('result', ['result']), unit('ack', ['ack']), unit('decision', ['decision'])],
    routes: [raw('result', 'attach', milestone([ref('result')])), raw('ack', 'noise'), raw('decision', 'create', milestone([ref('decision')]))], failed: [],
  }, { units: [unit('dm', ['dm'], 'dm')], routes: [raw('dm', 'attach')], failed: [] }],
  topics: [prediction('seed', 'delivery', ['seed-old', 'result', 'dm'], [milestone([ref('result')])]),
    prediction('new', 'decision', ['decision'], [milestone([ref('decision')])])],
};

test('perfect routing, evidence, cross-chat recall and categories pass', () => {
  const score = scoreCase(perfectFixture, perfectTrace);
  assert.equal(score.pass, true);
  const zeroMetrics = new Set(['overSplit', 'overMerge', 'falseMilestoneRate', 'negativeViolations',
    'forcedTargetViolations', 'topicCountDelta', 'parseFailureRate', 'validationFailureRate']);
  for (const [name, value] of Object.entries(score.metrics)) assert.equal(value, zeroMetrics.has(name) ? 0 : 1, name);
  assert.equal(score.denominators.crossChatRecall, 3);
  assert.equal(score.denominators.falseMilestoneRate, 2);
  assert.equal(score.denominators.categoryMacroF1, 2);
  assert.deepEqual(score.matching, [
    { goldKey: 'owner', predictedId: 'new', overlap: 1 },
    { goldKey: 'release', predictedId: 'seed', overlap: 3 },
  ]);
  assert.equal(score.confusion.action.attach.attach, 2);
  assert.equal(score.confusion.action.noise.noise, 1);
  assert.equal(score.confusion.progress.milestone.milestone, 2);
  assert.equal(score.confusion.progress.unchanged.unchanged, 2);
  assert.equal(score.confusion.category.decision.decision, 1);
});

test('forced target audits raw routing even when apply silently corrects the topic', () => {
  const forcedUnit = { ...unit('dm', ['dm'], 'dm'), forced_target: { topic_id: 'seed' } };
  const correctRoute = { ...raw('dm', 'attach'), topic_id: 'seed' };
  function scoreForced(route) {
    return scoreCase(perfectFixture, {
      ...perfectTrace,
      turns: [perfectTrace.turns[0], { units: [forcedUnit], routes: [route], failed: [] }],
    });
  }
  const correct = scoreForced(correctRoute);
  assert.equal(correct.pass, true);
  assert.equal(correct.counts.forcedTargets, 1);
  for (const route of [
    { ...correctRoute, topic_id: 'new' },
    { ...correctRoute, temp_id: 'temp' },
  ]) {
    const score = scoreForced(route);
    assert.equal(score.pass, false);
    check(score, { forcedTargetViolations: 1, actionAccuracy: 1, assignmentAccuracy: 1, validationFailureRate: 0 });
    assert.deepEqual(score.diagnostics.forcedTargetViolations, [{
      turnIndex: 1, clusterId: 'dm', expectedTopicId: 'seed', routeCount: 1,
      action: 'attach', topicId: route.topic_id, tempId: route.temp_id,
    }]);
  }
});

test('an empty raw progress array is invalid even when apply normalizes it to no progress', () => {
  const score = scoreCase(perfectFixture, {
    ...perfectTrace,
    turns: [perfectTrace.turns[0], { ...perfectTrace.turns[1], routes: [raw('dm', 'attach', [])] }],
  });
  assert.equal(score.pass, false);
  check(score, {
    progressAccuracy: 3 / 4, milestonePrecision: 1, milestoneRecall: 1,
    actionAccuracy: 1, parseFailureRate: 0, validationFailureRate: 0,
  });
  assert.equal(score.confusion.progress.unchanged.invalid, 1);
  assert.deepEqual(score.diagnostics.progressMismatches, [{
    turnIndex: 1, clusterId: 'dm', expected: 'unchanged', predicted: 'invalid', ids: ['dm'],
  }]);
});

test('global topic matching beats greedy and measures split, merge and cross-chat loss', () => {
  const group = ['a1', 'a2', 'a3'];
  const dm = ['a4', 'a5'];
  const score = scoreCase({
    id: 'clustering',
    batches: [{ messages: [...group.map(id => message(id)), ...dm.map(id => message(id, 'dm')), message('b1'), message('b2', 'dm')] }],
    gold: {
      assignments: { a1: 'a', a2: 'a', a3: 'a', a4: 'a', a5: 'a', b1: 'b', b2: 'b' },
      topics: { a: topic('delivery'), b: topic('customer') }, negatives: [],
    },
  }, {
    turns: [{
      units: [unit('a-first', group), unit('b-first', ['b1']), unit('b-second', ['b2'], 'dm'), unit('a-second', dm, 'dm')],
      routes: [raw('a-first', 'create'), raw('b-first', 'attach'), raw('b-second', 'attach'), raw('a-second', 'create')], failed: [],
    }],
    topics: [prediction('x', 'customer', [...group, 'b1', 'b2']), prediction('y', 'delivery', dm)],
  });
  assert.equal(score.pass, false);
  assert.deepEqual(score.matching, [
    { goldKey: 'a', predictedId: 'y', overlap: 2 },
    { goldKey: 'b', predictedId: 'x', overlap: 2 },
  ]);
  check(score, {
    actionAccuracy: 1 / 2, pairPrecision: 5 / 11, pairRecall: 5 / 11, pairF1: 5 / 11,
    crossChatRecall: 1 / 7, assignmentAccuracy: 4 / 7, overSplit: 1, overMerge: 1,
    categoryAccuracy: 1, categoryMacroF1: 1, topicCountDelta: 0,
  });
  assert.equal(score.confusion.action.create.attach, 1);
  assert.equal(score.confusion.action.attach.create, 1);
});

test('one-to-one milestone matching maximizes recall and penalizes extra and missing evidence', () => {
  const ids = ['p', 'q', 'r', 'chat'];
  const progress = [milestone([ref('p'), ref('q'), ref('r'), ref('chat')], '错误声称已恢复灰度'),
    milestone([ref('q')]), milestone([ref('chat')])];
  const score = scoreCase({
    id: 'progress', batches: [{ messages: [...ids, 'ack'].map(id => message(id)) }],
    gold: {
      assignments: { p: 'a', q: 'a', r: 'a', chat: 'a', ack: 'noise' },
      topics: { a: topic('delivery', [milestone(['p', 'q']), milestone(['r'])]) },
      negatives: [{ message_id: 'chat' }, { message_id: 'q', forbid: '已恢复灰度' }, { message_id: 'ack', forbid: '已恢复灰度' }],
    },
  }, {
    turns: [{ units: [unit('a', ids), unit('ack', ['ack'])],
      routes: [raw('a', 'create', progress), raw('ack', 'noise')], failed: [] }],
    topics: [prediction('prediction', 'delivery', ids, progress)],
  });
  assert.equal(score.pass, false);
  check(score, {
    milestonePrecision: 2 / 3, milestoneRecall: 1, falseMilestoneRate: 1 / 2, evidenceValidity: 1,
    milestoneEvidencePrecision: 1 / 3, milestoneEvidenceRecall: 2 / 3, milestoneEvidenceExactRate: 0,
    negativeViolations: 2,
  });
  assert.deepEqual(score.diagnostics.milestoneEvidenceMismatches, [
    { goldKey: 'a', predictedId: 'prediction', goldIndex: 0, predictedIndex: 1, missing: ['p'], extra: [] },
    { goldKey: 'a', predictedId: 'prediction', goldIndex: 1, predictedIndex: 0, missing: [], extra: ['p', 'q', 'chat'] },
  ]);
  assert.deepEqual(score.diagnostics.falseMilestoneMessages, ['chat']);
  assert.deepEqual(score.diagnostics.negativeViolations.map(item => item.message_id), ['chat', 'q']);
});

test('rejected readable progress still counts; parse and validation failures are disjoint', () => {
  const score = scoreCase({
    id: 'failures', seeds: [{ key: 'a', id: 'seed', messages: [message('old')] }],
    batches: [{ messages: [message('first')] }, { messages: ['visible', 'hidden', 'n'].map(id => message(id)) }],
    gold: {
      assignments: { old: 'a', first: 'b', visible: 'a', hidden: 'a', n: 'noise' },
      topics: { a: topic('delivery', [milestone(['visible'])]), b: topic('oncall', [milestone(['first'])]) },
      negatives: [{ message_id: 'hidden', forbid: '已重启' }],
    },
  }, {
    turns: [{ units: [unit('first', ['first'])], routes: [], failed: ['first'], parseError: '无法解析' }, {
      units: [unit('retry', ['visible', 'hidden'], 'group', ['old'], ['visible']), unit('n', ['n'])],
      routes: [raw('retry', 'attach', milestone([ref('old'), ref('visible'), ref('hidden'), ref('visible', 'dm')], '已经确认已重启')),
        raw('n', 'noise')], failed: ['retry'],
    }],
    topics: [prediction('seed', 'delivery', ['old'])],
  });
  assert.equal(score.pass, false);
  check(score, {
    actionAccuracy: 1 / 3, parseFailureRate: 1 / 2, validationFailureRate: 1 / 2, evidenceValidity: 1 / 4,
    progressAccuracy: 2 / 3,
    milestonePrecision: 1, milestoneRecall: 0, milestoneEvidenceRecall: 0, falseMilestoneRate: 0,
    categoryAccuracy: 1 / 2, categoryMacroF1: 1 / 2, negativeViolations: 1, topicCountDelta: -1,
  });
  assert.equal(score.denominators.validationFailureRate, 2);
  assert.equal(score.confusion.action.create.invalid, 1);
  assert.equal(score.confusion.action.attach.invalid, 1);
  assert.equal(score.confusion.progress.milestone.invalid, 1);
  assert.equal(score.confusion.progress.milestone.milestone, 1);
  assert.equal(score.confusion.category.oncall.unmatched, 1);
  assert.deepEqual(score.diagnostics.invalidEvidence.map(item => item.reason), ['readonly', 'notVisible', 'wrongChat']);
});

test('noise and category confusion include wrong, missing and extra outcomes', () => {
  const score = scoreCase({
    id: 'labels', batches: [{ messages: ['a', 'b', 'c', 'd', 'n1', 'n2'].map(id => message(id)) }],
    gold: {
      assignments: { a: 'a', b: 'b', c: 'c', d: 'd', n1: 'noise', n2: 'noise' },
      topics: { a: topic('customer'), b: topic('oncall'), c: topic('issue'), d: topic('issue') }, negatives: [],
    },
  }, {
    turns: [{
      units: ['a', 'b', 'c', 'd', 'n1', 'n2'].map(id => unit(id, [id])),
      routes: [raw('a', 'create'), raw('b', 'create'), raw('c', 'create'), raw('d', 'noise'), raw('n1', 'noise'), raw('n2', 'create')], failed: [],
    }],
    topics: [prediction('a', 'oncall', ['a']), prediction('b', 'oncall', ['b']), prediction('c', undefined, ['c']), prediction('excess', 'intel', ['n2'])],
  });
  assert.equal(score.pass, false);
  check(score, {
    actionAccuracy: 4 / 6, noisePrecision: 1 / 2, noiseRecall: 1 / 2,
    categoryAccuracy: 1 / 5, categoryMacroF1: (2 / 3) / 4, assignmentAccuracy: 4 / 6, topicCountDelta: 0,
  });
  assert.equal(score.confusion.category.customer.oncall, 1);
  assert.equal(score.confusion.category.oncall.oncall, 1);
  assert.equal(score.confusion.category.issue.invalid, 1);
  assert.equal(score.confusion.category.issue.unmatched, 1);
  assert.equal(score.confusion.category.unmatched.intel, 1);
});

test('wrong evidence on a matched topic is not rescued by correct evidence on an unmatched split', () => {
  const score = scoreCase({
    id: 'wrong-evidence', batches: [{ messages: ['a', 'support', 'b', 'idle'].map(id => message(id)) }],
    gold: { assignments: { a: 'a', support: 'a', b: 'b', idle: 'a' },
      topics: { a: topic('issue', [milestone(['support'])]), b: topic('issue', [milestone(['b'])]) } },
  }, {
    turns: [{
      units: [unit('a', ['a', 'idle']), unit('split', ['support']), unit('b', ['b'])],
      routes: [raw('a', 'create', milestone([ref('idle')])), raw('split', 'create', milestone([ref('support')])),
        raw('b', 'create', milestone([ref('b')]))],
      failed: [],
    }],
    topics: [prediction('a', 'issue', ['a', 'idle'], [milestone([ref('idle')])]),
      prediction('split', 'issue', ['support'], [milestone([ref('support')])]),
      prediction('b', 'issue', ['b'], [milestone([ref('b')])])],
  });
  check(score, {
    milestonePrecision: 1 / 3, milestoneRecall: 1 / 2, milestoneEvidencePrecision: 1 / 3,
    progressAccuracy: 2 / 3,
    milestoneEvidenceRecall: 1 / 2, milestoneEvidenceExactRate: 1, evidenceValidity: 1, falseMilestoneRate: 1 / 2,
  });
  assert.deepEqual(score.diagnostics.missingMilestones.map(item => item.goldKey), ['a']);
  assert.deepEqual(score.diagnostics.unmatchedMilestones.map(item => item.predictedId), ['a', 'split']);
});

test('aggregate pools denominators and confusion, with explicit empty denominators', () => {
  const perfect = scoreCase(perfectFixture, perfectTrace);
  const failed = scoreCase(perfectFixture, {
    ...perfectTrace, turns: [perfectTrace.turns[0], { ...perfectTrace.turns[1], routes: [], failed: ['dm'], parseError: '无法解析' }],
    topics: [prediction('seed', 'delivery', ['seed-old', 'result'], [milestone([ref('result')])]),
      prediction('new', 'issue', ['decision'], [milestone([ref('decision')])])],
  });
  const pooled = aggregate([perfect, failed]);
  check(pooled, {
    actionAccuracy: 7 / 8, crossChatRecall: 4 / 6, parseFailureRate: 1 / 4, validationFailureRate: 0,
    progressAccuracy: 7 / 8,
    categoryAccuracy: 3 / 4, categoryMacroF1: (1 + 2 / 3) / 3,
  });
  assert.deepEqual([pooled.passed, pooled.cases], [1, 2]);
  assert.equal(pooled.confusion.action.attach.invalid, 1);
  assert.equal(pooled.confusion.progress.unchanged.invalid, 1);
  assert.equal(pooled.confusion.category.decision.issue, 1);
  assert.equal(pooled.denominators.validationFailureRate, 7);
  const empty = aggregate([]);
  check(empty, {
    actionAccuracy: 1, pairF1: 1, categoryMacroF1: 1, evidenceValidity: 1,
    falseMilestoneRate: 0, parseFailureRate: 0, validationFailureRate: 0,
  });
  assert.ok(Object.values(empty.denominators).every(value => value === 0));
});
