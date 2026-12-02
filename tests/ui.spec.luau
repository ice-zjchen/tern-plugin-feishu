--!strict
-- The observation surface's pure UI contract: shelves, browsing filters, the
-- shortcuts that survive, blocked action shortcuts, both native row event
-- shapes, and the read-only progress projection the queue and detail use.
local t = require("./t")
local keymap = require("../src/shared/keymap")
local ids = require("../src/ui/ids")
local input = require("../src/ui/input")
local views = require("../src/core/views")

local function model(over: any?): any
	local m = {
		cfg = { settings = {} }, view = "observed", filter = "all", shelf = "all", thread_view = "chat",
		command = "", command_cursor = 0, draft_cursor = 0, marked = {},
	}
	for key, value in over or {} do m[key] = value end
	return m
end

local function message(id: string, chat_id: string, link: string?): any
	return { id = id, chat_id = chat_id, time = "2026-11-26 10:00", content = id, link = link }
end

local function bucket(chat_id: string, name: string, messages: { any }, latest_link: string?): any
	local ids_list = {}
	for _, item in messages do table.insert(ids_list, item.id) end
	return {
		chat_id = chat_id, chat_name = name, chat_type = "group",
		message_ids = ids_list, trigger_ids = {}, messages = messages,
		latest_time = "2026-11-26 10:00", latest_link = latest_link,
		unread_count = 0,
	}
end

local function topic(over: any?): any
	local base = {
		id = "t1", title = "发布核对", revision = 0, context_epoch = 0,
		created_at = "2026-11-26 09:00", updated_at = "2026-11-26 10:00",
		buckets = {}, signals = { participants = {}, participant_ids = {} },
		involvement = "direct", related_topics = {}, reply_targets = {},
		analysis = { phase = "done", gen = 0, judgment = nil },
		disposition = nil, task = nil, edits = {}, talk = {}, progress = nil,
	}
	for key, value in over or {} do base[key] = value end
	return base
end

