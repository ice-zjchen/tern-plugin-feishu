import assert from 'node:assert/strict';
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { spawnSync } from 'node:child_process';
import test from 'node:test';

const names = [
 'app/fetch', 'core/chunker', 'core/cluster', 'core/topic', 'core/status', 'core/types',
 'shared/markup', 'shared/text', 'shared/time',
];
const sources = Object.fromEntries(names.map(name => [name, readFileSync(new URL(`../src/${name}.luau`, import.meta.url), 'utf8')]));

const fixture = `
local sources = {
${Object.entries(sources).map(([name, source]) => `["${name}"] = [====[${source}]====],`).join('\n')}
}
local calls = {}
local scripted = { chats = {}, chat_messages = {}, thread_messages = {}, search = {}, chat_settings = {} }
local function shift(kind)
 local item = table.remove(scripted[kind], 1)
 assert(item, "no scripted " .. kind)
 return item
end
local lark = {}
function lark.whoami(done) done("ou_me", nil) end
function lark.iso(at) return "iso:" .. tostring(at) end
function lark.chats(query, done)
 table.insert(calls, { kind = "chats", query = query })
 local item = shift("chats")
 if item.error then done(nil, item.error) else done(item.data, nil) end
end
function lark.chat_messages(query, done)
 table.insert(calls, { kind = "chat_messages", query = query })
 local item = shift("chat_messages")
 if item.error then done(nil, item.error) else done(item.data, nil) end
end
function lark.thread_messages(query, done)
 table.insert(calls, { kind = "thread_messages", query = query })
 local item = shift("thread_messages")
 if item.error then done(nil, item.error) else done(item.data, nil) end
end
function lark.search(query, done)
 table.insert(calls, { kind = "search", query = query })
 local item = shift("search")
 if item.error then done(nil, item.error) else done(item.data, nil) end
end
function lark.chat_settings(ids, done)
 table.insert(calls, { kind = "chat_settings", ids = ids })
 local item = shift("chat_settings")
 if item.error then done(item.found or {}, item.error) else done(item.found or {}, nil) end
end
local cache = {}
local function module(name)
 if cache[name] then return cache[name] end
 local chunk = assert(loadstring(sources[name], "@src/" .. name .. ".luau"))
 setfenv(chunk, setmetatable({ require = function(path)
  if path == "../services/lark" then return lark end
  local map = {
   ["../core/chunker"] = "core/chunker", ["../core/cluster"] = "core/cluster",
   ["./chunker"] = "core/chunker", ["./topic"] = "core/topic", ["./types"] = "core/types",
   ["./status"] = "core/status", ["../shared/markup"] = "shared/markup",
   ["../shared/text"] = "shared/text", ["../shared/time"] = "shared/time",
  }
  local target = map[path]
  assert(target, "unexpected dependency " .. path)
  return module(target)
 end }, { __index = getfenv() }))
 cache[name] = chunk()
 return cache[name]
end
local fetch = module("app/fetch")
local time = module("shared/time")
local function eq(actual, expected) assert(actual == expected, tostring(actual) .. " ~= " .. tostring(expected)) end
local function settings(overrides)
 local base = {
  lookback_days = 2, use_agenda = true, source_mention = true, source_dm = false, source_star = false,
  hide_atall = false, hide_bots = false, hide_muted = false, ignore_keywords = "",
  chat_scope = "recent_active", chat_limit = 20, chat_whitelist = "",
 }
 for key, value in overrides or {} do base[key] = value end
 return base
end
local function request(extra)
 local base = {
  gen = 7, more = false, settings = settings(), stars = {}, cursors = {}, me = nil,
  chat_watermarks = {}, chat_rotation = nil, pending_members = {}, seen = {}, rules = {}, cluster_gen = 2,
 }
 for key, value in extra or {} do base[key] = value end
 return base
end
local function run(req)
 local events = {}
 fetch.run(req, function(event) table.insert(events, event) end)
 return events
end
local function messages_of(events)
 local found = {}
 for _, event in events do
  if event.type == "fetch-page" or event.type == "fetch-search" then
   for _, cluster in event.pending or {} do
    for _, message in cluster.messages do
     found[message.id] = (found[message.id] or 0) + 1
    end
   end
  end
 end
 return found
end
local function find(events, kind, chat)
 for _, event in events do
  if event.type == kind and (chat == nil or event.chat_id == chat) then return event end
 end
 return nil
end
local function count(events, kind)
 local n = 0
 for _, event in events do if event.type == kind then n += 1 end end
 return n
end
`;

