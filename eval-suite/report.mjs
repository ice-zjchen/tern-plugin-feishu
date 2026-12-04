// JSON keeps full precision and both confusion matrices; round only for display.
const number = n => n == null ? '—' : Number.isInteger(n) ? String(n) : n.toFixed(4);
const delta = n => n == null ? '—' : `${n > 0 ? '+' : ''}${number(n)}`;
const row = cells => `| ${cells.join(' | ')} |`;
const header = labels => [row(labels), row(labels.map(() => '---'))];

export function summaryTable(r) {
  const lines = header(['用例', '动作准确率', '聚类 F1', '进展证据匹配 P', '进展证据匹配 R', '分类准确率', '议题数差', '通过']);
  function line(id, m, status) {
    return row([id, ...[m.actionAccuracy, m.pairF1, m.milestonePrecision, m.milestoneRecall,
      m.categoryAccuracy, m.topicCountDelta].map(number), status]);
  }
  for (const c of r.results) lines.push(line(c.id, c.metrics, c.pass ? '是' : '否'));
  lines.push(line('合计', r.aggregate.metrics, `${r.aggregate.passed}/${r.results.length}`));
  return lines.join('\n');
}

export function markdown(r) {
  const lines = [`# Topicizer 效果评测：${r.name}`, '', `模式：${r.mode}；数据指纹：\`${r.datasetSha256}\``, '',
    '进展按同一议题内的证据匹配计分；摘要含义是否忠实需另行人工核对。', '',
    summaryTable(r), '', '## 汇总指标', '', ...header(['指标', '值'])];
  for (const [key, v] of Object.entries(comparable(r))) lines.push(row([key, number(v)]));
  for (const [name, matrix] of Object.entries(r.aggregate.confusion)) {
    const cols = [...new Set(Object.values(matrix).flatMap(Object.keys))];
    lines.push('', `## ${name} 混淆矩阵`, '', ...header(['金标 \\ 预测', ...cols]));
    for (const [gold, cells] of Object.entries(matrix)) lines.push(row([gold, ...cols.map(c => cells[c] ?? 0)]));
  }
  lines.push('', '逐例对齐、原始路由、拒绝簇和最终状态见同目录 `report.json`。');
  return lines.join('\n') + '\n';
}

function comparable(r) {
  return { ...r.aggregate.metrics, passedCases: r.aggregate.passed,
    recordedCost: r.usage.cost, recordedLatencyMs: r.usage.latencyMs };
}

export function compare(a, b) {
  if (a.format !== 1 || a.format !== b.format || a.datasetSha256 !== b.datasetSha256 || !a.datasetSha256) {
    throw new Error('报告版本、用例集合或金标不同，不能直接比较');
  }
  const before = comparable(a), after = comparable(b);
  if (Object.keys(before).sort().join() !== Object.keys(after).sort().join()) throw new Error('指标版本不同');
  const metrics = Object.fromEntries(Object.entries(before).map(([key, base]) => [key, {
    baseline: base, candidate: after[key], delta: base == null || after[key] == null ? null : after[key] - base,
  }]));
  return { format: 1, baseline: a.name, candidate: b.name, datasetSha256: a.datasetSha256, metrics,
    cases: a.results.map((r, i) => {
      if (r.id !== b.results[i]?.id) throw new Error('报告用例顺序不符');
      const next = b.results[i];
      const changes = Object.fromEntries(Object.entries(r.metrics).filter(([k, v]) => v !== next.metrics[k])
        .map(([k, v]) => [k, next.metrics[k] - v]));
      return { id: r.id, baseline: r.pass, candidate: next.pass, changes };
    }) };
}

export function deltaTable(d) {
  const lines = header(['指标', '基线', '候选', '差值（候选 − 基线）']);
  for (const [key, { baseline, candidate, delta: change }] of Object.entries(d.metrics)) {
    if (baseline !== candidate) lines.push(row([key, number(baseline), number(candidate), delta(change)]));
  }
  return lines.length === 2 ? '所有汇总指标相同。' : lines.join('\n');
}
