--!strict
-- Per-unit candidate allowsets: genuinely unit-specific shortlists, a shared
-- union of descriptive cards, and frozen attach/related validation enforced by
-- both the full and the partial route transaction and by the prompt payload.
local t = require("./t")
local schema = require("../src/shared/schema")
local snapshot = require("../src/core/snapshot")
local topic = require("../src/core/topic")
local cluster = require("../src/core/cluster")
local input = require("../src/services/topicizer_input")

local NOW = 1793527200

local function cfg(now: number?): any
	local settings: { [string]: any } = {}
	for _, field in schema.FIELDS do
		settings[field.id] = field.default
	end
	settings.agent_enabled = true
	return { settings = settings, rules = {}, stars = {}, now = now or NOW, visible = true }
end

local function model(now: number?): any
	local m = snapshot.empty(cfg(now))
	m.me = "ou_me"
	m.loaded = true
	return m
end

local function msg(id: string, chat: string, content: string): any
	return {
		id = id, chat_id = chat, chat_name = chat, chat_type = "group",
		sender_id = "ou_p", sender_name = "张三", sender_type = "user",
		time = "2026-11-01 10:00:00", content = content,
		mention = false, deleted = false, mine = false, at_all = false, images = {}, root_id = id,
	}
end

local function pending(m: any, cid: string, chat: string, entities: { string }?, root_id: string?): any
	local message = msg(cid, chat, "消息 " .. cid)
	m.pending_clusters[cid] = {
		cluster_id = cid, chat_id = chat, chat_name = chat, chat_type = "group",
		messages = { message }, entities = entities or {}, root_id = root_id or cid,
		mention = false, generation = 1,
	}
	return message
end

local function topic_of(m: any, title: string, chat: string, entities: { string }?, participants: { string }?, disposition: string?): any
	local item = topic.new(m, {
		title = title,
		buckets = { { chat_id = chat, chat_name = chat, chat_type = "group", messages = { msg(title .. "-seed", chat, "seed") } } },
	}, m.cfg.now)
	item.signals.entities = entities or {}
	item.signals.participant_ids = participants or {}
	item.updated_at = "2026-11-01 09:00:00"
	if disposition then
		(item :: any).disposition = disposition
	end
	return item
end

t.test("recall gives each unit its own allowset and only shares the card union", function()
	local m = model()
	pending(m, "a1", "ca")
	pending(m, "b1", "cb")
	local a = topic_of(m, "A", "ca")
	local b = topic_of(m, "B", "cb")
	-- Participant-only match: the same participant is in every chat, but this
	-- weak signal must never grant attach permission.
	local c = topic_of(m, "C", "cc", {}, { "ou_p" })
	local batch = cluster.next(m, m.cfg).batch
	local active_ids: { [string]: boolean } = {}
	for _, card in batch.active do
		active_ids[card.id] = true
	end
	-- Descriptions are shared across the whole batch.
	t.eq(active_ids[a.id], true)
	t.eq(active_ids[b.id], true)
	t.eq(active_ids[c.id], true)
	t.eq(batch.snapshot[c.id] ~= nil, true)
	-- Permission is unit-specific.
	t.eq(batch.allowed_by_unit["a1"][a.id], true)
	t.eq(batch.allowed_by_unit["a1"][b.id], nil)
	t.eq(batch.allowed_by_unit["b1"][b.id], true)
	t.eq(batch.allowed_by_unit["b1"][a.id], nil)
	t.eq(batch.allowed_by_unit["a1"][c.id], nil)
	t.eq(batch.allowed_by_unit["b1"][c.id], nil)
end)

t.test("an exact entity is a legitimate cross-chat candidate", function()
	local m = model()
	pending(m, "a1", "ca", { "FEISHU-1" })
	local b = topic_of(m, "B", "cb", { "FEISHU-1" })
	local batch = cluster.next(m, m.cfg).batch
	t.eq(batch.allowed_by_unit["a1"][b.id], true)
	local res = cluster.apply_partial(m, batch, {
		{ cluster_id = "a1", action = "attach", topic_id = b.id, progress = "unchanged" },
	}, { cfg = m.cfg, now = m.cfg.now })
	t.eq(res.ok, true)
	-- The new evidence lands in the topic under its own chat bucket.
	t.eq(b.buckets.ca.messages[1].id, "a1")
end)

