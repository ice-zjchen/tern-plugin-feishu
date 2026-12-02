--!strict
-- Deterministic, zero-model preparation of new messages: normalize one CLI
-- message, group it into a reply-chain cluster, extract explicit entities, and
-- cut a bounded batch. No storage, no model calls, no mutations of its inputs.

local markup = require("../shared/markup")

local chunker = {}

-- Canonical pending shape; core/types aliases these two types so both modules
-- agree without a cycle. The cluster owns chat metadata; the message owns
-- sender display/id and provenance.
export type PendingMessage = {
	id: string,
	chat_id: string,
	chat_name: string,
	chat_type: string,
	sender_id: string,
	sender_name: string,
	sender_type: "user" | "bot" | "unknown",
	time: string,
	content: string,
	mention: boolean,
	deleted: boolean,
	mine: boolean,
	at_all: boolean,
	starred: boolean?,
	link: string?,
	images: { string },
	root_id: string?,
	parent_id: string?,
}

export type MessageCluster = {
	cluster_id: string,
	chat_id: string,
	chat_name: string,
	chat_type: string,
	messages: { PendingMessage },
	entities: { string },
	root_id: string?,
	mention: boolean,
	generation: number,
	-- Trailing messages from a committed hot-thread prefix, passed to the model
	-- as read-only context only (never citable as new progress evidence).
	readonly_context: { PendingMessage }?,
	-- Confirmed target inherited from a committed prefix or manual correction.
	pinned_topic_id: string?,
	-- Correction receipt ID when this unit is a locked-target re-evaluation.
	correction_id: string?,
	-- Last dispatch timestamp for least-recently-scheduled fair rotation.
	last_scheduled_at: number?,
}

-- A persisted cluster with its derived routing data.
export type Unit = {
	cluster_id: string,
	chat_id: string,
	chat_name: string,
	chat_type: string,
	root_id: string,
	message_ids: { string },
	messages: { PendingMessage },
	entities: { string },
	participants: { string },
	participant_ids: { string },
	mention: boolean,
	latest_time: string,
	latest_id: string,
	new_count: number,
	readonly_context: { PendingMessage }?,
	pinned_topic_id: string?,
	correction_id: string?,
	last_scheduled_at: number?,
}

export type IngestMeta = {
	chat_id: string,
	chat_name: string,
	chat_type: string,
	me: string?,
	mention: boolean?,
	generation: number,
}

local MAX_ENTITIES = 24
local MAX_BATCH_MESSAGES = 40
local MAX_BATCH_CHARS = 16000

local function trim(value: string): string
	return (string.gsub(value, "^%s*(.-)%s*$", "%1"))
end

local function add(list: { string }, seen: { [string]: boolean }, value: string)
	local key = string.lower(value)
	if #key < 2 or seen[key] or #list >= MAX_ENTITIES then
		return
	end
	seen[key] = true
	table.insert(list, value)
end

-- Explicit handles, links, ticket ids and error codes: things two people talking
-- about the same incident will repeat, and that a topic can be recalled by.
function chunker.entities(text: string): { string }
	local out: { string } = {}
	local seen: { [string]: boolean } = {}
	if type(text) ~= "string" or text == "" then
		return out
	end
	-- Feishu doc/table/base/wiki paths and their bare tokens. Lua patterns have
	-- no alternation, so each URL kind is scanned separately.
	for _, kind in { "docx", "doc", "docs", "sheets", "base", "wiki", "mindnotes", "minutes" } do
		for token in string.gmatch(text, "feishu%.cn/" .. kind .. "/([%w]+)") do
			add(out, seen, token)
		end
	end
	for _, pattern in { "%f[%w](doc%w+)", "%f[%w](wik%w+)", "%f[%w](sht%w+)", "%f[%w](bas%w+)", "%f[%w](box%w+)" } do
		for token in string.gmatch(text, pattern) do
			if #token >= 10 then
				add(out, seen, token)
			end
		end
	end
	-- PR / issue / merge-request links, reduced to their stable path.
	for _, pattern in {
		"([%w%.%-]+/[%w%.%-]+/pull/%d+)",
		"([%w%.%-]+/[%w%.%-]+/issues/%d+)",
		"([%w%.%-]+/[%w%.%-]+/merge_requests/%d+)",
	} do
		for path in string.gmatch(text, pattern) do
			add(out, seen, path)
		end
	end
	-- Ticket ids such as FEISHU-1234.
	for ticket in string.gmatch(text, "%f[%u]([A-Z][A-Z0-9]+%-%d+)") do
		add(out, seen, ticket)
	end
	-- Error codes: 0x…, labelled codes and HTTP statuses.
	for code in string.gmatch(text, "0x%x%x%x%x+") do
		add(out, seen, code)
	end
	for code in string.gmatch(text, "错误码[:：]?%s*([%w_%-]+)") do
		add(out, seen, code)
	end
	for code in string.gmatch(text, "[Hh][Tt][Tt][Pp]%s*(%d%d%d)") do
		add(out, seen, "http" .. code)
	end
	return out
end

