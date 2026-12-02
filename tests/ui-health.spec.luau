--!strict
-- The home health strip and per-topic coverage projections: scope labels,
-- partial source failure, stopped sources, pending backlog and the minimum
-- continuous watermark. Rendering itself needs `tern`; these are the pure
-- calculations the renderers consume.
local t = require("./t")
local schema = require("../src/shared/schema")
local snapshot = require("../src/core/snapshot")
local views = require("../src/core/views")

local function cfg(now: number?, over: { [string]: any }?): any
	local settings: { [string]: any } = {}
	for _, field in schema.FIELDS do
		settings[field.id] = field.default
	end
	if over then
		for k, v in over do settings[k] = v end
	end
	return { settings = settings, rules = {}, stars = {}, now = now or 1793527200, visible = true }
end

local function model(over: { [string]: any }?): any
	local m: any = snapshot.empty(cfg(nil, { chat_scope = "whitelist", chat_whitelist = "c1,c2" }))
	m.onboarding_done = true
	for k, v in over or {} do m[k] = v end
	return m
end

local function bucket(chat_id: string, name: string): any
	return {
		chat_id = chat_id, chat_name = name, chat_type = "group", message_ids = {}, trigger_ids = {},
		latest_time = "2026-11-25 10:00", unread_count = 0, messages = {},
	}
end

t.test("scope labels separate strict mentions, legacy strong signals and an empty whitelist", function()
	t.eq(views.scope_label("mentions_only", ""), "仅检查提及你的消息")
	t.eq(views.scope_label("strong_signals", ""), "仅强信号")
	t.eq(views.scope_label("whitelist", "群A"), "指定会话")
	t.eq(views.scope_label("whitelist", ""), "尚未选择观测群")
	t.eq(views.scope_label("whitelist", nil), "尚未选择观测群")
	t.eq(views.scope_label("recent_active", ""), "最近活跃")
	-- A choice chip always names the mode; the empty state belongs to the status
	-- line only, so onboarding can still offer 指定会话 while nothing is filled in.
	t.eq(views.scope_choice_label("whitelist"), "指定会话")
	t.eq(views.scope_choice_label("mentions_only"), "仅检查提及你的消息")
	t.eq(views.scope_choice_label("strong_signals"), "仅强信号")
end)

t.test("coverage_time parses the stored UTC boundary and keeps unknown text visible", function()
	local shown = views.coverage_time("2026-11-25T10:30:00Z")
	t.eq(shown ~= nil, true)
	t.eq(string.find(shown :: string, "^%d%d%-%d%d %d%d:%d%d$") ~= nil, true)
	t.eq(views.coverage_time(nil), nil)
	t.eq(views.coverage_time("not-a-time"), "not-a-time")
end)

