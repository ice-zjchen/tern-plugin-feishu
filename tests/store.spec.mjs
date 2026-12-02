import assert from 'node:assert/strict';
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { spawnSync } from 'node:child_process';
import test from 'node:test';

const names = [
 'services/store', 'services/noise_cache', 'core/snapshot', 'core/types', 'core/topic',
 'core/task', 'core/views', 'core/status', 'core/chunker', 'shared/schema', 'shared/time',
 'shared/markup',
];
const sources = Object.fromEntries(names.map(name => [name, readFileSync(new URL(`../src/${name}.luau`, import.meta.url), 'utf8')]));

const fixture = `
local sources = {
${Object.entries(sources).map(([name, source]) => `["${name}"] = [====[${source}]====],`).join('\n')}
}
local kv = {}
local failed_backup = false
local tern = {
 kv = { get = function(key) return kv[key] end, set = function(key, value)
  if failed_backup and key == "inbox_snapshot_backup" then error("disk full") end
  kv[key] = value
 end },
 timer = function(ms, fn) return { cancel = function() end } end,
}
local cache = {}
local function norm(base, path)
 local parts = {}
 for part in string.gmatch((string.match(base, "^(.*)/") or "") .. "/" .. path, "[^/]+") do
  if part == ".." then table.remove(parts) elseif part ~= "." then table.insert(parts, part) end
 end
 return table.concat(parts, "/")
end
local function module(name)
 if cache[name] then return cache[name] end
 local chunk = assert(loadstring(assert(sources[name], name), "@" .. name))
 setfenv(chunk, setmetatable({ require = function(path)
  if path == "tern" then return tern end
  return module(norm(name, path))
 end }, { __index = getfenv() }))
 cache[name] = chunk()
 return cache[name]
end
local store = module("services/store")
local snapshot = module("core/snapshot")
local time = module("shared/time")
local cfg = { settings = {}, rules = {}, stars = {}, now = 1794000000 }
-- A fresh store drops the retired model without flushing it over throttled fixtures.
local function reset_store() cache = {}; store = module("services/store"); return store end
local function eq(actual, expected) assert(actual == expected, tostring(actual) .. " ~= " .. tostring(expected)) end
local function parsed(value) return assert(time.parse(value)) end
local function count() local n = 0; for _ in (if kv.noise_bodies then kv.noise_bodies.entries else {}) do n += 1 end; return n end
local function receipt(id, at, extra)
 local value = { id = id, chat_id = "oc_g", time = "2026-11-01 10:00:00", judged_at = at }
 for key, item in extra or {} do value[key] = item end
 return value
end
local function message(id, content, at, extra)
 local value = { id = id, content = content, time = "2026-11-01 10:00:00" }
 for key, item in extra or {} do value[key] = item end
 return value
end
`;

function check(name, scenario) {
 test(name, () => {
  const directory = mkdtempSync(join(tmpdir(), 'feishu-store-test-'));
  try {
   const path = join(directory, 'store.spec.luau');
   writeFileSync(path, fixture + '\n' + scenario);
   const result = spawnSync('luau', [path], { encoding: 'utf8', timeout: 10_000 });
   assert.ifError(result.error);
   assert.equal(result.status, 0, result.stdout + result.stderr);
  } finally {
   rmSync(directory, { recursive: true, force: true });
  }
 });
}

const base = 'parsed("2026-11-01 10:00:00")';

check('save-noise-bodies fills the bounded cache and never touches the snapshot key', `
local at = ${base}
kv.inbox_snapshot = "sentinel"
local items = {
 { receipt = receipt("m1", at, { chat_name = "群" }), message = message("m1", "甲", at) },
 { receipt = receipt("m2", at), message = message("m2", "乙", at) },
 { receipt = receipt("big", at), message = message("big", string.rep("x", 4 * 1024 * 1024 + 1), at) },
}
eq(store.save_noise_bodies(items, at), 2)
eq(kv.inbox_snapshot, "sentinel")
eq(count(), 2)
local body, reason = store.noise_body("m1", at)
eq(reason, nil)
eq(body.content, "甲")
eq(body.chat_name, "群")
-- Every cached record is already a normalized pending message for strict decode.
eq(body.sender_id, "")
eq(type(body.sender_name), "string")
eq(body.sender_type, "unknown")
eq(body.chat_type, "group")
eq(type(body.images), "table")
eq(select(2, store.noise_body("nope", at)), "missing")
`);