function check(name, scenario) {
 test(name, () => {
  const directory = mkdtempSync(join(tmpdir(), 'feishu-fetch-test-'));
  try {
   const path = join(directory, 'fetch.spec.luau');
   writeFileSync(path, fixture + '\n' + scenario);
   const result = spawnSync('luau', [path], { encoding: 'utf8', timeout: 30_000 });
   assert.ifError(result.error);
   assert.equal(result.status, 0, result.stdout + result.stderr);
  } finally {
   rmSync(directory, { recursive: true, force: true });
  }
 });
}

check('history commits a watermark only on the last page and search never does', `
scripted.chats = {
 { data = { chats = {
 { chat_id = "oc_a", name = "研发", chat_mode = "group" },
 { chat_id = "oc_hidden", name = "隐藏", chat_mode = "group" },
 { chat_id = "oc_manual", name = "手工", chat_mode = "group" },
}, has_more = true, page_token = "next" } },
 { data = { chats = {}, has_more = false } },
}
scripted.chat_messages = {
 { data = { messages = { { message_id = "m1", chat_id = "oc_a", sender = { id = "ou_a", name = "甲" }, content = "发布失败", create_time = "2026-11-25 09:00:00" } }, has_more = true, page_token = "p2" } },
 { data = { messages = { { message_id = "m2", chat_id = "oc_a", sender = { id = "ou_a", name = "甲" }, content = "补充", create_time = "2026-11-25 09:01:00" } }, has_more = false } },
 { data = { messages = { { message_id = "m4", chat_id = "oc_manual", sender = { id = "ou_a", name = "甲" }, content = "手工处理", create_time = "2026-11-25 09:02:00" } }, has_more = false } },
}
scripted.search = { { data = { messages = {
 { message_id = "m1", chat_id = "oc_a", chat_name = "研发", chat_type = "group", sender = { id = "ou_a", name = "甲" }, content = "发布失败", create_time = "2026-11-25 09:00:00" },
 { message_id = "m5", chat_id = "oc_a", chat_name = "研发", chat_type = "group", sender = { id = "ou_a", name = "甲" }, content = "另见", create_time = "2026-11-25 09:03:00" },
}, has_more = false } } }
local events = run(request({ rules = { oc_hidden = { mode = "hide", name = "隐藏" }, oc_manual = { mode = "manual", name = "手工" } } }))
local fetched = find(events, "fetched")
assert(fetched, "missing fetched")
eq(fetched.rotation.token, nil)
eq(fetched.error, nil)
local first, last = nil, nil
for _, event in events do
 if event.type == "fetch-page" and event.chat_id == "oc_a" then
  if not first then first = event end
  if event.watermark then last = event end
 end
end
assert(first and not first.watermark)
assert(last and last.watermark and string.find(last.watermark, "Z$"))
local found = messages_of(events)
eq(found.m1, 1); eq(found.m2, 1); eq(found.m4, 1); eq(found.m5, 1)
for _, call in calls do
 if call.kind == "chat_messages" then assert(call.query.chat_id ~= "oc_hidden") end
end
eq(fetched.me, "ou_me")
`);

check('a middle page failure keeps the old boundary and retries from it', `
scripted.chats = { { data = { chats = { { chat_id = "oc_b", name = "研发", chat_mode = "group" } }, has_more = false } } }
scripted.chat_messages = {
 { data = { messages = { { message_id = "m1", chat_id = "oc_b", sender = { id = "ou_a", name = "甲" }, content = "开始", create_time = "2026-11-25 09:00:00" } }, has_more = true, page_token = "p2" } },
 { error = "网络中断" },
}
scripted.search = { { data = { messages = {}, has_more = false } } }
local events = run(request())
for _, event in events do
 if event.type == "fetch-page" then eq(event.watermark, nil) end
end
local fetched = find(events, "fetched")
assert(fetched.error and string.find(fetched.error, "网络中断", 1, true))
eq(messages_of(events).m1, 1)
`);

