--!strict
-- The workbench's pure UI contract: stable control paths, keyboard decoding and
-- the filter/thread-view state the topic UI reads. Renderers themselves need
-- Tern; acceptance for those lives in tests/ui/fixture (see README).
local t = require("./t")
local keymap = require("../src/shared/keymap")
local ids = require("../src/ui/ids")
local input = require("../src/ui/input")
local views = require("../src/core/views")

local function model(over: any?): any
	local m = {
		cfg = { settings = {} }, view = "pending", filter = "all", thread_view = "chat",
		command = "", command_cursor = 0, draft_cursor = 0, marked = {},
	}
	for key, value in over or {} do m[key] = value end
	return m
end

-- The contract Model confirmed: four involvement filters in this order.
t.test("views exposes the four topic filters in order", function()
	t.eq(#views.FILTERS, 4)
	t.eq(views.FILTERS[1].id, "all")
	t.eq(views.FILTERS[2].id, "mine")
	t.eq(views.FILTERS[3].id, "ambient")
	t.eq(views.FILTERS[4].id, "cross")
end)

t.test("q cycles the involvement filter and wraps", function()
	t.eq(input.key(model(), { text = "q" }).value, "mine")
	t.eq(input.key(model({ filter = "mine" }), { text = "q" }).value, "ambient")
	t.eq(input.key(model({ filter = "cross" }), { text = "q" }).value, "all")
	t.eq(input.key(model(), { text = "q" }).name, "filter")
end)

t.test("t toggles the evidence view between groups and timeline", function()
	local chat = input.key(model(), { text = "t" })
	t.eq(chat.name, "thread-view")
	t.eq(chat.value, "timeline")
	t.eq(input.key(model({ thread_view = "timeline" }), { text = "t" }).value, "chat")
end)

t.test("target, mute and split shortcuts decode", function()
	t.eq((keymap.action("]")), "target-move")
	t.eq(select(2, keymap.action("]")), "1")
	t.eq((keymap.action("[")), "target-move")
	t.eq(select(2, keymap.action("[")), "-1")
	t.eq((keymap.action("M")), "mute")
	t.eq((keymap.action("S")), "split")
	local move = input.key(model(), { text = "]" })
	t.eq(move.name, "target-move")
	t.eq(move.value, "1")
	t.eq(input.key(model(), { text = "M" }).name, "mute")
	t.eq(input.key(model(), { text = "S" }).name, "split")
end)

t.test("stage tabs stay on 1-6 and follow views.LIST", function()
	for i, def in views.LIST do
		if i <= 6 then
			local event = input.key(model(), { text = tostring(i) })
			t.eq(event.name, "view")
			t.eq(event.value, def.id)
		end
	end
end)

t.test("a cue and the dock hints describe the topic shortcuts", function()
	local hints = table.concat(keymap.hints(nil, true, false, "pending"), ",")
	t.eq(string.find(hints, "q 筛选", 1, true) ~= nil, true)
	t.eq(string.find(hints, "t 按群/时间线", 1, true) ~= nil, true)
	t.eq(string.find(hints, "6 @我", 1, true), nil)
	local narrow = table.concat(keymap.hints(nil, true, true, "pending"), ",")
	t.eq(string.find(narrow, "q 筛选", 1, true) ~= nil, true)
	t.eq(string.find(narrow, "M 静默", 1, true), nil)
end)

t.test("reply-target editor paths round-trip and do not capture the topic editor", function()
	local target = "oc_group:om_message_1"
	local control = ids.target_draft_id(target)
	t.eq(ids.target_of(control), target)
	t.eq(ids.target_of(ids.DRAFT_ID), nil)
	t.eq(ids.target_of(ids.COMMAND_ID), nil)
	t.eq(ids.target_of(ids.QUEUE_PREFIX .. target), nil)
end)

t.test("clicking a target editor focuses that exact reply target", function()
	local control = ids.target_draft_id("oc_b:om_2")
	local event = input.event(model(), { ev = "focus", id = control })
	t.eq(event.type, "focus")
	t.eq(event.mode, "draft")
	t.eq(event.target, "oc_b:om_2")
	local topic = input.event(model(), { ev = "focus", id = ids.DRAFT_ID })
	t.eq(topic.mode, "draft")
	t.eq(topic.target, nil)
end)

t.test("queue selection, filters and target actions pass through as intents", function()
	local select_event = input.event(model(), { ev = "select", item = ids.QUEUE_PREFIX .. "topic-1" })
	t.eq(select_event.type, "select")
	t.eq(select_event.id, "topic-1")
	t.eq(select_event.open, false)
	local open = input.event(model(), { ev = "activate", item = ids.QUEUE_PREFIX .. "topic-1" })
	t.eq(open.open, true)
	t.eq(input.event(model(), { ev = "select", item = "main.body.left.other" }), nil)
	local action = input.event(model(), { ev = "action", act = "handoff-target", value = "t1" })
	t.eq(action.type, "action")
	t.eq(action.name, "handoff-target")
	t.eq(action.value, "t1")
	t.eq(input.event(model(), { ev = "action", act = "cite", value = "oc_a" }).name, "cite")
	t.eq(input.event(model(), { ev = "action", act = "mark", value = "om_1" }).name, "mark")
	t.eq(input.event(model(), { ev = "action", act = "merge", value = "topic-2" }).name, "merge")
	t.eq(input.event(model(), { ev = "action", act = "related", value = "old-1" }).name, "related")
	t.eq(input.event(model(), { ev = "action", act = "open-chat", value = "oc_a" }).name, "open-chat")
end)

t.test("an open overlay owns Escape and closes without leaving the topic", function()
	t.eq(input.key(model({ dialog = "topic-1" }), { name = "escape" }).name, "close-thread")
	t.eq(input.key(model({ dialog = "topic-1" }), { text = "a" }), nil)
	t.eq(input.event(model({ dialog = "topic-1" }), { ev = "action", act = "close-thread" }).name, "close-thread")
end)

t.test("focused fields keep character keys away from shortcuts", function()
	local event = input.key(model({ mode = "draft" }), { text = "M" })
	t.eq(event.type, "field-key")
	t.eq(event.key.text, "M")
end)

t.done()