t.test("a thread already owned by a topic is a strong cross-chat candidate", function()
	local m = model()
	local owner = topic_of(m, "A", "cx")
	owner.buckets.cx.message_ids = { "root-1" }
	pending(m, "ca:root-1", "ca", nil, "root-1")
	local batch = cluster.next(m, m.cfg).batch
	t.eq(batch.allowed_by_unit["ca:root-1"][owner.id], true)
	local res = cluster.apply_partial(m, batch, {
		{ cluster_id = "ca:root-1", action = "attach", topic_id = owner.id, progress = "unchanged" },
	}, { cfg = m.cfg, now = m.cfg.now })
	t.eq(res.ok, true)
	t.eq(owner.buckets.ca.messages[1].id, "ca:root-1")
end)

t.test("cluster.next freezes a pinned target into the unit allowset", function()
	local m = model()
	local pinned = topic_of(m, "P", "cx")
	pending(m, "ca:r", "ca", nil, "r")
	m.split_constraints.thread_route_overrides["ca:r"] = pinned.id
	local batch = cluster.next(m, m.cfg).batch
	t.eq(batch.forced["ca:r"], pinned.id)
	t.eq(batch.allowed_by_unit["ca:r"][pinned.id], true)
	t.eq(batch.snapshot[pinned.id] ~= nil, true)
	local res = cluster.apply_partial(m, batch, {
		{ cluster_id = "ca:r", action = "attach", topic_id = pinned.id, progress = "unchanged" },
	}, { cfg = m.cfg, now = m.cfg.now })
	t.eq(res.ok, true)
end)

