import { categories } from './cases.mjs';

const actions = ['create', 'attach', 'noise'];
const actionRows = [...actions, 'mixed'];
const actionColumns = [...actions, 'invalid'];
const progressRows = ['milestone', 'unchanged'];
const progressColumns = [...progressRows, 'invalid'];
const categoryRows = [...categories, 'unmatched'];
const categoryColumns = [...categories, 'invalid', 'unmatched'];

const ratio = (numerator, denominator, empty = 1) => denominator ? numerator / denominator : empty;
const f1 = (correct, predicted, expected) => ratio(2 * correct, predicted + expected);
const table = (rows, columns) => Object.fromEntries(rows.map(row => [row,
  Object.fromEntries(columns.map(column => [column, 0])),
]));
const sum = values => values.reduce((total, value) => total + value, 0);
function overlapSize(left, right) {
  let size = 0;
  for (const id of left) if (right.has(id)) size += 1;
  return size;
}
const difference = (left, right) => [...left].filter(id => !right.has(id));

function blank() {
  return {
    counts: {
      actionCorrect: 0, units: 0, noiseCorrect: 0, noisePredicted: 0, noiseExpected: 0,
      progressCorrect: 0, forcedTargets: 0, forcedTargetViolations: 0,
      pairsCorrect: 0, pairsPredicted: 0, pairsExpected: 0, overSplit: 0, overMerge: 0,
      crossChatCorrect: 0, crossChatExpected: 0, milestonesCorrect: 0,
      milestonesPredicted: 0, milestonesExpected: 0, falseMilestoneMessages: 0, nonProgressMessages: 0,
      citationsValid: 0, citations: 0, milestoneEvidenceCorrect: 0, milestoneEvidencePredicted: 0,
      milestoneEvidenceExpected: 0, milestoneEvidenceExact: 0, negativeViolations: 0, negatives: 0,
      categoryCorrect: 0, categoryComparisons: 0, assignmentsCorrect: 0, assignments: 0,
      topicsPredicted: 0, topicsExpected: 0, turns: 0, parseFailures: 0,
      validationUnits: 0, validationFailures: 0,
    },
    confusion: {
      action: table(actionRows, actionColumns),
      progress: table(progressRows, progressColumns),
      category: table(categoryRows, categoryColumns),
    },
  };
}

function metricsAndDenominators({ counts: c, confusion }) {
  const activeCategories = categories.map(category => {
    const tp = confusion.category[category][category];
    const predicted = sum(categoryRows.map(row => confusion.category[row][category]));
    const expected = sum(Object.values(confusion.category[category]));
    return { tp, predicted, expected };
  }).filter(({ predicted, expected }) => predicted + expected > 0);
  const fractions = {
    actionAccuracy: [c.actionCorrect, c.units],
    progressAccuracy: [c.progressCorrect, c.units],
    noisePrecision: [c.noiseCorrect, c.noisePredicted],
    noiseRecall: [c.noiseCorrect, c.noiseExpected],
    pairPrecision: [c.pairsCorrect, c.pairsPredicted],
    pairRecall: [c.pairsCorrect, c.pairsExpected],
    pairF1: [2 * c.pairsCorrect, c.pairsPredicted + c.pairsExpected],
    crossChatRecall: [c.crossChatCorrect, c.crossChatExpected],
    milestonePrecision: [c.milestonesCorrect, c.milestonesPredicted],
    milestoneRecall: [c.milestonesCorrect, c.milestonesExpected],
    falseMilestoneRate: [c.falseMilestoneMessages, c.nonProgressMessages, 0],
    evidenceValidity: [c.citationsValid, c.citations],
    milestoneEvidencePrecision: [c.milestoneEvidenceCorrect, c.milestoneEvidencePredicted],
    milestoneEvidenceRecall: [c.milestoneEvidenceCorrect, c.milestoneEvidenceExpected],
    milestoneEvidenceExactRate: [c.milestoneEvidenceExact, c.milestonesCorrect],
    categoryAccuracy: [c.categoryCorrect, c.categoryComparisons],
    categoryMacroF1: [sum(activeCategories.map(({ tp, predicted, expected }) => f1(tp, predicted, expected))),
      activeCategories.length],
    assignmentAccuracy: [c.assignmentsCorrect, c.assignments],
    parseFailureRate: [c.parseFailures, c.turns, 0],
    validationFailureRate: [c.validationFailures, c.validationUnits, 0],
  };
  return {
    metrics: {
      ...Object.fromEntries(Object.entries(fractions).map(([key, args]) => [key, ratio(...args)])),
      overSplit: c.overSplit,
      overMerge: c.overMerge,
      negativeViolations: c.negativeViolations,
      forcedTargetViolations: c.forcedTargetViolations,
      topicCountDelta: c.topicsPredicted - c.topicsExpected,
    },
    denominators: Object.fromEntries(Object.entries(fractions).map(([key, [, denominator]]) => [key, denominator])),
  };
}