local function sender_type_of(value: any): "user" | "bot" | "unknown"
	local raw = if type(value) == "table" then value.sender_type else nil
	if raw == "bot" or raw == "app" then
		return "bot"
	elseif raw == "user" then
		return "user"
	elseif type(value) == "table" and value.id_type == "app_id" then
		return "bot"
	end
	return "unknown"
end

local function mentions_me(message: any, me: string?): boolean
	if type(message.mentions) ~= "table" or not me then
		return false
	end
	for _, mention in message.mentions do
		if type(mention) == "table" and mention.id == me then
			return true
		end
	end
	return false
end

-- One CLI message as a pending unit. `meta.mention` carries a search source's
-- explicit @me filter; the message's own mentions are checked as well.
function chunker.pending(message: any, meta: IngestMeta): PendingMessage?
	if type(message) ~= "table" or type(message.message_id) ~= "string" or message.message_id == "" then
		return nil
	end
	local from = if type(message.sender) == "table" then message.sender else {}
	local content = tostring(message.content or "")
	local root_id = if type(message.root_id) == "string" and message.root_id ~= "" then message.root_id else nil
	local parent_id = if type(message.parent_id) == "string" and message.parent_id ~= "" then message.parent_id else nil
	return {
		id = message.message_id,
		chat_id = meta.chat_id,
		chat_name = meta.chat_name,
		chat_type = meta.chat_type,
		sender_id = tostring(from.id or ""),
		sender_name = tostring(from.name or from.id or "未知发送者"),
		sender_type = sender_type_of(from),
		time = tostring(message.create_time or ""),
		content = content,
		at_all = markup.mentions_all(content),
		mention = meta.mention == true or mentions_me(message, meta.me),
		mine = meta.me ~= nil and from.id == meta.me,
		deleted = message.deleted == true,
		root_id = root_id,
		parent_id = parent_id,
		link = if type(message.message_app_link) == "string" then message.message_app_link else nil,
		images = markup.images(content, 4),
	}
end

local function message_key(a: PendingMessage, b: PendingMessage): boolean
	if a.time ~= b.time then
		return a.time < b.time
	end
	return a.id < b.id
end

