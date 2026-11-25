--!strict
-- Topicizer boundary acceptance: bounded recall, rules privacy, atomic route
-- transaction, protected topics, muted/doing attach semantics and local manual
-- topics that never enter a model.
local t = require("./t")
local cluster = require("../src/core/cluster")
local chunker = require("../src/core/chunker")
local topic_lib = require("../src/core/topic")

local NOW = os.time({ year = 2026, month = 11, day = 25, hour = 10, min = 0, sec = 0 })
local OLD = "2025-01-01 00:00:00"

local function model(): any
	return {
		topics = {},
		pending_clusters = {},
		cluster_gen = 0,
		topic_seq = 0,
		noise_receipts = {},
		seen_message_ids = {},
		chat_watermarks = {},
		chat_rotation = nil,
		split_constraints = { pairs = {}, thread_route_overrides = {} },
		cfg = { settings = { topic_history_days = 14, ignore_keywords = "" }, rules = {}, stars = {}, now = NOW },
		me = "ou_me",
		log = {},
	}
end

local function add_pending(m: any, id: string, opts: any?): string
	local options = opts or {}
	local chat = options.chat or "oc_team"
	local root = options.root_id or options.parent_id or id
	local cluster_id = chat .. ":" .. root
	local message = chunker.pending({
		message_id = id,
		chat_id = chat,
		chat_name = options.chat_name or "研发群",
		chat_type = options.chat_type or "group",
		sender = { id = options.sender or "ou_a", name = options.name or "甲", sender_type = "user" },
		content = options.content or ("消息 " .. id),
		create_time = options.time or "2026-11-25 09:00:00",
		mention = options.mention == true,
		root_id = options.root_id,
		parent_id = options.parent_id,
		message_app_link = "https://applink.feishu.cn/" .. id,
	}, {
		chat_id = chat, chat_name = options.chat_name or "研发群", chat_type = options.chat_type or "group",
		me = m.me, mention = false, generation = m.cluster_gen,
	})
	assert(message, "pending message invalid")
	local found = m.pending_clusters[cluster_id]
	if not found then
		found = {
			cluster_id = cluster_id, chat_id = chat, chat_name = options.chat_name or "研发群",
			chat_type = options.chat_type or "group",
			messages = {}, entities = {}, root_id = root, mention = false, generation = m.cluster_gen,
		}
		m.pending_clusters[cluster_id] = found
	end
	table.insert(found.messages, message)
	found.mention = found.mention or message.mention
	return cluster_id
end

local function units(m: any, only: { string }?): { any }
	local out = {}
	for _, unit in chunker.units(m.pending_clusters) do
		if not only or table.find(only, unit.cluster_id) then
			table.insert(out, unit)
		end
	end
	return out
end

local function request(m: any, only: { string }?, snapshot: any?): any
	return { gen = m.cluster_gen, units = units(m, only), snapshot = snapshot or {} }
end

local function topic_message(id: string, mention: boolean?): any
	return {
		message_id = id, chat_id = "oc_team", chat_name = "研发群", chat_type = "group",
		sender = { id = "ou_a", name = "甲", sender_type = "user" },
		content = "内容 " .. id, create_time = "2026-11-24 09:00:00", mention = mention == true,
	}
end

local function new_topic(m: any, title: string, chat: string?, messages: { any }?): any
	local chat_id = chat or "oc_team"
	local bucket_messages = {}
	for _, raw in messages or { topic_message("seed-" .. title) } do
		local copy = table.clone(raw)
		copy.chat_id = chat_id
		table.insert(bucket_messages, copy)
	end
	return topic_lib.new(m, {
		title = title,
		buckets = { {
			chat_id = chat_id, chat_name = "研发群", chat_type = "group",
			messages = bucket_messages,
		} },
	}, NOW)
end

local function card_ids(cards: { any }): string
	local out = {}
	for _, card in cards do
		table.insert(out, card.id)
	end
	table.sort(out)
	return table.concat(out, ",")
end

