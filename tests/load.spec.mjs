import assert from 'node:assert/strict';
import { mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { spawnSync } from 'node:child_process';
import test from 'node:test';

test('entries register without host storage; legacy settings migrate on use', () => {
  const root = new URL('../', import.meta.url);
  const names = ['host.luau', 'window.luau', ...readdirSync(new URL('src/', root), { recursive: true }).filter(name => name.endsWith('.luau')).map(name => `src/${name}`)];
  const sources = names.map(name => `["${name}"] = [====[${readFileSync(new URL(name, root), 'utf8')}]====],`).join('\n');
  const dir = mkdtempSync(join(tmpdir(), 'feishu-load-'));
  try {
    const file = join(dir, 'load.luau');
    writeFileSync(file, `
local sources = { ${sources} }
local loading = true
local data = { settings = { model = "legacy-model", source_atall = false } }
local writes, commands, blocks, timers = 0, {}, {}, {}
local tern = {
 getenv = function() return nil end,
 pane = { list = function() return {} end },
 kv = {
  get = function(key) assert(not loading, "host storage unavailable during load"); return data[key] end,
  set = function(key, value) assert(not loading); data[key] = value; writes += 1 end,
 },
 command = function(command) commands[command.id] = command end,
 block = { define = function(id, block) blocks[id] = block end },
 route = { link = function() end }, on = function() end,
 timer = function(_, callback) table.insert(timers, callback) end,
}
local cache = {}
local function module(name)
 if cache[name] then return cache[name] end
 local chunk = assert(loadstring(assert(sources[name], name), "@" .. name))
 setfenv(chunk, setmetatable({ require = function(path)
  if path == "tern" then return tern end
  local parts = {}
  for part in string.gmatch((string.match(name, "^(.*)/") or ".") .. "/" .. path, "[^/]+") do
   if part == ".." then table.remove(parts) elseif part ~= "." then table.insert(parts, part) end
  end
  return module(table.concat(parts, "/") .. ".luau")
 end }, { __index = getfenv() }))
 local value = chunk()
 cache[name] = value or true
 return cache[name]
end
module("host.luau")
module("window.luau")
assert(commands.inbox and blocks.inbox)
loading = false
local opened = false
commands.inbox.run({ new_block = function(_, id) opened = id == "tern-plugin-feishu.inbox"; return true end })
assert(opened)
local settings = module("src/shared/settings.luau")
assert(settings.get("model_analysis") == "legacy-model")
assert(settings.get("model_relevance") == "legacy-model")
assert(settings.get("hide_atall") == true)
assert(data.settings.model == nil and data.settings.source_atall == nil)
assert(writes == 1)
settings.set("cli_profile", "new-profile")
assert(settings.get("cli_profile") == "new-profile")
-- A legacy account's implicit strong-signal scope must not silently become
-- mention-only or expand to group history. Preserve its explicit identity.
data.inbox_snapshot = {version=1, items={}}
local rt = module("src/app/runtime.luau").start()
assert(rt.model.onboarding_done == true)
assert(rt.model.cfg.settings.chat_scope == "strong_signals" and settings.get("chat_scope") == "strong_signals")
assert(settings.get("cli_profile") == "new-profile")
`);
    const result = spawnSync('luau', [file], { encoding: 'utf8', timeout: 10_000 });
    assert.ifError(result.error);
    assert.equal(result.status, 0, result.stdout + result.stderr);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});
