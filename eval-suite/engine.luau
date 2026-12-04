local chunker = require("../src/core/chunker")
local cluster = require("../src/core/cluster")
local topic = require("../src/core/topic")
local input = require("../src/services/topicizer_input")
local topicizer = require("../src/services/topicizer")
local omp = require("../src/services/omp")
local tern = require("tern")

local engine = {}
local array = tern.json.array
local FIRST_DISPATCH = 1800000000

local function start()
	return {
		model = {
			topics = {}, pending_clusters = {}, cluster_gen = 0, topic_seq = 0,
			noise_receipts = {}, seen_message_ids = {}, chat_watermarks = {}, log = {},
			split_constraints = { pairs = {}, thread_route_overrides = {} },
			cfg = { settings = { topic_history_days = 14, ignore_keywords = "" }, rules = {}, stars = {}, now = FIRST_DISPATCH },
		},
		messages = {}, members = {},
	}
end

local function ingest(state, messages, is_seed)
	local by_chat, chats = {}, {}
	for _, message in messages do
		local id = message.chat_id
		if not by_chat[id] then
			by_chat[id] = {}
			table.insert(chats, id)
		end
		assert(not state.messages[message.message_id], "Duplicate fixture message: " .. message.message_id)
		table.insert(by_chat[id], message)
	end
	table.sort(chats)
	local deltas, buckets = {}, if is_seed then {} else nil
	for _, chat in chats do
		local group = by_chat[chat]
		local head = group[1]
		local meta = { chat_id = chat, chat_type = head.chat_type, chat_name = head.chat_name, generation = state.model.cluster_gen }
		local members = state.members[chat] or {}
		state.members[chat] = members
		local bucket = if buckets then { chat_id = chat, chat_type = meta.chat_type, chat_name = meta.chat_name, messages = {} } else nil
		if buckets then table.insert(buckets, bucket) end
		for _, delta in chunker.clusters(group, meta, nil, members) do
			deltas[delta.cluster_id] = delta
			for _, message in delta.messages do
				assert(not state.messages[message.id], "Duplicate fixture message: " .. message.id)
				members[message.id] = delta.cluster_id
				state.messages[message.id] = message
				if bucket then table.insert(bucket.messages, message) end
			end
		end
	end
	return deltas, buckets
end

local function seed_topics(state, seeds)
	for _, seed in seeds do
		assert(topic.linkable_id(seed.id) and not topic.find(state.model, seed.id), "Invalid seed topic id: " .. seed.id)
		local _, buckets = ingest(state, seed.messages, true)
		local seeded = topic.new(state.model, { title = seed.title, category = seed.category, buckets = buckets }, FIRST_DISPATCH)
		seeded.id = seed.id
	end
	-- Seed ids are pre-existing identities, not this case's newly allocated ids.
	state.model.topic_seq = 0
end

local function stage_locks(state, locks)
	local model = state.model
	local seen, warnings = {}, nil
	for _, lock in locks do
		local unit = assert(model.pending_clusters[lock.cluster_id], "No cluster for fixture lock: " .. lock.cluster_id)
		assert(not seen[lock.cluster_id], "Duplicate fixture lock: " .. lock.cluster_id)
		seen[lock.cluster_id] = true
		local target = topic.find(model, lock.topic_id)
		local bucket = target and topic.bucket(target, unit.chat_id)
		local context, committed = {}, true
		for _, id in lock.readonly_ids or {} do
			local message = assert(state.messages[id], "Unknown fixture read-only message: " .. id)
			assert(message.chat_id == unit.chat_id, "Read-only context crossed chat: " .. id)
			committed = committed and bucket ~= nil and table.find(bucket.message_ids, id) ~= nil
			table.insert(context, message)
		end
		-- A previous prediction may not have produced the inherited target or
		-- committed the prefix to it. Do not manufacture either for this turn.
		if not target or not committed then
			warnings = warnings or array()
			table.insert(warnings, {
				cluster_id = lock.cluster_id, topic_id = lock.topic_id,
				reason = if target then "uncommitted_prefix" else "missing_target",
			})
			continue
		end
		unit.pinned_topic_id = lock.topic_id
		unit.correction_id = lock.correction_id
		if #context > 0 then unit.readonly_context = context end
		if lock.correction_id then
			local cid = lock.correction_id
			target.pending_reeval = target.pending_reeval or {}
			assert(not target.pending_reeval[cid], "Duplicate fixture correction: " .. cid)
			target.pending_reeval[cid] = unit.messages[1].id
			model.corrections = model.corrections or {}
			table.insert(model.corrections, { id = cid, target_topic_id = target.id, reeval_status = "pending" })
		end
	end
	return warnings
end