t.test("apply_partial rejects a foreign unit's exclusive candidate and isolates", function()
	local m = model()
	pending(m, "a1", "ca")
	pending(m, "b1", "cb")
	local a = topic_of(m, "A", "ca")
	local b = topic_of(m, "B", "cb")
	local batch = cluster.next(m, m.cfg).batch
	local res = cluster.apply_partial(m, batch, {
		{ cluster_id = "a1", action = "attach", topic_id = b.id, progress = "unchanged" },
		{ cluster_id = "b1", action = "noise", progress = "unchanged" },
	}, { cfg = m.cfg, now = m.cfg.now })
	t.eq(res.ok, true)
	assert(res.failed["a1"] ~= nil)
	t.eq(res.committed[1], "b1")
	t.eq(m.pending_clusters["a1"] ~= nil, true)
	t.eq(m.pending_clusters["b1"], nil)
	t.eq(#b.buckets.cb.message_ids, 1)
	t.eq(#a.buckets.ca.message_ids, 1)

	-- A later crossed reply that fails every unit consumes nothing.
	local retry = cluster.next(m, m.cfg).batch
	local crossed = cluster.apply_partial(m, retry, {
		{ cluster_id = "a1", action = "attach", topic_id = b.id, progress = "unchanged" },
	}, { cfg = m.cfg, now = m.cfg.now })
	t.eq(crossed.ok, false)
	t.eq(m.pending_clusters["a1"] ~= nil, true)
end)

t.test("full cluster.apply enforces the same frozen allowsets atomically", function()
	local m = model()
	pending(m, "a1", "ca")
	pending(m, "b1", "cb")
	local b = topic_of(m, "B", "cb")
	local batch = cluster.next(m, m.cfg).batch
	local res = cluster.apply(m, batch, {
		{ cluster_id = "a1", action = "attach", topic_id = b.id, progress = "unchanged" },
		{ cluster_id = "b1", action = "noise", progress = "unchanged" },
	}, { cfg = m.cfg, now = m.cfg.now })
	t.eq(res.ok, false)
	t.eq(m.pending_clusters["a1"] ~= nil, true)
	t.eq(m.pending_clusters["b1"] ~= nil, true)
	t.eq(#b.buckets.cb.message_ids, 1)
end)

t.test("related topics are limited to the unit's own candidates", function()
	local m = model()
	pending(m, "a1", "ca", { "FEISHU-1" })
	pending(m, "a2", "ca")
	local settled = topic_of(m, "S", "cb", { "FEISHU-1" }, nil, "replied")
	local batch = cluster.next(m, m.cfg).batch
	t.eq(batch.allowed_by_unit["a1"][settled.id], true)
	t.eq(batch.allowed_by_unit["a2"][settled.id], nil)
	local res = cluster.apply_partial(m, batch, {
		{ cluster_id = "a1", action = "create", temp_id = "n1", title = "延续", related_topic_ids = { settled.id }, progress = "unchanged" },
		{ cluster_id = "a2", action = "create", temp_id = "n2", title = "无关", related_topic_ids = { settled.id }, progress = "unchanged" },
	}, { cfg = m.cfg, now = m.cfg.now })
	t.eq(res.ok, true)
	assert(res.failed["a2"] ~= nil)
	t.eq(m.pending_clusters["a2"] ~= nil, true)
	t.eq(#res.created, 1)
	local made = m.topics[#m.topics]
	assert(made.related_topics and #made.related_topics == 1)
	t.eq(made.related_topics[1].id, settled.id)
end)

t.test("sixteen units: a foreign exclusive candidate is rejected while unrelated successes commit", function()
	local m = model()
	for i = 1, 16 do
		pending(m, "u" .. tostring(i), if i == 16 then "cb" else "ca")
	end
	local b = topic_of(m, "B", "cb")
	local batch = cluster.next(m, m.cfg).batch
	t.eq(#batch.units, 16)
	t.eq(batch.allowed_by_unit["u1"][b.id], nil)
	t.eq(batch.allowed_by_unit["u16"][b.id], true)
	local routes: { any } = {}
	for i = 1, 16 do
		table.insert(routes, if i == 1
			then { cluster_id = "u1", action = "attach", topic_id = b.id, progress = "unchanged" }
			else { cluster_id = "u" .. tostring(i), action = "noise", progress = "unchanged" })
	end
	local res = cluster.apply_partial(m, batch, routes, { cfg = m.cfg, now = m.cfg.now })
	t.eq(res.ok, true)
	assert(res.failed["u1"] ~= nil)
	t.eq(#res.committed, 15)
	t.eq(m.pending_clusters["u1"] ~= nil, true)
	t.eq(#b.buckets.cb.message_ids, 1)
end)

t.test("the payload carries per-unit allowsets and the frozen batch clock in both modes", function()
	local m = model()
	pending(m, "a1", "ca")
	pending(m, "b1", "cb")
	local a = topic_of(m, "A", "ca")
	local b = topic_of(m, "B", "cb")
	local batch = cluster.next(m, m.cfg).batch
	t.eq(batch.now, m.cfg.now)
	local expected_now = os.date("%Y-%m-%d %H:%M", m.cfg.now :: number)
	for _, compact in { false, true } do
		local payload = input.build(batch, compact)
		t.eq(payload.now, expected_now)
		local by_id: { [string]: any } = {}
		for _, card in payload.clusters do
			by_id[card.cluster_id] = card
		end
		t.eq(table.concat(by_id["a1"].allowed_topic_ids, ","), a.id)
		t.eq(table.concat(by_id["b1"].allowed_topic_ids, ","), b.id)
	end
end)

t.test("a legacy payload without a frozen clock still renders a time", function()
	local legacy = input.build({
		me = "ou_me", active = {}, settled = {}, constraints = { pairs = {} },
		units = { { cluster_id = "c1", chat_id = "c1", chat_name = "群", chat_type = "group",
			root_id = "r", messages = { msg("m1", "c1", "内容") } } },
	}, false)
	t.eq(type(legacy.now), "string")
	t.eq(legacy.clusters[1].allowed_topic_ids ~= nil, true)
end)

t.done()
