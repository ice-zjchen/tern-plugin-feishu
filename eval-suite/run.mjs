import { createHash } from 'node:crypto';
import { mkdir, mkdtemp, readFile, readdir, writeFile } from 'node:fs/promises';
import { basename, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { parseArgs } from 'node:util';
import { runCase } from './bridge.mjs';
import { safeId, validateCase } from './cases.mjs';
import { withLive } from './live.mjs';
import { compare, deltaTable, markdown, summaryTable } from './report.mjs';
import { aggregate, scoreCase } from './score.mjs';

const suite = fileURLToPath(new URL('./', import.meta.url));
const local = join(suite, '.local');
const json = async path => JSON.parse(await readFile(path, 'utf8'));
const save = (path, value) => writeFile(path, JSON.stringify(value, null, 2) + '\n', { mode: 0o600 });
const digest = value => createHash('sha256').update(value).digest('hex');
const help = `用法（在仓库根目录）：
  node eval-suite/run.mjs replay [--recording perfect|flawed|live-编号] [--case 用例]
  node eval-suite/run.mjs live --model 模型 [--case 用例]   # 调用真实 omp，会消耗配额
  node eval-suite/run.mjs compare 基线/report.json 候选/report.json
报告和新录制只写 eval-suite/.local/；compare 只读两份报告，不运行模型。`;

async function run(mode, options) {
  const model = options.model;
  if (mode === 'live' && (!model?.trim() || model.startsWith('-'))) throw new Error('live 需要 --model 及有效模型名称');
  if (options.case !== undefined && !safeId(options.case)) throw new Error('无效 --case');
  const recording = options.recording ?? 'perfect';
  if (!safeId(recording)) throw new Error('无效 --recording');
  const files = (await readdir(join(suite, 'cases'))).filter(f => f.endsWith('.json') &&
    (!options.case || f === `${options.case}.json`)).sort();
  if (!files.length) throw new Error('没有匹配的用例');
  const cases = await Promise.all(files.map(async f => validateCase(await json(join(suite, 'cases', f)), basename(f, '.json'))));
  const datasetSha256 = digest(JSON.stringify(cases));
  const promptSha256 = digest(await readFile(join(suite, '../prompts/cluster.md')));
  await mkdir(local, { recursive: true });
  const liveReplay = mode === 'replay' && recording.startsWith('live-');
  const name = mode === 'live' ? basename(await mkdtemp(join(local, 'live-'))) : recording;
  const source = mode === 'live' || liveReplay ? join(local, name, 'recordings') : join(suite, 'recordings', name);
  const out = mode === 'live' ? join(local, name) : join(local, `replay-${name}${options.case ? '--' + options.case : ''}`);
  await mkdir(out, { recursive: true });
  let recordedModel = model ?? null;
  if (liveReplay) recordedModel = (await json(join(local, name, 'meta.json'))).model;
  if (mode === 'live') {
    await mkdir(source);
    await save(join(out, 'meta.json'), { model, datasetSha256, promptSha256, cases: cases.map(c => c.id) });
    console.error(`录制目录：${out}`);
  }
  async function evaluate(transport) {
    const results = [], measurements = [];
    for (const fixture of cases) {
      const path = join(source, fixture.id + '.json');
      const records = transport ? [] : await json(path);
      if (!transport && (!Array.isArray(records) || records.length !== fixture.batches.length)) throw new Error(`${fixture.id}: 录制批次数不符`);
      const calls = [];
      const trace = await runCase(fixture, async (request, i) => {
        const hash = digest(JSON.stringify([request.system, request.prompt]));
        let entry = records[i];
        if (transport) {
          entry = { promptSha256: hash, ...await transport(request) };
          records.push(entry);
          await save(path, records); // Preserve paid turns even if the next dispatch fails.
        }
        const captured = entry != null && typeof entry === 'object' && Object.hasOwn(entry, 'text');
        if (captured && entry.promptSha256 !== hash) throw new Error(`${fixture.id} 批次 ${i + 1} 的提示词与实录不一致`);
        if (captured && entry.error) throw new Error(`${fixture.id} 批次 ${i + 1} 调用失败：${entry.error}`);
        const text = captured ? entry.text : typeof entry === 'string' ? entry : JSON.stringify(entry);
        if (typeof text !== 'string') throw new Error(`${fixture.id}: 无效录制`);
        calls.push({ promptSha256: hash, cost: captured ? entry.cost : null, latencyMs: captured ? entry.latencyMs : null });
        return text;
      });
      if (calls.length !== fixture.batches.length) throw new Error(`${fixture.id}: 实际调度次数与批次不符`);
      const score = scoreCase(fixture, trace);
      measurements.push(...calls);
      results.push({ ...score, calls, trace });
    }
    // Null means unknown or unmeasured, not a free model call.
    const sum = k => measurements.every(c => Number.isFinite(c[k])) ? measurements.reduce((s, c) => s + c[k], 0) : null;
    const report = { format: 1, name, mode, recordedModel, datasetSha256, promptSha256,
      usage: { turns: measurements.length, cost: sum('cost'), latencyMs: sum('latencyMs') }, aggregate: aggregate(results), results };
    await save(join(out, 'report.json'), report);
    await writeFile(join(out, 'report.md'), markdown(report));
    console.log(summaryTable(report));
    console.log(`报告：eval-suite/.local/${basename(out)}/report.{md,json}`);
  }
  if (mode === 'live') await withLive(model, evaluate);
  else await evaluate(null);
}

async function main([cmd, ...args]) {
  if (cmd === '--help' || (['live', 'replay', 'compare'].includes(cmd) && args.length === 1 && args[0] === '--help')) return console.log(help);
  if (cmd === 'compare' && args.length === 2) {
    const d = compare(...await Promise.all(args.map(json)));
    const dir = join(local, 'compare');
    await mkdir(dir, { recursive: true });
    const table = deltaTable(d);
    await save(join(dir, 'delta.json'), d);
    await writeFile(join(dir, 'delta.md'), `# ${d.baseline} → ${d.candidate}\n\n${table}\n`);
    console.log(`${table}\n报告：eval-suite/.local/compare/delta.{md,json}`);
    return;
  }
  if (cmd !== 'replay' && cmd !== 'live') throw new Error(help);
  const string = { type: 'string' };
  const { values } = parseArgs({ args, options: { case: string, [cmd === 'live' ? 'model' : 'recording']: string } });
  await run(cmd, values);
}

main(process.argv.slice(2)).catch(error => { console.error(error.message); process.exitCode = 1; });
