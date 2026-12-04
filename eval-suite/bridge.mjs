import { execFile } from 'node:child_process';
import { mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join, posix } from 'node:path';
import { promisify } from 'node:util';

const exec = promisify(execFile);
const root = new URL('../', import.meta.url);
const engine = 'eval-suite/engine.luau';
const codec = 'eval-suite/codec.luau';
const stage = 'src/services/stage.luau';

function stringLiteral(value) {
  return '"' + value.replace(/["\\\u0000-\u001f\u007f]/g, char => {
    if (char === '"' || char === '\\') return '\\' + char;
    return '\\' + String(char.charCodeAt(0)).padStart(3, '0');
  }) + '"';
}

function literal(value) {
  if (value === null) return 'json.null';
  if (value === undefined) return 'nil';
  if (typeof value === 'string') return stringLiteral(value);
  if (typeof value === 'boolean' || Number.isFinite(value)) return String(value);
  if (Array.isArray(value)) return `json.array({${value.map(literal).join(',')}})`;
  if (typeof value !== 'object') throw new TypeError('Unsupported Luau input value');
  return `{${Object.keys(value).sort().filter(key => value[key] !== undefined)
    .map(key => `[${stringLiteral(key)}]=${literal(value[key])}`).join(',')}}`;
}

async function readSources(entry) {
  const sources = Object.create(null);
  async function load(name) {
    if (Object.hasOwn(sources, name)) return;
    const source = await readFile(new URL(name, root), 'utf8');
    sources[name] = source;
    for (const [, path] of source.matchAll(/^local\b[^\r\n]*?\brequire\("([^"]+)"\)/gm)) {
      if (path === 'tern') continue;
      if (!path.startsWith('.')) throw new Error(`Unsupported module dependency in ${name}: ${path}`);
      await load(posix.join(posix.dirname(name), path + '.luau'));
    }
  }
  await load(codec);
  await load(entry);
  return sources;
}

async function bootstrap(entry) {
  const sources = await readSources(entry);
  const files = entry === engine
    ? { 'prompts/cluster.md': await readFile(new URL('prompts/cluster.md', root), 'utf8') }
    : {};
  // Run the exact module sources under a CLI-local require. The fake host has
  // only JSON and the one prompt file; it cannot make any live service calls.
  return `
local sources, files = ${literal(sources)}, ${literal(files)}
local cache, host = {}, {}
local globals = getfenv()
local function load(name)
  if cache[name] ~= nil then return cache[name] end
  local chunk = assert(loadstring(assert(sources[name], name), "@" .. name))
  setfenv(chunk, setmetatable({ require = function(path)
    if path == "tern" then return host end
    local parts = {}
    for part in string.gmatch((string.match(name, "^(.*)/") or "") .. "/" .. path, "[^/]+") do
      if part == ".." then table.remove(parts) elseif part ~= "." then table.insert(parts, part) end
    end
    return load(table.concat(parts, "/") .. ".luau")
  end }, { __index = globals }))
  local value = chunk()
  cache[name] = value
  return value
end
local json = load(${literal(codec)})
host.json = table.clone(json)
host.json.encode = function(value)
  if host.capture_json then host.capture_json(value) end
  return json.encode(value)
end
host.fs = { read = function(path) return assert(files[path], path) end }
return { json = json, host = host, api = load(${literal(entry)}) }
`;
}

async function withDriver(entry, run) {
  const directory = await mkdtemp(join(tmpdir(), 'topicizer-luau-'));
  try {
    const file = join(directory, 'driver.luau');
    await writeFile(join(directory, 'bootstrap.luau'), await bootstrap(entry), { mode: 0o600 });
    return await run(async source => {
      await writeFile(file, `local worker = require("./bootstrap")\nlocal json, api, host = worker.json, worker.api, worker.host\n${source}`, { mode: 0o600 });
      const { stdout } = await exec('luau', [file], {
        cwd: directory, env: { PATH: process.env.PATH, TZ: 'UTC' },
        timeout: 10_000, maxBuffer: 16 * 1024 * 1024, killSignal: 'SIGKILL',
      });
      return JSON.parse(stdout);
    });
  } finally {
    await rm(directory, { recursive: true, force: true });
  }
}

