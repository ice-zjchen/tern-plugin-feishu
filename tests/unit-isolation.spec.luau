-- F2: a content-invalid unit is isolated only through independent (solo)
-- attempts. Mixed-batch errors merely persist a zero-count marker; blocked
-- dependents and shared collisions never accrue failures; stale frozen input
-- never counts; the least-recent marked unit is retried solo while ordinary
-- heads batch around markers that are not due yet.
local t = require("./t")
local schema = require("../src/shared/schema")
local snapshot = require("../src/core/snapshot")
local chunker = require("../src/core/chunker")
local cluster = require("../src/core/cluster")
local update = require("../src/core/update")

local NOW = 1793527200

local function cfg(extra: { [string]: any }?): any
	local settings: { [string]: any } = {}
	for _, field in schema.FIELDS do
		settings[field.id] = field.default
	end
	settings.agent_enabled = true
	if extra then
		for k, v in extra do settings[k] = v end
	end
	return { settings = settings, rules = {}, stars = {}, now = NOW, visible = true }
end

local function make_model(): any
	local m = snapshot.empty(cfg())
	m.me = "ou_me"
	m.loaded = true
	return m
end

local function make_msg(id: string, content: string): any
	return {
		id = id, chat_id = "c", chat_name = "群", chat_type = "group",
		sender_id = "ou_a", sender_name = "张三", sender_type = "user",
		time = "2026-11-01 10:00:00", content = content, mention = false,
		deleted = false, mine = false, at_all = false, images = {}, root_id = id,
	}
end

local function add(m: any, cid: string): any
	m.pending_clusters[cid] = {
		cluster_id = cid, chat_id = "c", chat_name = "群", chat_type = "group",
		messages = { make_msg(cid, cid) }, entities = {}, root_id = cid,
		mention = false, generation = 1,
	}
	return m.pending_clusters[cid]
end

local function plan_for(m: any, opts: any?): any
	local plan = cluster.next(m, m.cfg, opts)
	assert(plan ~= nil and plan.batch ~= nil, "expected a model batch")
	return plan
end

local function bad_create(cid: string): any
	return { cluster_id = cid, action = "create", temp_id = "badtemp", title = "", entities = {}, progress = "unchanged" }
end

local function marker(m: any, cid: string): any
	return m.unit_failures and m.unit_failures[cid]
end

