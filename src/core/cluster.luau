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

local function is_active(topic: any): boolean
	local disposition = topic.disposition
	return disposition == nil or ACTIVE[disposition] == true
end

local function is_settled(topic: any): boolean
	return topic.disposition == "archived" or topic.disposition == "replied"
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
		status = topic.disposition or "pending",
		title = topic.title or "",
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

local function take_ranked(list: { any }, limit: number): { any }
	local strong, weak = {}, {}
	for _, item in list do
		if item.score > 0 then
			table.insert(strong, item)
		else
			table.insert(weak, item)
		end
	end
	local function order(a: any, b: any): boolean
		if a.score ~= b.score then
			return a.score > b.score
		end
		if a.recency ~= b.recency then
			return a.recency > b.recency
		end
		return a.id < b.id
	end
	local function recent(a: any, b: any): boolean
		if a.recency ~= b.recency then
			return a.recency > b.recency
		end
		return a.id < b.id
	end
	table.sort(strong, order)
	table.sort(weak, recent)
	local out = {}
	for _, item in strong do
		if #out >= limit then
			return out
		end
		table.insert(out, item)
	end
	for _, item in weak do
		if #out >= limit then
			return out
		end
		table.insert(out, item)
	end
	return out
end

-- Bounded candidates for one batch: strong links first, recent topics fill the
-- rest, settled topics only within the configured history window. Returns the
-- snapshot the router must still match when its answer comes back.
function cluster.recall(model: any, units: { any }, cfg: any): any
	local chats: { [string]: boolean }, entities: { [string]: boolean }, participants: { [string]: boolean } = {}, {}, {}
	for _, unit in units or {} do
		chats[unit.chat_id] = true
		for _, entity in unit.entities or {} do
			entities[string.lower(tostring(entity))] = true
		end
		for _, id in unit.participant_ids or {} do
			participants[tostring(id)] = true
		end
	end
	local settings = if type(cfg) == "table" and type(cfg.settings) == "table" then cfg.settings else {}
	local history_days = tonumber(settings.topic_history_days) or 14
	local now = (type(cfg) == "table" and type(cfg.now) == "number") and cfg.now or os.time()
	local cutoff = now - history_days * 86400
	local active, settled = {}, {}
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
				local score = 0
				for chat_id in topic.buckets or {} do
					if chats[chat_id] then
						score += 1000
						break
					end
				end
				local hits = 0
				for _, entity in (if type(topic.signals) == "table" and type(topic.signals.entities) == "table" then topic.signals.entities else {}) do
					if entities[string.lower(tostring(entity))] then
						hits += 1
					end
				end
				score += math.min(hits, 5) * 100
				hits = 0
				for _, id in (if type(topic.signals) == "table" and type(topic.signals.participant_ids) == "table" then topic.signals.participant_ids else {}) do
					if participants[tostring(id)] then
						hits += 1
					end
				end
				score += math.min(hits, 5) * 25
				local item = { id = topic.id, score = score, recency = recency(topic), topic = topic }
				if kind == "settled" then
					table.insert(settled, item)
				else
					table.insert(active, item)
				end
			end
		end
	end
	local active_ranked = take_ranked(active, MAX_ACTIVE)
	local settled_ranked = take_ranked(settled, MAX_SETTLED)
	local active_cards, settled_cards, snapshot = {}, {}, {}
	local ids: { [string]: boolean } = {}
	for _, item in active_ranked do
		table.insert(active_cards, card_of(item.topic, "active"))
		snapshot[item.id] = { context_epoch = item.topic.context_epoch or 0, disposition = item.topic.disposition }
		ids[item.id] = true
	end
	for _, item in settled_ranked do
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
	}
end

-- Builds one bounded Topicizer batch plus the deterministic local routes that
-- must be consumed first. Never mutates the model.
function cluster.next(model: any, cfg: any): any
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
		local target = overrides[unit.chat_id .. ":" .. unit.root_id]
		local route_topic = target and find_topic(model, target)
		if cluster.hidden(cfg, unit.chat_id, unit.chat_name) then
			table.insert(drop, unit.cluster_id)
		elseif route_topic and locally_eligible(cfg, route_topic) then
			-- A human split/merge pins the target. Manual-only chats stay local
			-- and evidence-only for privacy; other pinned units still go to the
			-- isolated observer (target frozen) so their changes are not lost.
			if cluster.manual(cfg, unit.chat_id) or not cluster.allowed_topic(cfg, route_topic) then
				table.insert(local_units, unit)
				table.insert(local_routes, { cluster_id = unit.cluster_id, action = "attach", topic_id = target })
			else
				pinned[unit.cluster_id] = target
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
	local batches = chunker.batches(model_units)
	local batch_units = batches[1]
	if batch_units and #batch_units > 0 then
		local recalled = cluster.recall(model, batch_units, cfg)
		-- A pinned target must be visible to the router (with its current
		-- progress) and frozen in the snapshot even when recall ranked it out.
		local forced: { [string]: string } = {}
		for _, unit in batch_units do
			local id = pinned[unit.cluster_id]
			if id then
				forced[unit.cluster_id] = id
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
			me = model.me,
			units = batch_units,
			active = recalled.active,
			settled = recalled.settled,
			constraints = recalled.constraints,
			snapshot = recalled.snapshot,
			forced = forced,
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
			local related = related_topics(model, cfg, route.related_topic_ids, route.related_reason, allowed_related, strict_related)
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
	local cutoff = now - (days + 1) * 86400
	local receipts = model.noise_receipts or {}
	local kept: { { id: string, at: number } } = {}
	for id, value in receipts do
		local at = epoch(value)
		if not at or at < cutoff then
			receipts[id] = nil
		else
			table.insert(kept, { id = id, at = at })
		end
	end
	if #kept > MAX_NOISE_RECEIPTS then
		table.sort(kept, function(a: any, b: any): boolean
			return a.at < b.at
		end)
		for index = 1, #kept - MAX_NOISE_RECEIPTS do
			receipts[kept[index].id] = nil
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

return cluster
