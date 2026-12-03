-- P0 observation core invariants: partial commit, hot-thread prefix commit,
-- service vs content error handling, quarantine, dormancy, manual correction,
-- coverage views, and snapshot round-trip.
local t = require("./t")
local schema = require("../src/shared/schema")
local snapshot = require("../src/core/snapshot")
local topic = require("../src/core/topic")
local cluster = require("../src/core/cluster")
local views = require("../src/core/views")
local update = require("../src/core/update")

local function cfg(now: number?, extra_settings: { [string]: any }?): any
	local settings: { [string]: any } = {}
	for _, field in schema.FIELDS do
		settings[field.id] = field.default
	end
	settings.agent_enabled = true
	if extra_settings then
		for k, v in extra_settings do settings[k] = v end
	end
	return { settings = settings, rules = {}, stars = {}, now = now or 1793527200, visible = true }
end

local function make_model(now: number?, extra_settings: { [string]: any }?): any
	local m = snapshot.empty(cfg(now, extra_settings))
	m.me = "ou_me"
	m.loaded = true
	return m
end

local function make_msg(id: string, chat_id: string, chat_name: string, time_str: string, content: string, root_id: string?): any
	return {
		id = id,
		chat_id = chat_id,
		chat_name = chat_name,
		chat_type = "group",
		sender_id = "ou_a",
		sender_name = "张三",
		sender_type = "user",
		time = time_str,
		content = content,
		mention = false,
		deleted = false,
		mine = false,
		at_all = false,
		images = {},
		root_id = root_id or id,
	}
end

local function make_cluster(cid: string, chat_id: string, chat_name: string, messages: { any }): any
	return {
		cluster_id = cid,
		chat_id = chat_id,
		chat_name = chat_name,
		chat_type = "group",
		messages = messages,
		entities = {},
		root_id = messages[1].root_id or messages[1].id,
		mention = false,
		generation = 1,
	}
end