check('cache caps evict earliest records, and expiry physically drops bodies', `
local at = ${base}
local items = {}
for i = 1, 1001 do
 local t = string.format("2026-11-01 10:%02d:%02d", math.floor(i / 60), i % 60)
 items[i] = { receipt = { id = "m" .. i, chat_id = "oc_g", time = t, judged_at = at + i },
  message = { id = "m" .. i, content = "x", time = t } }
end
eq(store.save_noise_bodies(items, at + 1001), 1001)
eq(count(), 1000)
eq(select(2, store.noise_body("m1", at + 1001)), "missing")
eq(store.noise_body("m1001", at + 1001) ~= nil, true)
-- The lazy TTL skips scanning until the earliest expiry boundary.
eq(store.expire_noise(at + 86400), 0)
eq(count(), 1000)
eq(store.expire_noise(at + 8 * 86400), 1000)
eq(count(), 0)
eq(kv.noise_bodies, nil)
eq(select(2, store.noise_body("m1001", at + 8 * 86400)), "missing")
`);

check('an already-expired body never survives the save that caches it', `
local at = ${base}
eq(store.save_noise_bodies({ { receipt = receipt("old", at, { time = "2026-10-01 10:00:00" }), message = { id = "old", content = "旧", time = "2026-10-01 10:00:00" } } }, at), 1)
eq(count(), 0)
eq(select(2, store.noise_body("old", at)), "missing")
eq(store.expire_noise(at), 0)
`);

check('legacy v1/v2/v3 and pre-P0 v4 load with one migration backup and migrated=true', `
for _, legacy in { { version = 1, items = {} }, { version = 2, items = {} }, { version = 3, items = {} }, { version = 4, topics = {} } } do
 reset_store()
 kv = { inbox_snapshot = legacy }
 local before = kv.inbox_snapshot
 local model, migrated = store.load(cfg)
 eq(migrated, true)
 eq(model.onboarding_done, true)
 eq(kv[store.BACKUP_KEY], before)
 eq(kv.inbox_snapshot, before)
end
reset_store()
kv = { inbox_snapshot = snapshot.encode(snapshot.empty(cfg)) }
local model, migrated = store.load(cfg)
eq(migrated, false)
eq(model.onboarding_done, false)
eq(kv[store.BACKUP_KEY], nil)
`);

check('the first backup wins and migrated stays true until a new snapshot is written', `
kv = { inbox_snapshot = { version = 1, items = {} } }
local _, migrated = store.load(cfg)
eq(migrated, true)
local backup = kv[store.BACKUP_KEY]
eq(backup ~= nil, true)
reset_store()
kv = { inbox_snapshot = { version = 2, items = {} }, inbox_snapshot_backup = backup }
local second, migrated_again = store.load(cfg)
eq(migrated_again, true)
eq(second.onboarding_done, true)
eq(kv[store.BACKUP_KEY], backup)
store.save_now(second)
local stored = kv.inbox_snapshot
eq(stored.version, 4)
eq(stored.onboarding_done, true)
reset_store()
kv = { inbox_snapshot = stored }
local third, after = store.load(cfg)
eq(after, false)
eq(third.onboarding_done, true)
`);

check('a failed decode keeps the original and the backup', `
local legacy = { version = 1, items = "broken" }
kv = { inbox_snapshot = legacy }
local ok = pcall(store.load, cfg)
eq(ok, false)
eq(kv.inbox_snapshot, legacy)
eq(kv[store.BACKUP_KEY], legacy)
`);

check('a failed backup write aborts without touching the original', `
local legacy = { version = 3, items = {} }
kv = { inbox_snapshot = legacy }
failed_backup = true
local ok, err = pcall(store.load, cfg)
eq(ok, false)
assert(string.find(tostring(err), "备份", 1, true), tostring(err))
eq(kv.inbox_snapshot, legacy)
eq(kv[store.BACKUP_KEY], nil)
failed_backup = false
`);

check('snapshot saves stay on the snapshot key and never carry bodies', `
local at = ${base}
kv = {}
local model = store.load(cfg) or snapshot.empty(cfg)
store.save_noise_bodies({ { receipt = receipt("m1", at), message = message("m1", "秘密正文", at) } }, at)
model.loaded = true
store.save_now(model)
eq(type(kv.inbox_snapshot), "table")
eq(kv.inbox_snapshot.noise_bodies, nil)
eq(kv.noise_bodies.entries.m1.content, "秘密正文")
`);

check('a v4 snapshot with the explicit marker is not a migration', `
reset_store()
kv = { inbox_snapshot = { version = 4, topics = {}, onboarding_done = false } }
local model, migrated = store.load(cfg)
eq(migrated, false)
eq(model.onboarding_done, false)
eq(kv[store.BACKUP_KEY], nil)
reset_store()
kv = { inbox_snapshot = { version = 4, topics = {}, onboarding_done = true } }
local model2, migrated2 = store.load(cfg)
eq(migrated2, false)
eq(model2.onboarding_done, true)
`);