check('a committed boundary is re-read with a one second overlap and a fixed end', `
scripted.chats = { { data = { chats = { { chat_id = "oc_c", name = "研发", chat_mode = "group" } }, has_more = false } } }
scripted.chat_messages = { { data = { messages = {}, has_more = false } } }
scripted.search = { { data = { messages = {}, has_more = false } } }
local events = run(request({ chat_watermarks = { oc_c = "2026-11-25T08:00:00Z" } }))
local call
for _, entry in calls do if entry.kind == "chat_messages" then call = entry end end
assert(call, "missing chat_messages call")
eq(call.query.start, time.parse_iso("2026-11-25T08:00:00Z") - 1)
local page
for _, event in events do if event.type == "fetch-page" then page = event end end
assert(page and page.watermark)
eq(page.start, time.iso_utc(call.query.start))
eq(page.watermark, time.iso_utc(call.query.finish))
`);

check('inline thread replies are flattened and an incomplete expansion is completed', `
scripted.chats = { { data = { chats = { { chat_id = "oc_t", name = "研发", chat_mode = "group" } }, has_more = false } } }
scripted.chat_messages = { { data = { messages = { {
 message_id = "m1", chat_id = "oc_t", chat_name = "研发", thread_id = "omt_1", thread_has_more = true,
 thread_replies = { { message_id = "r1", sender = { id = "ou_b", name = "乙" }, content = "我也遇到", create_time = "2026-11-25 09:01:00" } },
 sender = { id = "ou_a", name = "甲" }, content = "发布失败", create_time = "2026-11-25 09:00:00",
} }, has_more = false } } }
scripted.thread_messages = { { data = { messages = { { message_id = "r2", sender = { id = "ou_c", name = "丙" }, content = "已回滚", create_time = "2026-11-25 09:02:00" } }, has_more = false } } }
scripted.search = { { data = { messages = {}, has_more = false } } }
local events = run(request())
local found = messages_of(events)
eq(found.m1, 1); eq(found.r1, 1); eq(found.r2, 1)
local roots = {}
for _, event in events do
 if event.type == "fetch-page" then
  for _, cluster in event.pending do
   for _, message in cluster.messages do roots[message.id] = message.root_id end
  end
 end
end
eq(roots.r1, "m1"); eq(roots.r2, "m1")
local page
for _, event in events do if event.type == "fetch-page" then page = event end end
assert(page.watermark, "incomplete expansion must not commit")
`);

check('an incomplete expansion without a thread id is a visible failure', `
scripted.chats = { { data = { chats = { { chat_id = "oc_t", name = "研发", chat_mode = "group" } }, has_more = false } } }
scripted.chat_messages = { { data = { messages = { {
 message_id = "m1", chat_id = "oc_t", chat_name = "研发", thread_replies_error = true,
 sender = { id = "ou_a", name = "甲" }, content = "发布失败", create_time = "2026-11-25 09:00:00",
} }, has_more = false } } }
scripted.search = { { data = { messages = {}, has_more = false } } }
local events = run(request())
local page
for _, event in events do if event.type == "fetch-page" then page = event end end
assert(page.error and string.find(page.error, "thread_id", 1, true))
eq(page.watermark, nil)
`);

check('mentions-only collects personal mentions, not DMs, starred senders or unmentioned thread replies', `
scripted.search = { { data = { messages = { { message_id = "m1", chat_id = "oc_x", chat_name = "研发", chat_type = "group", mentions = {{id="ou_me"}}, sender = { id = "ou_a", name = "甲" }, content = "@我 请看", create_time = "2026-11-25 09:00:00", thread_replies = {{message_id="m2",content="收到"}} } }, has_more = false } } }
local events = run(request({ settings = settings({ chat_scope = "mentions_only", source_dm = true, source_star = true }), stars = {{id="ou_a"}} }))
eq(messages_of(events).m2, nil)
local chat_calls = 0
for _, call in calls do if call.kind == "chats" then chat_calls += 1 end end
eq(chat_calls, 0)
eq(count(events, "fetch-page"), 0)
eq(messages_of(events).m1, 1)
local search
for _, call in calls do if call.kind == "search" then search = call end end
assert(search)
local page
for _, event in events do if event.type == "fetch-search" then page = event end end
assert(page and not page.error)
`);