// Hungarian assignment on a square matrix padded by zero-weight edges. Return
// only positive edges so arbitrary dummy assignments never become matches.
function maximumMatching(weights, columns) {
  const size = Math.max(weights.length, columns);
  const rowPotential = Array(size + 1).fill(0);
  const columnPotential = Array(size + 1).fill(0);
  const columnRow = Array(size + 1).fill(0);
  const previousColumn = Array(size + 1).fill(0);
  for (let row = 1; row <= size; row += 1) {
    columnRow[0] = row;
    const cost = Array(size + 1).fill(Infinity);
    const visited = Array(size + 1).fill(false);
    let column = 0;
    do {
      visited[column] = true;
      const activeRow = columnRow[column];
      let delta = Infinity;
      let next = 0;
      for (let candidate = 1; candidate <= size; candidate += 1) {
        if (visited[candidate]) continue;
        const reduced = -(weights[activeRow - 1]?.[candidate - 1] ?? 0)
          - rowPotential[activeRow] - columnPotential[candidate];
        if (reduced < cost[candidate]) {
          cost[candidate] = reduced;
          previousColumn[candidate] = column;
        }
        if (cost[candidate] < delta) {
          delta = cost[candidate];
          next = candidate;
        }
      }
      for (let candidate = 0; candidate <= size; candidate += 1) {
        if (visited[candidate]) {
          rowPotential[columnRow[candidate]] += delta;
          columnPotential[candidate] -= delta;
        } else {
          cost[candidate] -= delta;
        }
      }
      column = next;
    } while (columnRow[column] !== 0);
    do {
      const previous = previousColumn[column];
      columnRow[column] = columnRow[previous];
      column = previous;
    } while (column !== 0);
  }
  const matches = [];
  for (let column = 1; column <= columns; column += 1) {
    const rowIndex = columnRow[column] - 1;
    const columnIndex = column - 1;
    if (weights[rowIndex]?.[columnIndex] > 0) matches.push([rowIndex, columnIndex]);
  }
  return matches.sort(([left], [right]) => left - right);
}

function pairs(groups) {
  const result = new Map();
  for (const group of groups) {
    const ids = [...group.ids].sort();
    for (let i = 0; i < ids.length; i += 1) {
      for (let j = i + 1; j < ids.length; j += 1) {
        const pair = [ids[i], ids[j]];
        result.set(JSON.stringify(pair), pair);
      }
    }
  }
  return result;
}

const milestones = progress => Array.isArray(progress) ? progress : (progress && typeof progress === 'object' ? [progress] : []);
const evidence = milestone => Array.isArray(milestone?.evidence) ? milestone.evidence : [];
const evidenceKey = (chatId, messageId) => JSON.stringify([chatId, messageId]);

