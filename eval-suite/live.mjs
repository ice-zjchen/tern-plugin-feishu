import { spawnSync } from 'node:child_process';
import { mkdir, mkdtemp, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { performance } from 'node:perf_hooks';
import { stageLaunch } from './bridge.mjs';

// Keep the CLI's normal global model/auth configuration, not a Tern session or
// a parent's workspace, plugin paths, proxy command, node options or debug flags.
function environment(root) {
  const env = { TERN_CONFIG_DIR: join(root, 'tern'), DO_NOT_TRACK: '1', OTEL_SDK_DISABLED: 'true' };
  for (const k of ['PATH', 'HOME', 'LANG', 'TMPDIR', 'XDG_CONFIG_HOME', 'XDG_DATA_HOME',
    'OPENAI_API_KEY', 'ANTHROPIC_API_KEY', 'GEMINI_API_KEY', 'OPENROUTER_API_KEY']) {
    if (process.env[k]) env[k] = process.env[k];
  }
  return env;
}

export function readEvents(stdout) {
  let text = '', cost = null, missingCost = false, error;
  for (const line of stdout.split('\n')) {
    let event;
    try { event = JSON.parse(line); } catch { continue; }
    if (event?.type !== 'turn_end' || !event.message) continue;
    const message = event.message;
    if (message.stopReason === 'error') error = message.errorMessage || '模型调用失败';
    const parts = Array.isArray(message.content) ? message.content : [];
    if (parts.some(p => p?.type === 'toolCall')) error = '无工具阶段返回了工具调用';
    const amount = message.usage?.cost?.total;
    if (typeof amount === 'number' && Number.isFinite(amount)) cost = (cost ?? 0) + amount;
    else missingCost = true;
    const said = parts.filter(p => p?.type === 'text' && typeof p.text === 'string').map(p => p.text).join('');
    if (said) text = said;
  }
  return { text, cost: missingCost ? null : cost, ...(error && { error }) };
}

// The probe never receives a prompt. Fail closed rather than retrying with
// an older CLI's weaker interpretation of --no-tools or loading extensions.
export async function withLive(model, run) {
  const root = await mkdtemp(join(tmpdir(), 'topicizer-live-'));
  try {
    const env = environment(root);
    await mkdir(env.TERN_CONFIG_DIR);
    const opts = { env, cwd: root, encoding: 'utf8', maxBuffer: 16 * 1024 * 1024, killSignal: 'SIGKILL' };
    const probe = spawnSync('omp', ['--help'], { ...opts, timeout: 15000 });
    if (probe.error || probe.status !== 0) throw new Error(`omp --help 失败：${probe.error?.message ?? probe.status}`);
    return await run(async ({ system, prompt }) => {
      const launch = await stageLaunch(root, system, model, probe.stdout);
      await mkdir(launch.cwd, { recursive: true });
      await writeFile(launch.config, JSON.stringify(launch.overlay), { mode: 0o600 });
      const [program, ...args] = launch.argv;
      const start = performance.now();
      const turn = spawnSync(program, args, { ...opts, cwd: launch.cwd, input: launch.prefix + prompt,
        env: { ...env, FEISHU_WORKBENCH_STAGE: 'cluster', FEISHU_WORKBENCH_SYSTEM_PROMPT: system }, timeout: 180000 });
      const result = readEvents(turn.stdout ?? '');
      if (turn.error || turn.status !== 0) result.error ??= turn.error?.message ?? `omp exit ${turn.status ?? turn.signal}`;
      return { ...result, latencyMs: Math.round(performance.now() - start) };
    });
  } finally {
    await rm(root, { recursive: true, force: true });
  }
}
