--!strict
-- Bounded, disposable storage for ignored (`noise`) message bodies. The hot
-- snapshot keeps only receipts, so reviewable text never grows its write. This
-- module is pure: it decides validity, size, retention and eviction, and the
-- store owns the single KV read/write for the cache.
--
-- Caps (§P0): retention 7 days, at most 1,000 records, UTF-8 bodies at most
-- 4 MiB in total. Either cap evicts the earliest records first; one body over
-- the byte cap is never cached. A malformed cache is emptied instead of failing
-- observation.
--
-- Every entry carries the normalized pending-message fields (non-nil strings,
-- booleans and an `images` array) so a cached body can be fed straight into a
-- manual correction and still decode strictly.
local time_lib = require("../shared/time")

export type Entry = {
	id: string,
	chat_id: string,
	chat_name: string,
	chat_type: string,
	sender_id: string,
	sender_name: string,
	sender_type: string,
	time: string,
	content: string,
	images: { string },
	link: string?,
	root_id: string?,
	parent_id: string?,
	mention: boolean,
	deleted: boolean,
	mine: boolean,
	at_all: boolean,
	judged_at: number,
	stored_at: number,
	bytes: number,
}

export type Cache = { version: number, entries: { [string]: Entry } }

local noise = {}

noise.RETENTION_DAYS = 7
noise.MAX_ITEMS = 1000
noise.MAX_BYTES = 4 * 1024 * 1024

function noise.empty(): Cache
	return { version = 1, entries = {} }
end

local function text_field(value: any, fallback: string): string
	return if type(value) == "string" and value ~= "" then value else fallback
end

local function text_iif(value: any): string?
	return if type(value) == "string" and value ~= "" then value else nil
end

local function text_array(value: any): { string }
	local out: { string } = {}
	if type(value) == "table" then
		for _, item in value do
			if type(item) == "string" and item ~= "" then
				table.insert(out, item)
			end
		end
	end
	return out
end

local function finite(value: any): number?
	if type(value) ~= "number" or value ~= value or value == math.huge or value == -math.huge then
		return nil
	end
	return value
end

local function sender_type(value: any): string
	if value == "user" or value == "bot" or value == "unknown" then
		return value
	end
	return "unknown"
end

-- One stored record, or nil when it cannot be trusted. Records are disposable:
-- a bad entry is dropped instead of failing the whole cache.
local function read_entry(raw: any): Entry?
	if type(raw) ~= "table" then
		return nil
	end
	local id = text_iif(raw.id)
	local chat_id = text_iif(raw.chat_id)
	local content = if type(raw.content) == "string" then raw.content else nil
	if not (id and chat_id and content and content ~= "") then
		return nil
	end
	return {
		id = id,
		chat_id = chat_id,
		chat_name = text_field(raw.chat_name, ""),
		chat_type = text_field(raw.chat_type, "group"),
		sender_id = text_field(raw.sender_id, ""),
		sender_name = text_field(raw.sender_name, "未知发送者"),
		sender_type = sender_type(raw.sender_type),
		time = text_field(raw.time, ""),
		content = content,
		images = text_array(raw.images),
		link = text_iif(raw.link),
		root_id = text_iif(raw.root_id),
		parent_id = text_iif(raw.parent_id),
		mention = raw.mention == true,
		deleted = raw.deleted == true,
		mine = raw.mine == true,
		at_all = raw.at_all == true,
		judged_at = finite(raw.judged_at) or 0,
		stored_at = finite(raw.stored_at) or 0,
		bytes = #content,
	}
end

function noise.load(raw: any): Cache
	local cache = noise.empty()
	if type(raw) ~= "table" or type(raw.entries) ~= "table" then
		return cache
	end
	local entries: any = raw.entries
	for id, stored in entries do
		local key = text_iif(id)
		local entry = if key then read_entry(stored) else nil
		if key and entry then
			cache.entries[key] = entry
		end
	end
	return cache
end

-- Retention/sort instant: the message's own time when readable, else when it
-- was judged, else when it entered the cache. Zero means "unknown": kept until
-- capacity evicts it, never dropped by the retention window.
function noise.epoch(entry: Entry): number
	local parsed = time_lib.parse(entry.time)
	if parsed then
		return parsed
	elseif entry.judged_at > 0 then
		return entry.judged_at
	end
	return entry.stored_at
end