t.test("pipeline health names partial failure, backlog and undecided units", function()
	local m = model({
		last_cluster_at = 1793527000,
		cluster_fail_streak = 2,
		quarantined = { ["c2:m9"] = { id = "c2:m9", unit = { chat_id = "c2", messages = {} } } },
		source_coverage = {
			c1 = { chat_id = "c1", chat_name = "测试群", start = "2026-11-20T00:00:00Z", watermark = "2026-11-25T10:30:00Z" },
			c2 = { chat_id = "c2", chat_name = "发布群", start = "2026-11-20T00:00:00Z", watermark = "2026-11-25T09:50:00Z", error = "HTTP 500" },
		},
		pending_clusters = {
			["c2:m1"] = { cluster_id = "c2:m1", chat_id = "c2", chat_name = "发布群", messages = { { id = "m1" }, { id = "m2" } } },
		},
	})
	local h = views.pipeline_health(m)
	t.eq(h.scope, "whitelist")
	t.eq(h.needs_onboarding, false)
	t.eq(h.pending_count, 2)
	t.eq(h.fail_streak, 2)
	t.eq(h.undecided_count, 1)
	t.eq(h.partial_failure, true)
	t.eq(h.last_cluster_at, 1793527000)
	t.eq(#h.sources, 2)
	t.eq(h.sources[1].chat_name, "发布群")
	t.eq(h.sources[1].error, "HTTP 500")
	t.eq(h.sources[1].pending_count, 2)
	t.eq(h.sources[2].watermark, "2026-11-25T10:30:00Z")
end)

t.test("pipeline health reports a stopped source instead of healthy coverage", function()
	local m = model({
		source_coverage = {
			c1 = { chat_id = "c1", chat_name = "测试群", watermark = "2026-11-25T10:30:00Z" },
			gone = { chat_id = "gone", chat_name = "旧群", stopped = true, watermark = "2026-11-24T10:00:00Z" },
		},
	})
	local h = views.pipeline_health(m)
	t.eq(#h.sources, 2)
	t.eq(h.sources[1].stopped, true)
	t.eq(h.sources[1].chat_id, "gone")
	t.eq(h.partial_failure, false)
end)

t.test("a fresh snapshot asks for onboarding until the explicit marker is set", function()
	local m: any = snapshot.empty(cfg(nil, { chat_scope = "mentions_only", chat_whitelist = "" }))
	t.eq(views.needs_onboarding(m), true)
	t.eq(views.pipeline_health(m).needs_onboarding, true)
	-- Editing settings or already having topics never authorizes a read.
	m.cfg.settings.chat_scope = "whitelist"
	m.cfg.settings.chat_whitelist = "群A"
	t.eq(views.needs_onboarding(m), true)
	m.topics = { { id = "t1" } }
	t.eq(views.needs_onboarding(m), true)
	m.onboarding_done = true
	t.eq(views.needs_onboarding(m), false)
	t.eq(views.pipeline_health(m).needs_onboarding, false)
end)

t.test("topic coverage takes the minimum watermark and the latest start", function()
	local m = model({
		source_coverage = {
			c1 = { chat_id = "c1", chat_name = "测试群", start = "2026-11-20T00:00:00Z", watermark = "2026-11-25T10:30:00Z" },
			c2 = { chat_id = "c2", chat_name = "发布群", start = "2026-11-20T09:00:00Z", watermark = "2026-11-25T09:50:00Z" },
		},
	})
	local item = { id = "t1", buckets = { c1 = bucket("c1", "测试群"), c2 = bucket("c2", "发布群") } }
	local cov = views.topic_coverage(m, item)
	t.eq(cov.covered_until, "2026-11-25T09:50:00Z")
	t.eq(cov.start, "2026-11-20T09:00:00Z")
	t.eq(cov.has_gaps, false)
	t.eq(#cov.gaps, 0)
	t.eq(cov.all_stopped, false)
	-- Both sources have watermarks, but their intervals no longer intersect.
	m.source_coverage.c1.start = "2026-11-25T10:00:00Z"
	local separate = views.topic_coverage(m, item)
	t.eq(separate.covered_until, nil)
	t.eq(separate.start, nil)
	t.eq(separate.has_gaps, true)
	t.eq(#separate.sources, 2)
end)

t.test("topic coverage names a failed source, its backlog and an exited source", function()
	local m = model({
		source_coverage = {
			c1 = { chat_id = "c1", chat_name = "测试群", start = "2026-11-20T00:00:00Z", watermark = "2026-11-25T10:30:00Z" },
			c2 = { chat_id = "c2", chat_name = "发布群", start = "2026-11-20T00:00:00Z", watermark = "2026-11-25T09:50:00Z", error = "HTTP 500" },
		},
		pending_clusters = {
			["c2:m1"] = { cluster_id = "c2:m1", chat_id = "c2", chat_name = "发布群", messages = { { id = "m1" } } },
		},
		quarantined = { q1 = { id = "q1", unit = { chat_id = "c1", messages = {} } } },
	})
	local item = { id = "t1", buckets = { c1 = bucket("c1", "测试群"), c2 = bucket("c2", "发布群"), gone = bucket("gone", "旧群") } }
	local cov = views.topic_coverage(m, item)
	t.eq(cov.has_gaps, true)
	t.eq(#cov.gaps, 1)
	t.eq(cov.gaps[1].chat_id, "c2")
	t.eq(cov.gaps[1].error, "HTTP 500")
	t.eq(#cov.pending_by_source, 1)
	t.eq(cov.pending_by_source[1].count, 1)
	t.eq(#cov.stopped_sources, 1)
	t.eq(cov.stopped_sources[1].chat_id, "gone")
	t.eq(cov.undecided_count, 1)
	-- Sorted by chat name for a stable detail listing.
	t.eq(cov.sources[1].chat_id, "c1")
	t.eq(cov.sources[2].chat_id, "c2")
	-- The stopped source never lowers the common boundary.
	t.eq(cov.covered_until, "2026-11-25T09:50:00Z")
end)

t.test("identity-only scopes report no invented history coverage", function()
	local m = model()
	m.cfg.settings.chat_scope = "mentions_only"
	m.cfg.settings.chat_whitelist = ""
	local item = { id = "t1", buckets = { c1 = bucket("c1", "测试群") } }
	local cov = views.topic_coverage(m, item)
	t.eq(cov.covered_until, nil)
	t.eq(cov.has_gaps, false)
	t.eq(#cov.gaps, 0)
	t.eq(#cov.sources, 0)
	t.eq(views.history_scope("mentions_only"), false)
	t.eq(views.history_scope("strong_signals"), false)
	t.eq(views.history_scope("whitelist"), true)
end)

t.test("all sources exited: stopped observation, no invented coverage", function()
	local m = model({ chat_scope = "whitelist", chat_whitelist = "only" })
	local item = { id = "t1", buckets = { gone = bucket("gone", "旧群") } }
	local cov = views.topic_coverage(m, item)
	t.eq(cov.all_stopped, true)
	t.eq(cov.covered_until, nil)
	t.eq(cov.start, nil)
	t.eq(#cov.stopped_sources, 1)
end)

t.test("unknown watermark keeps the boundary unknown rather than guessing from message time", function()
	local m = model({ source_coverage = { c1 = { chat_id = "c1", chat_name = "测试群", start = "2026-11-20T00:00:00Z" } } })
	local item = { id = "t1", buckets = { c1 = bucket("c1", "测试群") } }
	local cov = views.topic_coverage(m, item)
	t.eq(cov.covered_until, nil)
	t.eq(cov.has_gaps, true)
end)

t.done()