t.test("views exposes the four observation filters in order", function()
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

t.test("s cycles the shelf and wraps", function()
	t.eq(input.key(model(), { text = "s" }).name, "shelf")
	t.eq(input.key(model(), { text = "s" }).value, "following")
	t.eq(input.key(model({ shelf = "following" }), { text = "s" }).value, "shelved")
	t.eq(input.key(model({ shelf = "shelved" }), { text = "s" }).value, "history")
	t.eq(input.key(model({ shelf = "history" }), { text = "s" }).value, "all")
end)

t.test("the source control opens on demand and filter choices stay decodable", function()
	local toggle = input.event(model(), { ev = "action", act = "toggle-sources" })
	t.eq(toggle.name, "toggle-sources")
	t.eq(toggle.value, nil)
	-- Opening and closing is a transient model flag the reducer flips; the action
	-- itself carries no payload and never changes the filter.
	t.eq(input.event(model({ sources_open = true }), { ev = "action", act = "toggle-sources" }).name, "toggle-sources")
	for _, id in { "all", "mine", "ambient", "cross" } do
		local chosen = input.event(model({ sources_open = true }), { ev = "action", act = "filter", value = id })
		t.eq(chosen.name, "filter")
		t.eq(chosen.value, id)
	end
end)

t.test("q and s keep working while the source control is collapsed", function()
	local collapsed = model({ sources_open = false })
	t.eq(input.key(collapsed, { text = "q" }).value, "mine")
	t.eq(input.key(collapsed, { text = "s" }).value, "following")
	t.eq(input.key(model({ sources_open = true, filter = "cross" }), { text = "q" }).value, "all")
end)

t.test("t toggles the evidence view between groups and timeline", function()
	local chat = input.key(model(), { text = "t" })
	t.eq(chat.name, "thread-view")
	t.eq(chat.value, "timeline")
	t.eq(input.key(model({ thread_view = "timeline" }), { text = "t" }).value, "chat")
	t.eq(input.key(model(), { text = "t" }, false).name, "open-thread")
	t.eq(input.key(model({ dialog = "t1" }), { text = "t" }, false).value, "timeline")
end)

t.test("browsing, refresh and settings shortcuts decode", function()
	t.eq((keymap.action("m")), "load-more")
	t.eq((keymap.action("R")), "refresh")
	t.eq((keymap.action("f5")), "refresh")
	t.eq((keymap.action(",")), "settings")
	t.eq((keymap.action("q")), "filter")
	t.eq((keymap.action("s")), "shelf")
	t.eq((keymap.action("t")), "thread-view")
	t.eq(input.key(model(), { text = "m" }).name, "load-more")
	t.eq(input.key(model(), { text = "R" }).name, "refresh")
	t.eq(input.key(model(), { text = "," }).name, "settings")
end)

t.test("no inbox, reply, task, archive or triage shortcut survives", function()
	for _, key in { "a", "e", "o", "r", "c", "x", "u", "*", "M", "S", "[", "]", "h", "p", "g", "i", "n", "/", "1", "5", "enter" } do
		t.eq(keymap.action(key), nil, "keymap " .. key)
		t.eq(input.key(model(), { text = key }), nil, "input " .. key)
	end
end)

t.test("dock hints describe only observation keys", function()
	local hints = table.concat(keymap.hints(nil, false), ",")
	t.eq(string.find(hints, "q 筛选", 1, true) ~= nil, true)
	t.eq(string.find(hints, "s 切换列表", 1, true) ~= nil, true)
	t.eq(string.find(hints, "t 按群/时间线", 1, true) ~= nil, true)
	t.eq(string.find(hints, "m 加载更早", 1, true) ~= nil, true)
	t.eq(string.find(hints, "R 刷新", 1, true) ~= nil, true)
	t.eq(string.find(hints, ", 设置", 1, true) ~= nil, true)
	for _, word in { "待处理", "回复", "任务", "归档", "静默", "拆分", "合并", "去处理", "下一步" } do
		t.eq(string.find(hints, word, 1, true), nil, word)
	end
	local narrow = table.concat(keymap.hints(nil, true), ",")
	t.eq(string.find(narrow, "q 筛选", 1, true) ~= nil, true)
	t.eq(string.find(narrow, "s 切换列表", 1, true) ~= nil, true)
	t.eq(string.find(narrow, "t 按群/时间线", 1, true) ~= nil, true)
	t.eq(string.find(narrow, "m 加载更早", 1, true), nil)
	t.eq(string.find(narrow, "R 刷新", 1, true), nil)
end)

t.test("queue selection and activation read in place instead of jumping out", function()
	local select_event = input.event(model(), { ev = "select", item = "topic-1" })
	t.eq(select_event.type, "select")
	t.eq(select_event.id, "topic-1")
	t.eq(select_event.open, false)
	local open = input.event(model(), { ev = "activate", item = "topic-1" })
	t.eq(open.type, "select")
	t.eq(open.open, false)
	t.eq(input.event(model(), { ev = "select", item = "" }), nil)
	t.eq(input.event(model(), { ev = "select", item = nil }), nil)
end)

t.test("row bookmarks decode the table cell and the action button shapes", function()
	-- ButtonCell: act + row id in `item`, no value.
	local cell = input.event(model(), { ev = "action", act = "follow", item = "om/legacy id" })
	t.eq(cell.name, "follow")
	t.eq(cell.value, "om/legacy id")
	-- Ordinary action button: action encodes the topic id in `value`.
	local button = input.event(model(), { ev = "action", act = "more", value = "t1760-3" })
	t.eq(button.name, "more")
	t.eq(button.value, "t1760-3")
	-- Both hide durations and restore carry the same id either way.
	for _, act in { "shelve-until", "shelve-always", "restore" } do
		t.eq(input.event(model(), { ev = "action", act = act, value = "om_legacy" }).value, "om_legacy")
	end
	t.eq(input.event(model(), { ev = "action", act = "follow" }), nil)
	-- A value is not a topic id for a row cell action that also has item.
	t.eq(input.event(model(), { ev = "action", act = "follow", item = "item-id", value = "value-id" }).value, "item-id")
end)

t.test("only observation actions pass through", function()
	for _, act in { "filter", "toggle-sources", "thread-view", "refresh", "load-more", "settings", "set", "rule-del", "open-chat", "open-evidence", "related", "open-thread", "back", "close-thread", "close-more" } do
		local event = input.event(model(), { ev = "action", act = act, value = "v" })
		t.eq(event.name, act)
		t.eq(event.value, "v")
	end
	t.eq(input.event(model(), { ev = "action", act = "shelf", value = "following" }).name, "shelf")
	t.eq(input.event(model(), { ev = "action", act = "shelf", value = "following" }).value, "following")
	t.eq(input.event(model(), { ev = "action", act = "queue-page", value = "1" }).name, "queue-page")
	t.eq(input.event(model(), { ev = "action", act = "queue-page", value = "1" }).value, "1")
	t.eq(input.event(model(), { ev = "action", act = "queue-page", value = "-1" }).value, "-1")
	t.eq(input.event(model(), { ev = "action", act = "move", value = "-1" }).direction, -1)
	for _, act in { "handoff-target", "mute", "archive", "mark", "merge", "primary", "copy", "snooze", "split", "confirm-target", "cite", "stop", "undo" } do
		t.eq(input.event(model(), { ev = "action", act = act, value = "v" }), nil, act)
	end
end)

t.test("an open overlay owns Escape and closes without leaving the topic", function()
	t.eq(input.key(model({ dialog = "t1" }), { name = "escape" }).name, "close-thread")
	t.eq(input.key(model({ dialog = "t1", more_for = "t1" }), { name = "escape" }).name, "close-thread")
	t.eq(input.key(model({ dialog = "t1" }), { text = "a" }), nil)
	t.eq(input.event(model({ dialog = "t1" }), { ev = "action", act = "close-thread" }).name, "close-thread")
	t.eq(input.event(model({ dialog = "t1" }), { ev = "action", act = "refresh" }), nil)
	t.eq(input.event(model({ dialog = "t1" }), { ev = "action", act = "open-evidence", value = "c1:m1" }).name, "open-evidence")
	t.eq(input.event(model({ dialog = "t1" }), { ev = "action", act = "thread-view", value = "timeline" }).name, "thread-view")
end)

t.test("Escape closes the selected topic's more menu before leaving it", function()
	t.eq(input.key(model({ more_for = "t1" }), { name = "escape" }).name, "close-more")
	t.eq(input.key(model({ more_for = "t1", reading = true }), { name = "escape" }).name, "close-more")
	t.eq(input.key(model({ reading = true }), { name = "escape" }).name, "back")
end)

t.test("settings focuses only known fields", function()
	local event = input.event(model(), { ev = "focus", id = ids.field_control_id("show_images") })
	t.eq(event.mode, "setting")
	t.eq(event.setting, "show_images")
	t.eq(input.event(model(), { ev = "focus", id = "main.body.right.reply.draft" }), nil)
end)

t.test("progress reads newest last and exposes exact sources", function()
	local messages_a = { message("m1", "c1", "link-1"), message("m2", "c1", "link-2") }
	local topics = topic({
		buckets = {
			c1 = bucket("c1", "群一", messages_a, "link-2"),
			c2 = bucket("c2", "群二", { message("m3", "c2", "link-3") }, "link-3"),
		},
		progress = {
			{ summary = "开始核对", at = "2026-11-26 09:10", evidence = { { chat_id = "c1", message_id = "m1" } } },
			{ summary = "已同步结论", at = "2026-11-26 10:00", evidence = {
				{ chat_id = "c1", message_id = "m2" }, { chat_id = "c2", message_id = "m3" },
			} },
		},
	})
	t.eq(#views.progress(topics), 2)
	local current = views.current_progress(topics) :: any
	t.eq(current.summary, "已同步结论")
	t.eq(views.progress(topics, 1)[1].summary, "已同步结论")
	local sources = views.progress_sources(topics, current)
	t.eq(#sources, 2)
	t.eq(sources[1].chat_name, "群一")
	t.eq(sources[1].link, "link-2")
	t.eq(sources[2].chat_name, "群二")
	t.eq(sources[2].link, "link-3")
end)

t.test("a topic without recorded progress has none, and legacy states do not create it", function()
	local plain = topic({ buckets = { c1 = bucket("c1", "群一", { message("m1", "c1", "link-1") }, "link-1") } })
	t.eq(views.current_progress(plain), nil)
	t.eq(#views.progress(plain), 0)
	local legacy = topic({
		buckets = { c1 = bucket("c1", "群一", { message("m1", "c1", "link-1") }, "link-1") },
		disposition = "archived", task = { phase = "done" },
		analysis = { phase = "done", gen = 0, judgment = { kind = "reply", pri = "P1", summary = "旧结论", why = "", draft = "旧回复", risk = "", task = { title = "", prompt = "", workspace = "" }, manual = false } },
	})
	t.eq(views.current_progress(legacy), nil)
	t.eq(#views.progress(legacy), 0)
end)

t.test("the active feed keeps live topics with progress and moves archived/quiet topics to history", function()
	local old = topic({ id = "old", disposition = "archived", buckets = { c1 = bucket("c1", "群一", { message("m1", "c1") }, nil) } })
	old.buckets.c1.latest_time = "2026-11-20 10:00"
	local fresh = topic({
		id = "fresh",
		buckets = { c1 = bucket("c1", "群一", { message("m2", "c1") }, nil) },
		progress = { { summary = "灰度已重启", at = "2026-11-26 10:00", seq = 1, evidence = { { chat_id = "c1", message_id = "m2" } } } },
	})
	fresh.buckets.c1.latest_time = "2026-11-26 10:00"
	local hidden = topic({ id = "hidden", hidden = true, buckets = { c1 = bucket("c1", "群一", { message("m3", "c1") }, nil) } })
	local bot = topic({ id = "bot", bot_profile = "profile", buckets = { c1 = bucket("c1", "群一", { message("m4", "c1") }, nil) } })
	bot.buckets.c1.latest_time = "2026-11-26 11:00"
	local listed: { any } = { old, fresh, hidden, bot }
	local shown = views.observed(listed :: any, "all", nil)
	t.eq(#shown, 1)
	t.eq(shown[1].id, "fresh")
	local history = views.visible(listed :: any, { view = "observed", filter = "all", shelf = "history" })
	t.eq(#history, 1)
	t.eq(history[1].id, "old")
	local counts = views.counts(listed :: any, "profile")
	t.eq(counts.observed, 2)
	t.eq(counts.bot, 1)
end)

t.test("the new badge follows accepted progress past the reader checkpoint", function()
	local t1 = topic({
		progress = {
			{ summary = "开始核对", at = "2026-11-26 09:10", seq = 1, evidence = {} },
			{ summary = "已同步结论", at = "2026-11-26 10:00", seq = 2, evidence = {} },
		},
		progress_seq = 2, read_progress = 1,
	})
	t.eq(views.has_new_progress(t1), true)
	t1.read_progress = 2
	t.eq(views.has_new_progress(t1), false)
	-- No checkpoint on a legacy topic means its existing trail is the baseline.
	t1.read_progress = nil
	t.eq(views.has_new_progress(t1), false)
end)

t.done()
