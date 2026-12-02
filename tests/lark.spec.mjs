import assert from 'node:assert/strict';
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { spawnSync } from 'node:child_process';
import test from 'node:test';

const sources = Object.fromEntries(['services/lark', 'shared/settings', 'shared/schema', 'shared/time'].map(name => [name, readFileSync(new URL(`../src/${name}.luau`, import.meta.url), 'utf8')]));
const fixture = `
local sources = {
${Object.entries(sources).map(([name, source]) => `["${name}"] = [====[${source}]====],`).join('\n')}
}
local kv, calls = {}, {}
local response = { ok = true, identity = "user", data = {}, identities = { user = { openId = "ou_user" } } }
local tern = {
 kv = { get = function(key) return kv[key] end, set = function(key, value) kv[key] = value end },
 json = { decode = function(_) return response end, encode = function(_) return "{}" end },
 process = { run = function(argv, options, done)
  table.insert(calls, { argv = argv, options = options })
  done({ status = 0, stdout = "json", stderr = "" })
 end },
}
local cache = {}
local function module(name)
 if cache[name] then return cache[name] end
 local chunk = assert(loadstring(sources[name], "@src/" .. name .. ".luau"))
 setfenv(chunk, setmetatable({ require = function(path)
  if path == "tern" then return tern end
  if path == "../shared/settings" then return module("shared/settings") end
  if path == "../shared/time" then return module("shared/time") end
  if path == "./schema" then return module("shared/schema") end
  error("unexpected dependency " .. path)
 end }, { __index = getfenv() }))
 cache[name] = chunk()
 return cache[name]
end
local lark, settings = module("services/lark"), module("shared/settings")
local function eq(actual, expected) assert(actual == expected, tostring(actual) .. " ~= " .. tostring(expected)) end
local function argv(expected)
 local actual = calls[#calls].argv
 eq(#actual, #expected)
 for i, value in expected do eq(actual[i], value) end
end
local function done() end
`;

function check(name, scenario) {
 test(name, () => {
  const directory = mkdtempSync(join(tmpdir(), 'feishu-lark-test-'));
  try {
   const path = join(directory, 'lark.spec.luau');
   writeFileSync(path, fixture + '\n' + scenario);
   const result = spawnSync('luau', [path], { encoding: 'utf8', timeout: 10_000 });
   assert.ifError(result.error);
   assert.equal(result.status, 0, result.stdout + result.stderr);
  } finally {
   rmSync(directory, { recursive: true, force: true });
  }
 });
}

check('default profile is empty and omits --profile on user calls', `
eq(settings.get("cli_profile"), "")
lark.whoami(function(id, err) eq(id, "ou_user"); eq(err, nil) end)
argv({ "lark-cli", "auth", "status" })
lark.agenda(done)
argv({ "lark-cli", "calendar", "+agenda", "--as", "user", "--format", "json" })
`);

check('profile edits apply on the next call, with an explicit empty opt-out', `
settings.set("cli_profile", "other profile")
kv.cli = "/custom/lark-cli"
lark.whoami(done)
argv({ "/custom/lark-cli", "--profile", "other profile", "auth", "status" })
settings.set("cli_profile", "")
lark.agenda(done)
argv({ "/custom/lark-cli", "calendar", "+agenda", "--as", "user", "--format", "json" })
settings.set("cli_profile", 123)
lark.whoami(done)
argv({ "/custom/lark-cli", "auth", "status" })
`);

check('dedicated bot profile remains independent of the user profile', `
settings.set("cli_profile", "user-profile")
response = { ok = true, data = { open_id = "ou_bot", app_name = "Bot" } }
lark.bot_info("bot-profile", function(id, err) eq(id, "ou_bot"); eq(err, nil) end)
argv({ "lark-cli", "--profile", "bot-profile", "api", "GET", "/open-apis/bot/v3/info", "--as", "bot", "--format", "json" })
local args = lark.bot_events_argv("bot-profile", "events", 30)
eq(args[2], "--profile"); eq(args[3], "bot-profile")
`);

check('login guidance selects the configured profile and quotes shell characters', String.raw`
settings.set("cli_profile", "a'b")
response = { ok = false, error = { missing_scopes = { "calendar:read" } } }
lark.agenda(function(_, err)
 assert(string.find(err, "lark-cli --profile 'a'\\''b' auth login --scope", 1, true), err)
end)
`);
