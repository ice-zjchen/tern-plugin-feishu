--!strict
-- Pure Topicizer boundary: bounded recall of candidate topics, bounded batches,
-- deterministic local topics for manual chats, and the atomic route transaction.
-- Nothing here calls a model, reads storage or touches a live message source.

local chunker = require("./chunker")
local markup = require("../shared/markup")
local topic_lib = require("./topic")
local text = require("../shared/text")
local time = require("../shared/time")

local cluster = {}

local MAX_ACTIVE = 30
local MAX_SETTLED = 20
-- Per-unit candidate quota. The union of cards stays within the existing token
-- budget; each unit still gets a genuinely unit-specific shortlist.
local MAX_UNIT_ACTIVE = 8
local MAX_UNIT_SETTLED = 5
local MAX_CARD_ENTITIES = 12
local MAX_CARD_PARTICIPANTS = 8
local MAX_TITLE = 120
local MAX_SUMMARY = 600
local MAX_HINT = 200
local MAX_ENTITIES_PER_ROUTE = 24
local MAX_NOISE_RECEIPTS = 5000
local MAX_PROGRESS_ENTRIES = 4
-- Character (not byte) bound: Chinese text is never cut at a byte offset.
local MAX_PROGRESS_SUMMARY = 120
local MAX_PROGRESS_EVIDENCE = 6
local MAX_PROGRESS_CARD = 6
local MAX_PROGRESS_CARD_SUMMARY = 160

cluster.MAX_ACTIVE = MAX_ACTIVE
cluster.MAX_SETTLED = MAX_SETTLED
cluster.MAX_PROGRESS_ENTRIES = MAX_PROGRESS_ENTRIES

local function trim(value: string): string
	return (string.gsub(value, "^%s*(.-)%s*$", "%1"))
end

local function clip(value: string?, limit: number): string
	return text.clip(value or "", limit)
end

-- Local wall-clock epoch for message and topic timestamps; coverage boundaries
-- are parsed by shared/time.parse_iso where fetch reads them.
local function epoch(value: any): number?
	return if type(value) == "string" then time.parse(value) else nil
end

local function find_topic(model: any, id: string?): any
	if not id then
		return nil
	end
	for _, topic in model.topics or {} do
		if topic.id == id then
			return topic
		end
	end
	return nil
end

local function rule_of(cfg: any, chat_id: string): any
	return if type(cfg) == "table" and type(cfg.rules) == "table" then cfg.rules[chat_id] else nil
end

local function ignores(cfg: any, chat_name: string): boolean
	local words = if type(cfg) == "table" and type(cfg.settings) == "table" then cfg.settings.ignore_keywords else nil
	if type(words) ~= "string" then
		return false
	end
	local name = string.lower(chat_name or "")
	local normalized = string.gsub(words, "，", ",")
	for word in string.gmatch(normalized, "[^,%s]+") do
		if string.find(name, string.lower(word), 1, true) then
			return true
		end
	end
	return false
end

-- Classifies a chat container so the observer respects Feishu's natural thread
-- boundaries instead of splitting single-issue dedicated groups or 1-on-1 DMs.
local DEDICATED_PATTERNS = {
	"p0:", "p1:", "p2:", "p3:",
	"需求同步群", "专项群", "班车", "hotfix", "应急",
	"售后", "运维支持", "沟通群", "poc", "上架", "项目群",
}

function cluster.chat_kind(chat_name: string?, chat_type: string?): "dedicated" | "dm" | "general"
	if chat_type == "p2p" then
		return "dm"
	end
	local lower = string.lower(tostring(chat_name or ""))
	if lower ~= "" then
		for _, pattern in DEDICATED_PATTERNS do
			if string.find(lower, pattern, 1, true) ~= nil then
				return "dedicated"
			end
		end
	end
	return "general"
end

local VALID_CATEGORIES: { [string]: boolean } = {
	decision = true,
	customer = true,
	oncall = true,
	delivery = true,
	issue = true,
	intel = true,
}

local function parse_category(value: any): string?
	if type(value) ~= "string" then return nil end
	local clean = string.lower(trim(value))
	return if VALID_CATEGORIES[clean] then clean else nil
end

-- Hidden before any model sees it: rule hide, or an ignored chat name.
function cluster.hidden(cfg: any, chat_id: string, chat_name: string): boolean
	local rule = rule_of(cfg, chat_id)
	return (rule ~= nil and rule.mode == "hide") or ignores(cfg, chat_name)
end

-- Manual-only chats may still form deterministic local topics, never model input.
function cluster.manual(cfg: any, chat_id: string): boolean
	local rule = rule_of(cfg, chat_id)
	return rule ~= nil and rule.mode == "manual"
end

-- A robot command topic locks its instruction slot against automatic merging.
function cluster.protected(topic: any): boolean
	return type(topic) == "table"
		and ((type(topic.bot_profile) == "string" and topic.bot_profile ~= "")
			or (type(topic.instruction) == "string" and topic.instruction ~= ""))
end

local ACTIVE = { snoozed = true, doing = true, handoff = true, muted = true }

local function is_dormant_topic(topic: any): boolean
	return type(topic) == "table" and (topic.dormant_at ~= nil or topic.observation_stopped == true)
end

local function is_active(topic: any): boolean
	if is_dormant_topic(topic) then
		return false
	end
	local disposition = topic.disposition
	return disposition == nil or ACTIVE[disposition] == true
end

local function is_settled(topic: any): boolean
	return is_dormant_topic(topic) or topic.disposition == "archived" or topic.disposition == "replied"
end

-- Dormant or observation-stopped topics live in the historical recall pool, but
-- unlike legacy archived/replied topics they can be revived with their original
-- ID when new evidence confirms continuation of the same event.
local function is_revivable(topic: any): boolean
	return is_dormant_topic(topic) and topic.disposition ~= "archived" and topic.disposition ~= "replied"
end

-- A deterministic override may attach only to a live local target. Archived,
-- replied, protected or hidden targets fall back to the model path (or a fresh
-- local topic for manual chats) instead of hanging forever.
local function locally_eligible(cfg: any, topic: any): boolean
	if type(topic) ~= "table" or cluster.protected(topic) or topic.hidden == true then
		return false
	end
	if not is_active(topic) then
		return false
	end
	for _, bucket in topic.buckets or {} do
		if cluster.hidden(cfg, bucket.chat_id, bucket.chat_name) then
			return false
		end
	end
	return true
end

local function recency(topic: any): number
	local at = epoch(topic.updated_at)
	if at then
		return at
	end
	local best = 0
	for _, bucket in topic.buckets or {} do
		local value = epoch(bucket.latest_time)
		if value and value > best then
			best = value
		end
	end
	return best
end

-- No model may see a topic touching a hidden or manual chat.
function cluster.allowed_topic(cfg: any, topic: any): boolean
	if type(topic) ~= "table" or topic.hidden == true or topic.no_agent == true or cluster.protected(topic) then
		return false
	end
	for _, bucket in topic.buckets or {} do
		if cluster.hidden(cfg, bucket.chat_id, bucket.chat_name) or cluster.manual(cfg, bucket.chat_id) then
			return false
		end
	end
	return true
end

-- The exact messages put in front of the model for one unit. The same sampling
-- drives prompt building and citation validation, so an oversized cluster can
-- never let the model cite a message it was not shown.
local PROMPT_MESSAGES_FULL = 32
local PROMPT_MESSAGES_COMPACT = 2

local function prompt_messages(unit: any, compact: boolean): { any }
	local messages = if type(unit) == "table" and type(unit.messages) == "table" then unit.messages else {}
	local count = #messages
	local limit = if compact then PROMPT_MESSAGES_COMPACT else PROMPT_MESSAGES_FULL
	local out = {}
	for slot = 1, math.min(limit, count) do
		local index = if slot == 1 or count <= limit then slot else count - limit + slot
		table.insert(out, messages[index])
	end
	return out
end
cluster.prompt_messages = prompt_messages

local function star_ids(cfg: any): { [string]: boolean }
	local stars: { [string]: boolean } = {}
	if type(cfg) ~= "table" or type(cfg.stars) ~= "table" then
		return stars
	end
	for _, star in cfg.stars do
		if type(star) == "table" and type(star.id) == "string" then
			stars[star.id] = true
		end
	end
	return stars
end

local function summary_of(topic: any): string
	if type(topic.summary) == "string" and topic.summary ~= "" then
		return clip(topic.summary, MAX_SUMMARY)
	end
	local judgment = type(topic.analysis) == "table" and topic.analysis.judgment or nil
	if type(judgment) == "table" and type(judgment.summary) == "string" then
		return clip(judgment.summary, MAX_SUMMARY)
	end
	return ""
end