check('before confirmation and after skipping, fetch obtains identity without reading chats or messages', `
for _, req in {request({identity_only=true}), request({settings=settings({chat_scope="whitelist", chat_whitelist=" ， "})})} do
 local events = run(req)
 eq(#events, 1); eq(find(events, "fetched").me, "ou_me"); eq(#calls, 0)
end
`);

check('first history retry starts at the original failed interval even after lookback moves', `
scripted.chats = {{data={chats={{chat_id="c", name="群"}}, has_more=false}}}
scripted.chat_messages = {{data={messages={},has_more=false}}}
scripted.search = {{data={messages={},has_more=false}}}
local start = "2026-01-01T11:00:00Z"
local events = run(request({source_coverage={c={start=start, error="初次采集失败"}}}))
local page = find(events, "fetch-page", "c")
eq(page.start,start); assert(page.watermark)
for _, call in calls do if call.kind=="chat_messages" then eq(call.query.start,time.parse_iso(start)) end end
`);

check('all_unmuted keeps its rotation cursor and excludes muted chats at the source', `
scripted.chats = { { data = { chats = { { chat_id = "oc_a", name = "研发", chat_mode = "group" } }, has_more = true, page_token = "next" } } }
scripted.chat_messages = { { data = { messages = {}, has_more = false } } }
scripted.search = { { data = { messages = {}, has_more = false } } }
local events = run(request({ settings = settings({ chat_scope = "all_unmuted", hide_muted = false, source_dm = false }), chat_rotation = "tok" }))
local first
for _, call in calls do if call.kind == "chats" then first = call; break end end
assert(first)
eq(first.query.token, "tok")
eq(first.query.exclude_muted, true)
eq(first.query.sort, "create_time")
eq(find(events, "fetched").rotation.token, "next")
`);

check('recent_active restarts at the first page even with a stale cursor', `
scripted.chats = { { data = { chats = {}, has_more = false } } }
scripted.search = { { data = { messages = {}, has_more = false } } }
local events = run(request({ chat_rotation = "stale" }))
local first
for _, call in calls do if call.kind == "chats" then first = call; break end end
assert(first)
eq(first.query.token, nil)
eq(first.query.sort, "active_time")
eq(find(events, "fetched").rotation.token, nil)
`);

check('muted and unverifiable group search hits never become pending', `
scripted.chats = { { data = { chats = {}, has_more = false } } }
scripted.search = { { data = { messages = {
 { message_id = "m1", chat_id = "oc_m1", chat_name = "群一", chat_type = "group", sender = { id = "ou_a", name = "甲" }, content = "发布失败", create_time = "2026-11-25 09:00:00" },
 { message_id = "m2", chat_id = "oc_m2", chat_name = "群二", chat_type = "group", sender = { id = "ou_a", name = "甲" }, content = "另一件事", create_time = "2026-11-25 09:01:00" },
}, has_more = false } } }
scripted.chat_settings = { { found = { oc_m1 = { chat_id = "oc_m1", is_muted = true, is_mute_at_all = false } }, error = "读取部分失败" } }
local events = run(request({ settings = settings({ chat_scope = "all_unmuted", hide_muted = false, source_dm = false }) }))
eq(messages_of(events).m1, nil)
eq(messages_of(events).m2, nil)
local fetched = find(events, "fetched")
assert(fetched.error and string.find(fetched.error, "免打扰", 1, true))
assert(fetched.error and string.find(fetched.error, "读取部分失败", 1, true))
local prefs
for _, call in calls do if call.kind == "chat_settings" then prefs = call end end
assert(prefs)
eq(#prefs.ids, 2)
`);

check('@all-only search hits are not personal mentions', `
scripted.search = { { data = { messages = {
 { message_id = "m1", chat_id = "oc_x", chat_name = "研发", chat_type = "group", sender = { id = "ou_a", name = "甲" }, content = "@_all 今晚发版", create_time = "2026-11-25 09:00:00" },
}, has_more = false } } }
local events = run(request({ settings = settings({ chat_scope = "mentions_only", hide_atall = true }) }))
eq(messages_of(events).m1, nil)
`);