t.test("hot-thread prefix commit keeps trailing replies with readonly_context and target inheritance", function()
	local m = make_model(1793527200)
	local m1 = make_msg("m1", "c_test", "测试群", "2026-11-01 10:00:00", "压测结果怎样？", "m1")
	local m2 = make_msg("m2", "c_test", "测试群", "2026-11-01 10:01:00", "错误率偏高，要回滚吗？", "m1")
	m.pending_clusters["c_test:m1"] = make_cluster("c_test:m1", "c_test", "测试群", { m1, m2 })

	local plan = cluster.next(m, m.cfg)
	t.eq(plan ~= nil and plan.batch ~= nil, true)

	-- While in flight, a new reply m3 arrives in the same hot thread!
	local m3 = make_msg("m3", "c_test", "测试群", "2026-11-01 10:02:00", "回滚吧", "m1")
	table.insert(m.pending_clusters["c_test:m1"].messages, m3)

	local res = cluster.apply_partial(m, plan.batch, {
		{ cluster_id = "c_test:m1", action = "create", temp_id = "new_1", title = "压测异常", entities = {}, progress = "unchanged" },
	}, { cfg = m.cfg, now = m.cfg.now })

	t.eq(res.ok, true)
	t.eq(#res.created, 1)
	local tid = res.created[1]
	-- Successor remains pending with only m3, pinned to tid, and carries m1..m2 as readonly_context!
	local succ = m.pending_clusters["c_test:m1"]
	t.eq(succ ~= nil, true)
	t.eq(#succ.messages, 1)
	t.eq(succ.messages[1].id, "m3")
	t.eq(succ.pinned_topic_id, tid)
	t.eq(succ.readonly_context ~= nil and #succ.readonly_context, 2)
	t.eq(succ.readonly_context[2].id, "m2")

	-- Noise prefix must NOT inherit a target on the successor!
	local n1 = make_msg("n1", "c_chat", "水群", "2026-11-01 10:00:00", "早安", "n1")
	m.pending_clusters["c_chat:n1"] = make_cluster("c_chat:n1", "c_chat", "水群", { n1 })
	local plan2 = cluster.next(m, m.cfg)
	local n2 = make_msg("n2", "c_chat", "水群", "2026-11-01 10:01:00", "顺便说下发布挂了", "n1")
	table.insert(m.pending_clusters["c_chat:n1"].messages, n2)

	local res2 = cluster.apply_partial(m, plan2.batch, {
		{ cluster_id = "c_test:m1", action = "attach", topic_id = tid, progress = { summary = "确认回滚。", evidence = { { chat_id = "c_test", message_id = "m3" } } } },
		{ cluster_id = "c_chat:n1", action = "noise", progress = "unchanged" },
	}, { cfg = m.cfg, now = m.cfg.now })
	t.eq(res2.ok, true)
	t.eq(m.pending_clusters["c_test:m1"], nil)
	local noise_succ = m.pending_clusters["c_chat:n1"]
	t.eq(noise_succ ~= nil, true)
	t.eq(noise_succ.pinned_topic_id, nil)
	t.eq(#noise_succ.messages, 1)
	t.eq(noise_succ.messages[1].id, "n2")
end)

t.test("partial commit isolates creator failure and blocks dependents without penalizing unrelated units", function()
	local m = make_model(1793527200)
	local a = make_msg("a1", "c1", "群A", "2026-11-01 10:00:00", "坏标题事件", "a1")
	local b = make_msg("b1", "c1", "群A", "2026-11-01 10:01:00", "依赖坏标题", "b1")
	local c = make_msg("c1", "c2", "群B", "2026-11-01 10:02:00", "正常独立事件", "c1")
	m.pending_clusters["c1:a1"] = make_cluster("c1:a1", "c1", "群A", { a })
	m.pending_clusters["c1:b1"] = make_cluster("c1:b1", "c1", "群A", { b })
	m.pending_clusters["c2:c1"] = make_cluster("c2:c1", "c2", "群B", { c })

	local plan = cluster.next(m, m.cfg)
	local res = cluster.apply_partial(m, plan.batch, {
		{ cluster_id = "c1:a1", action = "create", temp_id = "bad_1", title = "", entities = {}, progress = "unchanged" },
		{ cluster_id = "c1:b1", action = "attach", temp_id = "bad_1", progress = "unchanged" },
		{ cluster_id = "c2:c1", action = "create", temp_id = "good_1", title = "独立发布", entities = {}, progress = "unchanged" },
	}, { cfg = m.cfg, now = m.cfg.now })

	t.eq(res.ok, true)
	t.eq(#res.created, 1)
	t.eq(m.pending_clusters["c2:c1"], nil) -- unrelated unit committed!
	t.eq(m.pending_clusters["c1:a1"] ~= nil, true) -- invalid creator remains
	t.eq(m.pending_clusters["c1:b1"] ~= nil, true) -- dependent blocked, not lost
	t.eq(res.blocked["c1:b1"] ~= nil, true)
	t.eq(res.failed["c1:b1"], nil) -- dependent NOT blamed for creator failure
end)

t.test("service 429 backs off without splitting; content error splits and quarantines single unit after 3 failures", function()
	local m = make_model(1793527200)
	m.pending_clusters["c1:m1"] = make_cluster("c1:m1", "c1", "群1", { make_msg("m1", "c1", "群1", "2026-11-01 10:00:00", "消息1", "m1") })
	m.pending_clusters["c1:m2"] = make_cluster("c1:m2", "c1", "群1", { make_msg("m2", "c1", "群1", "2026-11-01 10:01:00", "消息2", "m2") })

	-- Open debounce and dispatch 2-unit batch
	update.apply(m, { type = "continue" })
	m.cfg.now += 46
	local out = update.apply(m, { type = "continue" })
	local req: any = nil
	for _, eff in out do if eff.type == "cluster" then req = eff end end
	t.eq(req ~= nil, true)
	t.eq(#req.batch.units, 2)

	-- 429 service error: backoff, NO split, NO quarantine
	update.apply(m, { type = "clustered", gen = req.gen, batch = req.batch, error = "HTTP 429 rate limit", retry_after = 60 })
	t.eq(m.cluster_fail_streak, 1)
	t.eq(m.cluster_split_limit, nil)
	t.eq(m.cluster_backoff_until, m.cfg.now + 60)
	t.eq(m.quarantined, nil)

	-- After backoff, dispatch again and hit unparseable content error -> splits to 1 unit
	m.cfg.now += 61
	out = update.apply(m, { type = "continue" })
	req = nil
	for _, eff in out do if eff.type == "cluster" then req = eff end end
	t.eq(req ~= nil, true)
	update.apply(m, { type = "clustered", gen = req.gen, batch = req.batch, error = "聚类返回不是 JSON 对象。" })
	t.eq(m.cluster_split_limit, 1)
	t.eq(m.quarantined, nil)

	-- Single unit fails 3 times on same frozen input -> quarantined into 「未判定」
	for attempt = 1, 3 do
		m.cfg.now += 46
		out = update.apply(m, { type = "continue" })
		req = nil
		for _, eff in out do if eff.type == "cluster" then req = eff end end
		t.eq(req ~= nil and #req.batch.units, 1)
		-- Keep retrying the same first unit by advancing its sibling's schedule or targeting single pending
		if attempt == 1 then
			m.pending_clusters["c1:m2"] = nil
		end
		update.apply(m, { type = "clustered", gen = req.gen, batch = req.batch, error = "JSON 解析失败" })
	end
	t.eq(m.pending_clusters["c1:m1"], nil)
	t.eq(m.quarantined ~= nil and m.quarantined["c1:m1"] ~= nil, true)
	t.eq(m.quarantined["c1:m1"].failures, 3)

	-- Manual retry restores from quarantined back to pending
	update.apply(m, { type = "retry-quarantined", id = "c1:m1" })
	t.eq(m.quarantined["c1:m1"], nil)
	t.eq(m.pending_clusters["c1:m1"] ~= nil, true)
end)

t.test("5xx and timeout retain the frozen prefix across consecutive service retries", function()
	local m = make_model()
	local msg = make_msg("x", "c", "群", "2026-11-01 10:00:00", "检查")
	m.pending_clusters.x = make_cluster("x", "c", "群", {msg})
	update.apply(m, {type="continue"}); m.cfg.now += 46
	update.apply(m, {type="wake"})
	local first = m.cluster_request
	table.insert(m.pending_clusters.x.messages, make_msg("y", "c", "群", "2026-11-01 10:01:00", "回复", "x"))
	for step, err in {"HTTP 507", "network timeout"} do
		update.apply(m, {type="clustered", gen=m.cluster_request.gen, error=err})
		t.eq(m.cluster_request, nil)
		t.eq(m.cluster_backoff_until, m.cfg.now + 30 * step)
		m.cfg.now = m.cluster_backoff_until
		update.apply(m, {type="wake"})
		local retry = m.cluster_request
		t.eq(#retry.batch.units[1].messages, 1)
		t.eq(retry.batch.frozen_keys.x, first.batch.frozen_keys.x)
		t.eq(m.cluster_split_limit, nil)
		t.eq(next(m.unit_failures or {}), nil)
	end
end)

t.test("a throttled 16-unit plan survives reload, preserves hot prefixes and rejects sibling-only candidates", function()
	local m = make_model(nil, {chat_scope="whitelist", chat_whitelist="a,b"})
	local at = "2026-11-01 10:00:00"
	local target = topic.new(m, {title="B", buckets={{chat_id="b", chat_name="B", chat_type="group",
		messages={make_msg("seed", "b", "B", at, "发布")}}}}, m.cfg.now)
	for i = 1, 16 do
		local id, chat = "u" .. tostring(i), if i == 16 then "b" else "a"
		m.pending_clusters[id] = make_cluster(id, chat, chat, {make_msg(id, chat, chat, at, "收到")})
	end
	update.apply(m, {type="continue"}); m.cfg.now += 46
	update.apply(m, {type="wake"})
	local first = m.cluster_request
	t.eq(#first.batch.units, 16)
	update.apply(m, {type="clustered", gen=first.gen, error="HTTP 429", retry_after=10})
	local deadline = m.cfg.now + 10
	t.eq(m.wake_at, deadline)
	table.insert(m.pending_clusters.u2.messages, make_msg("reply", "a", "a", "2026-11-01 10:01:00", "回滚吧", "u2"))
	local newcomer = make_msg("new", "a", "a", at, "另一件事")
	m.pending_clusters.new = make_cluster("new", "a", "a", {newcomer})
	-- The fresh topic would be recalled on a replan; it must not enter a service retry.
	local late = topic.new(m, {title="稍后建立", buckets={{chat_id="b", chat_name="B", chat_type="group",
		messages={make_msg("later", "b", "B", at, "发布")}}}}, m.cfg.now)
	m = assert(snapshot.decode(snapshot.encode(m), m.cfg))
	t.eq(m.cluster_backoff_step, 1)
	t.eq(m.cluster_backoff_until, deadline)
	m.cfg.now = deadline - 1
	update.apply(m, {type="init"}); t.eq(m.cluster_request, nil)
	m.cfg.now = deadline
	update.apply(m, {type="wake"})
	local retry = m.cluster_request
	t.eq(#retry.batch.units, 16)
	assert(retry.gen ~= first.gen)
	t.eq(retry.batch.now, first.batch.now)
	t.eq(retry.batch.snapshot[late.id], nil)
	t.eq(retry.batch.allowed_by_unit.u16[target.id], true)
	t.eq(retry.batch.allowed_by_unit.u1[target.id], nil)
	local routes = {}
	for _, unit in retry.batch.units do
		local id = unit.cluster_id
		t.eq(#unit.messages, 1)
		t.eq(retry.batch.frozen_keys[id], first.batch.frozen_keys[id])
		table.insert(routes, if id == "u1" or id == "u16" then
			{cluster_id=id, action="attach", topic_id=target.id, progress="unchanged"}
			else {cluster_id=id, action="noise", progress="unchanged"})
	end
	-- The first attempt cannot settle a newer lease.
	update.apply(m, {type="clustered", gen=first.gen, error="late response"})
	t.eq(m.cluster_request, retry)
	update.apply(m, {type="clustered", gen=retry.gen, routes=routes})
	t.eq(m.cluster_fail_streak, 0)
	t.eq(m.pending_clusters.u1 ~= nil, true)
	t.eq(m.pending_clusters.u16, nil)
	t.eq(m.pending_clusters.u2.messages[1].id, "reply")
	t.eq(assert(m.pending_clusters.u2.readonly_context)[1].id, "u2")
	t.eq(m.pending_clusters.new.messages[1].id, "new")
	t.eq(next(m.quarantined or {}), nil)
	t.eq(m.topics[1].buckets.a, nil)
	t.eq(assert(m.topics[1].checked)[1].id, "u16")
end)

t.test("a 429 retry drops only the edited unit and commits the other frozen prefix, also after reload", function()
	for _, reload in {false, true} do
		local m = make_model(nil, {chat_scope="whitelist", chat_whitelist="a,b"})
		local at = "2026-11-01 10:00:00"
		local function seed(id: string): any
			return topic.new(m, {title=id, buckets={{chat_id="b", chat_name="B", chat_type="group",
				messages={make_msg(id, "b", "B", at, id)}}}}, m.cfg.now)
		end
		local target = seed("seed")
		for _, id in {"a", "b"} do
			m.pending_clusters[id] = make_cluster(id, id, id, {make_msg(id, id, id, at, "发布")})
		end
		update.apply(m, {type="continue"}); m.cfg.now += 46
		update.apply(m, {type="wake"})
		local first = m.cluster_request
		first.batch.presented_mode = "compact"
		update.apply(m, {type="clustered", gen=first.gen, error="HTTP 429", retry_after=10})
		m.pending_clusters.a.messages[1].content = "已编辑的 A"
		table.insert(m.pending_clusters.b.messages, make_msg("later", "b", "B", "2026-11-01 10:01:00", "后继回复", "b"))
		local late_candidate = seed("new-candidate")
		if reload then m = assert(snapshot.decode(snapshot.encode(m), m.cfg)) end
		m.cfg.now += 10
		update.apply(m, {type="wake"})
		local retry = m.cluster_request
		assert(retry.gen ~= first.gen)
		t.eq(#retry.batch.units, 1)
		t.eq(retry.batch.units[1].cluster_id, "b")
		t.eq(#retry.batch.units[1].messages, 1)
		t.eq(retry.batch.frozen_keys.a, nil)
		t.eq(retry.batch.allowed_by_unit.a, nil)
		t.eq(retry.batch.frozen_keys.b, first.batch.frozen_keys.b)
		t.eq(retry.batch.now, first.batch.now)
		t.eq(retry.batch.presented_mode, "compact")
		t.eq(retry.batch.allowed_by_unit.b[target.id], true)
		t.eq(retry.batch.snapshot[late_candidate.id], nil)
		t.eq(retry.batch.allowed_by_unit.b[late_candidate.id], nil)
		update.apply(m, {type="clustered", gen=retry.gen, routes={
			{cluster_id="b", action="attach", topic_id=target.id, progress="unchanged"}
		}})
		t.eq(m.pending_clusters.a.messages[1].content, "已编辑的 A")
		t.eq(m.pending_clusters.b.messages[1].id, "later")
		t.eq(m.pending_clusters.b.pinned_topic_id, target.id)
		t.eq(assert(m.topics[1].checked)[1].id, "b")
		t.eq(next(m.unit_failures or {}), nil)
	end
end)

t.test("a revoked retry candidate cannot leak through shared cards or split constraints", function()
	local m = make_model(nil, {chat_scope="whitelist", chat_whitelist="a,b"})
	local at = "2026-11-01 10:00:00"
	local targets: {[string]: any} = {}
	for _, id in {"a", "b"} do
		targets[id] = topic.new(m, {title=id, buckets={{chat_id=id, chat_name=id, chat_type="group",
			messages={make_msg("seed-"..id, id, id, at, id)}}}}, m.cfg.now)
		m.pending_clusters[id] = make_cluster(id, id, id, {make_msg(id, id, id, at, id)})
	end
	m.split_constraints.pairs = {{a=targets.a.id, b=targets.b.id, reason="拆开记录"}}
	update.apply(m, {type="continue"}); m.cfg.now += 46; update.apply(m, {type="wake"})
	update.apply(m, {type="clustered", gen=m.cluster_request.gen, error="HTTP 503", retry_after=5})
	m.cfg.rules.a = {name="a", mode="hide"}
	m.cfg.now += 5; update.apply(m, {type="wake"})
	local retry = m.cluster_request.batch
	t.eq(#retry.units, 1); t.eq(retry.units[1].cluster_id, "b")
	t.eq(retry.snapshot[targets.a.id], nil)
	t.eq(#retry.active, 1); t.eq(retry.active[1].id, targets.b.id)
	t.eq(#retry.constraints.pairs, 0)
	-- No eligible frozen unit left: replan the edited B at the next deadline.
	update.apply(m, {type="clustered", gen=m.cluster_request.gen, error="HTTP 503", retry_after=5})
	m.pending_clusters.b.messages[1].content = "新输入"
	m.cfg.now += 5; update.apply(m, {type="wake"})
	local fresh = m.cluster_request.batch
	t.eq(fresh.units[1].messages[1].content, "新输入")
	assert(fresh.frozen_keys.b ~= retry.frozen_keys.b)
end)

t.test("401 survives restart and ticks; only explicit recovery allows the pending unit to run", function()
	local m = make_model()
	m.pending_clusters.x = make_cluster("x", "c", "群", {make_msg("x", "c", "群", "2026-11-01 10:00:00", "检查")})
	update.apply(m, {type="continue"}); m.cfg.now += 46
	update.apply(m, {type="wake"})
	update.apply(m, {type="clustered", gen=m.cluster_request.gen, error="HTTP 401"})
	m = assert(snapshot.decode(snapshot.encode(m), m.cfg))
	m.cfg.now += 3600
	for _, ty in {"init", "tick", "wake"} do
		update.apply(m, {type=ty})
		t.eq(m.cluster_auth_paused, "HTTP 401")
		t.eq(m.cluster_request, nil)
		t.eq(m.wake_at, nil)
	end
	update.apply(m, {type="clear-auth-pause"})
	m = assert(snapshot.decode(snapshot.encode(m), m.cfg))
	t.eq(m.cluster_auth_paused, nil)
	update.apply(m, {type="continue"}); m.cfg.now += 46
	update.apply(m, {type="wake"})
	t.eq(m.cluster_request.batch.units[1].cluster_id, "x")
end)

t.test("malformed routes isolated by unit, late duplicate leaves the next lease intact", function()
	local m = make_model()
	for _, id in {"a", "b"} do
		m.pending_clusters[id] = make_cluster(id, "c", "群", {make_msg(id, "c", "群", "2026-11-01 10:00:00", id)})
	end
	update.apply(m, {type="continue"})
	m.cfg.now += 46
	update.apply(m, {type="wake"})
	local first = m.cluster_request
	local reply = {type="clustered", gen=first.gen, batch=first.batch, routes={
		{cluster_id="a", action="attach", topic_id="invented"},
		{cluster_id="b", action="attach", topic_id="invented"},
	}}
	update.apply(m, reply)
	m.cfg.now += 46
	update.apply(m, {type="wake"})
	local retry = m.cluster_request
	t.eq(#retry.batch.units, 1)
	update.apply(m, reply)
	t.eq(m.cluster_request, retry)
	local unit = retry.batch.units[1]
	m.pending_clusters[unit.cluster_id].messages[1].content = "本地已发现编辑"
	update.apply(m, {type="clustered", gen=retry.gen, error="JSON 解析失败"})
	-- The untouched sibling is awaiting its first solo attempt; an edited
	-- unit must not inherit failures against the old body.
	local sibling = if unit.cluster_id == "a" then "b" else "a"
	t.eq(m.unit_failures[sibling].count, 0)
	t.eq(m.unit_failures[unit.cluster_id], nil)
	t.eq(next(m.quarantined or {}), nil)
end)

t.test("dormancy requires continuous coverage on monitored sources, ignores exited sources, and revives with same ID", function()
	local base = 1793527200 -- 2026-11-01
	local m = make_model(base, { chat_scope = "whitelist", chat_whitelist = "c_test,c_rel", dormant_days = 7 })
	local item = topic.new(m, {
		title = "灰度发布",
		buckets = {
			{ chat_id = "c_test", chat_name = "测试群", chat_type = "group", messages = { make_msg("m1", "c_test", "测试群", "2026-11-01 10:00:00", "修复已合入", "m1") } },
			{ chat_id = "c_rel", chat_name = "发布群", chat_type = "group", messages = { make_msg("m2", "c_rel", "发布群", "2026-11-01 10:30:00", "准备灰度", "m2") } },
		},
	}, base)
	item.followed = true
	item.shelved = "until_progress"

	local after_7d = base + 8 * 86400
	-- Missing coverage on c_rel blocks dormancy
	m.chat_watermarks["c_test"] = "2026-11-10T00:00:00Z"
	local r1 = topic.expire_dormant(m, after_7d)
	t.eq(r1.dormant, 0)
	t.eq(topic.is_dormant(item), false)

	-- Removing c_rel from whitelist means c_rel no longer blocks dormancy
	m.cfg.settings.chat_whitelist = "c_test"
	local r2 = topic.expire_dormant(m, after_7d)
	t.eq(r2.dormant, 1)
	t.eq(topic.is_dormant(item), true)
	t.eq(item.followed, true)
	t.eq(item.shelved, "until_progress")

	-- Reviving via continuation attach restores original ID and preserves bookmarks
	m.pending_clusters["c_test:m3"] = make_cluster("c_test:m3", "c_test", "测试群", {
		make_msg("m3", "c_test", "测试群", "2026-11-10 12:00:00", "灰度已重启", "m3"),
	})
	local plan = cluster.next(m, m.cfg)
	-- Dormant topic is in settled recall pool and snapshot
	t.eq(plan.batch.snapshot[item.id] ~= nil, true)
	local res = cluster.apply_partial(m, plan.batch, {
		{ cluster_id = "c_test:m3", action = "attach", topic_id = item.id, progress = { summary = "灰度已重启。", evidence = { { chat_id = "c_test", message_id = "m3" } } } },
	}, { cfg = m.cfg, now = after_7d + 100 })
	t.eq(res.ok, true)
	t.eq(topic.is_dormant(item), false)
	t.eq(item.followed, true)

	-- All sources exited -> observation_stopped immediately
	m.cfg.settings.chat_whitelist = "other_chat"
	local r3 = topic.expire_dormant(m, after_7d + 200)
	t.eq(r3.stopped, 1)
	t.eq(item.observation_stopped, true)
	t.eq(topic.is_dormant(item), true)
end)

t.test("manual correction on noise records audit receipt, enqueues locked re-eval, and rejects noise/target drift", function()
	local m = make_model(1793527200)
	local item = topic.new(m, {
		title = "线上故障",
		buckets = { { chat_id = "c1", chat_name = "故障群", chat_type = "group", messages = { make_msg("m1", "c1", "故障群", "2026-11-01 10:00:00", "错误率飙升", "m1") } } },
	}, m.cfg.now)
	m.noise_receipts["m2"] = { id = "m2", chat_id = "c1", chat_name = "故障群", time = "2026-11-01 10:05:00", judged_at = m.cfg.now }

	local rescued = make_msg("m2", "c1", "故障群", "2026-11-01 10:05:00", "回滚吧", "m2")
	update.apply(m, {
		type = "correct-message",
		message_id = "m2",
		chat_id = "c1",
		chat_name = "故障群",
		from_state = "noise",
		target_topic_id = item.id,
		message = rescued,
	})

	t.eq(m.noise_receipts["m2"], nil)
	t.eq(#(m.corrections or {}), 1)
	t.eq(m.corrections[1].reeval_status, "pending")
	t.eq(item.pending_reeval ~= nil, true)

	local plan = cluster.next(m, m.cfg)
	local corr_cid = "corr:" .. m.corrections[1].id
	t.eq(plan.batch.forced[corr_cid], item.id)

	-- Locked re-eval must reject `noise`!
	local bad = cluster.apply_partial(m, plan.batch, {
		{ cluster_id = corr_cid, action = "noise", progress = "unchanged" },
	}, { cfg = m.cfg, now = m.cfg.now })
	t.eq(bad.ok, false)

	-- Locked re-eval accepts attach to target with progress and marks correction done
	local ok = cluster.apply_partial(m, plan.batch, {
		{ cluster_id = corr_cid, action = "attach", topic_id = item.id, progress = { summary = "决定回滚。", evidence = { { chat_id = "c1", message_id = "m2" } } } },
	}, { cfg = m.cfg, now = m.cfg.now })
	t.eq(ok.ok, true)
	t.eq(m.corrections[1].reeval_status, "done")
	t.eq(item.pending_reeval, nil)
end)

t.test("coverage views report quiet-group watermark advancement and partial failures without fabricating boundaries", function()
	local m = make_model(1793527200, { chat_scope = "whitelist", chat_whitelist = "c_test,c_rel" })
	local item = topic.new(m, {
		title = "双群发布",
		buckets = {
			{ chat_id = "c_test", chat_name = "测试群", chat_type = "group", messages = { make_msg("m1", "c_test", "测试群", "2026-11-01 10:00:00", "已合入", "m1") } },
			{ chat_id = "c_rel", chat_name = "发布群", chat_type = "group", messages = { make_msg("m2", "c_rel", "发布群", "2026-11-01 09:50:00", "等待合入", "m2") } },
		},
	}, m.cfg.now)

	m.fetch_gen = 1
	update.apply(m, { type = "fetch-page", gen = 1, chat_id = "c_test", chat_name = "测试群", start = "2026-11-01T09:00:00Z", watermark = "2026-11-01T16:00:00Z", pending = {} })
	update.apply(m, { type = "fetch-page", gen = 1, chat_id = "c_rel", chat_name = "发布群", start = "2026-11-01T09:00:00Z", watermark = "2026-11-01T09:50:00Z", error = "权限不足", pending = {} })

	local health = views.pipeline_health(m)
	t.eq(health.partial_failure, true)
	local cov = views.topic_coverage(m, item)
	t.eq(cov.covered_until, "2026-11-01T09:50:00Z")
	t.eq(cov.has_gaps, true)
	t.eq(#cov.gaps, 1)
	t.eq(cov.gaps[1].chat_name, "发布群")

	-- Snapshot round-trip preserves all P0 fields cleanly
	local encoded = snapshot.encode(m)
	local restored: any = snapshot.decode(encoded, m.cfg)
	t.eq(restored ~= nil, true)
	t.eq(restored.source_coverage["c_rel"].error, "权限不足")
	t.eq(restored.source_coverage["c_test"].watermark, "2026-11-01T16:00:00Z")
end)

t.test("chat_kind classifies dedicated groups, DMs and general groups accurately", function()
	t.eq(cluster.chat_kind("Trae 企业版（tob） P2:陈昌頡 麒麟系统问题", "group"), "dedicated")
	t.eq(cluster.chat_kind("【TOB】支持 repowiki功能 - [需求同步群]", "group"), "dedicated")
	t.eq(cluster.chat_kind("【IDE+Work】[3.4.x] 12.01 日常班车", "group"), "dedicated")
	t.eq(cluster.chat_kind("凯捷Trae saas沟通群内部", "group"), "dedicated")
	t.eq(cluster.chat_kind("张皓洋", "p2p"), "dm")
	t.eq(cluster.chat_kind("TRAE ToB 端研发", "group"), "general")
	t.eq(cluster.chat_kind("team bug反馈群", "group"), "general")
end)

t.test("topic categories commit, filter, count, update on pivot, and round-trip in snapshot", function()
	local m = make_model(1793527200)
	local m1 = make_msg("m1", "c_cust", "亚信客户沟通群", "2026-11-01 10:00:00", "客户反馈统计偏低", "m1")
	local m2 = make_msg("m2", "c_dec", "软件工厂研发小群", "2026-11-01 10:05:00", "确认由方远接手", "m2")
	m.pending_clusters["c_cust:m1"] = make_cluster("c_cust:m1", "c_cust", "亚信客户沟通群", { m1 })
	m.pending_clusters["c_dec:m2"] = make_cluster("c_dec:m2", "c_dec", "软件工厂研发小群", { m2 })

	local plan = cluster.next(m, m.cfg)
	local res = cluster.apply_partial(m, plan.batch, {
		{ cluster_id = "c_cust:m1", action = "create", temp_id = "n1", title = "亚信统计偏低", category = "customer", entities = {},
			progress = { summary = "确认版本 3.4.29 正在灰度。", evidence = { { chat_id = "c_cust", message_id = "m1" } } } },
		{ cluster_id = "c_dec:m2", action = "create", temp_id = "n2", title = "Delivery AI 接手安排", category = "decision", entities = {},
			progress = { summary = "确认由方远接手。", evidence = { { chat_id = "c_dec", message_id = "m2" } } } },
	}, { cfg = m.cfg, now = m.cfg.now })
	t.eq(res.ok, true)
	t.eq(#m.topics, 2)

	local counts = views.category_counts(m.topics, { view = "observed", filter = "all", shelf = "all" })
	t.eq(counts.all, 2)
	t.eq(counts.customer, 1)
	t.eq(counts.decision, 1)
	t.eq(counts.issue, 0)

	update.apply(m, { type = "action", name = "category", value = "customer" })
	local facts = update.facts(m)
	t.eq(#facts.queue, 1)
	t.eq(facts.queue[1].category, "customer")
	-- Selecting a row-2 category never mutates row-1 shelf counts!
	t.eq(facts.shelves[1].count, 2)
	-- Switching row-1 shelf resets row-2 category back to "all".
	update.apply(m, { type = "action", name = "shelf", value = "history" })
	t.eq(m.category, "all")
	update.apply(m, { type = "action", name = "shelf", value = "all" })
	update.apply(m, { type = "action", name = "category", value = "customer" })

	-- Snapshot preserves both topic.category and model.category
	local restored: any = snapshot.decode(snapshot.encode(m), m.cfg)
	t.eq(restored.category, "customer")
	local found_cust, found_dec = false, false
	for _, it in restored.topics do
		if it.category == "customer" then found_cust = true end
		if it.category == "decision" then found_dec = true end
	end
	t.eq(found_cust, true)
	t.eq(found_dec, true)
end)

t.test("restricted-mode chats mark stopped without global failure banner and duplicate errors dedupe", function()
	local m = make_model(1793527200)
	m.fetch_gen = 1
	update.apply(m, {
		type = "fetch-page", gen = 1, chat_id = "c_ok", chat_name = "正常群",
		watermark = "2026-11-01T10:00:00Z", pending = {}, stopped = false,
	})
	update.apply(m, {
		type = "fetch-page", gen = 1, chat_id = "c_secret", chat_name = "保密群",
		error = "保密群（飞书禁止接口读取消息）", stopped = true, restricted = true, pending = {},
	})
	t.eq(m.problem, nil)
	t.eq(m.source_coverage["c_secret"].stopped, true)
	t.eq(views.pipeline_health(m).partial_failure, false)

	-- Same transient error from fetch-page and fetched appears only once in model.problem
	update.apply(m, {
		type = "fetch-page", gen = 1, chat_id = "c_err", chat_name = "异常群",
		error = "network timeout", stopped = false, pending = {},
	})
	update.apply(m, { type = "fetched", gen = 1, error = "network timeout" })
	t.eq(m.problem, "network timeout")
end)

t.test("recluster-recent requires two-step confirm, clears window topics/watermarks, and keeps bot & older history", function()
	local now = 1796290000 -- 2026-12-03
	local m = make_model(now, { lookback_days = 7 })
	local recent = topic.new(m, {
		title = "近期普通议题",
		buckets = { { chat_id = "c1", chat_name = "群1", chat_type = "group", messages = { make_msg("m1", "c1", "群1", "2026-12-02 10:00:00", "近期消息", "m1") } } },
	}, now)
	local older = topic.new(m, {
		title = "更早历史议题",
		buckets = { { chat_id = "c2", chat_name = "群2", chat_type = "group", messages = { make_msg("m2", "c2", "群2", "2026-11-10 10:00:00", "历史消息", "m2") } } },
	}, now)
	local bot = topic.new(m, {
		title = "机器人指令",
		buckets = { { chat_id = "c1", chat_name = "群1", chat_type = "group", messages = { make_msg("m3", "c1", "群1", "2026-12-03 10:00:00", "@机器人 处理", "m3") } } },
	}, now)
	bot.bot_profile = "feishu-bot"
	m.chat_watermarks["c1"] = "2026-12-03T08:00:00Z"
	m.seen_message_ids["m1"] = { chat_id = "c1", time = "2026-12-02 10:00:00" }
	m.seen_message_ids["m2"] = { chat_id = "c2", time = "2026-11-10 10:00:00" }

	-- First click arms confirmation without deleting anything
	update.apply(m, { type = "action", name = "recluster-recent" })
	t.eq(m.confirm_recluster, true)
	t.eq(#m.topics, 3)

	-- Second click executes reset, keeps bot + older (marked dormant), rolls back watermark, triggers fetch
	local out = update.apply(m, { type = "action", name = "recluster-recent" })
	t.eq(m.confirm_recluster, nil)
	t.eq(#m.topics, 2)
	t.eq(topic.find(m, recent.id), nil)
	t.eq(topic.find(m, bot.id) ~= nil, true)
	t.eq(topic.find(m, older.id) ~= nil, true)
	t.eq(older.dormant_at ~= nil, true)
	t.eq(m.seen_message_ids["m1"], nil)
	t.eq(m.seen_message_ids["m2"] ~= nil, true)
	t.eq(m.chat_watermarks["c1"] < "2026-12-03T00:00:00Z", true)
	local has_fetch = false
	for _, eff in out do if eff.type == "fetch" then has_fetch = true end end
	t.eq(has_fetch, true)
end)

t.done()