t.test("recall keeps strong links, bounds the list and never leaks blocked chats", function()
	local m = model()
	local cluster_id = add_pending(m, "p1", { chat = "oc_a", content = "见 FEISHU-1" })
	local pending = units(m)
	local a = new_topic(m, "A", "oc_a")
	local b = new_topic(m, "B", "oc_b")
	b.signals.entities = { "FEISHU-1" }
	local muted = new_topic(m, "Muted", "oc_mu")
	muted.disposition = "muted"
	local settled = new_topic(m, "Settled", "oc_s")
	settled.disposition = "archived"
	local old = new_topic(m, "Old", "oc_old")
	old.disposition = "replied"
	old.updated_at = OLD
	local bot = new_topic(m, "Bot", "oc_bot")
	bot.bot_profile = "robot"
	new_topic(m, "Manual", "oc_manual")
	m.cfg.rules["oc_manual"] = { mode = "manual", name = "手工" }
	new_topic(m, "Hidden", "oc_hidden")
	m.cfg.rules["oc_hidden"] = { mode = "hide", name = "隐藏" }
	local recalled = cluster.recall(m, pending, m.cfg)
	t.eq(card_ids(recalled.active), table.concat({ a.id, b.id, muted.id }, ","))
	t.eq(card_ids(recalled.settled), settled.id)
	t.eq(recalled.snapshot[a.id].context_epoch, 0)
	assert(cluster_id ~= "")
end)

