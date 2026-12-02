import assert from 'node:assert/strict';
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { spawnSync } from 'node:child_process';
import test from 'node:test';

// Behavioral service tests: the real omp.turn and topicizer.run are loaded with a
// fake `tern` whose process runner is fed scripted omp results. This covers the
// error classification/retry-after wiring and the payload actually sent.
const names = [
  'services/topicizer', 'services/topicizer_input', 'services/omp', 'services/proc',
  'services/prompts', 'services/stage',
  'shared/template', 'shared/text', 'shared/markup', 'shared/time', 'shared/ai_error',
  'core/cluster', 'core/chunker', 'core/topic', 'core/status', 'core/types', 'core/context_trace',
];
const sources = Object.fromEntries(names.map(name => [name, readFileSync(new URL(`../src/${name}.luau`, import.meta.url), 'utf8')]));
const prompt = readFileSync(new URL('../prompts/cluster.md', import.meta.url), 'utf8');

const fixture = String.raw`
local sources = {
${Object.entries(sources).map(([name, source]) => `["src/${name}"] = [====[${source}]====],`).join('\n')}
["src/shared/settings"] = [====[
local settings = {}
function settings.get(id)
  if id == "thinking" then return "default" end
  if id == "ai_timeout_minutes" then return 30 end
  return ""
end
return settings
]====],
["src/services/launch"] = [====[
local launch = {}
function launch.program() return "omp-test" end
function launch.prepare() return { cwd = "/tmp/work", config = "/tmp/work/config.yml", guard = "/tmp/work/guard.mjs" } end
function launch.environment() return {} end
return launch
]====],
}
local cluster_prompt = [====[${prompt}]====]

-- Minimal deterministic JSON codec for the scripted event stream and model text.
local null = {}
local function escape(s)
  return '"' .. string.gsub(s, '[%z\1-\31\\"]', function(c)
    if c == '"' then return '\\"' end
    if c == "\\" then return "\\\\" end
    if c == "\n" then return "\\n" end
    if c == "\r" then return "\\r" end
    if c == "\t" then return "\\t" end
    return string.format("\\u%04x", string.byte(c))
  end) .. '"'
end
local function encode(value)
  if value == null then return "null" end
  local kind = type(value)
  if kind == "boolean" then return value and "true" or "false" end
  if kind == "number" then
    if value == math.floor(value) then return string.format("%d", value) end
    return tostring(value)
  end
  if kind == "string" then return escape(value) end
  if kind == "table" then
    if #value > 0 then
      local out = {}
      for index = 1, #value do out[index] = encode(value[index]) end
      return "[" .. table.concat(out, ",") .. "]"
    end
    local keys = {}
    for key in pairs(value) do table.insert(keys, key) end
    table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
    local out = {}
    for _, key in keys do out[#out + 1] = escape(tostring(key)) .. ":" .. encode(value[key]) end
    return "{" .. table.concat(out, ",") .. "}"
  end
  error("cannot encode " .. kind)
end
local function decode(text)
  local pos = 1
  local function skip()
    while text:sub(pos, pos):match("%s") do pos += 1 end
  end
  local parse_value
  local function parse_string()
    pos += 1
    local out = {}
    while pos <= #text do
      local c = text:sub(pos, pos)
      if c == '"' then pos += 1; return table.concat(out) end
      if c == "\\" then
        local e = text:sub(pos + 1, pos + 1)
        pos += 2
        local map = { ['"'] = '"', ["\\"] = "\\", ["/"] = "/", b = "\b", f = "\f", n = "\n", r = "\r", t = "\t" }
        if map[e] then table.insert(out, map[e])
        elseif e == "u" then
          local hex = text:sub(pos, pos + 3)
          pos += 4
          table.insert(out, string.char(tonumber(hex, 16)))
        else error("bad escape " .. e) end
      else
        table.insert(out, c)
        pos += 1
      end
    end
    error("unterminated string")
  end
  local function parse_number()
    local start = pos
    while text:sub(pos, pos):match("[-+0-9.eE]") do pos += 1 end
    return tonumber(text:sub(start, pos - 1))
  end
  local function parse_table()
    local opening = text:sub(pos, pos)
    local closing = if opening == "{" then "}" else "]"
    pos += 1
    local value = {}
    skip()
    if text:sub(pos, pos) == closing then pos += 1; return value end
    while true do
      skip()
      local key
      if opening == "{" then
        key = parse_string()
        skip()
        assert(text:sub(pos, pos) == ":", "expected colon")
        pos += 1
        skip()
      else
        key = #value + 1
      end
      value[key] = parse_value()
      skip()
      local c = text:sub(pos, pos)
      pos += 1
      if c == closing then return value end
      assert(c == ",", "expected comma, got " .. c)
    end
  end
  function parse_value()
    skip()
    local c = text:sub(pos, pos)
    if c == '"' then return parse_string() end
    if c == "{" or c == "[" then return parse_table() end
    if text:sub(pos, pos + 3) == "true" then pos += 4; return true end
    if text:sub(pos, pos + 4) == "false" then pos += 5; return false end
    if text:sub(pos, pos + 3) == "null" then pos += 4; return null end
    return parse_number()
  end
  local value = parse_value()
  skip()
  assert(pos > #text, "trailing JSON")
  return value
end

local turns = {}
local last_options = nil
local tern = {
  plugin = { data = "/tmp/feishu-data" },
  kv = { get = function() return nil end, set = function() end },
  fs = {
    mkdir = function() end, remove = function() end, write = function() end,
    exists = function() return true end, list = function() return {} end,
    read = function(path)
      if path == "prompts/cluster.md" then return cluster_prompt end
      error("unexpected read " .. path)
    end,
  },
  json = { null = null, encode = encode, decode = decode },
  process = { run = function(argv, options, done)
    if table.find(argv, "--help") then
      done({ status = 0, stdout = "--no-tools  Allow only the built-in tools named in --tools; load no MCP, LSP, extensions, custom tools or memory" })
    else
      last_options = options
      local result = table.remove(turns, 1)
      assert(result, "no scripted turn")
      done(result)
    end
  end },
}

local cache = {}
local function module(name)
  if cache[name] ~= nil then return cache[name] end
  local chunk = assert(loadstring(assert(sources[name], "missing source " .. name), "@" .. name .. ".luau"))
  setfenv(chunk, setmetatable({ require = function(path)
    if path == "tern" then return tern end
    local parts = {}
    for part in string.gmatch((string.match(name, "^(.*)/") or ".") .. "/" .. path, "[^/]+") do
      if part == ".." then table.remove(parts) elseif part ~= "." then table.insert(parts, part) end
    end
    return module(table.concat(parts, "/"))
  end }, { __index = getfenv() }))
  local value = chunk()
  cache[name] = value or true
  return cache[name]
end

local topicizer = module("src/services/topicizer")
assert(#turns == 0)

local function make_batch()
  local messages = {}
  for index = 0, 4 do
    table.insert(messages, {
      id = "m" .. tostring(index), content = "旧" .. tostring(index), sender_name = "张三",
      sender_id = "ou_a", time = "2026-11-01 09:0" .. tostring(index) .. ":00",
      mention = false, mine = false, deleted = false, link = "https://x/m" .. tostring(index), images = {},
    })
  end
  return {
    me = "ou_me", active = {}, settled = {}, constraints = { pairs = {} },
    forced = { ["c1:m2"] = "t_override" },
    units = { {
      cluster_id = "c1:m2", chat_id = "c1", chat_name = "测试群", chat_type = "group",
      root_id = "m1", entities = { "发布" }, message_count = 1, mention = false,
      messages = { { id = "m2", content = "回滚吧", sender_name = "张三", sender_id = "ou_a",
        time = "2026-11-01 10:00:00", mention = false, mine = false, deleted = false,
        link = "https://x/m2", images = {} } },
      readonly_context = messages,
    } },
  }
end

local function run(batch)
  local got = nil
  topicizer.run(batch, function() end, function(routes, cost, err, kind, retry)
    got = { routes = routes, cost = cost, err = err, kind = kind, retry = retry }
  end)
  assert(got, "topicizer never reported")
  return got
end

local function event_text(text)
  return encode({ type = "turn_end", message = { content = { { type = "text", text = text } }, stopReason = "stop" } })
end

-- 1. Success payload: forced map override, capped read-only context and the
--    locked-target field all reach the real prompt input.
turns = { { status = 0, stderr = "", stdout = event_text(encode({ routes = {
  { cluster_id = "c1:m2", action = "attach", topic_id = "t_override", progress = "unchanged" },
} })) } }
local ok = run(make_batch())
assert(ok.err == nil, "unexpected error " .. tostring(ok.err))
assert(#ok.routes == 1 and ok.routes[1].topic_id == "t_override", "route not parsed")
assert(last_options and last_options.stdin, "prompt not captured")
assert(string.find(last_options.stdin, "readonly_context", 1, true), "read-only context missing from prompt")
assert(string.find(last_options.stdin, "forced_target", 1, true), "forced target missing from prompt")
assert(string.find(last_options.stdin, "t_override", 1, true), "forced override missing from prompt")
assert(string.find(last_options.stdin, "旧2", 1, true), "third read-only message missing")
assert(not string.find(last_options.stdin, "旧3", 1, true), "read-only context exceeded three")

-- Even when the retry subset would fit in full mode, do not widen the
-- evidence the model can see after a transport error.
local smaller = make_batch()
smaller.presented_mode = "compact"
smaller.units[1].messages[1].content = string.rep("x", 200) .. "hidden-compact-tail"
turns = {{status=0, stderr="", stdout=event_text(encode({routes={{cluster_id="c1:m2", action="noise", progress="unchanged"}}}))}}
assert(not run(smaller).err)
assert(not string.find(last_options.stdin, "hidden-compact-tail", 1, true))

-- 2. Nonzero exit with a provider failure only on stdout and empty stderr:
--    the structured 401 must still classify as auth.
turns = { { status = 1, stderr = "", stdout = encode({ type = "turn_end", message = {
  content = {}, stopReason = "error", errorMessage = "provider rejected", error = { status = 401 },
} }) } }
local auth = run(make_batch())
assert(auth.routes == nil and auth.err ~= nil, "auth error expected")
assert(auth.kind == "auth", "kind was " .. tostring(auth.kind))
assert(auth.retry == nil, "auth must not carry a retry delay")

-- 3. 429 with retry_after nested under message.error (milliseconds) becomes
--    service with whole seconds.
turns = { { status = 1, stderr = "", stdout = encode({ type = "turn_end", message = {
  content = {}, stopReason = "error", errorMessage = "overloaded", error = { status = 429, retryAfterMs = 2500 },
} }) } }
local limited = run(make_batch())
assert(limited.routes == nil, "service error expected")
assert(limited.kind == "service", "kind was " .. tostring(limited.kind))
assert(limited.retry == 3, "retry_after was " .. tostring(limited.retry))

-- 4. A structurally invalid reply is preserved for apply_partial: duplicates,
--    a missing progress and a failed temp creator are not filtered out.
turns = { { status = 0, stderr = "", stdout = event_text(encode({ routes = {
  { cluster_id = "c1:m2", action = "noise", progress = "unchanged" },
  { cluster_id = "c1:m2", action = "attach", topic_id = "t_override", progress = "unchanged" },
  { cluster_id = "c2:m3", action = "create", temp_id = "new_1" },
  { cluster_id = "c3:m4", action = "attach", temp_id = "new_1", progress = "unchanged" },
} })) } }
local partial = run(make_batch())
assert(partial.err == nil, "partial routes must reach apply")
assert(#partial.routes == 4, "routes were filtered: " .. tostring(#partial.routes))
assert(partial.routes[3].temp_id == "new_1", "failed creator was filtered out")
`;

test('topicizer service propagates omp failures and preserves raw routes', () => {
  const dir = mkdtempSync(join(tmpdir(), 'feishu-topicizer-'));
  try {
    const file = join(dir, 'service.luau');
    writeFileSync(file, fixture);
    const result = spawnSync('luau', [file], { encoding: 'utf8', timeout: 20_000 });
    assert.ifError(result.error);
    assert.equal(result.status, 0, result.stdout + result.stderr);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});
