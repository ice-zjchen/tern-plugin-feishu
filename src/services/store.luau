--!strict
-- One shared snapshot writer, not one timer per pane. A load replaces the
-- writer's owner; callbacks and saves from the retired model cannot overwrite it.
-- This service also owns the two durable sides of observation that must not
-- live inside the hot snapshot: the bounded ignored-body cache and the one-time
-- pre-P0 migration backup. Reading originals back from lark stays in runtime,
-- which already validates identity and profile; this is storage only.
local tern = require("tern")
local snapshot = require("../core/snapshot")
local types = require("../core/types")
local noise_cache = require("./noise_cache")

type Model = types.Model
type Config = types.Config

local store = {}
local SAVE_DELAY_MS = 500
local KEY = "inbox_snapshot"
-- Bodies of ignored (`noise`) messages: bounded, disposable, never in KEY.
local NOISE_KEY = "noise_bodies"
-- The first pre-P0 snapshot bytes, written once before migration. Never
-- overwritten, so a failed migration always has the original to return to.
-- Recovery reads this key directly; no copy is kept in memory.
local BACKUP_KEY = "inbox_snapshot_backup"
local active: Model? = nil
local retired: { [Model]: boolean } = setmetatable({}, { __mode = "k" }) :: any
local pending: Model? = nil
local timer: any = nil
local generation = 0

store.KEY = KEY
store.NOISE_KEY = NOISE_KEY
store.BACKUP_KEY = BACKUP_KEY

function store.stars(): { any }
	local stored = tern.kv.get("stars")
	return if type(stored) == "table" then stored else {}
end

local function cancel()
	generation += 1
	pending = nil
	local previous = timer
	timer = nil
	if previous then
		previous:cancel()
	end
end

local function owns(model: Model): boolean
	if retired[model] then
		return false
	end
	if active == nil then
		active = model
	end
	return active == model
end

local function write(model: Model)
	if model.loaded then
		tern.kv.set(KEY, snapshot.encode(model))
	end
end

-- Flush before starting any AI turn. Saving the running marker is what keeps a
-- reload from replaying a turn that may already have used tools.
function store.save_now(model: Model)
	if not owns(model) then
		return
	end
	cancel()
	write(model)
end

function store.save(model: Model)
	if not owns(model) or pending == model then
		return
	end
	pending = model
	generation += 1
	local ticket = generation
	timer = tern.timer(SAVE_DELAY_MS, function()
		if ticket ~= generation or active ~= model or pending ~= model then
			return
		end
		timer, pending = nil, nil
		write(model)
	end)
end

function store.flush(model: Model?)
	local current = model or active
	if current then
		store.save_now(current)
	end
end

-- Load the snapshot, returning `(model, migrated)`. `migrated` is true for any
-- raw pre-P0 snapshot (`snapshot.pre_p0`) even after its backup exists, so a
-- crash between load and the next save replays the same migration semantics.
-- The original is backed up once, before decoding, and the key is never touched
-- by this function: a failed decode or backup leaves the stored original.
function store.load(cfg: Config): (Model?, boolean)
	-- A debounced edit belongs to the old model until it has reached storage.
	-- Flush it first, then retire the model even if validation of storage fails.
	local previous = active
	if previous then
		store.save_now(previous)
		retired[previous] = true
	end
	cancel()
	active = nil
	local raw = tern.kv.get(KEY)
	local migrated = snapshot.pre_p0(raw)
	if migrated and tern.kv.get(BACKUP_KEY) == nil then
		local ok, err = pcall(tern.kv.set, BACKUP_KEY, raw)
		if not ok then
			error("无法保存迁移前的旧快照备份，已停止迁移以保留原件：" .. tostring(err), 0)
		end
	end
	local model = snapshot.decode(raw, cfg)
	active = model
	return model, migrated
end

local function cache_now(now: number?): number
	return now or os.time()
end

-- One decoded copy of the bounded cache, retained across reads. The store is its
-- only writer, so a pane opening with dozens of row lookups never re-decodes the
-- (up to 4 MiB) KV array per row; mutations write through once. `noise_expiry`
-- is the earliest instant any record can expire, so a caller ticking every
-- minute skips the whole scan until then. `nil` means every retained record has
-- an unknown time and nothing can expire.
local bodies_cache: noise_cache.Cache? = nil
local noise_expiry: number? = nil

local function refresh_expiry(cache: noise_cache.Cache)
	local next_at = noise_cache.next_expiry(cache)
	-- Retention removes at `at < now - 7d`, so one second past the boundary
	-- is the first instant a scan can remove anything.
	noise_expiry = if next_at then next_at + 1 else nil
end

local function bodies(): noise_cache.Cache
	if bodies_cache == nil then
		bodies_cache = noise_cache.load(tern.kv.get(NOISE_KEY))
		refresh_expiry(bodies_cache)
	end
	return bodies_cache :: noise_cache.Cache
end

local function write_cache(cache: noise_cache.Cache)
	bodies_cache = cache
	refresh_expiry(cache)
	local stored = if noise_cache.count(cache) > 0 then cache else nil
	tern.kv.set(NOISE_KEY, stored)
end

-- Response to `save-noise-bodies`: append the newly ignored bodies to the
-- bounded cache, evict expired/over-cap records, and never touch the snapshot.
-- Returns how many bodies were actually cached (oversized/empty ones are not).
function store.save_noise_bodies(items: { any }, now: number?): number
	local at = cache_now(now)
	local cache = bodies()
	local added = noise_cache.put_all(cache, items, at)
	write_cache(cache)
	return added
end

-- One ignored body, plus `"expired"` or `"missing"` when it cannot be shown.
-- A lookup never writes; the returned record always carries normalized
-- pending-message fields.
function store.noise_body(message_id: string, now: number?): (noise_cache.Entry?, string?)
	return noise_cache.find(bodies(), message_id, cache_now(now))
end

-- Drop bodies past the 7-day retention window. Cheap by design: the store scans
-- only once per expiry boundary, not on every tick, and writes only when a
-- record actually left the cache. Returns the number expired.
function store.expire_noise(now: number?): number
	local at = cache_now(now)
	local cache = bodies()
	if noise_expiry == nil or at < noise_expiry then
		return 0
	end
	local removed = noise_cache.prune(cache, at)
	if removed > 0 then
		write_cache(cache)
	else
		refresh_expiry(cache)
	end
	return removed
end

return store