t.test("recall caps recent active and settled candidates", function()
	local m = model()
	for index = 1, 40 do
		local topic = new_topic(m, "T" .. tostring(index), "oc_" .. tostring(index))
		topic.updated_at = "2026-11-2" .. tostring(index % 9 + 1) .. " 09:00:00"
	end
	local recalled = cluster.recall(m, {}, m.cfg)
	t.eq(#recalled.active, cluster.MAX_ACTIVE)
	t.eq(#recalled.settled, 0)
end)

t.test("create, attach, noise and temp merging in one atomic batch", function()
	local m = model()
	local first = add_pending(m, "p1", { chat = "oc_a", content = "发布失败", mention = true })
	local second = add_pending(m, "p2", { chat = "oc_b", content = "同样的问题" })
	local noise = add_pending(m, "p3", { chat = "oc_c", content = "午饭吃什么" })
	local req = request(m)
	local routes = {
		{ cluster_id = first, action = "create", temp_id = "new_1", title = "线上发布失败", summary_seed = "两个群在讨论同一发布故障" },
		{ cluster_id = second, action = "attach", temp_id = "new_1" },
		{ cluster_id = noise, action = "noise" },
	}
	local result = cluster.apply(m, req, routes, { cfg = m.cfg, now = NOW })
	t.eq(result.ok, true)
	t.eq(#m.topics, 1)
	t.eq(m.topics[1].title, "线上发布失败")
	t.eq(#m.topics[1].buckets["oc_a"].message_ids, 1)
	t.eq(#m.topics[1].buckets["oc_b"].message_ids, 1)
	t.eq(m.topics[1].buckets["oc_a"].unread_count, 1)
	t.eq(m.topics[1].buckets["oc_b"].unread_count, 1)
	assert(topic_lib.linkable_id(m.topics[1].id))
	t.eq(m.noise_receipts["p3"], "2026-11-25 09:00:00")
	t.eq(next(m.pending_clusters), nil)
end)

t.test("invalid batches consume nothing", function()
	local m = model()
	local cluster_id = add_pending(m, "p1", {})
	local req = request(m)
	local duplicate = cluster.apply(m, req, {
		{ cluster_id = cluster_id, action = "noise" },
		{ cluster_id = cluster_id, action = "noise" },
	}, { cfg = m.cfg, now = NOW })
	t.eq(duplicate.ok, false)
	assert(m.pending_clusters[cluster_id] ~= nil)
	t.eq(#m.topics, 0)

	local forward = cluster.apply(m, req, {
		{ cluster_id = cluster_id, action = "attach", temp_id = "new_2" },
	}, { cfg = m.cfg, now = NOW })
	t.eq(forward.ok, false)
	assert(m.pending_clusters[cluster_id] ~= nil)

	local missing = cluster.apply(m, req, {}, { cfg = m.cfg, now = NOW })
	t.eq(missing.ok, false)

	local stale = cluster.apply(m, { gen = 9, units = req.units, snapshot = {} }, {
		{ cluster_id = cluster_id, action = "noise" },
	}, { cfg = m.cfg, now = NOW })
	t.eq(stale.ok, false)
end)

t.test("changed pending input rejects the batch", function()
	local m = model()
	local cluster_id = add_pending(m, "p1", {})
	local req = request(m)
	add_pending(m, "p2", { root_id = "p1", parent_id = "p1" })
	local result = cluster.apply(m, req, {
		{ cluster_id = cluster_id, action = "noise" },
	}, { cfg = m.cfg, now = NOW })
	t.eq(result.ok, false)
	assert(m.pending_clusters[cluster_id] ~= nil)
end)

t.test("protected topics and changed candidates reject stale attach routes", function()
	local m = model()
	local cluster_id = add_pending(m, "p1", { chat = "oc_bot" })
	local bot = new_topic(m, "Bot", "oc_bot")
	bot.instruction = "处理发布"
	local snapshot = { [bot.id] = { context_epoch = 0, disposition = bot.disposition } }
	local protected_result = cluster.apply(m, request(m, { cluster_id }, snapshot), {
		{ cluster_id = cluster_id, action = "attach", topic_id = bot.id },
	}, { cfg = m.cfg, now = NOW })
	t.eq(protected_result.ok, false)
	assert(m.pending_clusters[cluster_id] ~= nil)

	local normal = new_topic(m, "Normal", "oc_team")
	snapshot = { [normal.id] = { context_epoch = 0, disposition = normal.disposition } }
	normal.context_epoch = 1
	local changed = cluster.apply(m, request(m, { cluster_id }, snapshot), {
		{ cluster_id = cluster_id, action = "attach", topic_id = normal.id },
	}, { cfg = m.cfg, now = NOW })
	t.eq(changed.ok, false)
	assert(m.pending_clusters[cluster_id] ~= nil)
end)

t.test("attach updates evidence; muted absorbs silently; doing counts new messages", function()
	local m = model()
	local target = new_topic(m, "Active", "oc_team", { topic_message("a1") })
	local revision = target.revision
	local unread = target.buckets["oc_team"].unread_count
	local first = add_pending(m, "p1", { mention = true })
	local snapshot = { [target.id] = { context_epoch = target.context_epoch, disposition = target.disposition } }
	local result = cluster.apply(m, request(m, { first }, snapshot), {
		{ cluster_id = first, action = "attach", topic_id = target.id, resolve_hint = "他人可能已回复解决" },
	}, { cfg = m.cfg, now = NOW })
	t.eq(result.ok, true)
	t.eq(target.revision, revision + 1)
	t.eq(target.buckets["oc_team"].unread_count, unread + 1)
	t.eq(target.resolution_hint, "他人可能已回复解决")
	assert(table.find(target.buckets["oc_team"].message_ids, "p1") ~= nil)

	target.disposition = "muted"
	revision = target.revision
	unread = target.buckets["oc_team"].unread_count
	local second = add_pending(m, "p2", {})
	snapshot = { [target.id] = { context_epoch = target.context_epoch, disposition = target.disposition } }
	local muted = cluster.apply(m, request(m, { second }, snapshot), {
		{ cluster_id = second, action = "attach", topic_id = target.id },
	}, { cfg = m.cfg, now = NOW })
	t.eq(muted.ok, true)
	t.eq(target.revision, revision)
	t.eq(target.buckets["oc_team"].unread_count, unread)
	assert(table.find(target.buckets["oc_team"].message_ids, "p2") ~= nil)

	target.disposition = "doing"
	target.task = { phase = "working", new_messages = 0 }
	local third = add_pending(m, "p3", {})
	snapshot = { [target.id] = { context_epoch = target.context_epoch, disposition = target.disposition } }
	local doing = cluster.apply(m, request(m, { third }, snapshot), {
		{ cluster_id = third, action = "attach", topic_id = target.id },
	}, { cfg = m.cfg, now = NOW })
	t.eq(doing.ok, true)
	t.eq(target.task.new_messages, 1)
end)

t.test("manual chats become deterministic local topics and never recall", function()
	local m = model()
	m.cfg.rules["oc_manual"] = { mode = "manual", name = "手工" }
	local first = add_pending(m, "p1", { chat = "oc_manual", content = "手工处理的发布问题" })
	local plan = cluster.next(m, m.cfg)
	assert(plan ~= nil)
	t.eq(#plan.local_routes, 1)
	t.eq(plan.local_routes[1].action, "create")
	t.eq(plan.batch, nil)
	local applied = cluster.apply(m, plan.local_request, plan.local_routes, { mode = "local", cfg = m.cfg, now = NOW })
	t.eq(applied.ok, true)
	t.eq(#m.topics, 1)
	local topic = m.topics[1]
	t.eq(m.split_constraints.thread_route_overrides["oc_manual:p1"], topic.id)
	t.eq(#cluster.recall(m, {}, m.cfg).active, 0)

	add_pending(m, "p2", { chat = "oc_manual", root_id = "p1", parent_id = "p1", content = "补充信息" })
	local second_plan = cluster.next(m, m.cfg)
	assert(second_plan ~= nil)
	t.eq(#second_plan.local_routes, 1)
	t.eq(second_plan.local_routes[1].action, "attach")
	t.eq(second_plan.local_routes[1].topic_id, topic.id)
	t.eq(cluster.apply(m, second_plan.local_request, second_plan.local_routes, { mode = "local", cfg = m.cfg, now = NOW }).ok, true)
	t.eq(#m.topics, 1)
	assert(table.find(topic.buckets["oc_manual"].message_ids, "p2") ~= nil)
	assert(first ~= "")
end)

t.test("hidden chats are dropped from the plan, protected topics never recall", function()
	local m = model()
	m.cfg.rules["oc_hidden"] = { mode = "hide", name = "隐藏" }
	add_pending(m, "p1", { chat = "oc_hidden" })
	local plan = cluster.next(m, m.cfg)
	assert(plan ~= nil)
	t.eq(#plan.drop, 1)
	t.eq(plan.batch, nil)
	t.eq(cluster.discard(m, plan.drop), 1)
	t.eq(next(m.pending_clusters), nil)

	local bot = new_topic(m, "Bot", "oc_bot")
	bot.bot_profile = "robot"
	t.eq(#cluster.recall(m, {}, m.cfg).active, 0)
end)

t.test("related settled topics and route hints are validated and stored", function()
	local m = model()
	local settled = new_topic(m, "历史故障", "oc_team")
	settled.disposition = "replied"
	local cluster_id = add_pending(m, "p1", {})
	local req = request(m)
	req.settled = { { id = settled.id } }
	local result = cluster.apply(m, req, {
		{
			cluster_id = cluster_id, action = "create", temp_id = "new_1", title = "同一故障复现",
			related_topic_ids = { settled.id }, related_reason = "同一错误码",
		},
	}, { cfg = m.cfg, now = NOW })
	t.eq(result.ok, true)
	local created = m.topics[#m.topics]
	t.eq(#created.related_topics, 1)
	t.eq(created.related_topics[1].id, settled.id)
	t.eq(created.related_topics[1].reason, "同一错误码")

	local bad = add_pending(m, "p2", {})
	local bad_req = request(m)
	bad_req.settled = { { id = settled.id } }
	local rejected = cluster.apply(m, bad_req, {
		{
			cluster_id = bad, action = "create", temp_id = "new_2", title = "无效关联",
			related_topic_ids = { "missing" },
		},
	}, { cfg = m.cfg, now = NOW })
	t.eq(rejected.ok, false)
	assert(m.pending_clusters[bad] ~= nil)
end)

t.test("prune keeps receipts through the lookback and drops older ones", function()
	local m = model()
	m.noise_receipts = {
		recent = "2026-11-24 09:00:00",
		old = "2026-01-01 09:00:00",
	}
	cluster.prune(m, NOW, 2)
	assert(m.noise_receipts.recent ~= nil)
	t.eq(m.noise_receipts.old, nil)
end)

t.done()
