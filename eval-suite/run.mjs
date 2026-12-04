import { mkdir, readFile, writeFile } from 'node:fs/promises';
import { basename, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { parseArgs } from 'node:util';
import { prepareRun, runExperimentCase, writeReport } from './experiment.mjs';
import { withLive } from './live.mjs';
import { compare, deltaTable, summaryTable } from './report.mjs';

const suite = fileURLToPath(new URL('./', import.meta.url));
const local = join(suite, '.local');
const json = async path => JSON.parse(await readFile(path, 'utf8'));
const save = (path, value) => writeFile(path, JSON.stringify(value, null, 2) + '\n', { mode: 0o600 });
const help = `用法（在仓库根目录）：
  node eval-suite/run.mjs replay [--recording perfect|flawed|live-编号] [--case 用例]
  node eval-suite/run.mjs live --model 模型 [--case 用例]   # 调用真实 omp，会消耗配额
  node eval-suite/run.mjs compare 基线/report.json 候选/report.json
报告和新录制只写 eval-suite/.local/；compare 只读两份报告，不运行模型。`;

async function run(mode, options) {
  const session = await prepareRun(mode, options);
  const { cases, name, out, recordedModel } = session;
  if (mode === 'live') console.error(`录制目录：${out}`);

  async function evaluate(transport) {
    const results = [];
    for (const fixture of cases) {
      results.push(await runExperimentCase(fixture, { recording: name, model: recordedModel, transport, outputDir: out }));
    }
    console.log(summaryTable(await writeReport(session, results)));
    console.log(`报告：eval-suite/.local/${basename(out)}/report.{md,json}`);
  }
  if (mode === 'live') await withLive(recordedModel, evaluate);
  else await evaluate();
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
