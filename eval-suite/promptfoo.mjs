import { mkdir } from 'node:fs/promises';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { parseArgs } from 'node:util';
import { prepareRun, runExperimentCase, writeReport } from './experiment.mjs';
import { withLive } from './live.mjs';

const local = fileURLToPath(new URL('./.local/promptfoo/', import.meta.url));
const help = `npm run eval [-- --case ID] [-- --recording perfect --recording flawed]
npm run eval:live -- --model MODEL [--case ID]`;

async function main([mode, ...args]) {
  if (args.includes('--help')) return console.log(help);
  if (!['replay', 'live'].includes(mode)) throw new Error(help);
  const { values } = parseArgs({ args, options: { case: { type: 'string' }, ...(mode === 'live'
    ? { model: { type: 'string' } } : { recording: { type: 'string', multiple: true } }) } });
  const variants = values.recording ?? [mode === 'live' ? undefined : 'perfect'];
  if (new Set(variants).size !== variants.length) throw new Error('不能重复选择同一录制');
  const runs = await Promise.all(variants.map(recording => prepareRun(mode, { case: values.case, model: values.model, recording })));
  await mkdir(local, { recursive: true, mode: 0o700 });
  // Configure before importing Promptfoo: no global database, telemetry, remote grading or sharing.
  Object.assign(process.env, { PROMPTFOO_CONFIG_DIR: local, PROMPTFOO_DISABLE_TELEMETRY: '1', PROMPTFOO_DISABLE_UPDATE: '1',
    PROMPTFOO_DISABLE_REMOTE_GENERATION: '1', PROMPTFOO_DISABLE_SHARING: '1' });
  const { evaluate } = await import('promptfoo');
  const cases = new Map(runs[0].cases.map(f => [f.id, f]));
  const results = runs.map(() => new Map());

  async function execute(transport) {
    const record = await evaluate({
      description: '飞书议题观测 · 结构与证据匹配（不判摘要语义）',
      prompts: ['{{case_id}}'], sharing: false, writeLatestResults: false,
      outputPath: ['json', 'csv'].map(ext => join(local, `${mode}.${ext}`)),
      tests: [...cases.values()].map(f => ({ description: f.description, vars: { case_id: f.id } })),
      providers: runs.map((run, i) => ({
        id: () => `workbench:${run.name}`, label: run.name,
        async callApi(caseId) {
          const result = await runExperimentCase(cases.get(caseId), {
            recording: run.name, model: values.model, transport, outputDir: run.out,
          });
          results[i].set(caseId, result);
          const problems = Object.entries(result.diagnostics).filter(([, errors]) => errors.length)
            .map(([key, errors]) => `${key}: ${errors.length}`);
          const reason = problems.join('; ') || '结构与证据匹配';
          const namedScores = Object.fromEntries(Object.entries(result.metrics).filter(([key]) => result.denominators[key] !== 0));
          return { output: `${caseId}: ${reason}`, metadata: { domain: {
            pass: result.pass, score: Number(result.pass), reason, namedScores,
          } } };
        },
      })),
      defaultTest: { assert: [{ type: 'javascript', value: (_, ctx) => ctx.providerResponse.metadata.domain }] },
    }, { cache: false, maxConcurrency: mode === 'live' ? 1 : 4, showProgressBar: false });
    const summary = await record.toEvaluateSummary();
    for (const [i, run] of runs.entries()) {
      if (results[i].size !== cases.size) continue; // Never overwrite a complete domain report with a partial run.
      await writeReport(run, run.cases.map(f => results[i].get(f.id)));
    }
    for (const row of summary.results) if (row.error || row.response?.error) console.error(row.error || row.response.error);
    console.log(`Promptfoo: ${summary.stats.successes} 通过，${summary.stats.failures} 未通过，${summary.stats.errors} 错误。报告：${local}${mode}.{json,csv}`);
    if (summary.stats.errors) process.exitCode = 1;
    else if (summary.stats.failures) process.exitCode = 100;
  }
  if (mode === 'live') await withLive(values.model, execute);
  else await execute(null);
}

main(process.argv.slice(2)).catch(error => { console.error(error.message); process.exitCode = 1; });