function rawProgressJudgment(progress) {
  if (progress === 'unchanged') return 'unchanged';
  const entries = milestones(progress);
  // Judge readable intent independently of whether the citations are in scope
  // and whether production accepted the route.
  return entries.length > 0 && entries.every(entry =>
    typeof entry?.summary === 'string' && entry.summary.trim() !== ''
    && Array.isArray(entry.evidence) && entry.evidence.length > 0
    && entry.evidence.every(ref => typeof ref?.chat_id === 'string' && typeof ref?.message_id === 'string'))
    ? 'milestone'
    : 'invalid';
}

function scoreRoutes(fixture, trace, assignments, goldEvidence, { counts, confusion, diagnostics }) {
  const seen = new Set((fixture.seeds ?? []).map(seed => seed.key));
  const negatives = fixture.gold.negatives ?? [];
  const violated = new Set();
  counts.turns = trace.turns.length;
  counts.negatives = negatives.length;
  for (const [turnIndex, turn] of trace.turns.entries()) {
    const units = new Map(turn.units.map(unit => [unit.cluster_id, unit]));
    const rawByUnit = new Map();
    const failed = new Set(turn.failed);
    const parseFailed = turn.parseError != null;
    if (parseFailed) {
      counts.parseFailures += 1;
      diagnostics.parseFailures.push({ turnIndex, error: turn.parseError });
    } else {
      counts.validationUnits += turn.units.length;
    }
    for (const route of turn.routes) {
      if (!route || typeof route !== 'object') continue;
      const clusterId = route.cluster_id;
      const unit = units.get(clusterId);
      if (unit) {
        if (!rawByUnit.has(clusterId)) rawByUnit.set(clusterId, []);
        rawByUnit.get(clusterId).push(route);
      }
      for (const milestone of milestones(route.progress)) {
        for (const citation of evidence(milestone)) {
          counts.citations += 1;
          const messageId = citation?.message_id;
          let reason;
          if (!unit) reason = 'unknownCluster';
          else if (citation?.chat_id !== unit.chat_id) reason = 'wrongChat';
          else if (unit.readonly.includes(messageId)) reason = 'readonly';
          else if (!unit.visible.includes(messageId)) reason = 'notVisible';
          if (reason) diagnostics.invalidEvidence.push({ turnIndex, clusterId, citation, reason });
          else counts.citationsValid += 1;
        }
        if (!unit) continue;
        for (const [index, assertion] of negatives.entries()) {
          if (!unit.ids.includes(assertion.message_id)) continue;
          if (assertion.forbid !== undefined && (typeof milestone?.summary !== 'string'
            || !milestone.summary.includes(assertion.forbid))) continue;
          if (violated.has(index)) continue;
          violated.add(index);
          diagnostics.negativeViolations.push({ turnIndex, clusterId, ...assertion, summary: milestone?.summary });
        }
      }
    }
    for (const unit of turn.units) {
      const { cluster_id: clusterId } = unit;
      const labels = new Set(unit.ids.map(id => assignments.get(id)));
      const [label] = labels;
      let expected = 'mixed';
      if (labels.size === 1 && label !== undefined) {
        if (label === 'noise') expected = 'noise';
        else {
          expected = seen.has(label) ? 'attach' : 'create';
          seen.add(label);
        }
      }
      const routes = rawByUnit.get(clusterId) ?? [];
      const route = routes.length === 1 ? routes[0] : undefined;
      const rejected = failed.has(clusterId) || !actions.includes(route?.action);
      const predicted = parseFailed || rejected ? 'invalid' : route.action;
      if (!parseFailed && rejected) {
        counts.validationFailures += 1;
        diagnostics.validationFailures.push({ turnIndex, clusterId });
      }
      counts.units += 1;
      counts.actionCorrect += Number(expected === predicted);
      counts.noiseCorrect += Number(expected === 'noise' && predicted === 'noise');
      counts.noisePredicted += Number(predicted === 'noise');
      counts.noiseExpected += Number(expected === 'noise');
      confusion.action[expected][predicted] += 1;
      if (expected !== predicted) diagnostics.actionMismatches.push({ turnIndex, clusterId, expected, predicted, ids: unit.ids });

      const expectedProgress = unit.ids.some(id => goldEvidence.has(id)) ? 'milestone' : 'unchanged';
      const predictedProgress = parseFailed ? 'invalid' : rawProgressJudgment(route?.progress);
      confusion.progress[expectedProgress][predictedProgress] += 1;
      counts.progressCorrect += Number(expectedProgress === predictedProgress);
      if (expectedProgress !== predictedProgress) {
        diagnostics.progressMismatches.push({ turnIndex, clusterId, expected: expectedProgress, predicted: predictedProgress, ids: unit.ids });
      }

      const forcedTopicId = unit.forced_target?.topic_id;
      if (forcedTopicId !== undefined) {
        counts.forcedTargets += 1;
        if (route?.action !== 'attach' || route.topic_id !== forcedTopicId || Object.hasOwn(route, 'temp_id')) {
          counts.forcedTargetViolations += 1;
          diagnostics.forcedTargetViolations.push({
            turnIndex, clusterId, expectedTopicId: forcedTopicId, routeCount: routes.length,
            action: route?.action, topicId: route?.topic_id, tempId: route?.temp_id,
          });
        }
      }
    }
  }
  counts.negativeViolations = violated.size;
}