-- Store one body. Returns false when it is empty, missing its ids, or larger
-- than the whole byte cap; an oversized rewrite also drops any older copy so a
-- stale body is never shown in place of the current one.
function noise.add(cache: Cache, receipt: any, message: any, now: number): boolean
	if type(receipt) ~= "table" or type(message) ~= "table" then
		return false
	end
	local id = text_iif(message.id) or text_iif(receipt.id)
	local chat_id = text_iif(receipt.chat_id) or text_iif(message.chat_id)
	local content = if type(message.content) == "string" then message.content else ""
	if not id or not chat_id or content == "" then
		return false
	end
	if #content > noise.MAX_BYTES then
		cache.entries[id] = nil
		return false
	end
	cache.entries[id] = {
		id = id,
		chat_id = chat_id,
		chat_name = text_field(receipt.chat_name, text_field(message.chat_name, "")),
		chat_type = text_field(receipt.chat_type, text_field(message.chat_type, "group")),
		sender_id = text_field(message.sender_id, ""),
		sender_name = text_field(receipt.sender_name, text_field(message.sender_name, "未知发送者")),
		sender_type = sender_type(message.sender_type),
		time = text_field(receipt.time, text_field(message.time, "")),
		content = content,
		images = text_array(message.images),
		link = text_iif(receipt.link) or text_iif(message.link),
		root_id = text_iif(message.root_id),
		parent_id = text_iif(message.parent_id),
		mention = message.mention == true,
		deleted = message.deleted == true,
		mine = message.mine == true,
		at_all = message.at_all == true,
		judged_at = finite(receipt.judged_at) or finite(message.judged_at) or now,
		stored_at = now,
		bytes = #content,
	}
	return true
end

-- Drop expired records, then evict earliest-first until both caps hold.
-- Returns the number removed.
function noise.prune(cache: Cache, now: number): number
	local cutoff = now - noise.RETENTION_DAYS * 86400
	local removed, count, bytes = 0, 0, 0
	local ordered: { { id: string, at: number } } = {}
	for id, entry in cache.entries do
		local at = noise.epoch(entry)
		if at > 0 and at < cutoff then
			cache.entries[id] = nil
			removed += 1
		else
			count += 1
			bytes += entry.bytes
			table.insert(ordered, { id = id, at = at })
		end
	end
	if count <= noise.MAX_ITEMS and bytes <= noise.MAX_BYTES then
		return removed
	end
	table.sort(ordered, function(a: any, b: any): boolean
		if a.at ~= b.at then
			return a.at < b.at
		end
		return a.id < b.id
	end)
	local index = 1
	while (count > noise.MAX_ITEMS or bytes > noise.MAX_BYTES) and index <= #ordered do
		local victim = cache.entries[ordered[index].id]
		index += 1
		if victim then
			cache.entries[victim.id] = nil
			count -= 1
			bytes -= victim.bytes
			removed += 1
		end
	end
	return removed
end

-- One retained body, or nil plus the reason it cannot be shown.
function noise.find(cache: Cache, id: string, now: number): (Entry?, string?)
	local entry = cache.entries[id]
	if not entry then
		return nil, "missing"
	end
	local at = noise.epoch(entry)
	if at > 0 and at < now - noise.RETENTION_DAYS * 86400 then
		return nil, "expired"
	end
	local copy = table.clone(entry)
	copy.images = table.clone(entry.images)
	return copy, nil
end

-- The `save-noise-bodies` effect's items: `{ receipt = …, message = … }`.
function noise.put_all(cache: Cache, items: any, now: number): number
	if type(items) ~= "table" then
		return 0
	end
	local added = 0
	for _, item in items do
		if type(item) == "table" and noise.add(cache, item.receipt, item.message, now) then
			added += 1
		end
	end
	noise.prune(cache, now)
	return added
end

function noise.count(cache: Cache): number
	local n = 0
	for _ in cache.entries do
		n += 1
	end
	return n
end

function noise.bytes(cache: Cache): number
	local total = 0
	for _, entry in cache.entries do
		total += entry.bytes
	end
	return total
end

-- The earliest instant at which any record can expire, or nil when every
-- retained record has an unknown time. Lets the store skip TTL scans until then.
function noise.next_expiry(cache: Cache): number?
	local soonest: number? = nil
	for _, entry in cache.entries do
		local at = noise.epoch(entry)
		if at > 0 then
			local when = at + noise.RETENTION_DAYS * 86400
			if soonest == nil or when < soonest then
				soonest = when
			end
		end
	end
	return soonest
end

return noise