-- Groups new messages into reply chains. `pending` is the existing map
-- {[cluster_id]: MessageCluster} so a chain continued on a later page joins its
-- existing cluster instead of starting a second one. Returns cluster deltas.
function chunker.clusters(messages: { any }, meta: IngestMeta, pending: { [string]: MessageCluster }?, members: { [string]: string }?): { MessageCluster }
	local member: { [string]: string } = {}
	local roots: { [string]: string } = {}
	local known: { [string]: boolean } = {}
	for cluster_id, cluster in pending or {} do
		roots[cluster_id] = cluster.root_id or string.sub(cluster_id, #cluster.chat_id + 2)
		for _, message in cluster.messages do
			member[message.id] = cluster_id
			known[message.id] = true
		end
	end
	-- Cross-page continuation: the caller may know existing member->cluster ids
	-- without keeping whole persisted clusters in memory.
	for message_id, cluster_id in members or {} do
		member[message_id] = cluster_id
		known[message_id] = true
		roots[cluster_id] = string.sub(cluster_id, #meta.chat_id + 2)
	end
	local entries: { PendingMessage } = {}
	for _, raw in messages do
		local message = chunker.pending(raw, meta)
		if message and not known[message.id] then
			known[message.id] = true
			table.insert(entries, message)
		end
	end
	table.sort(entries, message_key)
	local groups: { [string]: { PendingMessage } } = {}
	local order: { string } = {}
	for _, message in entries do
		local cluster_id: string? = nil
		local root = message.root_id
		if root then
			cluster_id = member[root]
			if cluster_id then
				root = roots[cluster_id]
			end
		elseif message.parent_id then
			cluster_id = member[message.parent_id]
			if cluster_id then
				root = roots[cluster_id]
			else
				root = message.parent_id
			end
		end
		root = root or message.id
		cluster_id = cluster_id or (message.chat_id .. ":" .. root)
		member[message.id] = cluster_id
		roots[cluster_id] = root
		local group = groups[cluster_id]
		if not group then
			group = {}
			groups[cluster_id] = group
			table.insert(order, cluster_id)
		end
		table.insert(group, message)
	end
	local deltas: { MessageCluster } = {}
	for _, cluster_id in order do
		local group = groups[cluster_id]
		local entities: { string } = {}
		local seen: { [string]: boolean } = {}
		local mention = false
		for _, message in group do
			mention = mention or message.mention
			for _, entity in chunker.entities(message.content) do
				local key = string.lower(entity)
				if #entities < MAX_ENTITIES and not seen[key] then
					seen[key] = true
					table.insert(entities, entity)
				end
			end
		end
		table.insert(deltas, {
			cluster_id = cluster_id,
			chat_id = meta.chat_id,
			chat_name = meta.chat_name,
			chat_type = meta.chat_type,
			messages = group,
			entities = entities,
			root_id = roots[cluster_id],
			mention = mention,
			generation = meta.generation,
		})
	end
	return deltas
end

-- Persisted clusters as ordered routing units, oldest activity first.
function chunker.units(pending: { [string]: MessageCluster }?): { Unit }
	local units: { Unit } = {}
	local used: { [string]: boolean } = {}
	for cluster_id, cluster in pending or {} do
		local messages = table.clone(cluster.messages)
		table.sort(messages, message_key)
		local ids: { string } = {}
		local entities: { string } = {}
		local entity_seen: { [string]: boolean } = {}
		local participants: { string } = {}
		local participant_seen: { [string]: boolean } = {}
		local participant_ids: { string } = {}
		local participant_id_seen: { [string]: boolean } = {}
		local mention = false
		local latest_time, latest_id, new_count = "", "", 0
		for _, message in messages do
			if not used[message.id] then
				used[message.id] = true
				table.insert(ids, message.id)
				mention = mention or message.mention
				new_count += 1
				for _, entity in chunker.entities(message.content) do
					local key = string.lower(entity)
					if #entities < MAX_ENTITIES and not entity_seen[key] then
						entity_seen[key] = true
						table.insert(entities, entity)
					end
				end
				if type(message.sender_name) == "string" and message.sender_name ~= "" and not participant_seen[message.sender_name] then
					participant_seen[message.sender_name] = true
					table.insert(participants, message.sender_name)
				end
				if type(message.sender_id) == "string" and message.sender_id ~= "" and not participant_id_seen[message.sender_id] then
					participant_id_seen[message.sender_id] = true
					table.insert(participant_ids, message.sender_id)
				end
				if type(message.time) == "string" and message.time >= latest_time then
					latest_time, latest_id = message.time, message.id
				end
			end
		end
		for _, entity in cluster.entities or {} do
			local key = string.lower(entity)
			if #entities < MAX_ENTITIES and not entity_seen[key] then
				entity_seen[key] = true
				table.insert(entities, entity)
			end
		end
		if #ids > 0 then
			table.insert(units, {
				cluster_id = cluster_id,
				chat_id = cluster.chat_id,
				chat_name = cluster.chat_name,
				chat_type = cluster.chat_type,
				root_id = cluster.root_id or string.sub(cluster_id, #cluster.chat_id + 2),
				message_ids = ids,
				messages = messages,
				entities = entities,
				participants = participants,
				participant_ids = participant_ids,
				mention = mention,
				latest_time = latest_time,
				latest_id = latest_id,
				new_count = new_count,
				readonly_context = cluster.readonly_context,
				pinned_topic_id = cluster.pinned_topic_id,
				correction_id = cluster.correction_id,
				last_scheduled_at = cluster.last_scheduled_at,
			})
		end
	end
	table.sort(units, function(a: Unit, b: Unit): boolean
		local sa, sb = a.last_scheduled_at or 0, b.last_scheduled_at or 0
		if sa ~= sb then
			return sa < sb
		end
		if a.latest_time ~= b.latest_time then
			return a.latest_time < b.latest_time
		end
		return a.latest_id < b.latest_id
	end)
	return units
end

-- Deterministic content version for one message, used to detect local edits or
-- recalls on a frozen unit without comparing full text everywhere.
function chunker.message_version(message: PendingMessage): string
	local content = tostring(message.content or "")
	local h = 5381
	for i = 1, #content do
		h = (h * 33 + string.byte(content, i)) % 4294967296
	end
	return table.concat({
		message.id,
		message.time,
		if message.deleted then "D" else "A",
		tostring(#content),
		tostring(h),
	}, ":")
end

-- Deterministic fingerprint for a frozen list of messages.
function chunker.frozen_key(messages: { PendingMessage }): string
	local parts: { string } = {}
	for _, message in messages do
		table.insert(parts, chunker.message_version(message))
	end
	return table.concat(parts, "\n")
end

-- Splits units into batches bounded by message count, text size and optional
-- unit count. A single oversized unit is still sent alone; batches never split
-- a reply chain.
function chunker.batches(
	units: { Unit },
	limits: { max_messages: number?, max_chars: number?, max_units: number? }?
): { { Unit } }
	local max_messages = (limits and limits.max_messages) or MAX_BATCH_MESSAGES
	local max_chars = (limits and limits.max_chars) or MAX_BATCH_CHARS
	local max_units = limits and limits.max_units
	local batches: { { Unit } } = {}
	local current: { Unit } = {}
	local messages, chars = 0, 0
	local function flush()
		if #current > 0 then
			table.insert(batches, current)
			current, messages, chars = {}, 0, 0
		end
	end
	for _, unit in units do
		local unit_chars = 0
		for _, message in unit.messages do
			unit_chars += #message.content + #message.sender_name + 32
		end
		if #current > 0 and (
			messages + #unit.messages > max_messages
			or chars + unit_chars > max_chars
			or (max_units ~= nil and #current >= max_units)
		) then
			flush()
		end
		table.insert(current, unit)
		messages += #unit.messages
		chars += unit_chars
	end
	flush()
	return batches
end

chunker.trim = trim
chunker.MAX_BATCH_MESSAGES = MAX_BATCH_MESSAGES
chunker.MAX_BATCH_CHARS = MAX_BATCH_CHARS

return chunker