function pick(value, fields) {
  return Object.fromEntries(fields.map(key => [key, value[key]]));
}

function raw(message) {
  return {
    ...pick(message, ['chat_id', 'chat_type', 'chat_name', 'create_time', 'message_id', 'content', 'root_id', 'parent_id']),
    deleted: message.deleted === true ? true : undefined,
    sender: pick(message.sender, ['id', 'name', 'sender_type']),
  };
}

function decodedReply(text) {
  // Locate the candidate for host JSON decoding. The exact production
  // omp.json_in still chooses the fragment, and the driver checks agreement.
  const first = text.indexOf('{'), last = text.lastIndexOf('}');
  if (first === -1 || last < first) return {};
  const fragment = text.slice(first, last + 1);
  try {
    const payload = JSON.parse(fragment, (_, value) => {
      if (typeof value === 'number' && !Number.isFinite(value)) throw new SyntaxError('Non-finite JSON number');
      return value;
    });
    return { fragment, payload, valid: true };
  } catch (error) {
    if (!(error instanceof SyntaxError)) throw error;
    return { fragment, valid: false };
  }
}

export async function runCase(fixture, turn) {
  // The engine sees the fixture's observations and explicit starting state only.
  const seeds = (fixture.seeds ?? []).map(seed => ({
    ...pick(seed, ['id', 'title', 'category']), messages: seed.messages.map(raw),
  }));
  const batches = fixture.batches.map(batch => ({
    messages: batch.messages.map(raw),
    locks: (batch.locks ?? []).map(lock => pick(lock, ['cluster_id', 'topic_id', 'correction_id', 'readonly_ids'])),
  }));
  if (!batches.length) throw new Error('Case has no labeled batches');
  return await withDriver(engine, async run => {
    const turns = [];
    let state, topics;
    for (const [index, batch] of batches.entries()) {
      const planned = await run(`print(json.encode(api.plan(${literal(state)},${literal(index === 0 ? seeds : undefined)},${literal(batch)},${index})))`);
      const text = await turn(planned.request, index);
      if (typeof text !== 'string') throw new TypeError('Model callback must return a string');
      const reply = decodedReply(text);
      const result = await run(`
local reply = ${literal(reply)}
local fragment, decoded = nil, false
host.json.decode = function(value)
  fragment, decoded = value, true
  assert(reply.valid, "Invalid JSON")
  return reply.payload
end
local result = api.apply(${literal(planned.state)},${literal(planned.batch)},${literal(planned.units)},${literal(text)},${index === batches.length - 1})
assert(decoded == (reply.fragment ~= nil) and fragment == reply.fragment, "Production JSON extraction differs from host decode")
print(json.encode(result))`);
      if (planned.lockWarnings) result.turn.lockWarnings = planned.lockWarnings;
      turns.push(result.turn);
      ({ state, topics } = result);
    }
    return { turns, topics };
  });
}

export async function stageLaunch(cwd, system, model, help) {
  return await withDriver(stage, run => run(`
assert(api.native_lock(${literal(help)}), "omp must support native --no-tools isolation")
local data, system, model = ${literal(cwd)}, ${literal(system)}, ${literal(model)}
local env = api.environment("cluster", data)
env.overlay.workspace.additionalDirectories = json.array()
env.overlay.skills.customDirectories = json.array()
local command = api.command({ purpose = "cluster", prompt = "", ephemeral = true, system_prompt = system }, env, "omp", system, model, "default", data, true)
print(json.encode({ cwd = env.cwd, config = env.config, overlay = env.overlay, argv = command.argv, prefix = command.prompt }))`));
}