t.test("mixed content failure marks a solo retry without consuming the budget", function()
	local m = make_model()
	add(m, "bad")
	add(m, "good")
	local plan = plan_for(m)
	t.eq(#plan.batch.units, 2, "mixed dispatch")
	local res = cluster.apply_partial(m, plan.batch, {
		bad_create("bad"),
		{ cluster_id = "good", action = "noise", progress = "unchanged" },
	}, { cfg = m.cfg, now = m.cfg.now })
	t.eq(res.ok, true)
	t.eq(m.pending_clusters["good"], nil, "sibling committed")
	t.eq(m.pending_clusters["bad"] ~= nil, true)
	local f = marker(m, "bad")
	t.eq(f ~= nil and f.count, 0, "mixed failure records zero count")
	t.eq(type(f.frozen_key) == "string" and #f.frozen_key > 0, true, "marker carries frozen_key")
	t.eq(m.quarantined, nil)
end)

t.test("fresh batches interleave with the marked solo attempt until quarantine", function()
	local m = make_model()
	add(m, "bad")
	add(m, "good1")
	local mixed = plan_for(m)
	for _, unit in mixed.batch.units do
		m.pending_clusters[unit.cluster_id].last_scheduled_at = NOW
	end
	cluster.apply_partial(m, mixed.batch, {
		bad_create("bad"),
		{ cluster_id = "good1", action = "noise", progress = "unchanged" },
	}, { cfg = m.cfg, now = m.cfg.now })
	t.eq(marker(m, "bad").count, 0)

	-- A newer arrival is less recently scheduled, so fresh work is dispatched
	-- first and the marker is skipped rather than charged by a mixed batch.
	for attempt = 1, 3 do
		local cid = "fresh" .. tostring(attempt)
		add(m, cid)
		local fresh = plan_for(m)
		t.eq(#fresh.batch.units, 1, "fresh work batches around the skipped marker")
		t.eq(fresh.batch.units[1].cluster_id, cid)
		t.eq(marker(m, "bad").count, attempt - 1, "a skipped marker never counts")
		for _, unit in fresh.batch.units do
			m.pending_clusters[unit.cluster_id].last_scheduled_at = NOW + attempt * 2
		end
		cluster.apply_partial(m, fresh.batch, {
			{ cluster_id = cid, action = "noise", progress = "unchanged" },
		}, { cfg = m.cfg, now = m.cfg.now })

		-- With fresh work drained the marker is the least recent head and gets
		-- a physically independent attempt.
		local solo = plan_for(m)
		t.eq(#solo.batch.units, 1, "marked head is retried alone")
		t.eq(solo.batch.units[1].cluster_id, "bad")
		for _, unit in solo.batch.units do
			m.pending_clusters[unit.cluster_id].last_scheduled_at = NOW + attempt * 2 + 1
		end
		cluster.apply_partial(m, solo.batch, { bad_create("bad") }, { cfg = m.cfg, now = m.cfg.now })
		if attempt < 3 then
			t.eq(marker(m, "bad").count, attempt, "solo attempt " .. tostring(attempt))
			t.eq(m.quarantined, nil)
			t.eq(m.pending_clusters["bad"] ~= nil, true)
		end
	end
	t.eq(m.pending_clusters["bad"], nil, "third solo failure quarantines")
	t.eq(marker(m, "bad"), nil, "counter retired")
	t.eq(m.quarantined["bad"].failures, 3)
	t.eq(m.pending_clusters["fresh3"], nil, "fresh work kept advancing")
end)

t.test("good sibling success never clears another unit's isolation marker", function()
	local m = make_model()
	add(m, "bad")
	add(m, "good")
	local plan = plan_for(m)
	for _, unit in plan.batch.units do
		m.pending_clusters[unit.cluster_id].last_scheduled_at = NOW
	end
	cluster.apply_partial(m, plan.batch, {
		bad_create("bad"),
		{ cluster_id = "good", action = "noise", progress = "unchanged" },
	}, { cfg = m.cfg, now = m.cfg.now })
	t.eq(marker(m, "bad").count, 0)
	local solo = plan_for(m)
	t.eq(#solo.batch.units, 1)
	m.pending_clusters["bad"].last_scheduled_at = NOW + 1
	cluster.apply_partial(m, solo.batch, { bad_create("bad") }, { cfg = m.cfg, now = m.cfg.now })
	t.eq(marker(m, "bad").count, 1)
	-- A newer sibling is dispatched first and succeeds, but never touches it.
	add(m, "good2")
	local fresh = plan_for(m)
	t.eq(#fresh.batch.units, 1, "fresh sibling batches around the marker")
	t.eq(fresh.batch.units[1].cluster_id, "good2")
	cluster.apply_partial(m, fresh.batch, {
		{ cluster_id = "good2", action = "noise", progress = "unchanged" },
	}, { cfg = m.cfg, now = m.cfg.now })
	t.eq(m.pending_clusters["good2"], nil)
	t.eq(marker(m, "bad").count, 1, "sibling success leaves the marker intact")
	-- The marker is still the least recent remaining unit and retries solo.
	local retry = plan_for(m)
	t.eq(#retry.batch.units, 1)
	t.eq(retry.batch.units[1].cluster_id, "bad")
end)

t.test("stale frozen input records neither count nor marker", function()
	local m = make_model()
	add(m, "bad")
	add(m, "good")
	local plan = plan_for(m)
	t.eq(#plan.batch.units, 2)
	-- Editing the frozen message itself invalidates the unit's version.
	m.pending_clusters["bad"].messages[1].content = "本地已发现编辑"
	local res = cluster.apply_partial(m, plan.batch, {
		bad_create("bad"),
		{ cluster_id = "good", action = "noise", progress = "unchanged" },
	}, { cfg = m.cfg, now = m.cfg.now })
	t.eq(res.ok, true)
	t.eq(res.failed["bad"].kind, "stale")
	t.eq(next(m.unit_failures or {}), nil, "edited input is not a failure verdict")
	t.eq(m.pending_clusters["bad"] ~= nil, true)
end)

t.test("creator counts only through solo attempts; dependents stay unmarked", function()
	local m = make_model()
	add(m, "creator")
	add(m, "dep")
	add(m, "good1")
	local mixed = plan_for(m)
	t.eq(#mixed.batch.units, 3)
	for _, unit in mixed.batch.units do
		m.pending_clusters[unit.cluster_id].last_scheduled_at = NOW
	end
	local res = cluster.apply_partial(m, mixed.batch, {
		bad_create("creator"),
		{ cluster_id = "dep", action = "attach", temp_id = "badtemp", progress = "unchanged" },
		{ cluster_id = "good1", action = "noise", progress = "unchanged" },
	}, { cfg = m.cfg, now = m.cfg.now })
	t.eq(res.ok, true)
	t.eq(res.blocked["dep"] ~= nil, true)
	t.eq(res.failed["dep"], nil, "dependent not blamed")
	t.eq(marker(m, "creator").count, 0, "mixed creator failure marks, does not count")
	t.eq(marker(m, "dep"), nil, "dependent never marked")
	-- Unscheduled work is dispatched first: the blocked dependent is re-routed
	-- as ordinary work while the creator's marker is skipped.
	add(m, "fresh")
	local ordinary = plan_for(m)
	t.eq(#ordinary.batch.units, 2)
	t.eq(ordinary.batch.units[1].cluster_id, "fresh")
	t.eq(ordinary.batch.units[2].cluster_id, "dep")
	cluster.apply_partial(m, ordinary.batch, {
		{ cluster_id = "fresh", action = "noise", progress = "unchanged" },
		{ cluster_id = "dep", action = "noise", progress = "unchanged" },
	}, { cfg = m.cfg, now = m.cfg.now })
	t.eq(m.pending_clusters["dep"], nil)
	t.eq(m.pending_clusters["fresh"], nil)
	for attempt = 1, 3 do
		local plan = plan_for(m)
		t.eq(#plan.batch.units, 1, "creator retried solo once fresh work drains")
		t.eq(plan.batch.units[1].cluster_id, "creator")
		m.pending_clusters["creator"].last_scheduled_at = NOW + 10 + attempt
		cluster.apply_partial(m, plan.batch, { bad_create("creator") }, { cfg = m.cfg, now = m.cfg.now })
		if attempt < 3 then
			t.eq(marker(m, "creator").count, attempt)
		end
	end
	t.eq(m.pending_clusters["creator"], nil, "creator quarantined")
	t.eq(m.quarantined["creator"] ~= nil, true)
end)

t.test("shared collisions mark both units for solo retry without counting", function()
	local m = make_model()
	add(m, "a")
	add(m, "b")
	local plan = plan_for(m)
	local res = cluster.apply_partial(m, plan.batch, {
		{ cluster_id = "a", action = "create", temp_id = "dup", title = "甲", entities = {}, progress = "unchanged" },
		{ cluster_id = "b", action = "create", temp_id = "dup", title = "乙", entities = {}, progress = "unchanged" },
	}, { cfg = m.cfg, now = m.cfg.now })
	t.eq(res.ok, false)
	t.eq(marker(m, "a").count, 0)
	t.eq(marker(m, "b").count, 0)
	t.eq(m.quarantined, nil)
	-- Solo retries can resolve the collision without any unit reaching 3.
	local solo = plan_for(m)
	t.eq(#solo.batch.units, 1)
	local cid = solo.batch.units[1].cluster_id
	local ok = cluster.apply_partial(m, solo.batch, {
		{ cluster_id = cid, action = "create", temp_id = "solo_" .. cid, title = "独立", entities = {}, progress = "unchanged" },
	}, { cfg = m.cfg, now = m.cfg.now })
	t.eq(ok.ok, true)
	t.eq(marker(m, cid), nil, "solo success clears that unit's marker")
end)

t.test("marked units rotate fairly by least recent schedule", function()
	local m = make_model()
	add(m, "a")
	add(m, "b")
	m.pending_clusters["a"].last_scheduled_at = 200
	m.pending_clusters["b"].last_scheduled_at = 100
	m.unit_failures = {
		a = { frozen_key = require("../src/core/chunker").frozen_key(m.pending_clusters["a"].messages), count = 1 },
		b = { frozen_key = require("../src/core/chunker").frozen_key(m.pending_clusters["b"].messages), count = 0 },
	}
	local first = plan_for(m)
	t.eq(#first.batch.units, 1)
	t.eq(first.batch.units[1].cluster_id, "b", "oldest marker first")
	m.pending_clusters["b"].last_scheduled_at = 300
	local second = plan_for(m)
	t.eq(#second.batch.units, 1)
	t.eq(second.batch.units[1].cluster_id, "a", "rotation resumes")
end)

t.test("zero-count marker survives a snapshot round-trip and clears on solo success", function()
	local m = make_model()
	add(m, "bad")
	add(m, "good")
	local plan = plan_for(m)
	cluster.apply_partial(m, plan.batch, {
		bad_create("bad"),
		{ cluster_id = "good", action = "noise", progress = "unchanged" },
	}, { cfg = m.cfg, now = m.cfg.now })
	local key = marker(m, "bad").frozen_key
	local restored: any = snapshot.decode(snapshot.encode(m), m.cfg)
	local restored_fails = assert(restored.unit_failures)
	t.eq(restored_fails["bad"].count, 0)
	t.eq(restored_fails["bad"].frozen_key, key)
	local solo = plan_for(restored)
	t.eq(#solo.batch.units, 1)
	local ok = cluster.apply_partial(restored, solo.batch, {
		{ cluster_id = "bad", action = "create", temp_id = "t", title = "完成", entities = {}, progress = "unchanged" },
	}, { cfg = restored.cfg, now = restored.cfg.now })
	t.eq(ok.ok, true)
	t.eq(restored.unit_failures["bad"], nil)
end)

t.test("update persists a mixed marker and defers its solo retry behind fresh work", function()
	local m = make_model()
	add(m, "bad")
	add(m, "good")
	update.apply(m, { type = "continue" })
	m.cfg.now += 46
	update.apply(m, { type = "wake" })
	local req = m.cluster_request
	assert(req ~= nil and #req.batch.units == 2)
	local out = update.apply(m, { type = "clustered", gen = req.gen, batch = req.batch, routes = {
		bad_create("bad"),
		{ cluster_id = "good", action = "noise", progress = "unchanged" },
	} })
	t.eq(m.unit_failures["bad"].count, 0)
	t.eq(m.pending_clusters["good"], nil)
	local saved = false
	for _, eff in out do if eff.type == "save-now" then saved = true end end
	t.eq(saved, true, "marker persisted")

	-- The newer arrival is less recently scheduled, so it is dispatched first
	-- and the marked unit is skipped instead of preempting it.
	add(m, "fresh")
	m.cfg.now += 46
	update.apply(m, { type = "wake" })
	req = m.cluster_request
	assert(req ~= nil, "fresh unit dispatched around the skipped marker")
	t.eq(#req.batch.units, 1)
	t.eq(req.batch.units[1].cluster_id, "fresh")
	update.apply(m, { type = "clustered", gen = req.gen, batch = req.batch, routes = {
		{ cluster_id = "fresh", action = "noise", progress = "unchanged" },
	} })
	t.eq(m.pending_clusters["fresh"], nil)
	t.eq(m.unit_failures["bad"].count, 0, "skipped marker untouched")

	m.cfg.now += 46
	update.apply(m, { type = "wake" })
	req = m.cluster_request
	assert(req ~= nil, "solo retry dispatched once fresh work drains")
	t.eq(#req.batch.units, 1, "physically independent attempt")
	t.eq(req.batch.units[1].cluster_id, "bad")
	update.apply(m, { type = "clustered", gen = req.gen, batch = req.batch, routes = { bad_create("bad") } })
	t.eq(m.unit_failures["bad"].count, 1)
end)

t.test("a failed answer never keeps a stale marker, while an untouched sibling's marker stays", function()
	local m = make_model()
	local a = add(m, "a")
	add(m, "b")
	local key_a = chunker.frozen_key(a.messages)
	m.unit_failures = {
		a = { frozen_key = key_a, count = 0 },
		b = { frozen_key = chunker.frozen_key(m.pending_clusters["b"].messages), count = 0 },
	}
	a.messages[1].content = "本地已发现编辑"
	local dispatched = { cluster_id = "a", chat_id = "c", messages = { { id = "a", time = "2026-11-01 10:00:00", content = "旧内容" } } }
	cluster.record_single_unit_failure(m, dispatched, key_a, "JSON 解析失败", m.cfg.now)
	t.eq(m.unit_failures["a"], nil, "edited input's stale marker removed")
	t.eq(m.unit_failures["b"] ~= nil, true, "untouched sibling keeps its marker")
end)

t.test("whole-response content error splits a multi-unit batch without blaming units", function()
	local m = make_model()
	add(m, "a")
	add(m, "b")
	update.apply(m, { type = "continue" })
	m.cfg.now += 46
	update.apply(m, { type = "wake" })
	local req = m.cluster_request
	assert(req ~= nil and #req.batch.units == 2)
	update.apply(m, { type = "clustered", gen = req.gen, batch = req.batch, error = "聚类返回不是 JSON 对象。" })
	t.eq(m.cluster_split_limit, 1)
	t.eq(next(m.unit_failures or {}), nil, "no unit blamed for an unparseable batch")
	t.eq(m.pending_clusters["a"] ~= nil and m.pending_clusters["b"] ~= nil, true)
end)

t.test("a stale marker is ordinary work, not a skipped isolation unit", function()
	local m = make_model()
	add(m, "a")
	add(m, "b")
	m.unit_failures = { a = { frozen_key = "旧版本", count = 1 } }
	local plan = plan_for(m)
	t.eq(#plan.batch.units, 2, "a stale marker never hides its unit from the batch")
	t.eq(plan.batch.units[1].cluster_id, "a")
	t.eq(plan.batch.units[2].cluster_id, "b")
end)

t.test("sixteen marked units rotate solo while fresh work and quarantine both advance", function()
	local m = make_model()
	for i, cid in { "fresh1", "fresh2" } do
		add(m, cid).last_scheduled_at = i - 1
	end
	local bad: { string } = {}
	m.unit_failures = {}
	for i = 1, 16 do
		local cid = string.format("bad%02d", i)
		local unit = add(m, cid)
		unit.last_scheduled_at = 9 + i
		table.insert(bad, cid)
		m.unit_failures[cid] = { frozen_key = chunker.frozen_key(unit.messages), count = 0 }
	end
	local clock = NOW
	local function stamp(units: { any })
		for _, unit in units do
			clock += 1
			m.pending_clusters[unit.cluster_id].last_scheduled_at = clock
		end
	end

	-- The ordinary head dispatches a bounded batch of healthy units only; all
	-- sixteen matching markers are skipped without consuming its budget.
	local first = plan_for(m)
	t.eq(#first.batch.units, 2, "marked units are skipped, not batched")
	t.eq(first.batch.units[1].cluster_id, "fresh1")
	t.eq(first.batch.units[2].cluster_id, "fresh2")
	t.eq(first.batch.frozen_keys["bad01"], nil, "skipped marker is never dispatched")
	stamp(first.batch.units)
	local ok = cluster.apply_partial(m, first.batch, {
		{ cluster_id = "fresh1", action = "noise", progress = "unchanged" },
		{ cluster_id = "fresh2", action = "noise", progress = "unchanged" },
	}, { cfg = m.cfg, now = m.cfg.now })
	t.eq(ok.ok, true)
	t.eq(m.pending_clusters["fresh1"], nil)
	t.eq(m.pending_clusters["fresh2"], nil)

	-- The marked side then rotates: each head is attempted alone, least recent
	-- first, so every poison unit gets its independent attempt in turn.
	for cycle = 1, 2 do
		for i, cid in bad do
			local plan = plan_for(m)
			t.eq(#plan.batch.units, 1, "marked head is a physically solo attempt")
			t.eq(plan.batch.units[1].cluster_id, cid, "rotation order in cycle " .. tostring(cycle))
			stamp(plan.batch.units)
			cluster.apply_partial(m, plan.batch, { bad_create(cid) }, { cfg = m.cfg, now = m.cfg.now })
			t.eq(marker(m, cid).count, cycle, "solo attempt " .. tostring(cycle) .. " counts toward budget")
		end
	end

	-- The third independent attempt still quarantines; rotation continues with
	-- the next marked unit instead of restarting the whole backlog.
	local third = plan_for(m)
	t.eq(third.batch.units[1].cluster_id, "bad01")
	cluster.apply_partial(m, third.batch, { bad_create("bad01") }, { cfg = m.cfg, now = m.cfg.now })
	t.eq(m.pending_clusters["bad01"], nil, "third solo failure quarantines")
	t.eq(marker(m, "bad01"), nil, "counter retired")
	t.eq(m.quarantined["bad01"].failures, 3)
	local after = plan_for(m)
	t.eq(after.batch.units[1].cluster_id, "bad02")
	t.eq(marker(m, "bad02").count, 2)
end)

t.done()
