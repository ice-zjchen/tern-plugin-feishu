--!strict
-- Reducer acceptance: scheduling, stale callbacks, transactional fetch, bot
-- authorization, multi-target replies, isolated drafts, corrections and mute.
local t = require("./t")
local types = require("../src/core/types")
local topic = require("../src/core/topic")
local status = require("../src/core/status")
local update = require("../src/core/update")
local snapshot = require("../src/core/snapshot")
local schema = require("../src/shared/schema")

type Model = types.Model
type Topic = types.Topic
type ReplyTarget = types.ReplyTarget

local function model(): Model
	local settings: { [string]: any } = {}
	for _, f in schema.FIELDS do settings[f.id] = f.default end
	settings.agent_enabled = false
	settings.background = false
	return snapshot.empty({ settings = settings, rules = {}, stars = {}, now = 1794000000 })
end

local function raw(id: string, clock: string?, content: string?, chat: string?, mention: boolean?): any
	return {
		id = id, chat_id = chat or "chat",
		sender = { id = "sender", name = "甲", sender_type = "user" },
		content = content or "请排查", create_time = clock or "2026-11-01 10:00:00",
		mention = if mention == nil then true else mention,
		message_app_link = "https://applink.feishu.cn/client/chat/open?chat=x",
	}
end

local function add(s: Model, id: string, kind: types.Kind?, chat: string?): Topic
	local chat_id = chat or "chat"
	local it = topic.new(s, {
		title = id,
		buckets = { { chat_id = chat_id, chat_name = "研发", chat_type = "group", messages = { raw(id, nil, nil, chat_id) } } },
	}, s.cfg.now)
	it.analysis.settle_at = nil
	if kind then
		local j = status.manual_judgment()
		j.kind, j.manual, j.summary, j.draft = kind, false, id, "我来看看"
		j.task = { title = "任务", prompt = "分析仓库", workspace = "" }
		it.analysis.phase, it.analysis.judgment = "done", j
	end
	s.selected = s.selected or it.id
	return it
end

local function target(s: Model, it: Topic, chat: string?, reply_to: string?): ReplyTarget
	local chat_id = chat or "chat"
	local bucket = it.buckets[chat_id]
	return topic.ensure_target(it, {
		chat_id = chat_id, chat_name = if bucket then bucket.chat_name else chat_id,
		reply_to_id = reply_to or (if bucket then bucket.message_ids[1] else it.id),
	})
end

local function action(s: Model, name: string, value: any?): { update.Effect }
	local out = update.apply(s, { type = "action", name = name, value = value })
	return out
end

local function effects(out: { update.Effect }, kind: string): { any }
	local result = {}
	for _, e in out do if e.type == kind then table.insert(result, e) end end
	return result
end

local function pending_message(id: string, chat: string?, content: string?): any
	return { id = id, chat_id = chat or "chat", chat_name = "研发", chat_type = "group",
		sender = "甲", sender_id = "u1", sender_name = "甲", sender_type = "user",
		time = "2026-11-01 09:59:00", content = content or "报错",
		mention = false, at_all = false, mine = false, deleted = false, images = {} }
end

local function pending_page(cluster_id: string, messages: { any }): { any }
	return { { cluster_id = cluster_id, chat_id = "chat", chat_name = "研发", chat_type = "group",
		messages = messages, entities = {}, mention = false, generation = 0 } }
end

local function configure_bot(s: Model)
	s.cfg.settings.bot_profile, s.cfg.bot_owner, s.cfg.bot_id = "dedicated", "ou_me", "ou_bot"
end

local function bot_event(s: Model, cmd: string, target: string, chat: string?)
	return update.apply(s, { type = "bot-event", event = { type = "im.message.receive_v1", sender_type = "user",
		message_id = cmd, sender_id = "ou_me", chat_type = "group", chat_id = chat or "chat",
		content = "@bot 排查", reply_to = target, mentions = { { id = "ou_bot" } } } })
end

local function bot_result(s: Model, cmd: string, target: string, chat: string?)
	return update.apply(s, { type = "bot-message", command = cmd, bot_profile = "dedicated",
		message = { message_id = target, chat_id = chat or "chat", content = "订单报错",
			create_time = "2026-11-01 09:59:00" } })
end

local function judgment(kind: types.Kind): types.Judgment
	local j = status.manual_judgment()
	j.kind, j.manual, j.summary = kind, false, "结论"
	j.task = { title = "任务", prompt = "分析仓库", workspace = "" }
	return j
end

-- A topic that is ready to be scheduled: no settle deadline, visible work.
local function runnable(s: Model): Model
	s.loaded, s.queue_enabled = true, true
	s.cfg.settings.agent_enabled = true
	s.cfg.visible = true
	s.view, s.filter = "pending", "all"
	return s
end