function scoreMilestones(expected, predicted, topicMatches, chatByMessage, counts, diagnostics) {
  const goldEvidence = new Set();
  for (const topic of expected) {
    topic.milestones = topic.milestones.map(milestone => {
      for (const id of milestone.evidence) goldEvidence.add(id);
      return { summary: milestone.summary, keys: new Set(milestone.evidence.map(id => evidenceKey(chatByMessage.get(id), id))) };
    });
    counts.milestonesExpected += topic.milestones.length;
    counts.milestoneEvidenceExpected += sum(topic.milestones.map(milestone => milestone.keys.size));
  }
  const cited = new Set();
  for (const topic of predicted) {
    topic.milestones = topic.progress.map(milestone => {
      for (const ref of evidence(milestone)) {
        if (chatByMessage.has(ref.message_id) && chatByMessage.get(ref.message_id) === ref.chat_id) cited.add(ref.message_id);
      }
      return { summary: milestone.summary, keys: new Set(evidence(milestone).map(ref => evidenceKey(ref.chat_id, ref.message_id))) };
    });
    counts.milestonesPredicted += topic.milestones.length;
    counts.milestoneEvidencePredicted += sum(topic.milestones.map(milestone => milestone.keys.size));
  }
  const matchedGold = expected.map(() => new Set());
  const matchedPredicted = predicted.map(() => new Set());
  for (const [goldTopic, predictedTopic] of topicMatches) {
    const gold = expected[goldTopic];
    const prediction = predicted[predictedTopic];
    const overlaps = gold.milestones.map(({ keys }) => prediction.milestones.map(milestone => overlapSize(keys, milestone.keys)));
    const exactBonus = Math.min(gold.milestones.length, prediction.milestones.length) + 1;
    const cardinalityBonus = sum(gold.milestones.map(({ keys }) => keys.size)) * exactBonus + exactBonus;
    const weights = overlaps.map((row, i) => row.map((overlap, j) => overlap > 0
      ? cardinalityBonus + overlap * exactBonus + Number(overlap === gold.milestones[i].keys.size && overlap === prediction.milestones[j].keys.size)
      : 0));
    for (const [i, j] of maximumMatching(weights, prediction.milestones.length)) {
      const goldMilestone = gold.milestones[i];
      const predictedMilestone = prediction.milestones[j];
      const missing = difference(goldMilestone.keys, predictedMilestone.keys);
      const extra = difference(predictedMilestone.keys, goldMilestone.keys);
      matchedGold[goldTopic].add(i);
      matchedPredicted[predictedTopic].add(j);
      counts.milestonesCorrect += 1;
      counts.milestoneEvidenceCorrect += overlaps[i][j];
      counts.milestoneEvidenceExact += Number(missing.length === 0 && extra.length === 0);
      if (missing.length || extra.length) {
        diagnostics.milestoneEvidenceMismatches.push({
          goldKey: gold.key, predictedId: prediction.id, goldIndex: i, predictedIndex: j,
          missing: missing.map(key => JSON.parse(key)[1]), extra: extra.map(key => JSON.parse(key)[1]),
        });
      }
    }
  }
  for (const [topicIndex, topic] of expected.entries()) {
    for (const [index, milestone] of topic.milestones.entries()) {
      if (!matchedGold[topicIndex].has(index)) diagnostics.missingMilestones.push({ goldKey: topic.key, index, summary: milestone.summary });
    }
  }
  for (const [topicIndex, topic] of predicted.entries()) {
    for (const [index, milestone] of topic.milestones.entries()) {
      if (!matchedPredicted[topicIndex].has(index)) diagnostics.unmatchedMilestones.push({ predictedId: topic.id, index, summary: milestone.summary });
    }
  }
  return { goldEvidence, cited };
}

