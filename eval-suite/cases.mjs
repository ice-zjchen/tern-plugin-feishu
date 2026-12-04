export const categories = ['decision', 'customer', 'oncall', 'delivery', 'issue', 'intel'];
export const safeId = s => typeof s === 'string' && /^[a-zA-Z0-9_-]+$/.test(s);

// Fail before spending quota or turning a typo in the denominator into a score.
export function validateCase(f, id) {
  function check(ok, detail) { if (!ok) throw new Error(`${id}: ${detail}`); }
  const nonempty = s => typeof s === 'string' && s.trim() !== '';
  check(safeId(id) && f.id === id && nonempty(f.description), '无效用例标识或描述');
  const { topics, assignments, negatives } = f.gold ?? {};
  check(topics && assignments && Array.isArray(negatives), '缺少金标');
  const messages = new Map(), seeds = new Set(), seededTopics = new Set();
  function message(m) {
    for (const k of ['message_id', 'chat_id', 'chat_name', 'create_time', 'content']) check(nonempty(m[k]), `缺少 ${k}`);
    check(['group', 'p2p'].includes(m.chat_type) && nonempty(m.sender?.id) && nonempty(m.sender?.name), '无效会话或合成发件人');
    check(!messages.has(m.message_id), `重复消息 ${m.message_id}`);
    messages.set(m.message_id, m);
    const key = assignments[m.message_id];
    check(key === 'noise' || Object.hasOwn(topics, key), `消息 ${m.message_id} 没有有效归属`);
  }
  for (const s of f.seeds ?? []) {
    check(nonempty(s.id) && !seededTopics.has(s.id) && Object.hasOwn(topics, s.key) && nonempty(s.title) && categories.includes(s.category) && s.messages?.length, '无效初始议题');
    seededTopics.add(s.id);
    for (const m of s.messages) {
      message(m); seeds.add(m.message_id);
      check(assignments[m.message_id] === s.key, `初始议题归属冲突 ${m.message_id}`);
    }
  }
  check(Array.isArray(f.batches) && f.batches.length, '缺少批次');
  for (const b of f.batches) {
    check(Array.isArray(b.messages) && b.messages.length, '空批次');
    for (const m of b.messages) message(m);
  }
  for (const mid of Object.keys(assignments)) check(messages.has(mid), `归属引用不存在的消息 ${mid}`);
  for (const [key, t] of Object.entries(topics)) {
    check(key !== 'noise' && Object.values(assignments).includes(key), `空议题或保留键 ${key}`);
    check(categories.includes(t.category) && Array.isArray(t.milestones), `议题 ${key} 分类或进展无效`);
    for (const e of t.milestones) {
      check(nonempty(e.summary) && Array.isArray(e.evidence) && e.evidence.length > 0 && new Set(e.evidence).size === e.evidence.length, `议题 ${key} 缺少摘要或有效证据`);
      for (const mid of e.evidence) check(assignments[mid] === key && !seeds.has(mid) && !messages.get(mid)?.deleted, `议题 ${key} 证据无效 ${mid}`);
    }
  }
  for (const n of negatives) check(messages.has(n.message_id) && !seeds.has(n.message_id) && (n.forbid === undefined || nonempty(n.forbid)), '负例断言无效');
  return f;
}