t.test("analysis commits bucket watermarks only on a matching successful result", function()
	local s = runnable(model())
	local it = add(s, "m1")
	it.buckets.chat.message_ids = { "m1", "m2" }
	it.revision = 2
	local out = update.apply(s, { type = "select", id = it.id })
	local analyze = effects(out, "analyze")[1]
	t.eq(analyze ~= nil, true); t.eq(it.analysis.phase, "running")
	-- New evidence during the turn invalidates the result and the watermark.
	it.revision = 3
	s.queue_enabled = false
	update.apply(s, { type = "analyzed", id = it.id, gen = analyze.gen, judgment = judgment("reply"),
		request = { gen = analyze.gen, revision = analyze.revision, context_epoch = 0, watermarks = { chat = "m2" } } })
	t.eq(it.analysis.phase, "queued"); t.eq(it.buckets.chat.watermark, nil)
	t.eq(it.analysis.judgment, nil)
	-- Stale epoch is dropped just the same.
	s.queue_enabled = true
	out = update.apply(s, { type = "continue" })
	local again = effects(out, "analyze")[1]
	it.context_epoch += 1
	s.queue_enabled = false
	update.apply(s, { type = "analyzed", id = it.id, gen = again.gen, judgment = judgment("reply"),
		request = { gen = again.gen, revision = it.revision, context_epoch = 0, watermarks = { chat = "m2" } } })
	t.eq(it.analysis.phase, "queued"); t.eq(it.buckets.chat.watermark, nil)
end)

t.test("successful fresh and resumed analyses advance only their own buckets", function()
	local s = runnable(model())
	local it = add(s, "m1")
	it.buckets.chat2 = {
		chat_id = "chat2", chat_name = "产品", chat_type = "group", message_ids = { "x1" }, trigger_ids = {},
		latest_time = "", latest_link = nil, unread_count = 0, watermark = "old", messages = {},
	}
	it.revision = 1
	local out = update.apply(s, { type = "select", id = it.id })
	local analyze = effects(out, "analyze")[1]
	update.apply(s, { type = "analyzed", id = it.id, gen = analyze.gen, judgment = judgment("reply"),
		request = { gen = analyze.gen, revision = it.revision, context_epoch = 0, resumed = true,
			watermarks = { chat = "m1" } } })
	t.eq(it.buckets.chat.watermark, "m1"); t.eq(it.buckets.chat2.watermark, "old")
	t.eq(it.analysis.phase, "done")
	-- A fresh session rewrites every bucket, clearing unlisted ones.
	it.analysis.phase, it.analysis.settle_at = "queued", nil
	out = update.apply(s, { type = "continue" })
	analyze = effects(out, "analyze")[1]
	update.apply(s, { type = "analyzed", id = it.id, gen = analyze.gen, judgment = judgment("reply"),
		request = { gen = analyze.gen, revision = it.revision, context_epoch = 0, resumed = false,
			watermarks = { chat = "m1" } } })
	t.eq(it.buckets.chat.watermark, "m1"); t.eq(it.buckets.chat2.watermark, nil)
end)

t.test("failed analysis never advances a watermark", function()
	local s = runnable(model())
	local it = add(s, "m1")
	local analyze = effects(update.apply(s, { type = "select", id = it.id }), "analyze")[1]
	update.apply(s, { type = "analyzed", id = it.id, gen = analyze.gen, error = "boom",
		request = { gen = analyze.gen, revision = it.revision, context_epoch = 0, watermarks = { chat = "m1" } } })
	t.eq(it.analysis.phase, "failed"); t.eq(it.buckets.chat.watermark, nil)
end)

t.test("a stopped analysis discards a successful callback entirely", function()
	local s = runnable(model())
	local it = add(s, "m1")
	local analyze = effects(update.apply(s, { type = "select", id = it.id }), "analyze")[1]
	it.analysis.session, it.buckets.chat.watermark = "old", "m0"
	action(s, "stop")
	update.apply(s, { type = "analyzed", id = it.id, gen = analyze.gen, judgment = judgment("reply"), session = "new",
		request = { gen = analyze.gen, revision = it.revision, context_epoch = 0, watermarks = { chat = "m1" } } })
	t.eq(it.analysis.phase, "failed")
	t.eq(string.find(it.analysis.error or "", "手动停止", 1, true) ~= nil, true)
	t.eq(it.analysis.judgment, nil)
	t.eq(it.analysis.session, "old"); t.eq(it.buckets.chat.watermark, "m0")
end)