export function scoreCase(fixture, trace) {
  const { counts, confusion } = blank();
  const diagnostics = {
    parseFailures: [], validationFailures: [], actionMismatches: [], assignmentMismatches: [],
    progressMismatches: [], forcedTargetViolations: [],
    categoryMismatches: [], invalidEvidence: [], negativeViolations: [], milestoneEvidenceMismatches: [],
    missingMilestones: [], unmatchedMilestones: [], falseMilestoneMessages: [], overSplit: [], overMerge: [],
    unmatchedGoldTopics: [], unmatchedPredictedTopics: [],
  };
  const assignments = new Map(Object.entries(fixture.gold.assignments));
  const expected = Object.keys(fixture.gold.topics).sort().map(key => ({
    ...fixture.gold.topics[key], key, ids: new Set(),
  }));
  const goldByKey = new Map(expected.map(topic => [topic.key, topic]));
  for (const [id, key] of assignments) goldByKey.get(key)?.ids.add(id);

  const predicted = [...trace.topics].sort((a, b) => a.id < b.id ? -1 : Number(a.id > b.id))
    .map(topic => ({ ...topic, ids: new Set(topic.ids) }));
  const overlaps = expected.map(gold => predicted.map(prediction => overlapSize(gold.ids, prediction.ids)));
  const overlapMultiplier = Math.min(expected.length, predicted.length) + 1;
  const topicMatches = maximumMatching(overlaps.map(row => row.map(overlap => overlap > 0
    ? overlap * overlapMultiplier + 1 : 0)), predicted.length);
  const matching = topicMatches.map(([i, j]) => ({ goldKey: expected[i].key, predictedId: predicted[j].id, overlap: overlaps[i][j] }));
  const matchingByGold = new Map(matching.map(match => [match.goldKey, match.predictedId]));
  const matchedPredicted = new Set(matching.map(match => match.predictedId));
  const predictedByMessage = new Map();
  for (const { id, ids } of predicted) {
    for (const messageId of ids) {
      if (!predictedByMessage.has(messageId)) predictedByMessage.set(messageId, []);
      predictedByMessage.get(messageId).push(id);
    }
  }
  for (const messageId of new Set([...assignments.keys(), ...predictedByMessage.keys()])) {
    const goldKey = assignments.get(messageId);
    const target = matchingByGold.get(goldKey);
    const predictedIds = predictedByMessage.get(messageId) ?? [];
    const correct = goldKey === 'noise' ? predictedIds.length === 0
      : target !== undefined && predictedIds.length === 1 && predictedIds[0] === target;
    counts.assignments += 1;
    counts.assignmentsCorrect += Number(correct);
    if (!correct) diagnostics.assignmentMismatches.push({ messageId, goldKey, predictedIds });
  }

  counts.topicsExpected = expected.length;
  counts.topicsPredicted = predicted.length;
  for (const [i, gold] of expected.entries()) {
    const overlapping = predicted.filter((_, j) => overlaps[i][j] > 0).map(topic => topic.id);
    if (overlapping.length > 1) diagnostics.overSplit.push({ goldKey: gold.key, predictedIds: overlapping });
    if (!matchingByGold.has(gold.key)) diagnostics.unmatchedGoldTopics.push(gold.key);
  }
  for (const [j, prediction] of predicted.entries()) {
    const overlapping = expected.filter((_, i) => overlaps[i][j] > 0).map(topic => topic.key);
    if (overlapping.length > 1) diagnostics.overMerge.push({ predictedId: prediction.id, goldKeys: overlapping });
    if (!matchedPredicted.has(prediction.id)) diagnostics.unmatchedPredictedTopics.push(prediction.id);
  }
  counts.overSplit = diagnostics.overSplit.length;
  counts.overMerge = diagnostics.overMerge.length;

  const chatByMessage = new Map();
  for (const batch of [...(fixture.seeds ?? []), ...fixture.batches]) {
    for (const message of batch.messages) chatByMessage.set(message.message_id, message.chat_id);
  }
  const goldPairs = pairs(expected);
  const predictedPairs = pairs(predicted);
  counts.pairsExpected = goldPairs.size;
  counts.pairsPredicted = predictedPairs.size;
  for (const [key, [left, right]] of goldPairs) {
    const correct = predictedPairs.has(key);
    counts.pairsCorrect += Number(correct);
    if (chatByMessage.get(left) !== chatByMessage.get(right)) {
      counts.crossChatExpected += 1;
      counts.crossChatCorrect += Number(correct);
    }
  }

  const { goldEvidence, cited } = scoreMilestones(expected, predicted, topicMatches, chatByMessage, counts, diagnostics);
  scoreRoutes(fixture, trace, assignments, goldEvidence, { counts, confusion, diagnostics });
  const newIds = new Set(fixture.batches.flatMap(batch => batch.messages.map(message => message.message_id)));
  for (const id of newIds) {
    if (!assignments.has(id) || goldEvidence.has(id)) continue;
    counts.nonProgressMessages += 1;
    if (cited.has(id)) diagnostics.falseMilestoneMessages.push(id);
  }
  counts.falseMilestoneMessages = diagnostics.falseMilestoneMessages.length;

  function compareCategory(gold, prediction) {
    const expectedCategory = gold?.category ?? 'unmatched';
    const predictedCategory = !prediction ? 'unmatched' : categories.includes(prediction.category) ? prediction.category : 'invalid';
    confusion.category[expectedCategory][predictedCategory] += 1;
    counts.categoryComparisons += 1;
    counts.categoryCorrect += Number(expectedCategory === predictedCategory);
    if (expectedCategory !== predictedCategory) {
      diagnostics.categoryMismatches.push({ goldKey: gold?.key, predictedId: prediction?.id, expected: expectedCategory, predicted: predictedCategory });
    }
  }
  for (const [i, j] of topicMatches) compareCategory(expected[i], predicted[j]);
  for (const key of diagnostics.unmatchedGoldTopics) compareCategory(goldByKey.get(key), undefined);
  for (const topic of predicted) if (!matchedPredicted.has(topic.id)) compareCategory(undefined, topic);

  const pass = Object.values(diagnostics).every(issues => issues.length === 0);
  return { id: fixture.id, pass, ...metricsAndDenominators({ counts, confusion }), counts, confusion, matching, diagnostics };
}

export function aggregate(scores) {
  const { counts, confusion } = blank();
  for (const score of scores) {
    for (const key of Object.keys(counts)) counts[key] += score.counts[key];
    for (const [name, rows] of Object.entries(confusion)) {
      for (const [row, columns] of Object.entries(rows)) {
        for (const column of Object.keys(columns)) columns[column] += score.confusion[name][row][column];
      }
    }
  }
  return {
    ...metricsAndDenominators({ counts, confusion }), counts, confusion,
    passed: scores.filter(score => score.pass).length, cases: scores.length,
  };
}
