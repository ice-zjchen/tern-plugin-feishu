--!strict
-- Topicizer input boundary: read-only thread context, locked targets and the
-- partial-route path that preserves malformed routes for apply_partial.
local t = require("./t")
local input = require("../src/services/topicizer_input")

local function msg(id: string, content: string): any
	return {
		id = id, content = content, sender_name = "张三", sender_id = "ou_a",
		time = "2026-11-01 10:00:00", mention = false, mine = false, deleted = false,
		link = "https://applink.feishu.cn/" .. id, images = {},
	}
end

local function unit(extra: any?): any
	local value: any = {
		cluster_id = "c1:m2", chat_id = "c1", chat_name = "测试群", chat_type = "group",
		root_id = "m1", entities = { "发布" }, message_count = 1, mention = false,
		messages = { msg("m2", "回滚吧") },
	}
	for key, item in extra or {} do value[key] = item end
	return value
end

local function build(extra: any?): any
	return input.build({
		me = "ou_me", active = {}, settled = {}, constraints = { pairs = {} },
		units = { unit(extra) },
	}, false)
end

t.test("read-only prefix context is marked and never mixed into routable messages", function()
	local card = build({ readonly_context = { msg("m0", "压测未通过，要回滚吗？") }, pinned_topic_id = "t1" }).clusters[1]
	t.eq(#card.messages, 1)
	t.eq(card.messages[1].id, "m2")
	t.eq(card.messages[1].readonly, nil)
	t.eq(#card.readonly_context, 1)
	t.eq(card.readonly_context[1].id, "m0")
	t.eq(card.readonly_context[1].readonly, true)
	t.eq(card.forced_target.topic_id, "t1")
	t.eq(card.forced_target.correction_id, nil)
end)

t.test("the plan's forced map supplies the locked target, including manual overrides", function()
	local value = input.build({
		me = "ou_me", active = {}, settled = {}, constraints = { pairs = {} },
		units = { unit() },
		forced = { ["c1:m2"] = "t_override" },
	}, false)
	t.eq(value.clusters[1].forced_target.topic_id, "t_override")
end)

t.test("read-only context is capped at three messages and survives compact mode", function()
	local context = { msg("m0", "a"), msg("m1", "b"), msg("m2", "c"), msg("m3", "d"), msg("m4", "e") }
	local card = input.build({
		me = "ou_me", active = {}, settled = {}, constraints = { pairs = {} },
		units = { unit({ readonly_context = context, pinned_topic_id = "t1", correction_id = "corr_1" }) },
	}, true).clusters[1]
	t.eq(#card.readonly_context, 3)
	t.eq(card.entities, nil)
	t.eq(card.forced_target.correction_id, "corr_1")
	t.eq(card.readonly_context[1].readonly, true)
end)

t.test("malformed routes are preserved for apply_partial, not filtered", function()
	local routes, err = input.parse({ routes = {
		{ cluster_id = "c1:m2", action = "noise", progress = "unchanged" },
		{ cluster_id = "c2:m3", action = "attach" }, -- no target, no progress
		{ cluster_id = "c2:m3", action = "noise", progress = "unchanged" }, -- duplicate cluster
	} })
	t.eq(err, nil)
	t.eq(#assert(routes), 3)
	t.eq((routes :: { any })[2].action, "attach")
end)

t.test("a non-array or empty routes reply stays a content error", function()
	local none, message = input.parse(nil)
	t.eq(none, nil)
	t.eq(message, "聚类返回不是 JSON 对象。")
	local empty, empty_error = input.parse({ routes = {} })
	t.eq(empty, nil)
	t.eq(type(empty_error), "string")
	local junk, junk_error = input.parse({ routes = { "不是对象" } })
	t.eq(junk, nil)
	t.eq(type(junk_error), "string")
end)

t.test("a fully valid payload is returned unchanged", function()
	local routes, err = input.parse({ routes = {
		{ cluster_id = "c1:m2", action = "attach", topic_id = "t1", progress = "unchanged" },
		{ cluster_id = "c2:m3", action = "noise", progress = "unchanged" },
	} })
	t.eq(err, nil)
	t.eq(#assert(routes), 2)
	t.eq((routes :: { any })[1].topic_id, "t1")
end)

t.done()
