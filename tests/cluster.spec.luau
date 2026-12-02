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

t.test("receipt count evicts the oldest only outside lookback; a quiet installation keeps its index", function()
	local m = model()
	m.noise_receipts = {
		recent = "2026-11-24 09:00:00",
		old = "2026-01-01 09:00:00",
	}
	cluster.prune(m, NOW, 2)
	assert(m.noise_receipts.old ~= nil)
	for i = 1, cluster.MAX_NOISE_RECEIPTS do
		m.noise_receipts["m" .. tostring(i)] = m.noise_receipts.recent
	end
	cluster.prune(m, NOW, 2)
	assert(m.noise_receipts.recent ~= nil)
	t.eq(m.noise_receipts.old, nil)
end)

t.test("create and same-batch attaches record ordered evidence-backed progress", function()
	local m = model()
	local first = add_pending(m, "p1", { chat = "oc_a", content = "修复已合入", time = "2026-11-25 09:10:00" })
	local second = add_pending(m, "p2", { chat = "oc_b", content = "灰度已重启，正在观察错误率", time = "2026-11-25 09:40:00" })
	local third = add_pending(m, "p3", { chat = "oc_a", content = "错误率回落到 0.1%", time = "2026-11-25 09:30:00" })
	local result = cluster.apply(m, request(m), {
		{ cluster_id = first, action = "create", temp_id = "new_1", title = "线上灰度异常",
			progress = { summary = "修复已合入", evidence = { { chat_id = "oc_a", message_id = "p1" } } } },
		{ cluster_id = second, action = "attach", temp_id = "new_1",
			progress = { summary = "灰度已重启，正在观察错误率", evidence = { { chat_id = "oc_b", message_id = "p2" } } } },
		{ cluster_id = third, action = "attach", temp_id = "new_1",
			progress = { summary = "错误率回落到 0.1%", evidence = { { chat_id = "oc_a", message_id = "p3" } } } },
	}, { cfg = m.cfg, now = NOW })
	t.eq(result.ok, true)
	local made = m.topics[1]
	assert(made.progress)
	t.eq(#made.progress, 3)
	-- Source order, not route order: 09:10, 09:30, 09:40.
	t.eq(made.progress[1].summary, "修复已合入")
	t.eq(made.progress[1].at, "2026-11-25 09:10:00")
	t.eq(made.progress[2].summary, "错误率回落到 0.1%")
	t.eq(made.progress[3].summary, "灰度已重启，正在观察错误率")
	t.eq(made.progress[3].at, "2026-11-25 09:40:00")
	-- Times are source times, never the model/process clock.
	t.eq(made.progress[3].at, "2026-11-25 09:40:00")
	assert(made.progress[3].at ~= os.date("%Y-%m-%d %H:%M:%S", NOW))
	t.eq(made.progress[3].evidence[1].chat_id, "oc_b")
	t.eq(made.progress[3].evidence[1].message_id, "p2")
end)

t.test("progress appends only: replays, late evidence and unchanged leave history intact", function()
	local m = model()
	local target = new_topic(m, "Active", "oc_team", { topic_message("a1") })
	local first = add_pending(m, "p1", { time = "2026-11-25 09:00:00" })
	local snapshot = { [target.id] = { context_epoch = target.context_epoch, disposition = target.disposition } }
	local applied = cluster.apply(m, request(m, { first }, snapshot), {
		{ cluster_id = first, action = "attach", topic_id = target.id,
			progress = { summary = "已复现", evidence = { { chat_id = "oc_team", message_id = "p1" } } } },
	}, { cfg = m.cfg, now = NOW })
	t.eq(applied.ok, true)
	assert(target.progress)
	t.eq(#target.progress, 1)
	local original = target.progress[1].summary

	-- Late evidence on an older source time cannot rewrite the current state.
	local late = add_pending(m, "p0", { time = "2026-11-25 08:00:00" })
	local late_result = cluster.apply(m, request(m, { late }, snapshot), {
		{ cluster_id = late, action = "attach", topic_id = target.id,
			progress = { summary = "更早的复现记录", evidence = { { chat_id = "oc_team", message_id = "p0" } } } },
	}, { cfg = m.cfg, now = NOW })
	t.eq(late_result.ok, true)
	t.eq(#target.progress, 1)
	t.eq(target.progress[1].summary, original)
	assert(table.find(target.buckets["oc_team"].message_ids, "p0") ~= nil)

	-- Explicit unchanged and a legacy omission both mean no new entry.
	local quiet = add_pending(m, "p2", { time = "2026-11-25 09:20:00" })
	t.eq(cluster.apply(m, request(m, { quiet }, snapshot), {
		{ cluster_id = quiet, action = "attach", topic_id = target.id, progress = "unchanged" },
	}, { cfg = m.cfg, now = NOW }).ok, true)
	t.eq(#target.progress, 1)
	local older = add_pending(m, "p3", { time = "2026-11-25 09:30:00" })
	t.eq(cluster.apply(m, request(m, { older }, snapshot), {
		{ cluster_id = older, action = "attach", topic_id = target.id },
	}, { cfg = m.cfg, now = NOW }).ok, true)
	t.eq(#target.progress, 1)

	-- A later contradictory statement is appended; the earlier entry is unchanged.
	local changed = add_pending(m, "p4", { time = "2026-11-25 09:50:00" })
	t.eq(cluster.apply(m, request(m, { changed }, snapshot), {
		{ cluster_id = changed, action = "attach", topic_id = target.id,
			progress = { summary = "错误率再次上升，已回滚", evidence = { { chat_id = "oc_team", message_id = "p4" } } } },
	}, { cfg = m.cfg, now = NOW }).ok, true)
	t.eq(#target.progress, 2)
	t.eq(target.progress[1].summary, original)
	t.eq(target.progress[2].summary, "错误率再次上升，已回滚")
end)

t.test("invalid progress rejects the whole batch without consuming evidence", function()
	local m = model()
	local target = new_topic(m, "Active", "oc_team", { topic_message("a1") })
	local cluster_id = add_pending(m, "p1", { time = "2026-11-25 09:00:00" })
	local other = add_pending(m, "q1", { chat = "oc_b", time = "2026-11-25 09:01:00" })
	local snapshot = { [target.id] = { context_epoch = target.context_epoch, disposition = target.disposition } }
	local function attempt(progress: any, action: any?): any
		return cluster.apply(m, request(m, { cluster_id, other }, snapshot), {
			{ cluster_id = cluster_id, action = action or "attach", topic_id = target.id, progress = progress },
			{ cluster_id = other, action = "noise", progress = "unchanged" },
		}, { cfg = m.cfg, now = NOW })
	end
	local cases: { any } = {
		{ summary = "编造", evidence = { { chat_id = "oc_team", message_id = "missing" } } },
		{ summary = "跨会话", evidence = { { chat_id = "oc_team", message_id = "q1" } } },
		{ summary = "错误会话", evidence = { { chat_id = "oc_team", message_id = "p1" }, { chat_id = "oc_b", message_id = "q1" } } },
		{ summary = "", evidence = { { chat_id = "oc_team", message_id = "p1" } } },
		{ summary = string.rep("字", 121), evidence = { { chat_id = "oc_team", message_id = "p1" } } },
		{ summary = "无证据", evidence = {} },
	}
	for _, progress in cases do
		local result = attempt(progress)
		t.eq(result.ok, false)
		t.eq(target.progress, nil)
		assert(m.pending_clusters[cluster_id] ~= nil)
		assert(table.find(target.buckets["oc_team"].message_ids, "p1") == nil)
	end
	t.eq(attempt({ summary = "忽略路由不能记录", evidence = {} }, "noise").ok, false)

	-- A real model call must answer explicitly; a legacy request (no dispatch
	-- record) may still omit progress.
	local strict = request(m, { cluster_id }, snapshot)
	strict.presented_mode = "full"
	local silent = cluster.apply(m, strict, {
		{ cluster_id = cluster_id, action = "attach", topic_id = target.id },
	}, { cfg = m.cfg, now = NOW })
	t.eq(silent.ok, false)
	assert(m.pending_clusters[cluster_id] ~= nil)
end)

t.test("progress can only cite messages actually shown to the model", function()
	local m = model()
	for index = 1, 40 do
		add_pending(m, "p" .. tostring(index), {
			chat = "oc_team", root_id = "root", time = "2026-11-25 09:" .. string.format("%02d", index),
		})
	end
	local req = request(m)
	req.presented_mode = "full"
	local unit = req.units[1]
	assert(unit and #unit.messages == 40)
	-- The prompt shows the first message and the last 31; p5 is in the unit but
	-- was not shown, so it must not become progress evidence.
	local hidden = cluster.apply(m, req, {
		{ cluster_id = unit.cluster_id, action = "create", temp_id = "new_1", title = "大批次",
			progress = { summary = "隐藏证据", evidence = { { chat_id = "oc_team", message_id = "p5" } } } },
	}, { cfg = m.cfg, now = NOW })
	t.eq(hidden.ok, false)

	local shown = cluster.apply(m, req, {
		{ cluster_id = unit.cluster_id, action = "create", temp_id = "new_1", title = "大批次",
			progress = { summary = "末尾证据", evidence = { { chat_id = "oc_team", message_id = "p40" } } } },
	}, { cfg = m.cfg, now = NOW })
	t.eq(shown.ok, true)
	t.eq(m.topics[1].progress[1].evidence[1].message_id, "p40")
end)

t.test("deleted and non-presented evidence cannot become progress", function()
	local m = model()
	local cluster_id = add_pending(m, "p1", { chat = "oc_team", time = "2026-11-25 09:00:00" })
	local req = request(m)
	m.pending_clusters[cluster_id].messages[1].deleted = true
	local result = cluster.apply(m, req, {
		{ cluster_id = cluster_id, action = "create", temp_id = "new_1", title = "已删除",
			progress = { summary = "已删除", evidence = { { chat_id = "oc_team", message_id = "p1" } } } },
	}, { cfg = m.cfg, now = NOW })
	t.eq(result.ok, false)
end)

t.test("local deterministic topics never fabricate progress from summary_seed", function()
	local m = model()
	m.cfg.rules["oc_manual"] = { mode = "manual", name = "手工" }
	add_pending(m, "p1", { chat = "oc_manual", content = "手工发布问题", time = "2026-11-25 09:00:00" })
	local plan = cluster.next(m, m.cfg)
	assert(plan)
	t.eq(plan.local_routes[1].action, "create")
	t.eq(plan.local_routes[1].progress, nil)
	t.eq(cluster.apply(m, plan.local_request, plan.local_routes, { mode = "local", cfg = m.cfg, now = NOW }).ok, true)
	t.eq(m.topics[1].progress, nil)
end)

t.test("candidate cards expose the current progress trail", function()
	local m = model()
	local target = new_topic(m, "Active", "oc_team", { topic_message("seed-Active") })
	target.progress = {
		{ summary = "旧状态", at = "2026-11-20 09:00:00", evidence = { { chat_id = "oc_team", message_id = "seed-Active" } } },
		{ summary = "当前状态", at = "2026-11-21 09:00:00", evidence = { { chat_id = "oc_team", message_id = "seed-Active" } } },
	}
	local recalled = cluster.recall(m, {}, m.cfg)
	local card = recalled.active[1]
	assert(card)
	t.eq(#card.progress, 2)
	t.eq(card.progress[2].summary, "当前状态")
	t.eq(card.progress[2].evidence[1].message_id, "seed-Active")
end)

t.test("a pinned route stays deterministic but non-manual evidence is still observed", function()
	local m = model()
	local pinned = new_topic(m, "Pinned", "oc_team", { topic_message("a1") })
	m.split_constraints.thread_route_overrides["oc_team:root-x"] = pinned.id
	local cluster_id = add_pending(m, "p1", { chat = "oc_team", root_id = "root-x", time = "2026-11-25 09:00:00" })
	local plan = cluster.next(m, m.cfg)
	assert(plan and plan.batch)
	t.eq(plan.local_routes[1], nil)
	t.eq(plan.batch.forced[cluster_id], pinned.id)
	t.eq(plan.batch.snapshot[pinned.id].context_epoch, pinned.context_epoch)
	local observed = cluster.apply(m, plan.batch, {
		{ cluster_id = cluster_id, action = "attach", topic_id = pinned.id,
			progress = { summary = "灰度继续观察", evidence = { { chat_id = "oc_team", message_id = "p1" } } } },
	}, { cfg = m.cfg, now = NOW })
	t.eq(observed.ok, true)
	assert(table.find(pinned.buckets["oc_team"].message_ids, "p1") ~= nil)
	t.eq(pinned.progress[1].summary, "灰度继续观察")

	-- Manual-only chats stay local and evidence-only.
	local manual = model()
	manual.cfg.rules["oc_manual"] = { mode = "manual", name = "手工" }
	local manual_topic = new_topic(manual, "Manual", "oc_manual", { topic_message("m1") })
	manual.split_constraints.thread_route_overrides["oc_manual:root-m"] = manual_topic.id
	add_pending(manual, "m2", { chat = "oc_manual", root_id = "root-m" })
	local manual_plan = cluster.next(manual, manual.cfg)
	assert(manual_plan)
	t.eq(#manual_plan.local_routes, 1)
	t.eq(manual_plan.batch, nil)
end)

t.test("parse_routes requires an explicit progress answer from the model", function()
	local ok, err = cluster.parse_routes({ routes = {
		{ cluster_id = "c1", action = "noise" },
	} })
	t.eq(ok, nil)
	assert(string.find(tostring(err), "进展", 1, true) ~= nil)
	local with_unchanged = cluster.parse_routes({ routes = {
		{ cluster_id = "c1", action = "noise", progress = "unchanged" },
	} })
	assert(with_unchanged)
	local with_change = cluster.parse_routes({ routes = {
		{ cluster_id = "c1", action = "attach", topic_id = "t1",
			progress = { summary = "已确认", evidence = { { chat_id = "c", message_id = "m" } } } },
	} })
	assert(with_change)
end)

t.done()