function engine.plan(state, seeds, batch, index)
	if not state then
		state = start()
		seed_topics(state, seeds)
	end
	local model = state.model
	model.cfg.now = FIRST_DISPATCH + index
	-- Locks may only refer to messages that existed before the current batch.
	for _, lock in batch.locks do
		for _, id in lock.readonly_ids or {} do
			assert(state.messages[id], "Read-only message is not from an earlier batch or seed: " .. id)
		end
	end
	local pending = ingest(state, batch.messages)
	model.pending_clusters = pending
	local lock_warnings = stage_locks(state, batch.locks)
	local plan = cluster.next(model, model.cfg)
	assert(plan and plan.batch and #plan.local_routes == 0 and #plan.drop == 0, "Fixture must have one model dispatch")
	local planned = plan.batch
	local count = 0
	for _, unit in planned.units do count += #unit.message_ids end
	assert(count == #batch.messages, "Fixture messages exceed one dispatch or were not admitted")

	local request, context, request_error
	tern.capture_json = function(value) context = value end
	omp.turn = function(turn)
		assert(turn.purpose == "cluster" and turn.ephemeral == true and request == nil, "Unexpected topicizer invocation")
		request = { system = turn.system_prompt, prompt = turn.prompt }
	end
	topicizer.run(planned, function() end, function(_, _, err) request_error = err end)
	assert(request and context, request_error or "Topicizer did not dispatch")

	local units = array()
	for i, unit in planned.units do
		local card = context.clusters[i]
		assert(card.cluster_id == unit.cluster_id, "Unexpected topicizer unit order")
		local visible, readonly = array(), array()
		for _, message in card.messages do
			if not state.messages[message.id].deleted then table.insert(visible, message.id) end
		end
		for _, message in card.readonly_context or {} do table.insert(readonly, message.id) end
		table.insert(units, {
			cluster_id = unit.cluster_id, chat_id = unit.chat_id, ids = unit.message_ids,
			visible = visible, readonly = readonly,
			forced_target = card.forced_target, allowed_topic_ids = array(card.allowed_topic_ids),
		})
	end
	return { state = state, batch = planned, units = units, request = request, lockWarnings = lock_warnings }
end

local function project_topics(model)
	local rows, seen = array(), {}
	for _, t in model.topics do
		assert(not seen[t.id], "Duplicate permanent topic id: " .. t.id)
		seen[t.id] = true
		local ids, progress, checked = array(), array(), array()
		for _, bucket in topic.bucket_list(t) do
			for _, id in bucket.message_ids do table.insert(ids, id) end
		end
		for _, entry in t.progress or {} do
			table.insert(progress, { summary = entry.summary, evidence = entry.evidence })
		end
		for _, entry in t.checked or {} do table.insert(checked, entry.id) end
		table.insert(rows, { id = t.id, title = t.title, category = t.category, ids = ids, progress = progress, checked = checked })
	end
	return rows
end

local function project_pending(model)
	local rows = array()
	for id, unit in model.pending_clusters do
		local ids = array()
		for _, message in unit.messages do table.insert(ids, message.id) end
		table.insert(rows, { cluster_id = id, ids = ids })
	end
	table.sort(rows, function(a, b) return a.cluster_id < b.cluster_id end)
	return rows
end

local function project_noise(model)
	local ids = array()
	for id in model.noise_receipts do table.insert(ids, id) end
	table.sort(ids)
	return ids
end

function engine.apply(state, batch, units, text, last)
	local model = state.model
	local payload = omp.json_in(text)
	local routes, parse_error = input.parse(payload)
	local trace = {
		units = units,
		presentedMode = batch.presented_mode,
		routes = if type(payload) == "table" and tern.json.is_array(payload.routes) then payload.routes else array(),
		failed = array(),
		parseError = parse_error,
	}
	local committed, result = {}, nil
	if routes then
		result = cluster.apply_partial(model, batch, routes, { new_topic = topic.new, cfg = model.cfg, now = batch.now })
		for _, id in result.committed or {} do committed[id] = true end
	end
	trace.committed = array(result and result.committed or {})
	for _, unit in units do
		local id = unit.cluster_id
		if not committed[id] then
			table.insert(trace.failed, id)
			if result then
				local rejection = result.failed and result.failed[id]
				local blocked = result.blocked and result.blocked[id]
				trace.rejections = trace.rejections or {}
				trace.rejections[id] = rejection or { reason = blocked or result.reason, kind = if blocked then "blocked" else nil }
			end
		end
	end
	-- Observe the commit before the eval scheduler clears this dispatch's
	-- queue and retry markers. Each labeled answer gets exactly one attempt.
	trace.pending = project_pending(model)
	trace.topics = project_topics(model)
	trace.noiseIds = project_noise(model)
	model.pending_clusters = {}
	model.unit_failures = nil
	return { turn = trace, topics = if last then trace.topics else nil, state = if last then nil else state }
end

return engine