t.test("a chat turn answers a stale epoch without installing a session or changes", function()
	local s = model(); s.cfg.visible = false
	local it = add(s, "m1", "reply")
	s.command = "改一下"
	local converse = effects(action(s, "run-command"), "converse")[1]
	local talk_before = #it.talk
	it.context_epoch += 1
	update.apply(s, { type = "conversed", id = it.id, gen = converse.gen, reply = "旧回答", session = "new",
		change = { kind = "deep" } })
	t.eq(#it.talk, talk_before); t.eq(it.analysis.session, nil)
	t.eq(status.kind(it), "reply")
	-- A stale revision keeps the words but does not extend the session either.
	s.command = "再改一下"
	converse = effects(action(s, "run-command"), "converse")[1]
	it.revision += 1
	update.apply(s, { type = "conversed", id = it.id, gen = converse.gen, reply = "另一回答", session = "new2",
		change = { task = "x" } })
	t.eq(it.analysis.session, nil); t.eq(it.edits.task, nil)
end)

t.test("a hide rule during analysis cancels the session, watermarks and drafts", function()
	local s = runnable(model())
	local it = add(s, "m1", "reply")
	local one = target(s, it)
	it.analysis.phase, it.analysis.stage, it.analysis.gen = "running", "model", it.analysis.gen
	it.analysis.session, it.buckets.chat.watermark = "sess", "m1"
	s.drafting[update.draft_key(it.id, one.target_id)] = { gen = 3, revision = it.revision, epoch = it.context_epoch, topic_id = it.id, cited = {} }
	s.target = one.target_id
	action(s, "hide-chat", "chat")
	t.eq(it.context_epoch > 0, true)
	t.eq(it.analysis.session, nil); t.eq(it.buckets.chat.watermark, nil)
	t.eq(s.drafting[update.draft_key(it.id, one.target_id)], nil)
	t.eq(it.analysis.phase, "queued")
end)

t.test("a failed draft is latched until new evidence or an explicit retry", function()
	local s = runnable(model())
	local it = add(s, "m1", "reply")
	local one = target(s, it); one.draft = ""
	s.target = one.target_id
	s.drafting[update.draft_key(it.id, one.target_id)] = { gen = 5, revision = it.revision, epoch = it.context_epoch, topic_id = it.id, cited = {} }
	update.apply(s, { type = "drafted", id = it.id, target_id = one.target_id, gen = 5, error = "boom",
		request = { target_id = one.target_id, revision = it.revision, cited_chat_ids = {} } })
	t.eq(s.drafting[update.draft_key(it.id, one.target_id)].failed, true)
	for _ = 1, 3 do
		t.eq(#effects(update.apply(s, { type = "continue" }), "draft"), 0)
	end
	-- New evidence opens a new attempt.
	it.revision += 1
	t.eq(#effects(update.apply(s, { type = "continue" }), "draft"), 1)
end)

t.test("two topics with the same target id never share an in-flight draft", function()
	local s = model()
	local first = add(s, "a", "reply"); local t1 = target(s, first)
	local second = add(s, "b", "reply"); local t2 = target(s, second)
	t.eq(t1.target_id, t2.target_id)
	first.revision, first.context_epoch = 4, 0
	second.revision, second.context_epoch = 4, 0
	s.drafting[update.draft_key(second.id, t2.target_id)] =
		{ gen = 21, revision = 4, epoch = 0, topic_id = second.id, cited = {} }
	-- A callback addressed to the first topic cannot satisfy the second's slot.
	update.apply(s, { type = "drafted", id = first.id, target_id = t1.target_id, gen = 21,
		request = { target_id = t1.target_id, revision = 4, cited_chat_ids = {} }, draft = "错误" })
	t.eq(t1.draft, ""); t.eq(t2.draft, "")
	update.apply(s, { type = "drafted", id = second.id, target_id = t2.target_id, gen = 21,
		request = { topic_id = second.id, target_id = t2.target_id, revision = 4, cited_chat_ids = {} }, draft = "正确" })
	t.eq(t2.draft, "正确"); t.eq(t1.draft, "")
end)

t.test("analysis preserves user task and target edits", function()
	local s = runnable(model())
	local it = add(s, "m1", "reply")
	local one = target(s, it)
	one.edit, it.edits.task, it.edits.workspace = "我的手稿", "我的任务", "/mine"
	it.analysis.phase, it.analysis.judgment, it.analysis.settle_at = "queued", nil, nil
	local analyze = effects(update.apply(s, { type = "select", id = it.id }), "analyze")[1]
	update.apply(s, { type = "analyzed", id = it.id, gen = analyze.gen, judgment = judgment("reply"),
		request = { gen = analyze.gen, revision = it.revision, context_epoch = 0, watermarks = {} } })
	t.eq(one.edit, "我的手稿"); t.eq(it.edits.task, "我的任务"); t.eq(it.edits.workspace, "/mine")
end)

t.test("clustered callbacks apply atomically and stale generations consume nothing", function()
	local s = model(); s.cfg.visible = true
	s.pending_clusters["c1"] = {
		cluster_id = "c1", chat_id = "chat", chat_name = "研发", chat_type = "group",
		messages = { { id = "m1", chat_id = "chat", chat_name = "研发", chat_type = "group", sender = "甲", sender_id = "u1",
			sender_name = "甲", sender_type = "user", time = "2026-11-01 10:00:00", content = "请排查",
			mention = true, at_all = false, mine = false, deleted = false, images = {} } },
		entities = {}, mention = true, generation = 0,
	}
	update.apply(s, { type = "continue" }) -- opens the debounce window
	s.cfg.now += 46
	local out = update.apply(s, { type = "continue" })
	local effect = effects(out, "cluster")[1]
	t.eq(effect ~= nil, true); t.eq(effect.gen, s.cluster_gen)
	t.eq(#effect.batch.units, 1)
	local routes = { { cluster_id = "c1", action = "create", temp_id = "n1", title = "主题", summary = "摘要", entities = {} } }
	local applied = update.apply(s, { type = "clustered", gen = effect.gen, batch = effect.batch, routes = routes })
	t.eq(#s.topics, 1); t.eq(next(s.pending_clusters), nil)
	t.eq(#effects(applied, "save-now"), 1)
	-- A stale generation is refused and consumes nothing.
	s.pending_clusters["c2"] = {
		cluster_id = "c2", chat_id = "chat", chat_name = "研发", chat_type = "group",
		messages = { { id = "m2", chat_id = "chat", chat_name = "研发", chat_type = "group", sender = "甲", sender_id = "u1",
			sender_name = "甲", sender_type = "user", time = "2026-11-01 10:00:00", content = "又一条",
			mention = false, at_all = false, mine = false, deleted = false, images = {} } },
		entities = {}, mention = false, generation = 0,
	}
	update.apply(s, { type = "continue" }) -- open the window for this burst
	s.cfg.now += 46
	out = update.apply(s, { type = "continue" })
	effect = effects(out, "cluster")[1]
	t.eq(effect ~= nil, true)
	s.cluster_gen += 1
	update.apply(s, { type = "clustered", gen = effect.gen, batch = effect.batch,
		routes = { { cluster_id = "c2", action = "create", temp_id = "n1", title = "错误", summary = "", entities = {} } } })
	t.eq(#s.topics, 1); t.eq(next(s.pending_clusters) ~= nil, true)
end)

t.test("fetch pages are atomic: pending dedupe, body ledger and watermark only when supplied", function()
	local s = model(); s.fetch_gen = 4
	local message = { id = "m1", chat_id = "chat", chat_name = "研发", chat_type = "group", sender_id = "u1",
		sender_name = "甲", sender_type = "user", time = "2026-11-01 10:00:00", content = "请排查",
		mention = true, mine = false, deleted = false, images = {} }
	local page = { c1 = { cluster_id = "c1", chat_id = "chat", chat_name = "研发", chat_type = "group",
		messages = { message }, entities = {}, mention = true, generation = 0 } }
	local out = update.apply(s, { type = "fetch-page", gen = 4, chat_id = "chat", pending = page,
		watermark = "2026-11-01 10:10:00" })
	t.eq(s.loaded, true)
	t.eq(s.chat_watermarks.chat, "2026-11-01 10:10:00")
	t.eq(s.seen_message_ids.m1.chat_id, "chat")
	t.eq(#s.pending_clusters.c1.messages, 1)
	t.eq(#effects(out, "save-now"), 1)
	-- Same page again changes nothing.
	out = update.apply(s, { type = "fetch-page", gen = 4, chat_id = "chat", pending = page })
	t.eq(#s.pending_clusters.c1.messages, 1)
	t.eq(#effects(out, "save-now"), 1)
	-- Search supplements never move a watermark and never re-add a body.
	local before = s.chat_watermarks.chat
	update.apply(s, { type = "fetch-search", gen = 4, pending = page })
	t.eq(s.chat_watermarks.chat, before); t.eq(#s.pending_clusters.c1.messages, 1)
	-- Page errors accumulate; the final event must not wipe them.
	local s2 = model(); s2.fetch_gen = 9
	update.apply(s2, { type = "fetch-page", gen = 9, chat_id = "chat", pending = {}, error = "page-a" })
	update.apply(s2, { type = "fetched", gen = 9, cursors = {}, error = "final-b" })
	assert(s2.problem and string.find(s2.problem, "page-a", 1, true) and string.find(s2.problem, "final-b", 1, true))
end)

t.test("ordinary ingress alone never authorizes a bot command", function()
	local s = model(); s.fetch_gen = 1
	s.cfg.settings.bot_profile, s.cfg.bot_owner, s.cfg.bot_id = "dedicated", "ou_me", "ou_bot"
	local message = { id = "om_cmd", chat_id = "chat", chat_name = "研发", chat_type = "group", sender_id = "ou_me",
		sender_name = "我", sender_type = "user", time = "2026-11-01 10:00:00", content = "@bot 排查",
		mention = true, mine = true, deleted = false, images = {} }
	update.apply(s, { type = "fetch-page", gen = 1, chat_id = "chat",
		pending = { c1 = { cluster_id = "c1", chat_id = "chat", chat_name = "研发", chat_type = "group",
			messages = { message }, entities = {}, mention = true, generation = 0 } } })
	t.eq(s.bot_seen == nil or next(s.bot_seen) == nil, true)
	t.eq(#s.topics, 0)
end)

t.test("a verified bot command authorizes once regardless of arrival order and replay", function()
	local s = model()
	s.cfg.settings.bot_profile, s.cfg.bot_owner, s.cfg.bot_id = "dedicated", "ou_me", "ou_bot"
	local event = { type = "im.message.receive_v1", sender_type = "user", message_id = "om_cmd", sender_id = "ou_me",
		chat_type = "group", chat_id = "chat", content = "@bot 排查报错", reply_to = "om_target", mentions = { { id = "ou_bot" } } }
	local out = update.apply(s, { type = "bot-event", event = event })
	local fetch = effects(out, "bot-fetch")
	t.eq(#fetch, 1); t.eq(fetch[1].target, "om_target")
	update.apply(s, { type = "bot-message", command = "om_cmd", bot_profile = "dedicated",
		message = { message_id = "om_target", chat_id = "chat", content = "订单报错", create_time = "2026-11-01 09:59:00" } })
	t.eq(#s.topics, 1); t.eq(s.topics[1].bot_profile, "dedicated")
	t.eq((s.bot_seen :: any)["dedicated:om_cmd"], true)
	-- Replayed event and replayed callback create nothing new.
	t.eq(#effects(update.apply(s, { type = "bot-event", event = event }), "bot-fetch"), 0)
	update.apply(s, { type = "bot-message", command = "om_cmd", bot_profile = "dedicated",
		message = { message_id = "om_target", chat_id = "chat", content = "订单报错", create_time = "2026-11-01 09:59:00" } })
	t.eq(#s.topics, 1)
	-- A callback for another chat is refused without writing a receipt.
	local s2 = model()
	s2.cfg.settings.bot_profile, s2.cfg.bot_owner, s2.cfg.bot_id = "dedicated", "ou_me", "ou_bot"
	update.apply(s2, { type = "bot-event", event = event })
	update.apply(s2, { type = "bot-message", command = "om_cmd", bot_profile = "dedicated",
		message = { message_id = "om_target", chat_id = "other", content = "x", create_time = "2026-11-01 09:59:00" } })
	t.eq(#s2.topics, 0); t.eq(s2.bot_seen == nil or next(s2.bot_seen) == nil, true)
end)

t.test("a bot command never reopens a muted topic", function()
	local s = model()
	s.cfg.settings.bot_profile, s.cfg.bot_owner, s.cfg.bot_id = "dedicated", "ou_me", "ou_bot"
	local muted = add(s, "om_target", "reply")
	muted.disposition = "muted"
	local revision, epoch = muted.revision, muted.context_epoch
	local event = { type = "im.message.receive_v1", sender_type = "user", message_id = "om_cmd", sender_id = "ou_me",
		chat_type = "group", chat_id = "chat", content = "@bot 看这个", reply_to = "om_target", mentions = { { id = "ou_bot" } } }
	update.apply(s, { type = "bot-event", event = event })
	update.apply(s, { type = "bot-message", command = "om_cmd", bot_profile = "dedicated",
		message = { message_id = "om_target", chat_id = "chat", content = "订单报错", create_time = "2026-11-01 09:59:00" } })
	t.eq(muted.disposition, "muted"); t.eq(muted.revision, revision); t.eq(muted.context_epoch, epoch)
	t.eq(#s.topics, 2); t.eq(s.topics[2].bot_profile, "dedicated")
end)

t.test("copy and confirm act on one target; spoken is only a hint", function()
	local s = model()
	local it = add(s, "m1", "reply")
	local one = target(s, it)
	local extra = topic.ensure_target(it, { chat_id = "chat", chat_name = "研发", reply_to_id = "second" })
	t.eq(extra.target_id ~= one.target_id, true)
	one.draft, extra.draft = "回复一", "回复二"
	s.target = one.target_id
	local out = action(s, "handoff-target", one.target_id)
	t.eq(#effects(out, "copy"), 1); t.eq(effects(out, "copy")[1].text, "回复一")
	t.eq(one.status, "handoff"); t.eq(extra.status, nil)
	update.apply(s, { type = "spoken", id = it.id, target_id = one.target_id, revision = it.revision, text = "我回复了" })
	t.eq(one.spoken, "我回复了"); t.eq(one.status, "handoff")
	action(s, "confirm-target", one.target_id)
	t.eq(one.status, "replied"); t.eq(extra.status, nil); t.eq(it.disposition, nil)
	action(s, "handoff-target", extra.target_id)
	action(s, "confirm-target", extra.target_id)
	t.eq(it.disposition, "replied")
end)

t.test("zero targets never auto-complete, and a live task blocks completion", function()
	local s = model()
	local it = add(s, "m1", "reply")
	t.eq(#it.reply_targets, 0)
	t.eq(status.settled(it), false); t.eq(it.disposition, nil)
	update.apply(s, { type = "spoken", id = it.id, target_id = nil, revision = it.revision, text = "x" })
	t.eq(it.disposition, nil)
	local tasked = add(s, "m2", "reply")
	local only = target(s, tasked)
	only.status = "replied"
	tasked.disposition, tasked.task = "doing", { phase = "working", new_messages = 0 }
	action(s, "confirm-target", only.target_id)
	t.eq(tasked.disposition, "doing")
end)

t.test("drafted writes one target only when revision and citations still match", function()
	local s = model()
	local it = add(s, "m1", "reply")
	local one = target(s, it)
	local two = topic.ensure_target(it, { chat_id = "chat", chat_name = "研发", reply_to_id = "second" })
	t.eq(two.target_id ~= one.target_id, true)
	it.revision, it.context_epoch = 3, 0
	s.drafting[update.draft_key(it.id, one.target_id)] = { gen = 7, revision = 3, epoch = 0, topic_id = it.id, cited = {} }
	local out = update.apply(s, { type = "drafted", id = it.id, target_id = one.target_id, gen = 7,
		request = { target_id = one.target_id, revision = 3, cited_chat_ids = {} }, draft = "对外稿" })
	t.eq(one.draft, "对外稿"); t.eq(two.draft, ""); t.eq(#effects(out, "copy"), 0)
	-- Manual text is never cleared by a new suggestion.
	one.edit = "我的手稿"
	s.drafting[update.draft_key(it.id, one.target_id)] = { gen = 8, revision = 3, epoch = 0, topic_id = it.id, cited = {} }
	update.apply(s, { type = "drafted", id = it.id, target_id = one.target_id, gen = 8,
		request = { target_id = one.target_id, revision = 3, cited_chat_ids = {} }, draft = "新建议" })
	t.eq(one.edit, "我的手稿"); t.eq(one.draft, "新建议")
	-- Stale generation, revision and citations are dropped.
	s.drafting[update.draft_key(it.id, one.target_id)] = { gen = 10, revision = 3, epoch = 0, topic_id = it.id, cited = {} }
	update.apply(s, { type = "drafted", id = it.id, target_id = one.target_id, gen = 9,
		request = { target_id = one.target_id, revision = 3, cited_chat_ids = {} }, draft = "旧" })
	t.eq(one.draft, "新建议")
	update.apply(s, { type = "drafted", id = it.id, target_id = one.target_id, gen = 10,
		request = { target_id = one.target_id, revision = 2, cited_chat_ids = {} }, draft = "过期" })
	t.eq(one.draft, "新建议")
	update.apply(s, { type = "drafted", id = it.id, target_id = one.target_id, gen = 10,
		request = { target_id = one.target_id, revision = 3, cited_chat_ids = { "chat" } }, draft = "跨群" })
	t.eq(one.draft, "新建议")
end)

t.test("changing cited sources invalidates the old suggestion and in-flight reply", function()
	local s = model()
	local it = add(s, "m1", "reply")
	topic.add_message(it, raw("x1", nil, nil, "chat2"))
	local one = target(s, it)
	one.draft, one.based_on_revision = "旧建议", it.revision
	s.drafting[update.draft_key(it.id, one.target_id)] = { gen = 5, revision = it.revision, epoch = it.context_epoch, topic_id = it.id, cited = {} }
	s.target = one.target_id
	action(s, "cite", "chat2")
	t.eq(table.find(one.cited_chat_ids, "chat2") ~= nil, true)
	t.eq(one.draft, ""); t.eq(s.drafting[update.draft_key(it.id, one.target_id)], nil)
	action(s, "cite", "chat2")
	t.eq(table.find(one.cited_chat_ids, "chat2"), nil)
	t.eq(it.buckets.chat2 ~= nil, true)
end)

t.test("split, merge and mute bump the epoch and drop in-flight drafts", function()
	local s = model()
	local it = add(s, "m1", "reply")
	local bucket = it.buckets.chat
	table.insert(bucket.messages, { id = "m2", sender = "甲", time = "2026-11-01 10:01:00", content = "补充",
		deleted = false, mine = false, chat_id = "chat", mention = false })
	table.insert(bucket.message_ids, "m2")
	local one = target(s, it)
	s.drafting[update.draft_key(it.id, one.target_id)] = { gen = 4, revision = it.revision, epoch = it.context_epoch, topic_id = it.id, cited = {} }
	local before_epoch = it.context_epoch
	action(s, "split", "m2")
	t.eq(it.context_epoch > before_epoch, true)
	t.eq(s.drafting[update.draft_key(it.id, one.target_id)], nil)
	-- Merge absorbs the second topic.
	local a = add(s, "a", "reply"); local b = add(s, "b", "reply")
	s.selected = a.id
	action(s, "merge", b.id)
	t.eq(topic.find(s, a.id), nil); t.eq(topic.find(s, b.id) ~= nil, true)
	-- Mute releases the session, clears watermarks and hides from analysis.
	local muted = add(s, "m3", "reply")
	muted.analysis.session = "sess"
	muted.buckets.chat.watermark = "m3"
	s.selected = muted.id
	local epoch = muted.context_epoch
	action(s, "mute")
	t.eq(muted.disposition, "muted"); t.eq(muted.analysis.session, nil)
	t.eq(muted.buckets.chat.watermark, nil); t.eq(muted.context_epoch > epoch, true)
	s.view, s.selected = "fyi", muted.id
	action(s, "unmute")
	t.eq(muted.disposition, nil); t.eq(muted.analysis.phase, "queued")
end)

t.test("a task <reply> stays user-only and never becomes a copyable target draft", function()
	local s = model()
	local it = add(s, "m1", "reply")
	local one = target(s, it)
	one.draft = "已有稿"
	it.disposition = "doing"
	it.task = { phase = "working", new_messages = 0, request_id = 1, revision = 0,
		task_text = "排查", workspace = "/w", default_workspace = "/w" }
	local out = update.apply(s, { type = "tasks", tasks = { [it.id] = { version = 2, matter_id = it.id,
		revision = 0, request_id = 1, state = "done", result = "结论\n<reply>不应复制的对外稿</reply>" } } })
	t.eq(string.find((it.task :: types.Task).result or "", "不应复制的对外稿", 1, true) ~= nil, true)
	t.eq(one.draft, "已有稿")
	t.eq(#effects(out, "copy"), 0)
end)

t.test("with background off and no pane, queued topics are not analyzed", function()
	local s = model(); s.loaded = true; s.queue_enabled = true
	s.cfg.settings.agent_enabled = true
	s.cfg.visible, s.cfg.settings.background = false, false
	local it = add(s, "m1")
	local out = update.apply(s, { type = "continue" })
	t.eq(#effects(out, "analyze"), 0); t.eq(it.analysis.phase, "queued")
end)

t.test("cancelling a split mark selection clears the set", function()
	local s = model()
	local it = add(s, "m1", "reply")
	s.selected = it.id
	action(s, "mark", "m1")
	local marked: any = s.marked
	t.eq(marked ~= nil and marked.m1, true)
	action(s, "mark", "m1")
	t.eq((s.marked :: any).m1, nil)
end)

t.test("history first: the protected topic removes only its bodies from a real reply chain", function()
	local s = model(); s.fetch_gen = 1
	configure_bot(s)
	local page = pending_page("chat:root", {
		pending_message("om_other", "chat", "同帖其他证据"),
		pending_message("om_cmd", "chat", "@bot 排查"),
		pending_message("om_target", "chat", "订单报错"),
	})
	update.apply(s, { type = "fetch-page", gen = 1, chat_id = "chat", pending = page })
	t.eq(#s.pending_clusters["chat:root"].messages, 3)
	local fetch = effects(bot_event(s, "om_cmd", "om_target"), "bot-fetch")
	t.eq(#fetch, 1)
	bot_result(s, "om_cmd", "om_target")
	t.eq(#s.topics, 1); t.eq(s.topics[1].bot_profile, "dedicated")
	t.eq((s.seen_message_ids :: any).om_cmd ~= nil, true)
	t.eq((s.seen_message_ids :: any).om_target ~= nil, true)
	local unit = s.pending_clusters["chat:root"]
	t.eq(unit ~= nil, true)
	t.eq(#unit.messages, 1); t.eq(unit.messages[1].id, "om_other")
end)

t.test("bot first: ordinary history cannot re-route the owned bodies later", function()
	local s = model(); s.fetch_gen = 2
	configure_bot(s)
	bot_event(s, "om_cmd", "om_target")
	bot_result(s, "om_cmd", "om_target")
	t.eq(#s.topics, 1)
	local page = pending_page("chat:root", {
		pending_message("om_other"), pending_message("om_cmd"), pending_message("om_target"),
	})
	update.apply(s, { type = "fetch-page", gen = 2, chat_id = "chat", pending = page })
	t.eq(#s.topics, 1)
	local unit = s.pending_clusters["chat:root"]
	t.eq(unit ~= nil, true); t.eq(#unit.messages, 1); t.eq(unit.messages[1].id, "om_other")
end)

t.test("an in-flight cluster reply that contains the command is invalidated, not applied", function()
	local s = model(); s.cfg.visible = true
	configure_bot(s)
	s.pending_clusters["chat:root"] = {
		cluster_id = "chat:root", chat_id = "chat", chat_name = "研发", chat_type = "group",
		messages = { pending_message("om_cmd"), pending_message("om_target"), pending_message("om_other") },
		entities = {}, mention = false, generation = 0,
	}
	update.apply(s, { type = "continue" })
	s.cfg.now += 46
	local effect = effects(update.apply(s, { type = "continue" }), "cluster")[1]
	t.eq(effect ~= nil, true)
	bot_event(s, "om_cmd", "om_target")
	bot_result(s, "om_cmd", "om_target")
	local protected = #s.topics
	t.eq(protected, 1)
	t.eq(s.cluster_gen > effect.gen, true)
	-- The old dispatched batch must not create a second ordinary topic.
	update.apply(s, { type = "clustered", gen = effect.gen, batch = effect.batch,
		routes = { { cluster_id = "chat:root", action = "create", temp_id = "n1", title = "旧", summary = "", entities = {} } } })
	t.eq(#s.topics, protected)
	local unit = s.pending_clusters["chat:root"]
	t.eq(unit ~= nil and #unit.messages == 1 and unit.messages[1].id == "om_other", true)
end)

t.test("bot authorization and body dedupe survive encode/decode and replay", function()
	local s = model()
	configure_bot(s)
	bot_event(s, "om_cmd", "om_target")
	bot_result(s, "om_cmd", "om_target")
	t.eq(#s.topics, 1)
	local restored = snapshot.decode(snapshot.encode(s), s.cfg) :: Model
	t.eq(#restored.topics, 1)
	t.eq((restored.bot_seen :: any)["dedicated:om_cmd"], true)
	t.eq((restored.seen_message_ids :: any).om_cmd ~= nil, true)
	t.eq((restored.seen_message_ids :: any).om_target ~= nil, true)
	t.eq(#effects(bot_event(restored, "om_cmd", "om_target"), "bot-fetch"), 0)
	bot_result(restored, "om_cmd", "om_target")
	t.eq(#restored.topics, 1)
end)

t.test("headless verified deep command autoruns exactly once and stop cancels launch", function()
	local s = model(); s.loaded = true
	s.cfg.settings.agent_enabled = true
	s.cfg.visible, s.cfg.settings.background = false, false
	configure_bot(s)
	bot_event(s, "om_cmd", "om_target")
	local out = bot_result(s, "om_cmd", "om_target")
	t.eq(#effects(out, "analyze"), 1)
	local it = s.topics[1]
	local analyze = effects(out, "analyze")[1]
	local deep = judgment("deep")
	local assessed = update.apply(s, { type = "analyzed", id = it.id, gen = analyze.gen, judgment = deep, session = "s",
		request = { gen = analyze.gen, revision = it.revision, context_epoch = 0, watermarks = {} } })
	local req = effects(assessed, "context")[1]
	t.eq(req ~= nil, true); t.eq(it.preparing ~= nil, true); t.eq(it.preparation.auto, true)
	local launched = update.apply(s, { type = "context-prepared", id = it.id, gen = req.gen, revision = req.revision,
		prompt = "机器人任务", needs = nil })
	t.eq(#effects(launched, "write-task"), 1)
	t.eq(effects(launched, "write-task")[1].auto, true)
	t.eq(it.disposition, "doing"); t.eq((it.task :: types.Task).auto, true)
	-- Replaying the command never starts a second protected task.
	bot_event(s, "om_cmd", "om_target")
	bot_result(s, "om_cmd", "om_target")
	t.eq(#s.topics, 1)
	-- A second command stopped before context is ready must not launch.
	bot_event(s, "om_cmd2", "om_target2")
	local second = bot_result(s, "om_cmd2", "om_target2")
	t.eq(#effects(second, "analyze"), 1)
	local m2 = s.topics[2]
	local a2 = effects(second, "analyze")[1]
	local pending_context = effects(update.apply(s, { type = "analyzed", id = m2.id, gen = a2.gen,
		judgment = judgment("deep"), session = "s2",
		request = { gen = a2.gen, revision = m2.revision, context_epoch = 0, watermarks = {} } }), "context")[1]
	t.eq(pending_context ~= nil, true)
	s.selected = m2.id
	action(s, "stop")
	update.apply(s, { type = "context-prepared", id = m2.id, gen = pending_context.gen,
		revision = pending_context.revision, prompt = "迟到", needs = nil })
	t.eq(#s.topics, 2); t.eq(m2.disposition, nil)
	t.eq(m2.preparing, nil); t.eq(m2.preparation, nil); t.eq(m2.auto_task, nil)
end)

t.done()
