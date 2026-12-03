--!strict
-- Pure half of the isolated Topicizer: it builds the bounded observation payload
-- (candidate cards, read-only thread context and locked targets) and parses the
-- model's route batch. No `tern`, no model, no storage, so it is unit-testable.

local cluster = require("../core/cluster")
local markup = require("../shared/markup")
local text = require("../shared/text")

local input = {}

local MAX_MESSAGE_CHARS = 1500
local MAX_IMAGES = 4

input.MAX_UNITS = 80
input.MAX_INPUT_BYTES = 90000

local function message_card(message: any, compact: boolean, as_context: boolean): any
	local content = text.clip(markup.clean(tostring(message.content or "")), if compact then 96 else MAX_MESSAGE_CHARS)
	if compact then return { id = message.id, content = content, mention = message.mention == true, readonly = if as_context then true else nil } end
	local images = {}
	for index, key in message.images or {} do
		if index > MAX_IMAGES then
			break
		end
		table.insert(images, tostring(key))
	end
	return {
		id = message.id,
		sender = message.sender_name,
		sender_id = message.sender_id,
		time = message.time,
		content = content,
		mention = message.mention == true,
		mine = message.mine == true,
		deleted = message.deleted == true,
		link = message.link,
		images = images,
		readonly = if as_context then true else nil,
	}
end

local function unit_card(unit: any, compact: boolean, forced_map: { [string]: string }?, allowed_ids: { string }): any
	-- The shared sampler is also the citation whitelist, so progress evidence can
	-- only cite these exact messages. Commit still consumes the complete,
	-- validated reply chain.
	local messages = {}
	for _, message in cluster.prompt_messages(unit, compact) do
		table.insert(messages, message_card(message, compact, false))
	end
	-- Trailing messages of a committed hot-thread prefix are shown only to explain
	-- the thread. They are not part of the routed messages and cannot be cited.
	-- Core caps this at three; the payload keeps the same hard bound.
	local context = {}
	local kept = 0
	for _, message in unit.readonly_context or {} do
		if kept >= 3 then break end
		kept += 1
		table.insert(context, message_card(message, compact, true))
	end
	-- The plan's forced map also carries manual split/merge overrides that are not
	-- copied onto the unit.
	local forced = (forced_map and forced_map[unit.cluster_id]) or unit.pinned_topic_id
	return {
		cluster_id = unit.cluster_id,
		chat = {
			id = unit.chat_id,
			name = text.clip(unit.chat_name, 64),
			type = unit.chat_type,
			container = cluster.chat_kind(unit.chat_name, unit.chat_type),
		},
		root_id = unit.root_id,
		entities = if compact then nil else unit.entities,
		message_count = #unit.messages,
		mention = unit.mention == true,
		messages = messages,
		readonly_context = if #context > 0 then context else nil,
		forced_target = if forced then { topic_id = forced, correction_id = unit.correction_id } else nil,
		-- This unit's frozen candidate allowset. Attaching to any other topic id
		-- (even one shown in the shared active/settled descriptions) is invalid.
		allowed_topic_ids = allowed_ids,
	}
end

-- A set map yields its true keys; a plain array yields its string values.
local function allowed_id_of(key: any, value: any): string?
	if type(value) == "string" then
		return value
	end
	if value == true and type(key) == "string" then
		return key
	end
	return nil
end

-- Collects one unit's frozen candidates, accepting either the batch's set map or
-- a plain array carried on the unit.
local function allowed_ids(batch: any, unit: any): { string }
	local out: { string } = {}
	local seen: { [string]: boolean } = {}
	local map = batch.allowed_by_unit
	local set = if type(map) == "table" then map[unit.cluster_id] else nil
	if type(set) ~= "table" then
		set = unit.allowed_topic_ids
	end
	if type(set) == "table" then
		for key, value in set do
			local id = allowed_id_of(key, value)
			if id and not seen[id] then
				seen[id] = true
				table.insert(out, id)
			end
		end
	end
	table.sort(out)
	return out
end

local function candidates(cards: { any }, compact: boolean): { any }
	if not compact then return cards end
	local short = {}
	for _, card in cards do
		local latest = nil
		local list = card.progress
		if type(list) == "table" and #list > 0 then
			latest = text.clip(list[#list].summary or "", 80)
		end
		table.insert(short, { id = card.id, title = text.clip(card.title or "", 48), status = card.status, progress = latest })
	end
	return short
end

-- The observation input object for one bounded batch. Callers encode it; the
-- executor alone may replace a missing `self.open_id` with JSON null.
function input.build(batch: any, compact: boolean): any
	local cards = {}
	local forced: { [string]: string }? = if type(batch.forced) == "table" then batch.forced else nil
	for _, unit in batch.units do
		table.insert(cards, unit_card(unit, compact, forced, allowed_ids(batch, unit)))
	end
	-- Render the batch's dispatch clock when frozen, so a retried request keeps an
	-- identical prompt. Direct callers without one fall back to wall-clock time.
	local now = if type(batch.now) == "number" then os.date("%Y-%m-%d %H:%M", batch.now) else os.date("%Y-%m-%d %H:%M")
	return {
		self = { open_id = batch.me },
		now = now,
		active_topics = candidates(batch.active or {}, compact),
		settled_topics = candidates(batch.settled or {}, compact),
		split_constraints = batch.constraints,
		clusters = cards,
	}
end

-- Parses one model reply into routes. A structurally valid reply is used as-is.
-- Otherwise the raw route array is preserved for apply_partial, which fails only
-- the affected units: filtering routes here would commit one copy of a duplicate
-- cluster and lose a failed temp_id creator that its dependents must see as
-- blocked. A non-array or empty reply stays a content error so the batch splits.
function input.parse(payload: any): ({ any }?, string?)
	if type(payload) == "table" and type(payload.routes) == "table" and #payload.routes == 0 then
		return nil, "聚类返回缺少路由。"
	end
	local routes, parse_error = cluster.parse_routes(payload)
	if routes then
		return routes, nil
	end
	if type(payload) == "table" and type(payload.routes) == "table" then
		for _, route in payload.routes do
			-- Keep the raw array, including duplicates and malformed entries, so
			-- apply_partial can fail only the affected units. An array of no
			-- object route at all is still an unparseable reply.
			if type(route) == "table" then
				return payload.routes, nil
			end
		end
	end
	return nil, parse_error
end

return input