local function card_of(topic: any, kind: string): any
	local entity_list: { string } = {}
	for _, entity in (if type(topic.signals) == "table" and type(topic.signals.entities) == "table" then topic.signals.entities else {}) do
		if #entity_list >= MAX_CARD_ENTITIES then
			break
		end
		table.insert(entity_list, tostring(entity))
	end
	local participant_list: { string } = {}
	for _, name in (if type(topic.signals) == "table" and type(topic.signals.participants) == "table" then topic.signals.participants else {}) do
		if #participant_list >= MAX_CARD_PARTICIPANTS then
			break
		end
		table.insert(participant_list, tostring(name))
	end
	local chat_ids: { string } = {}
	local latest = topic.updated_at or ""
	for chat_id, bucket in topic.buckets or {} do
		table.insert(chat_ids, tostring(chat_id))
		if type(bucket.latest_time) == "string" and bucket.latest_time > latest then
			latest = bucket.latest_time
		end
	end
	table.sort(chat_ids)
	-- The current understanding and its recent trail let the isolated router
	-- decide whether new evidence is a material change. Bounded, evidence-backed.
	local progress = {}
	local stored = topic.progress
	if type(stored) == "table" then
		local first = math.max(1, #stored - MAX_PROGRESS_CARD + 1)
		for index = first, #stored do
			local entry = stored[index]
			if type(entry) == "table" and type(entry.summary) == "string" and type(entry.at) == "string" then
				local evidence = {}
				for _, pair in entry.evidence or {} do
					if type(pair) == "table" and type(pair.chat_id) == "string" and type(pair.message_id) == "string" then
						table.insert(evidence, { chat_id = pair.chat_id, message_id = pair.message_id })
					end
				end
				if #evidence > 0 then
					table.insert(progress, {
						summary = clip(entry.summary, MAX_PROGRESS_CARD_SUMMARY),
						at = entry.at,
						evidence = evidence,
					})
				end
			end
		end
	end
	local card: any = {
		id = topic.id,
		context_epoch = topic.context_epoch or 0,
		disposition = topic.disposition,
		status = if is_revivable(topic) then (if topic.observation_stopped then "observation_stopped" else "dormant")
			else topic.disposition or "pending",
		title = topic.title or "",
		category = topic.category,
		summary = summary_of(topic),
		entities = entity_list,
		chat_ids = chat_ids,
		participants = participant_list,
		last_time = latest,
		progress = progress,
	}
	if kind == "settled" then
		card.settled_at = topic.updated_at or ""
	end
	return card
end

-- Candidate evidence for one unit against one topic. A thread relation, an
-- exact entity hit or the same chat are strong: they may be cited by that unit.
-- A participant-only match is a weak description signal and never grants
-- attach permission by itself, so the same participant in every chat cannot
-- manufacture a cross-owner candidate.
local function unit_match(topic: any, unit: any, entities: { [string]: boolean }, participants: { [string]: boolean }): any
	local chat_hit = false
	for chat_id in topic.buckets or {} do
		if chat_id == unit.chat_id then
			chat_hit = true
			break
		end
	end
	local entity_hits = 0
	for _, entity in (if type(topic.signals) == "table" and type(topic.signals.entities) == "table" then topic.signals.entities else {}) do
		if entities[string.lower(tostring(entity))] then
			entity_hits += 1
		end
	end
	local participant_hits = 0
	for _, id in (if type(topic.signals) == "table" and type(topic.signals.participant_ids) == "table" then topic.signals.participant_ids else {}) do
		if participants[tostring(id)] then
			participant_hits += 1
		end
	end
	local thread_hit = unit.pinned_topic_id == topic.id
	if not thread_hit and type(unit.root_id) == "string" then
		for _, bucket in topic.buckets or {} do
			for _, id in bucket.message_ids or {} do
				if id == unit.root_id then
					thread_hit = true
					break
				end
			end
			if thread_hit then
				break
			end
		end
	end
	return {
		thread = thread_hit,
		entities = math.min(entity_hits, 5),
		chat = chat_hit,
		participants = math.min(participant_hits, 5),
		strong = thread_hit or entity_hits > 0 or chat_hit,
	}
end

-- Known thread relation first, then exact entity hits above same-chat-only,
-- then participants as a weak signal. Time never erases an exact entity match.
local function unit_rank(a: any, b: any): boolean
	if a.match.thread ~= b.match.thread then
		return a.match.thread
	end
	if a.match.entities ~= b.match.entities then
		return a.match.entities > b.match.entities
	end
	if a.match.chat ~= b.match.chat then
		return a.match.chat
	end
	if a.match.participants ~= b.match.participants then
		return a.match.participants > b.match.participants
	end
	if a.recency ~= b.recency then
		return a.recency > b.recency
	end
	return a.id < b.id
end

-- Round-robin union of the per-unit shortlists, then recent topics fill what is
-- left of the same token budget. The union stays bounded, so no single unit can
-- crowd out the others.
local function assemble_union(lists: { { any } }, limit: number, recent: { any }): { any }
	local union, seen = {}, {}
	local deepest = 0
	for _, list in lists do
		if #list > deepest then
			deepest = #list
		end
	end
	for slot = 1, deepest do
		for _, list in lists do
			local item = list[slot]
			if item and not seen[item.id] then
				seen[item.id] = true
				table.insert(union, item)
				if #union >= limit then
					return union
				end
			end
		end
	end
	for _, item in recent do
		if #union >= limit then
			break
		end
		if not seen[item.id] then
			seen[item.id] = true
			table.insert(union, item)
		end
	end
	return union
end

-- Bounded candidates for one batch. Each unit independently ranks its own
-- candidates (thread relation, exact entities, same chat, participants as a
-- weak signal), active and settled keep separate quotas, and only the union of
-- cards is shared. `allowed_by_unit` freezes the strong candidates each unit
-- may cite; a topic matched only by another unit is descriptive, not a target.
-- Returns the snapshot the router must still match when its answer comes back.
function cluster.recall(model: any, units: { any }, cfg: any): any
	local settings = if type(cfg) == "table" and type(cfg.settings) == "table" then cfg.settings else {}
	local history_days = tonumber(settings.topic_history_days) or 14
	local now = (type(cfg) == "table" and type(cfg.now) == "number") and cfg.now or os.time()
	local cutoff = now - history_days * 86400
	local active_items, settled_items = {}, {}
	local function recent(a: any, b: any): boolean
		if a.recency ~= b.recency then
			return a.recency > b.recency
		end
		return a.id < b.id
	end
	for _, topic in model.topics or {} do
		if cluster.allowed_topic(cfg, topic) then
			local kind: string? = nil
			if is_settled(topic) then
				if (epoch(topic.updated_at) or 0) >= cutoff then
					kind = "settled"
				end
			elseif is_active(topic) then
				kind = "active"
			end
			if kind then
				local item = { id = topic.id, recency = recency(topic), topic = topic }
				if kind == "settled" then
					table.insert(settled_items, item)
				else
					table.insert(active_items, item)
				end
			end
		end
	end
	table.sort(active_items, recent)
	table.sort(settled_items, recent)

	local unit_list = units or {}
	local active_lists: { { any } } = {}
	local settled_lists: { { any } } = {}
	local allowed_by_unit: { [string]: { [string]: boolean } } = {}
	for _, unit in unit_list do
		local entities: { [string]: boolean } = {}
		for _, entity in unit.entities or {} do
			entities[string.lower(tostring(entity))] = true
		end
		local participants: { [string]: boolean } = {}
		for _, id in unit.participant_ids or {} do
			participants[tostring(id)] = true
		end
		local function shortlist(items: { any }, limit: number): { any }
			local picked = {}
			for _, item in items do
				local match = unit_match(item.topic, unit, entities, participants)
				if match.strong or match.participants > 0 then
					table.insert(picked, { id = item.id, recency = item.recency, topic = item.topic, match = match })
				end
			end
			table.sort(picked, unit_rank)
			while #picked > limit do
				table.remove(picked)
			end
			return picked
		end
		table.insert(active_lists, shortlist(active_items, MAX_UNIT_ACTIVE))
		table.insert(settled_lists, shortlist(settled_items, MAX_UNIT_SETTLED))
		allowed_by_unit[unit.cluster_id] = {}
	end

	local active_union = assemble_union(active_lists, MAX_ACTIVE, active_items)
	local settled_union = assemble_union(settled_lists, MAX_SETTLED, settled_items)
	local active_ids, settled_ids = {}, {}
	for _, item in active_union do
		active_ids[item.id] = true
	end
	for _, item in settled_union do
		settled_ids[item.id] = true
	end
	-- Only a strong candidate that actually made it into the shared cards may be
	-- cited. A dropped card must not stay silently attachable.
	for index, unit in unit_list do
		local allowed = allowed_by_unit[unit.cluster_id]
		for _, item in active_lists[index] do
			if item.match.strong and active_ids[item.id] then
				allowed[item.id] = true
			end
		end
		for _, item in settled_lists[index] do
			if item.match.strong and settled_ids[item.id] then
				allowed[item.id] = true
			end
		end
	end

	local active_cards, settled_cards, snapshot = {}, {}, {}
	local ids: { [string]: boolean } = {}
	for _, item in active_union do
		table.insert(active_cards, card_of(item.topic, "active"))
		snapshot[item.id] = { context_epoch = item.topic.context_epoch or 0, disposition = item.topic.disposition }
		ids[item.id] = true
	end
	for _, item in settled_union do
		table.insert(settled_cards, card_of(item.topic, "settled"))
		snapshot[item.id] = { context_epoch = item.topic.context_epoch or 0, disposition = item.topic.disposition }
		ids[item.id] = true
	end
	local pairs_list: { any } = {}
	local constraints = if type(model.split_constraints) == "table" then model.split_constraints else {}
	for _, pair in (constraints.pairs or constraints.forbid or {}) do
		if type(pair) == "table" and (ids[pair.a] or ids[pair.b]) then
			table.insert(pairs_list, { a = pair.a, b = pair.b, reason = pair.reason })
		end
	end
	return {
		active = active_cards,
		settled = settled_cards,
		snapshot = snapshot,
		constraints = { pairs = pairs_list },
		allowed_by_unit = allowed_by_unit,
	}
end

-- True when a unit's persisted marker targets exactly its current frozen input,
-- i.e. the unit still owes an independent solo attempt for this body.
local function retry_marked(failures: any, unit: any): boolean
	local f = failures[unit.cluster_id]
	return type(f) == "table" and type(f.frozen_key) == "string"
		and f.frozen_key == chunker.frozen_key(unit.messages)
end

-- Builds one bounded Topicizer batch plus the deterministic local routes that
-- must be consumed first. Never mutates the model.
function cluster.next(model: any, cfg: any, opts: { max_units: number? }?): any
	cfg = cfg or model.cfg or {}
	local units = chunker.units(model.pending_clusters)
	if #units == 0 then
		return nil
	end
	local constraints = if type(model.split_constraints) == "table" then model.split_constraints else {}
	local overrides = constraints.thread_route_overrides or {}
	local local_units: { any } = {}
	local local_routes: { any } = {}
	local model_units: { any } = {}
	local pinned: { [string]: string } = {}
	local drop: { string } = {}
	local generation = model.cluster_gen or 0
	for _, unit in units do
		local target = unit.pinned_topic_id or overrides[unit.chat_id .. ":" .. unit.root_id]
		local route_topic = target and find_topic(model, target)
		local target_ok = route_topic ~= nil and (locally_eligible(cfg, route_topic) or (unit.correction_id ~= nil and is_revivable(route_topic) and not cluster.protected(route_topic) and route_topic.hidden ~= true))
		if cluster.hidden(cfg, unit.chat_id, unit.chat_name) then
			table.insert(drop, unit.cluster_id)
		elseif target_ok and route_topic then
			-- A human split/merge, committed hot-thread prefix, or manual correction
			-- pins the target. Manual-only chats stay local and evidence-only.
			if cluster.manual(cfg, unit.chat_id) or not cluster.allowed_topic(cfg, route_topic) then
				table.insert(local_units, unit)
				table.insert(local_routes, { cluster_id = unit.cluster_id, action = "attach", topic_id = target })
			else
				pinned[unit.cluster_id] = target :: string
				table.insert(model_units, unit)
			end
		elseif cluster.manual(cfg, unit.chat_id) then
			local first = unit.messages[1]
			local title = trim(markup.clean(tostring(first and first.content or "")))
			if title == "" then
				title = tostring(unit.chat_name or "会话") .. " 的讨论"
			end
			table.insert(local_units, unit)
			table.insert(local_routes, {
				cluster_id = unit.cluster_id, action = "create", temp_id = "local_" .. tostring(#local_routes),
				title = clip(title, 60), entities = unit.entities,
			})
		else
			table.insert(model_units, unit)
		end
	end
	local plan: any = {
		gen = generation,
		local_request = { gen = generation, units = local_units },
		local_routes = local_routes,
		drop = drop,
	}
	local limits: { max_messages: number?, max_chars: number?, max_units: number? }? = if opts and opts.max_units then { max_units = opts.max_units } else nil
	-- Oldest ready unit chooses the lane, not the first failure anywhere in
	-- the queue. Compact this local pool in place; a marked unit never joins
	-- an ordinary batch, even when the batch has room.
	local failures: { [string]: any }? = model.unit_failures
	local head = model_units[1]
	local batch_units: { any }? = nil
	if head ~= nil then
		if failures and retry_marked(failures, head) then
			batch_units = { head }
		else
			if failures and next(failures) then
				local kept = 1
				for i = 2, #model_units do
					local unit = model_units[i]
					if not retry_marked(failures, unit) then
						kept += 1
						if kept ~= i then model_units[kept] = unit end
					end
				end
				for i = #model_units, kept + 1, -1 do model_units[i] = nil end
			end
			batch_units = chunker.batches(model_units, limits)[1]
		end
	end
	if batch_units and #batch_units > 0 then
		local recalled = cluster.recall(model, batch_units, cfg)
		-- A pinned target must be visible to the router (with its current
		-- progress) and frozen in the snapshot even when recall ranked it out.
		local forced: { [string]: string } = {}
		local frozen_keys: { [string]: string } = {}
		local allowed_by_unit = recalled.allowed_by_unit
		for _, unit in batch_units do
			frozen_keys[unit.cluster_id] = chunker.frozen_key(unit.messages)
			local id = pinned[unit.cluster_id]
			if id then
				forced[unit.cluster_id] = id
				local allowed = allowed_by_unit[unit.cluster_id]
				if not allowed then
					allowed = {}
					allowed_by_unit[unit.cluster_id] = allowed
				end
				-- A human pin is citable by this unit even when recall ranked it out.
				allowed[id] = true
				if not recalled.snapshot[id] then
					local topic = find_topic(model, id)
					if topic then
						table.insert(recalled.active, card_of(topic, "active"))
						recalled.snapshot[id] = { context_epoch = topic.context_epoch or 0, disposition = topic.disposition }
					end
				end
			end
		end
		plan.batch = {
			gen = generation,
			now = if type(cfg) == "table" and type(cfg.now) == "number" then cfg.now else nil,
			me = model.me,
			units = batch_units,
			active = recalled.active,
			settled = recalled.settled,
			constraints = recalled.constraints,
			snapshot = recalled.snapshot,
			forced = forced,
			frozen_keys = frozen_keys,
			allowed_by_unit = allowed_by_unit,
		}
	end
	if #local_routes == 0 and not plan.batch and #drop == 0 then
		return nil
	end
	return plan
end

local function fail(reason: string): any
	return { ok = false, reason = reason }
end

local function join_ids(ids: { string }): string
	local copy = table.clone(ids)
	table.sort(copy)
	return table.concat(copy, "\n")
end

local function sanitize_entities(value: any): { string }?
	if value == nil then
		return {}
	end
	if type(value) ~= "table" then
		return nil
	end
	local out: { string } = {}
	local seen: { [string]: boolean } = {}
	for _, entity in value do
		if type(entity) ~= "string" then
			return nil
		end
		local text = trim(entity)
		local key = string.lower(text)
		if text ~= "" and #text <= 200 and not seen[key] and #out < MAX_ENTITIES_PER_ROUTE then
			seen[key] = true
			table.insert(out, text)
		end
	end
	return out
end

local function related_topics(model: any, cfg: any, ids: any, reason: any, allowed: any, strict: boolean): { any }?
	if ids == nil then
		return {}
	end
	if type(ids) ~= "table" then
		return nil
	end
	local settings = if type(cfg) == "table" and type(cfg.settings) == "table" then cfg.settings else {}
	local days = tonumber(settings.topic_history_days) or 14
	local now = (type(cfg) == "table" and type(cfg.now) == "number") and cfg.now or os.time()
	local cutoff = now - days * 86400
	local out: { any } = {}
	local seen: { [string]: boolean } = {}
	for _, id in ids do
		if type(id) ~= "string" then
			return nil
		end
		if strict and (type(allowed) ~= "table" or not allowed[id]) then
			return nil
		end
		local topic = find_topic(model, id)
		if not topic or not is_settled(topic) or (epoch(topic.updated_at) or 0) < cutoff then
			return nil
		end
		if not seen[id] then
			seen[id] = true
			table.insert(out, {
				id = id, title = topic.title or "", settled_at = topic.updated_at or "",
				reason = clip(if type(reason) == "string" then reason else "", MAX_SUMMARY),
			})
		end
	end
	return out
end

-- Model-proposed history links may only reference the settled cards recalled for
-- this batch; a topic anywhere else in storage is not a link candidate.
local function related_allowed(request: any): ({ [string]: boolean }?, boolean)
	if type(request.settled) == "table" and #request.settled > 0 then
		local allowed: { [string]: boolean } = {}
		for _, card in request.settled do
			if type(card) == "table" and type(card.id) == "string" then
				allowed[card.id] = true
			end
		end
		return allowed, true
	elseif type(request.snapshot) == "table" then
		local allowed: { [string]: boolean } = {}
		for id, snapshot in request.snapshot do
			if type(snapshot) == "table"
				and (snapshot.disposition == "archived" or snapshot.disposition == "replied") then
				allowed[id] = true
			end
		end
		return allowed, true
	end
	return nil, false
end

-- The frozen candidate allowset for one unit. Absent means a legacy request
-- that never carried per-unit candidates; present but empty denies every
-- attach, so weak or foreign candidates can never be reached by fallback.
local function allowed_set(request: any, cid: string): { [string]: boolean }?
	if type(request.allowed_by_unit) ~= "table" then
		return nil
	end
	local set = request.allowed_by_unit[cid]
	return if type(set) == "table" then set else {}
end

-- Scope the shared settled allowlist down to this unit's own candidates.
local function related_scope(request: any, cid: string, allowed: any, strict: boolean): (any, boolean)
	local candidates = allowed_set(request, cid)
	if not candidates then
		return allowed, strict
	end
	local scoped: { [string]: boolean } = {}
	for id, value in allowed or {} do
		if candidates[id] then
			scoped[id] = value
		end
	end
	return scoped, true
end

-- True only when source time `a` is strictly later than `b`.
local function source_later(a: string, b: string): boolean
	local ea, eb = epoch(a), epoch(b)
	if ea and eb then return ea > eb end
	if ea then return true end
	if eb then return false end
	return a > b
end

-- Parse optional route progress. Omitted or "unchanged" means no material
-- change. Every cited message must exist in this route's own input cluster:
-- source ids are frozen with the batch, so invented or other-cluster ids are
-- rejected instead of being stored as facts. `at` is derived from those
-- messages, never from the model or the process clock.
local function parse_progress(value: any, unit: any, presented: { [string]: boolean }?): ({ any }?, string?)
	if value == nil or value == "unchanged" then return {}, nil end
	if type(value) ~= "table" then return nil, "进展格式无效" end
	local list: { any }
	if value.summary ~= nil or value.evidence ~= nil then
		list = { value }
	else
		list = value
	end
	if #list == 0 then return {}, nil end
	if #list > MAX_PROGRESS_ENTRIES then return nil, "进展条目过多" end
	local messages: { [string]: any } = {}
	for _, message in unit.messages or {} do
		if type(message) == "table" and type(message.id) == "string" then
			messages[message.id] = message
		end
	end
	local unit_chat = tostring(unit.chat_id or "")
	local out = {}
	for _, raw in list do
		if type(raw) ~= "table" then return nil, "进展条目格式无效" end
		local summary = if type(raw.summary) == "string" then trim(raw.summary) else ""
		local summary_chars = utf8.len(summary)
		if summary == "" or (summary_chars or #summary) > MAX_PROGRESS_SUMMARY then return nil, "进展摘要无效" end
		local evidence = raw.evidence
		if type(evidence) ~= "table" or #evidence == 0 then return nil, "进展缺少证据" end
		if #evidence > MAX_PROGRESS_EVIDENCE then return nil, "进展证据过多" end
		local pairs_out: { any } = {}
		local seen: { [string]: boolean } = {}
		local newest: string? = nil
		for _, pair in evidence do
			if type(pair) ~= "table" or type(pair.chat_id) ~= "string" or type(pair.message_id) ~= "string" then
				return nil, "进展证据格式无效"
			end
			if pair.chat_id ~= unit_chat then return nil, "进展证据不在本批输入" end
			local message = messages[pair.message_id]
			if not message then return nil, "进展证据不在本批输入" end
			-- Citations must come from the exact messages shown to the model and
			-- must not be deleted evidence.
			if presented ~= nil and not presented[pair.message_id] then return nil, "进展证据未提供给模型" end
			if message.deleted == true then return nil, "进展证据已删除" end
			local at = if type(message.time) == "string" then message.time else ""
			if at == "" then return nil, "进展证据缺少来源时间" end
			if not seen[pair.message_id] then
				seen[pair.message_id] = true
				table.insert(pairs_out, { chat_id = pair.chat_id, message_id = pair.message_id })
				if newest == nil or source_later(at, newest) then newest = at end
			end
		end
		table.sort(pairs_out, function(a: any, b: any): boolean
			if a.chat_id ~= b.chat_id then return a.chat_id < b.chat_id end
			return a.message_id < b.message_id
		end)
		table.insert(out, { summary = summary, at = newest, evidence = pairs_out })
	end
	return out, nil
end

local function remove_topic(model: any, id: string)
	for index, topic in model.topics or {} do
		if topic.id == id then
			table.remove(model.topics, index)
			return
		end
	end
end

-- Validates and applies one Topicizer/local route batch atomically. Every input
-- cluster must be assigned exactly once; stale generation, changed pending
-- input, rules, protected targets or a changed candidate snapshot reject the
-- whole batch and consume nothing.
function cluster.apply(model: any, request: any, routes: any, opts: any): any
	if type(model) ~= "table" or type(request) ~= "table" then
		return fail("输入无效")
	end
	local options = opts or {}
	local cfg = options.cfg or request.cfg or model.cfg or {}
	local now: number = if type(options.now) == "number" then options.now
		elseif type(cfg) == "table" and type(cfg.now) == "number" then cfg.now else os.time()
	local mode = options.mode or "model"
	if (model.cluster_gen or 0) ~= request.gen then
		return fail("聚类代号已变化")
	end
	local dispatched: { [string]: any } = {}
	local dispatch_keys: { [string]: string } = {}
	for _, unit in request.units or {} do
		if type(unit) ~= "table" or type(unit.cluster_id) ~= "string" then
			return fail("聚类输入无效")
		end
		if dispatched[unit.cluster_id] then
			return fail("聚类输入重复")
		end
		dispatched[unit.cluster_id] = unit
		dispatch_keys[unit.cluster_id] = join_ids(unit.message_ids or {})
	end
	if next(dispatched) == nil then
		return fail("空批次")
	end
	local current: { [string]: string } = {}
	for _, unit in chunker.units(model.pending_clusters) do
		current[unit.cluster_id] = join_ids(unit.message_ids)
	end
	for cluster_id, unit in dispatched do
		if current[cluster_id] ~= dispatch_keys[cluster_id] then
			return fail("待处理消息已变化，请重新聚类")
		end
		if cluster.hidden(cfg, unit.chat_id, unit.chat_name) then
			return fail("会话已被隐藏")
		end
		if mode == "model" and cluster.manual(cfg, unit.chat_id) then
			return fail("会话不交给模型")
		end
	end
	if type(routes) ~= "table" then
		return fail("路由格式无效")
	end
	local created_decls: { [string]: boolean } = {}
	local alias_of: { [string]: string } = {}
	local planned: { any } = {}
	local covered: { [string]: boolean } = {}
	-- Citations must come from the messages actually shown to the model for this
	-- unit; a compact fallback narrows that set.
	local presented_compact = request.presented_mode == "compact"
	local presented_cache: { [string]: { [string]: boolean } } = {}
	local function presented_ids(unit: any): { [string]: boolean }
		local cached = presented_cache[unit.cluster_id]
		if cached ~= nil then return cached end
		local ids: { [string]: boolean } = {}
		for _, message in prompt_messages(unit, presented_compact) do
			if type(message) == "table" and type(message.id) == "string" then ids[message.id] = true end
		end
		presented_cache[unit.cluster_id] = ids
		return ids
	end
	local allowed_related, strict_related = related_allowed(request)
	for _, route in routes do
		if type(route) ~= "table" or type(route.cluster_id) ~= "string" then
			return fail("路由格式无效")
		end
		local unit = dispatched[route.cluster_id]
		if not unit then
			return fail("路由引用了未知聚类")
		end
		if covered[route.cluster_id] then
			return fail("聚类被分配多次")
		end
		covered[route.cluster_id] = true
		local action = route.action
		if action ~= "attach" and action ~= "create" and action ~= "noise" then
			return fail("未知路由动作")
		end
		local forced_id: string? = nil
		local pinned = if type(request.forced) == "table" then request.forced[route.cluster_id] else nil
		if type(pinned) == "string" then forced_id = pinned end
		local item: any = { cluster_id = route.cluster_id, action = action, unit = unit }
		if route.resolve_hint ~= nil then
			if type(route.resolve_hint) ~= "string" then
				return fail("解决提示格式无效")
			end
			local hint = trim(route.resolve_hint)
			if #hint > MAX_HINT then
				return fail("解决提示过长")
			end
			item.resolve_hint = if hint == "" then nil else hint
		end
		local progress, progress_error = parse_progress(route.progress, unit, presented_ids(unit))
		if not progress then
			return fail(progress_error or "进展格式无效")
		end
		-- A real model call must answer every cluster: a canonical change or an
		-- explicit "unchanged". Silent omission would consume evidence unseen.
		if route.progress == nil and request.presented_mode ~= nil then
			return fail("聚类结果缺少进展判断，请重新聚类")
		end
		if action == "noise" and not forced_id and #progress > 0 then
			return fail("忽略路由不能记录进展")
		end
		if mode ~= "model" and #progress > 0 then
			return fail("本地路由不能记录进展")
		end
		item.progress = progress
		if forced_id then
			-- A human split/merge pins routing; the observer may still record a
			-- material change against that frozen target.
			local pin = find_topic(model, forced_id)
			if not pin then return fail("强制路由目标不存在") end
			if not cluster.allowed_topic(cfg, pin) then return fail("强制路由目标已不可用") end
			local pin_snapshot = request.snapshot and request.snapshot[forced_id]
			if not pin_snapshot then return fail("强制路由目标不在候选快照") end
			if (pin.context_epoch or 0) ~= pin_snapshot.context_epoch or pin.disposition ~= pin_snapshot.disposition then
				return fail("强制路由目标已变化")
			end
			item.action = "attach"
			item.topic_id = forced_id
			item.forced = true
			if action == "create" then
				-- Keep same-batch temp references valid while routing the evidence
				-- to the pinned topic.
				local temp = route.temp_id
				if type(temp) ~= "string" or not string.match(temp, "^[%w_%-]+$") then
					return fail("临时编号无效")
				end
				if created_decls[temp] or find_topic(model, temp) then
					return fail("临时编号重复")
				end
				created_decls[temp] = true
				alias_of[temp] = forced_id
			end
		elseif action == "noise" then
			if mode ~= "model" then
				return fail("本地路由不能忽略消息")
			end
			if route.topic_id ~= nil or route.temp_id ~= nil then
				return fail("忽略路由不能指定目标")
			end
		elseif action == "create" then
			local temp = route.temp_id
			if type(temp) ~= "string" or not string.match(temp, "^[%w_%-]+$") then
				return fail("临时编号无效")
			end
			if created_decls[temp] or find_topic(model, temp) then
				return fail("临时编号重复")
			end
			created_decls[temp] = true
			local title = if type(route.title) == "string" then trim(route.title) else ""
			if title == "" or #title > MAX_TITLE then
				return fail("标题无效")
			end
			local summary = route.summary_seed
			if summary ~= nil and type(summary) ~= "string" then
				return fail("摘要格式无效")
			end
			local entities = sanitize_entities(route.entities)
			if not entities then
				return fail("实体格式无效")
			end
			local unit_related_allowed, unit_related_strict = related_scope(request, route.cluster_id, allowed_related, strict_related)
			local related = related_topics(model, cfg, route.related_topic_ids, route.related_reason, unit_related_allowed, unit_related_strict)
			if not related then
				return fail("关联历史 Topic 无效")
			end
			item.temp_id = temp
			item.title = title
			item.summary = clip(if type(summary) == "string" then summary else "", MAX_SUMMARY)
			item.entities = entities
			item.related = related
		else
			local topic_id = route.topic_id
			local temp = route.temp_id
			if topic_id ~= nil and temp ~= nil then
				return fail("目标不唯一")
			end
			if topic_id == nil and temp == nil then
				return fail("缺少目标")
			end
			if temp ~= nil and type(temp) == "string" and alias_of[temp] ~= nil then
				-- A pinned cluster declared this temp; its evidence went to the pin.
				topic_id, temp = alias_of[temp], nil
			end
			if temp ~= nil then
				if type(temp) ~= "string" or not created_decls[temp] then
					return fail("引用了尚未创建的 Topic")
				end
				item.temp_id = temp
			else
				if type(topic_id) ~= "string" then
					return fail("目标格式无效")
				end
				local unit_allowed = allowed_set(request, route.cluster_id)
				if unit_allowed and not unit_allowed[topic_id] then
					return fail("目标不在该单元允许的候选集中")
				end
				local topic = find_topic(model, topic_id)
				if not topic then
					return fail("目标 Topic 不存在")
				end
				if cluster.protected(topic) then
					return fail("机器人 Topic 受保护")
				end
				if mode == "model" then
					if not cluster.allowed_topic(cfg, topic) then
						return fail("目标 Topic 已不可用")
					end
					local snapshot = request.snapshot and request.snapshot[topic_id]
					if not snapshot then
						return fail("目标不在候选快照")
					end
					if (topic.context_epoch or 0) ~= snapshot.context_epoch or topic.disposition ~= snapshot.disposition then
						return fail("目标 Topic 已变化")
					end
				else
					-- Local manual routes may target manual-evidence topics, but
					-- never a hidden one, and only the same chat/root chain.
					if topic.hidden == true then
						return fail("目标 Topic 已隐藏")
					end
					for _, bucket in topic.buckets or {} do
						if cluster.hidden(cfg, bucket.chat_id, bucket.chat_name) then
							return fail("目标 Topic 已隐藏")
						end
					end
					if not (topic.buckets and topic.buckets[unit.chat_id]) then
						return fail("拆分约束目标不匹配")
					end
				end
				item.topic_id = topic_id
			end
		end
		table.insert(planned, item)
	end
	for cluster_id in dispatched do
		if not covered[cluster_id] then
			return fail("聚类未分配")
		end
	end
	-- Build every new topic before changing the rest of shared state. A failed
	-- creation rolls back what it already inserted, so the batch stays atomic.
	local created: { [string]: any } = {}
	local created_ids: { string } = {}
	for _, route in planned do
		if route.action == "create" then
			local unit = route.unit
			local seed = {
				title = route.title, summary = route.summary, entities = route.entities,
				related_topics = route.related,
				buckets = { { chat_id = unit.chat_id, chat_name = unit.chat_name, chat_type = unit.chat_type, messages = unit.messages } },
			}
			local ok, topic = pcall(topic_lib.new, model, seed, now)
			if not ok or type(topic) ~= "table" then
				for _, id in created_ids do
					remove_topic(model, id)
				end
				return fail("创建 Topic 失败：" .. tostring(topic))
			end
			created[route.temp_id] = topic
			table.insert(created_ids, topic.id)
		end
	end
	local stars = star_ids(cfg)
	local result: any = { ok = true, created = {}, attached = {}, noise = 0, hints = 0 }
	-- Progress is committed once per topic after all of its evidence is in place,
	-- so a create plus same-batch attaches order as one chronological trail.
	local progress_targets: { [string]: any } = {}
	local progress_order: { string } = {}
	local function queue_progress(target: any, entries: any)
		if not target or type(entries) ~= "table" or #entries == 0 then return end
		local key = target.id
		local queued = progress_targets[key]
		if not queued then
			queued = { topic = target, entries = {} }
			progress_targets[key] = queued
			table.insert(progress_order, key)
		end
		for _, entry in entries do table.insert(queued.entries, entry) end
	end
	for _, route in planned do
		local unit = route.unit
		local target: any = nil
		if route.action == "create" then
			target = created[route.temp_id]
			table.insert(result.created, target.id)
		elseif route.action == "attach" then
			target = if route.temp_id then created[route.temp_id] else find_topic(model, route.topic_id)
			if not target then
				for _, id in created_ids do
					remove_topic(model, id)
				end
				return fail("目标 Topic 不存在")
			end
			for _, message in unit.messages do
				local raw: any = table.clone(message)
				raw.chat_id, raw.chat_name, raw.chat_type = unit.chat_id, unit.chat_name, unit.chat_type
				topic_lib.add_message(target, raw, {
					trigger = message.mention == true, now = now, starred = stars[message.sender_id] == true,
				})
			end
			table.insert(result.attached, target.id)
		else
			model.noise_receipts = model.noise_receipts or {}
			for _, message in unit.messages do
				model.noise_receipts[message.id] = message.time
			end
			result.noise += #unit.message_ids
		end
		if target then
			if route.resolve_hint and target.disposition ~= "muted" then
				target.resolution_hint = route.resolve_hint
				result.hints += 1
			end
			queue_progress(target, route.progress)
			if mode == "local" then
				model.split_constraints = model.split_constraints or { pairs = {}, thread_route_overrides = {} }
				model.split_constraints.thread_route_overrides = model.split_constraints.thread_route_overrides or {}
				model.split_constraints.thread_route_overrides[unit.chat_id .. ":" .. unit.root_id] = target.id
			end
		end
		model.pending_clusters[unit.cluster_id] = nil
	end
	-- Every cited source message now lives in its topic. Commit each trail in one
	-- assignment; commit_progress itself never rewrites an accepted entry.
	for _, key in progress_order do
		local queued = progress_targets[key]
		topic_lib.commit_progress(queued.topic, queued.entries)
	end
	return result
end

local MAX_CONTENT_FAILURES = 3
local READONLY_CONTEXT_LIMIT = 3

-- Classifies a Topicizer error into `auth`, `service` (transport/timeout/429/5xx)
-- or `content` (unparseable/schema/citation). Only content failures may split a
-- batch or count toward single-unit quarantine.
function cluster.classify_error(err: any, explicit_kind: string?): "auth" | "service" | "content"
	if explicit_kind == "auth" or explicit_kind == "service" or explicit_kind == "content" then
		return explicit_kind
	end
	local msg = string.lower(tostring(err or ""))
	if string.find(msg, "401", 1, true) or string.find(msg, "403", 1, true)
		or string.find(msg, "unauthorized", 1, true) or string.find(msg, "api key", 1, true)
		or string.find(msg, "认证", 1, true) or string.find(msg, "凭证", 1, true) then
		return "auth"
	end
	if string.find(msg, "429", 1, true) or string.find(msg, "rate limit", 1, true)
		or string.match(msg, "%f[%d]5%d%d%f[%D]") ~= nil
		or string.find(msg, "timeout", 1, true) or string.find(msg, "timed out", 1, true)
		or string.find(msg, "超时", 1, true) or string.find(msg, "econn", 1, true)
		or string.find(msg, "network", 1, true) or string.find(msg, "网络", 1, true) then
		return "service"
	end
	return "content"
end

-- Helper: checks whether current pending messages still match the frozen prefix.
-- Returns: status ("exact" | "prefix" | "stale"), trailing_messages
local function check_frozen_prefix(unit: any, current_cluster: any, frozen_key: string): (string, { any }?)
	if type(current_cluster) ~= "table" or type(current_cluster.messages) ~= "table" then
		return "stale", nil
	end
	local current_units = chunker.units({ [unit.cluster_id] = current_cluster })
	local current_unit = current_units[1]
	if not current_unit then
		return "stale", nil
	end
	local current_messages = current_unit.messages
	local frozen_count = #unit.messages
	if #current_messages < frozen_count then
		return "stale", nil
	end
	local prefix: { any } = {}
	for i = 1, frozen_count do
		table.insert(prefix, current_messages[i])
	end
	if chunker.frozen_key(prefix) ~= frozen_key then
		return "stale", nil
	end
	if #current_messages == frozen_count then
		return "exact", nil
	end
	local trailing: { any } = {}
	for i = frozen_count + 1, #current_messages do
		table.insert(trailing, current_messages[i])
	end
	return "prefix", trailing
end

-- Preserve the original plan for every still-authorized, unedited prefix.
-- An expired unit stays pending for a later normal plan; it is not a failed
-- model attempt. Never re-recall candidates or splice new replies into a retry.
function cluster.retry_batch(model: any, batch: any): any
	if batch.me ~= model.me then return nil end
	local revoked: { [string]: boolean }? = nil
	for id, frozen in batch.snapshot do
		local target = find_topic(model, id)
		if not target or not cluster.allowed_topic(model.cfg, target)
			or (target.context_epoch or 0) ~= frozen.context_epoch or target.disposition ~= frozen.disposition then
			revoked = revoked or {}
			revoked[id] = true
		end
	end
	local retry = table.clone(batch)
	local function eligible(unit: any): boolean
		local cid = unit.cluster_id
		if revoked then
			for id in batch.allowed_by_unit[cid] do
				if revoked[id] then return false end
			end
		end
		local source = model.pending_clusters[cid]
		return source ~= nil and source.chat_id == unit.chat_id and source.pinned_topic_id == unit.pinned_topic_id
			and source.correction_id == unit.correction_id
			and not cluster.hidden(model.cfg, source.chat_id, source.chat_name) and not cluster.manual(model.cfg, source.chat_id)
			and check_frozen_prefix(unit, source, batch.frozen_keys[cid]) ~= "stale"
	end
	for i, unit in batch.units do
		if not eligible(unit) then
			if retry.units == batch.units then
				retry.units = table.move(batch.units, 1, i - 1, 1, {})
				retry.allowed_by_unit = table.clone(batch.allowed_by_unit)
				retry.frozen_keys = table.clone(batch.frozen_keys)
				retry.forced = table.clone(batch.forced)
			end
			local cid = unit.cluster_id
			retry.allowed_by_unit[cid], retry.frozen_keys[cid], retry.forced[cid] = nil, nil, nil
		elseif retry.units ~= batch.units then
			table.insert(retry.units, unit)
		end
	end
	if #retry.units == 0 then return nil end
	if revoked then
		-- Descriptive cards and constraint reasons are shared prompt text. Do
		-- not disclose a revoked candidate even to units that cannot cite it.
		retry.snapshot = table.clone(batch.snapshot)
		for id in revoked do retry.snapshot[id] = nil end
		for _, pool in {"active", "settled"} do
			retry[pool] = {}
			for _, card in batch[pool] do
				if not revoked[card.id] then table.insert(retry[pool], card) end
			end
		end
		retry.constraints = {pairs = {}}
		for _, pair in batch.constraints.pairs do
			if not revoked[pair.a] and not revoked[pair.b] then table.insert(retry.constraints.pairs, pair) end
		end
	end
	return retry
end

local function trailing_context(messages: { any }): { any }
	local out: { any } = {}
	local from = math.max(1, #messages - READONLY_CONTEXT_LIMIT + 1)
	for i = from, #messages do
		table.insert(out, table.clone(messages[i]))
	end
	return out
end

local function record_single_unit_failure(model: any, unit: any, frozen_key: string, reason: string, now: number): any?
	-- A failed answer is not a verdict on an edited input or new replies. Drop
	-- any stale marker so a changed input starts from a clean slate.
	local current = model.pending_clusters and model.pending_clusters[unit.cluster_id]
	if check_frozen_prefix(unit, current, frozen_key) ~= "exact" then
		if model.unit_failures then model.unit_failures[unit.cluster_id] = nil end
		return nil
	end
	model.unit_failures = model.unit_failures or {}
	local prev = model.unit_failures[unit.cluster_id]
	local count = if prev and prev.frozen_key == frozen_key then (prev.count or 0) + 1 else 1
	if count >= MAX_CONTENT_FAILURES then
		model.unit_failures[unit.cluster_id] = nil
		model.quarantined = model.quarantined or {}
		local stored_cluster = current
		local entry = {
			id = unit.cluster_id,
			unit = stored_cluster,
			reason = reason,
			failures = count,
			failed_at = now,
			frozen_key = frozen_key,
			topic_id = unit.pinned_topic_id,
		}
		model.quarantined[unit.cluster_id] = entry
		if model.pending_clusters then
			model.pending_clusters[unit.cluster_id] = nil
		end
		return entry
	end
	model.unit_failures[unit.cluster_id] = { frozen_key = frozen_key, count = count, reason = reason }
	return nil
end

-- A content failure in a multi-unit answer is not yet a verdict: the model was
-- not asked about that unit in isolation, so the attempt must not consume its
-- failure budget. Record a durable zero-count marker instead; the next plan
-- sends exactly that unit alone, and only that independent attempt increments.
-- An existing count for the same frozen input is preserved; a changed input
-- starts over. Sibling success never clears another unit's marker.
local function mark_solo_retry(model: any, unit: any, frozen_key: string, reason: string): boolean
	local current = model.pending_clusters and model.pending_clusters[unit.cluster_id]
	if check_frozen_prefix(unit, current, frozen_key) ~= "exact" then return false end
	model.unit_failures = model.unit_failures or {}
	local prev = model.unit_failures[unit.cluster_id]
	local count = if prev and prev.frozen_key == frozen_key then (prev.count or 0) else 0
	model.unit_failures[unit.cluster_id] = { frozen_key = frozen_key, count = count, reason = reason }
	return true
end

-- Per-unit partial commit for P0 observation:
-- 1. Unrelated valid units commit even when another unit fails validation.
-- 2. Hot-thread growth with an intact frozen prefix commits the prefix and
--    leaves new replies as a successor unit with up to 3 read-only context msgs.
-- 3. `temp_id` creators commit first; creator failure only blocks dependents
--    (dependents do not accumulate content errors for a creator's failure).
-- 4. A multi-unit content error only marks the unit for a solo retry (count 0).
--    Only an independent single-unit attempt on the same frozen input counts,
--    and 3 such failures quarantine it.
-- 5. Dormant/observation-stopped topics can be revived with their original ID.
function cluster.apply_partial(model: any, request: any, routes: any, opts: any): any
	if type(model) ~= "table" or type(request) ~= "table" then
		return fail("输入无效")
	end
	local options = opts or {}
	local cfg = options.cfg or request.cfg or model.cfg or {}
	local now: number = if type(options.now) == "number" then options.now
		elseif type(cfg) == "table" and type(cfg.now) == "number" then cfg.now else os.time()
	local mode = options.mode or "model"
	if (model.cluster_gen or 0) ~= request.gen then
		return fail("聚类代号已变化")
	end
	local dispatched: { [string]: any } = {}
	local frozen_keys: { [string]: string } = {}
	local unit_count = 0
	for _, unit in request.units or {} do
		if type(unit) ~= "table" or type(unit.cluster_id) ~= "string" then
			return fail("聚类输入无效")
		end
		if dispatched[unit.cluster_id] then
			return fail("聚类输入重复")
		end
		dispatched[unit.cluster_id] = unit
		frozen_keys[unit.cluster_id] = (request.frozen_keys and request.frozen_keys[unit.cluster_id])
			or chunker.frozen_key(unit.messages or {})
		unit_count += 1
	end
	if unit_count == 0 then
		return fail("空批次")
	end
	if type(routes) ~= "table" then
		return fail("路由格式无效")
	end

	local snapshot = if type(request.snapshot) == "table" then request.snapshot else {}
	local forced = if type(request.forced) == "table" then request.forced else {}
	local allowed_related, strict_related = related_allowed(request)
	local presented_mode = request.presented_mode

	local failed: { [string]: { reason: string, kind: string } } = {}
	local route_by_id: { [string]: any } = {}
	local route_order: { string } = {}
	local duplicate_ids: { [string]: boolean } = {}
	for _, route in routes do
		if type(route) == "table" and type(route.cluster_id) == "string" and dispatched[route.cluster_id] then
			if route_by_id[route.cluster_id] then
				duplicate_ids[route.cluster_id] = true
			else
				route_by_id[route.cluster_id] = route
				table.insert(route_order, route.cluster_id)
			end
		end
	end

	-- Phase 1: Validate each unit's freshness and route independently.
	local unit_state: { [string]: { status: string, trailing: { any }? } } = {}
	local valid_plans: { [string]: any } = {}
	local temp_creators: { [string]: string } = {} -- temp_id -> cluster_id
	local dup_temps: { [string]: boolean } = {}
	local seen_order: { [string]: number } = {}

	for idx, cid in route_order do
		seen_order[cid] = idx
	end

	for cid, unit in dispatched do
		local pending_cluster = model.pending_clusters and model.pending_clusters[cid]
		if cluster.hidden(cfg, unit.chat_id, unit.chat_name) then
			failed[cid] = { reason = "会话已被隐藏", kind = "stale" }
			continue
		end
		if mode == "model" and cluster.manual(cfg, unit.chat_id) then
			failed[cid] = { reason = "会话不交给模型", kind = "stale" }
			continue
		end
		local fstatus, trailing = check_frozen_prefix(unit, pending_cluster, frozen_keys[cid])
		if fstatus == "stale" then
			failed[cid] = { reason = "冻结消息已变化", kind = "stale" }
			continue
		end
		unit_state[cid] = { status = fstatus, trailing = trailing }
		if duplicate_ids[cid] then
			failed[cid] = { reason = "聚类被分配多次", kind = "content" }
			continue
		end
		local route = route_by_id[cid]
		if not route then
			failed[cid] = { reason = "聚类未分配", kind = "content" }
			continue
		end
		local action = route.action
		if action ~= "attach" and action ~= "create" and action ~= "noise" then
			failed[cid] = { reason = "未知路由动作", kind = "content" }
			continue
		end
		local forced_id = forced[cid]
		local presented: { [string]: boolean }? = nil
		if mode == "model" and presented_mode ~= nil then
			presented = {}
			for _, message in prompt_messages(unit, presented_mode == "compact") do
				(presented :: { [string]: boolean })[message.id] = true
			end
		end
		local progress, progress_error = parse_progress(route.progress, unit, presented)
		if not progress then
			failed[cid] = { reason = progress_error or "进展格式无效", kind = "content" }
			continue
		end
		if mode == "model" and presented_mode ~= nil and route.progress == nil then
			failed[cid] = { reason = "聚类结果缺少进展判断", kind = "content" }
			continue
		end
		if action == "noise" and not forced_id and #progress > 0 then
			failed[cid] = { reason = "忽略路由不能记录进展", kind = "content" }
			continue
		end
		if mode == "local" and #progress > 0 then
			failed[cid] = { reason = "本地路由不能记录进展", kind = "content" }
			continue
		end

		local item: any = { unit = unit, action = action, progress = progress, cid = cid,
			explicit_unchanged = route.progress == "unchanged",
			category = parse_category(route.category) }
		-- Forced / locked-target validation (corrections or pinned threads).
		if forced_id then
			local pin = find_topic(model, forced_id)
			local pin_ok = pin ~= nil and (is_active(pin) or (unit.correction_id ~= nil and is_revivable(pin)))
			if not pin or not pin_ok or not cluster.allowed_topic(cfg, pin) then
				failed[cid] = { reason = "强制路由目标已不可用", kind = "stale" }
				continue
			end
			local pin_snap = snapshot[forced_id]
			if not pin_snap or (pin.context_epoch or 0) ~= (pin_snap.context_epoch or 0) or pin.disposition ~= pin_snap.disposition then
				failed[cid] = { reason = "强制路由目标已变化", kind = "stale" }
				continue
			end
			if unit.correction_id ~= nil then
				-- Manual correction re-eval: MUST attach to forced_id, never noise/create/other.
				if action ~= "attach" or route.topic_id ~= forced_id then
					failed[cid] = { reason = "人工纠正重评不能改变目标或判为忽略", kind = "content" }
					continue
				end
				-- A second correction supersedes the first. Its receipt is no longer
				-- pending and the target's pending map no longer names it, so a late
				-- batch for the old correction must not append progress or a mark.
				local rec = nil
				for _, entry in model.corrections or {} do
					if entry.id == unit.correction_id then rec = entry; break end
				end
				if not rec or rec.reeval_status ~= "pending" or rec.target_topic_id ~= forced_id
					or not pin.pending_reeval or pin.pending_reeval[unit.correction_id] == nil then
					failed[cid] = { reason = "纠正已失效或目标已改变", kind = "stale" }
					continue
				end
			end
			item.action = "attach"
			item.topic_id = forced_id
		elseif action == "noise" then
			if mode == "local" then
				failed[cid] = { reason = "本地路由不能忽略消息", kind = "content" }
				continue
			end
			if route.topic_id ~= nil or route.temp_id ~= nil then
				failed[cid] = { reason = "忽略路由不能指定目标", kind = "content" }
				continue
			end
		elseif action == "create" then
			local temp_id = route.temp_id
			if type(temp_id) ~= "string" or temp_id == "" or not string.match(temp_id, "^[%w_%-]+$") or find_topic(model, temp_id) then
				failed[cid] = { reason = "临时编号无效", kind = "content" }
				continue
			end
			if temp_creators[temp_id] then
				dup_temps[temp_id] = true
				failed[cid] = { reason = "临时编号重复", kind = "content" }
				local owner = temp_creators[temp_id]
				failed[owner] = { reason = "临时编号重复", kind = "content" }
				valid_plans[owner] = nil
				continue
			end
			-- Register creator before validating title/entities so dependents see
			-- a failed creator as `blocked` rather than an unknown temp_id error.
			temp_creators[temp_id] = cid
			local title = if type(route.title) == "string" then trim(route.title) else ""
			if title == "" or #title > MAX_TITLE then
				failed[cid] = { reason = "标题无效", kind = "content" }
				continue
			end
			local entities = sanitize_entities(route.entities)
			if not entities then
				failed[cid] = { reason = "实体格式无效", kind = "content" }
				continue
			end
			local unit_related_allowed, unit_related_strict = related_scope(request, cid, allowed_related, strict_related)
			local related = related_topics(model, cfg, route.related_topic_ids, route.related_reason, unit_related_allowed, unit_related_strict)
			if not related then
				failed[cid] = { reason = "关联历史 Topic 无效", kind = "content" }
				continue
			end
			item.temp_id = temp_id
			item.title = title
			item.summary = clip(if type(route.summary_seed) == "string" then route.summary_seed else "", MAX_SUMMARY)
			item.entities = entities
			item.related = related
		elseif action == "attach" then
			if route.topic_id ~= nil and route.temp_id ~= nil then
				failed[cid] = { reason = "目标不唯一", kind = "content" }
				continue
			end
			if route.topic_id == nil and route.temp_id == nil then
				failed[cid] = { reason = "缺少目标", kind = "content" }
				continue
			end
			if route.temp_id ~= nil then
				item.temp_id = route.temp_id
			else
				local topic_id = route.topic_id
				if type(topic_id) ~= "string" then
					failed[cid] = { reason = "目标格式无效", kind = "content" }
					continue
				end
				-- Per-unit allowed_topic_ids guard frozen with the batch. An empty
				-- set denies attaches; a foreign exclusive candidate is rejected.
				local allowed_unit = allowed_set(request, cid)
				if allowed_unit and not allowed_unit[topic_id] then
					failed[cid] = { reason = "目标不在该单元允许的候选集中", kind = "content" }
					continue
				end
				local target_topic = find_topic(model, topic_id)
				if not target_topic then
					failed[cid] = { reason = "目标 Topic 不存在", kind = if snapshot[topic_id] then "stale" else "content" }
					continue
				end
				if cluster.protected(target_topic) then
					failed[cid] = { reason = "机器人 Topic 受保护", kind = "content" }
					continue
				end
				if mode == "model" then
					if not cluster.allowed_topic(cfg, target_topic) or (not is_active(target_topic) and not is_revivable(target_topic)) then
						failed[cid] = { reason = "目标 Topic 已不可用", kind = "stale" }
						continue
					end
					local frozen_snap = snapshot[topic_id]
					if not frozen_snap then
						failed[cid] = { reason = "目标不在候选快照", kind = "content" }
						continue
					end
					if (target_topic.context_epoch or 0) ~= (frozen_snap.context_epoch or 0)
						or target_topic.disposition ~= frozen_snap.disposition then
						failed[cid] = { reason = "目标 Topic 已变化", kind = "stale" }
						continue
					end
				end
				item.topic_id = topic_id
			end
		end
		valid_plans[cid] = item
	end

	-- Phase 2: Resolve temp_id dependencies. Creators must precede dependents;
	-- creator failures block dependents without counting as dependent content errors.
	local blocked: { [string]: string } = {}
	for cid, item in valid_plans do
		if item.action == "attach" and item.temp_id ~= nil then
			local tid = item.temp_id
			if type(tid) ~= "string" or dup_temps[tid] then
				failed[cid] = { reason = "临时目标无效", kind = "content" }
				valid_plans[cid] = nil
			else
				local creator_cid = temp_creators[tid]
				if not creator_cid then
					failed[cid] = { reason = "引用了未知临时 Topic", kind = "content" }
					valid_plans[cid] = nil
				elseif not valid_plans[creator_cid] then
					-- Creator failed: block dependent without penalizing it.
					blocked[cid] = "创建者失败"
					valid_plans[cid] = nil
				elseif (seen_order[creator_cid] or 0) >= (seen_order[cid] or 0) then
					failed[cid] = { reason = "引用了尚未创建的 Topic", kind = "content" }
					valid_plans[cid] = nil
				end
			end
		end
	end

	-- Phase 3: Commit valid creators first, then valid attaches & noise.
	local created_map: { [string]: any } = {}
	local stars = star_ids(cfg)
	local result: any = {
		ok = false,
		committed = {},
		failed = {},
		blocked = blocked,
		quarantined = {},
		recorded = {},
		created = {},
		attached = {},
		noise = 0,
		noise_items = {},
		hints = 0,
	}
	local progress_targets: { [string]: any } = {}
	local progress_order: { string } = {}
	local function queue_progress(target: any, entries: any)
		if not target or type(entries) ~= "table" or #entries == 0 then return end
		local key = target.id
		local queued = progress_targets[key]
		if not queued then
			queued = { topic = target, entries = {} }
			progress_targets[key] = queued
			table.insert(progress_order, key)
		end
		for _, entry in entries do table.insert(queued.entries, entry) end
	end

	local function finalize_pending(cid: string, unit: any, target_id: string?)
		local state = unit_state[cid]
		if model.unit_failures then
			model.unit_failures[cid] = nil
		end
		if state and state.status == "prefix" and state.trailing and #state.trailing > 0 then
			-- Keep successor replies in pending_clusters with trailing read-only context.
			local prev_cluster = model.pending_clusters[cid]
			local trailing_msgs = state.trailing
			local mention = false
			for _, msg in trailing_msgs do
				if msg.mention then mention = true end
			end
			model.pending_clusters[cid] = {
				cluster_id = cid,
				chat_id = unit.chat_id,
				chat_name = unit.chat_name,
				chat_type = unit.chat_type,
				messages = trailing_msgs,
				entities = if prev_cluster and prev_cluster.entities then table.clone(prev_cluster.entities) else {},
				root_id = unit.root_id,
				mention = mention,
				generation = if prev_cluster then (prev_cluster.generation or 0) + 1 else 1,
				readonly_context = trailing_context(unit.messages),
				pinned_topic_id = target_id, -- nil when prefix was noise!
			}
		else
			model.pending_clusters[cid] = nil
		end
	end

	local function mark_correction_done(unit: any, target: any)
		if not unit.correction_id then return end
		for _, rec in model.corrections or {} do
			if rec.id == unit.correction_id and rec.reeval_status == "pending" and rec.target_topic_id == target.id then
				rec.reeval_status = "done"
				rec.reeval_error = nil
				break
			end
		end
		if target and target.pending_reeval and target.pending_reeval[unit.correction_id] ~= nil then
			target.pending_reeval[unit.correction_id] = nil
			if next(target.pending_reeval) == nil then
				target.pending_reeval = nil
			end
		end
	end

	-- Only a route that explicitly said "unchanged" leaves a durable checked
	-- marker. Absence of a progress citation is never treated as a verdict.
	local function mark_checked(target: any, unit: any, at: number)
		local list = target.checked or {}
		target.checked = list
		local known: { [string]: boolean } = {}
		for _, entry in list do known[entry.id] = true end
		for _, message in unit.messages do
			if message.id and not known[message.id] then
				known[message.id] = true
				table.insert(list, {
					id = message.id,
					chat_id = unit.chat_id,
					chat_name = unit.chat_name,
					time = message.time,
					link = message.link,
					sender_name = message.sender_name,
					judged_at = at,
				})
			end
		end
		while #list > 200 do table.remove(list, 1) end
	end

	local function clear_checked(target: any, unit: any)
		if not target.checked then return end
		local drop: { [string]: boolean } = {}
		for _, message in unit.messages do
			if message.id then drop[message.id] = true end
		end
		local kept: { any } = {}
		for _, entry in target.checked do
			if not drop[entry.id] then table.insert(kept, entry) end
		end
		target.checked = if #kept > 0 then kept else nil
	end

	-- 3a. Creators
	for _, cid in route_order do
		local item = valid_plans[cid]
		if item and item.action == "create" then
			local unit = item.unit
			local seed = {
				title = item.title, summary = item.summary, entities = item.entities,
				category = item.category,
				related_topics = item.related,
				buckets = { { chat_id = unit.chat_id, chat_name = unit.chat_name, chat_type = unit.chat_type, messages = unit.messages } },
			}
			local ok_new, new_topic = pcall(topic_lib.new, model, seed, now)
			if not ok_new or type(new_topic) ~= "table" then
				failed[cid] = { reason = "创建 Topic 失败：" .. tostring(new_topic), kind = "content" }
				valid_plans[cid] = nil
			else
				created_map[item.temp_id] = new_topic
				table.insert(result.created, new_topic.id)
				table.insert(result.committed, cid)
				queue_progress(new_topic, item.progress)
				-- A create with an explicit `unchanged` leaves the same durable
				-- checked marker an attach does; a material change records none.
				if item.explicit_unchanged and #item.progress == 0 then
					mark_checked(new_topic, unit, now)
				end
				finalize_pending(cid, unit, new_topic.id)
			end
		end
	end

	-- 3b. Attaches & noise
	for _, cid in route_order do
		local item = valid_plans[cid]
		if item and item.action ~= "create" then
			local unit = item.unit
			if item.action == "attach" then
				local target = if item.temp_id then created_map[item.temp_id] else find_topic(model, item.topic_id)
				if not target then
					if item.temp_id then
						blocked[cid] = "创建者失败"
					else
						failed[cid] = { reason = "目标 Topic 不存在", kind = "stale" }
					end
					continue
				end
				if is_revivable(target) then
					topic_lib.revive(target)
				end
				if item.category ~= nil then
					target.category = item.category
				end
				for _, message in unit.messages do
					local raw: any = table.clone(message)
					raw.chat_id, raw.chat_name, raw.chat_type = unit.chat_id, unit.chat_name, unit.chat_type
					topic_lib.add_message(target, raw, {
						trigger = message.mention == true, now = now, starred = stars[message.sender_id] == true,
					})
				end
				table.insert(result.attached, target.id)
				table.insert(result.committed, cid)
				queue_progress(target, item.progress)
				if item.explicit_unchanged and #item.progress == 0 then
					mark_checked(target, unit, now)
				elseif #item.progress > 0 then
					clear_checked(target, unit)
				end
				mark_correction_done(unit, target)
				if mode == "local" then
					model.split_constraints = model.split_constraints or { pairs = {}, thread_route_overrides = {} }
					model.split_constraints.thread_route_overrides = model.split_constraints.thread_route_overrides or {}
					model.split_constraints.thread_route_overrides[unit.chat_id .. ":" .. unit.root_id] = target.id
				end
				finalize_pending(cid, unit, target.id)
			else
				-- noise
				model.noise_receipts = model.noise_receipts or {}
				for _, message in unit.messages do
					local receipt = {
						id = message.id,
						chat_id = unit.chat_id,
						chat_name = unit.chat_name,
						chat_type = unit.chat_type,
						time = message.time,
						judged_at = now,
						link = message.link,
						sender_name = message.sender_name,
					}
					model.noise_receipts[message.id] = receipt
					table.insert(result.noise_items, { receipt = receipt, message = message })
				end
				result.noise += #unit.message_ids
				table.insert(result.committed, cid)
				finalize_pending(cid, unit, nil)
			end
		end
	end

	for _, key in progress_order do
		local queued = progress_targets[key]
		topic_lib.commit_progress(queued.topic, queued.entries)
	end

	-- Phase 4: Record failures. A content failure only consumes the failure
	-- budget on an independent attempt (the model physically received exactly
	-- this one unit). In a multi-unit answer it merely marks the unit for a solo
	-- retry, so unrelated successes can keep committing while the poison unit is
	-- isolated on its own input. Blocked dependents are never in `failed`.
	local first_reason: string? = nil
	for cid, info in failed do
		result.failed[cid] = info
		if not first_reason then first_reason = info.reason end
		if info.kind == "content" then
			if unit_count > 1 then
				if mark_solo_retry(model, dispatched[cid], frozen_keys[cid], info.reason) then
					table.insert(result.recorded, cid)
				end
			else
				local q = record_single_unit_failure(model, dispatched[cid], frozen_keys[cid], info.reason, now)
				if q then
					table.insert(result.quarantined, q)
				elseif model.unit_failures and model.unit_failures[cid] then
					table.insert(result.recorded, cid)
				end
			end
		end
	end

	result.ok = #result.committed > 0
	if not result.ok then
		result.reason = first_reason or "本批没有可提交的路由"
	end
	return result
end

-- Structural parse of the Topicizer JSON. Target/state validation stays in
-- apply; this rejects malformed shapes before a batch is dispatched.
function cluster.parse_routes(payload: any): ({ any }?, string?)
	if type(payload) ~= "table" then
		return nil, "聚类返回不是 JSON 对象。"
	end
	local routes = payload.routes
	if type(routes) ~= "table" then
		return nil, "聚类返回缺少 routes 数组。"
	end
	local seen: { [string]: boolean } = {}
	for index, route in routes do
		if type(route) ~= "table" then
			return nil, "第 " .. tostring(index) .. " 条路由不是对象。"
		end
		local id = route.cluster_id
		if type(id) ~= "string" or id == "" then
			return nil, "第 " .. tostring(index) .. " 条路由缺少 cluster_id。"
		end
		if seen[id] then
			return nil, "聚类 " .. id .. " 被分配了多次。"
		end
		seen[id] = true
		local action = route.action
		if action ~= "attach" and action ~= "create" and action ~= "noise" then
			return nil, "聚类 " .. id .. " 的动作无效。"
		end
		if action == "create" then
			if type(route.temp_id) ~= "string" or route.temp_id == ""
				or not string.match(route.temp_id, "^[%w_%-]+$") then
				return nil, "聚类 " .. id .. " 的临时编号无效。"
			end
			if type(route.title) ~= "string" or not string.find(route.title, "%S") then
				return nil, "聚类 " .. id .. " 缺少标题。"
			end
		elseif action == "attach" then
			if route.topic_id == nil and route.temp_id == nil then
				return nil, "聚类 " .. id .. " 缺少目标。"
			end
			if type(route.topic_id) ~= "string" and type(route.temp_id) ~= "string" then
				return nil, "聚类 " .. id .. " 的目标无效。"
			end
		end
		-- Every routed cluster must answer explicitly: a canonical change or
		-- "unchanged". Silence would consume evidence without observing it.
		if route.progress == nil then
			return nil, "聚类 " .. id .. " 缺少进展判断（progress 或 \"unchanged\"）。"
		end
		if route.progress ~= "unchanged" and type(route.progress) ~= "table" then
			return nil, "聚类 " .. id .. " 的进展格式无效。"
		end
	end
	return routes, nil
end

-- Drops pending clusters whose chat became hidden, and overrides pointing at
-- topics that no longer exist. Returns how many pending clusters were removed.
function cluster.purge(model: any, cfg: any): number
	local removed = 0
	local pending = model.pending_clusters or {}
	for cluster_id, value in pending do
		if cluster.hidden(cfg, value.chat_id, value.chat_name) then
			pending[cluster_id] = nil
			removed += 1
		end
	end
	local constraints = model.split_constraints
	if type(constraints) == "table" and type(constraints.thread_route_overrides) == "table" then
		for key, topic_id in constraints.thread_route_overrides do
			if not find_topic(model, topic_id) then
				constraints.thread_route_overrides[key] = nil
			end
		end
	end
	return removed
end

-- Removes clusters a plan reported as hidden, without touching topic evidence.
function cluster.discard(model: any, cluster_ids: { string }): number
	local removed = 0
	for _, id in cluster_ids do
		if (model.pending_clusters or {})[id] then
			model.pending_clusters[id] = nil
			removed += 1
		end
	end
	return removed
end

-- Noise receipts and the seen ledger share this GC owner.
function cluster.prune(model: any, now: number, lookback_days: number)
	local days = math.max(0, lookback_days)
	local floor = now - days * 86400
	local receipts = model.noise_receipts or {}
	local count = 0
	for _ in receipts do count += 1 end
	if count > MAX_NOISE_RECEIPTS then
		local expired: { { id: string, at: number } } = {}
		for id, value in receipts do
			local raw_time = if type(value) == "table" then value.time else value
			local at = epoch(raw_time) or 0
			if at < floor then table.insert(expired, { id = id, at = at }) end
		end
		table.sort(expired, function(a: any, b: any): boolean
			return if a.at == b.at then a.id < b.id else a.at < b.at
		end)
		-- Keep at least receipts still inside lookback_days so search supplements
		-- do not re-ingest recently ignored messages.
		for index = 1, math.min(count - MAX_NOISE_RECEIPTS, #expired) do
			receipts[expired[index].id] = nil
		end
	end
	-- Seen ledger: evict only when the chat has a complete committed boundary and
	-- the message has passed both that boundary's one-second overlap and the
	-- configured search lookback. Unknown or unparseable values are kept.
	local seen = model.seen_message_ids or {}
	local watermarks = model.chat_watermarks or {}
	for id, entry in seen do
		if type(entry) ~= "table" then
			seen[id] = nil
		else
			local boundary = type(entry.chat_id) == "string" and watermarks[entry.chat_id] or nil
			local boundary_at = if type(boundary) == "string" then time.parse_iso(boundary) else nil
			local at = if type(entry.time) == "string" then time.parse(entry.time) else nil
			if boundary_at and at and at < boundary_at - 1 and at < now - days * 86400 then
				seen[id] = nil
			end
		end
	end
end

cluster.epoch = epoch
cluster.clip = clip
cluster.units = chunker.units
cluster.MAX_NOISE_RECEIPTS = MAX_NOISE_RECEIPTS
cluster.MAX_CONTENT_FAILURES = MAX_CONTENT_FAILURES
cluster.record_single_unit_failure = record_single_unit_failure

return cluster
