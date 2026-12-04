import { createHash } from 'node:crypto';
import { mkdir, mkdtemp, readFile, readdir, writeFile } from 'node:fs/promises';
import { basename, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { runCase } from './bridge.mjs';
import { safeId, validateCase } from './cases.mjs';
import { markdown } from './report.mjs';
import { aggregate, scoreCase } from './score.mjs';

const suite = fileURLToPath(new URL('./', import.meta.url));
const local = join(suite, '.local');
const casesDir = join(suite, 'cases');
const json = async path => JSON.parse(await readFile(path, 'utf8'));
const save = (path, value) => writeFile(path, JSON.stringify(value, null, 2) + '\n', { mode: 0o600 });
const digest = value => createHash('sha256').update(value).digest('hex');
const validModel = value => typeof value === 'string' && value.trim() && !value.trimStart().startsWith('-');
const liveRecording = name => safeId(name) && name.startsWith('live-') && name.length > 'live-'.length;

function checkRecordingName(name) {
  if (name !== 'perfect' && name !== 'flawed' && !liveRecording(name)) throw new Error('无效 --recording');
}

export function requestHash({ system, prompt }) {
  if (typeof system !== 'string' || typeof prompt !== 'string') {
    throw new TypeError('录制指纹需要完整的 system 和 prompt 字符串');
  }
  return digest(JSON.stringify([system, prompt]));
}

export async function listCases(caseId) {
  if (caseId !== undefined && !safeId(caseId)) throw new Error('无效 --case');
  const files = (await readdir(casesDir)).filter(file => file.endsWith('.json') &&
    (caseId === undefined || file === `${caseId}.json`)).sort();
  if (!files.length) throw new Error('没有匹配的用例');
  return Promise.all(files.map(async file => validateCase(await json(join(casesDir, file)), basename(file, '.json'))));
}

export async function prepareRun(mode, { model, recording = 'perfect', case: caseId } = {}) {
  if (mode !== 'live' && mode !== 'replay') throw new Error('无效运行模式');
  if (mode === 'live' && !validModel(model)) throw new Error('live 需要 --model 及有效模型名称');
  checkRecordingName(recording);
  const cases = await listCases(caseId);
  const datasetSha256 = digest(JSON.stringify(cases));
  const promptSha256 = digest(await readFile(join(suite, '../prompts/cluster.md')));
  const metadata = { datasetSha256, promptSha256 };
  if (mode === 'live') {
    await mkdir(local, { recursive: true });
    const out = await mkdtemp(join(local, 'live-'));
    await save(join(out, 'meta.json'), { model, ...metadata, cases: cases.map(fixture => fixture.id) });
    return { mode, cases, name: basename(out), out, recordedModel: model, ...metadata };
  }
  const recordedModel = liveRecording(recording) ? (await json(join(local, recording, 'meta.json'))).model : null;
  if (liveRecording(recording) && !validModel(recordedModel)) throw new Error(`${recording}: 录制缺少有效模型名称`);
  const out = join(local, `replay-${recording}${caseId ? '--' + caseId : ''}`);
  await mkdir(out, { recursive: true });
  return { mode, cases, name: recording, out, recordedModel, ...metadata };
}

function checkedEntry(entry, id, index) {
  const label = `${id} 批次 ${index + 1}`;
  if (entry === null || typeof entry !== 'object' || Array.isArray(entry) ||
      typeof entry.promptSha256 !== 'string' || !/^[a-f0-9]{64}$/.test(entry.promptSha256)) {
    throw new Error(`${label} 缺少有效的录制提示词指纹`);
  }
  if (typeof entry.text !== 'string' || (entry.error !== undefined && typeof entry.error !== 'string') ||
      ![entry.cost, entry.latencyMs].every(value => value == null || Number.isFinite(value))) {
    throw new Error(`${label} 的录制内容无效`);
  }
  return entry;
}

export async function runExperimentCase(fixture, { recording = 'perfect', model, transport, outputDir } = {}) {
  const id = fixture?.id;
  validateCase(fixture, id);
  let path, records;
  if (transport != null) {
    if (typeof transport !== 'function') throw new TypeError('live 需要模型传输函数');
    if (model !== undefined && !validModel(model)) throw new Error('live 需要有效模型名称');
    if (typeof outputDir !== 'string' || !outputDir) throw new TypeError('live 需要录制输出目录');
    const dir = join(outputDir, 'recordings');
    await mkdir(dir, { recursive: true });
    path = join(dir, `${id}.json`);
    records = [];
  } else {
    checkRecordingName(recording);
    const dir = liveRecording(recording) ? join(local, recording, 'recordings') : join(suite, 'recordings', recording);
    records = await json(join(dir, `${id}.json`));
    if (!Array.isArray(records) || records.length !== fixture.batches.length) throw new Error(`${id}: 录制批次数不符`);
    records.forEach((entry, index) => checkedEntry(entry, id, index));
  }

  const calls = [];
  const trace = await runCase(fixture, async (request, index) => {
    const promptSha256 = requestHash(request);
    if (transport) {
      const { text, cost, latencyMs, error } = await transport(request, index);
      records.push(checkedEntry({ promptSha256, text, cost, latencyMs, error }, id, index));
      await save(path, records); // Keep paid turns even if the next dispatch fails.
    }
    const entry = records[index];
    if (entry.promptSha256 !== promptSha256) throw new Error(`${id} 批次 ${index + 1} 的提示词与实录不一致`);
    if (entry.error) throw new Error(`${id} 批次 ${index + 1} 调用失败：${entry.error}`);
    calls.push({ promptSha256, cost: entry.cost ?? null, latencyMs: entry.latencyMs ?? null });
    return entry.text;
  });
  if (calls.length !== fixture.batches.length) throw new Error(`${id}: 实际调度次数与批次不符`);
  return { ...scoreCase(fixture, trace), calls, trace };
}

export async function writeReport({ mode, cases, name, out, recordedModel, datasetSha256, promptSha256 }, results) {
  const byId = new Map(results.map(result => [result.id, result]));
  const ordered = cases.map(fixture => byId.get(fixture.id));
  if (results.length !== cases.length || ordered.some(result => !result)) throw new Error('报告结果与用例集合不符');

  let turns = 0, cost = 0, latencyMs = 0;
  for (const result of ordered) {
    for (const call of result.calls) {
      turns++;
      // Null means unknown or unmeasured, not a free turn.
      if (cost !== null) cost = Number.isFinite(call.cost) ? cost + call.cost : null;
      if (latencyMs !== null) latencyMs = Number.isFinite(call.latencyMs) ? latencyMs + call.latencyMs : null;
    }
  }
  const report = { format: 1, name, mode, recordedModel, datasetSha256, promptSha256,
    usage: { turns, cost, latencyMs }, aggregate: aggregate(ordered), results: ordered };
  await save(join(out, 'report.json'), report);
  await writeFile(join(out, 'report.md'), markdown(report));
  return report;
}
