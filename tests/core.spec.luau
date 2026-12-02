--!strict
-- Reducer acceptance for observation-only work: ordinary ingress never spends a
-- model turn or starts workspace work, explicit @机器人 turns keep their old
-- guarantees, and retired callbacks/actions cannot mutate the feed.
local t = require("./t")
local types = require("../src/core/types")
local topic = require("../src/core/topic")
local status = require("../src/core/status")
local update = require("../src/core/update")
local views = require("../src/core/views")
local snapshot = require("../src/core/snapshot")
local schema = require("../src/shared/schema")

type Model = types.Model
type Topic = types.Topic

local WORK = {
	analyze = true, draft = true, converse = true, prepare = true,
	context = true, ["write-task"] = true, copy = true, ["stop-analysis"] = true,
	["open-task"] = true,
}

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
		message_app_link = "https://applink.feishu.cn/client/chat/open?chat=" .. (chat or "chat") .. "&message=" .. id,
	}
end

local function add(s: Model, id: string, clock: string?, chat: string?): Topic
	local chat_id = chat or "chat"
	return topic.new(s, {
		title = id,
		buckets = { { chat_id = chat_id, chat_name = "研发", chat_type = "group", messages = { raw(id, clock, nil, chat_id) } } },
	}, s.cfg.now)
end

local function action(s: Model, name: string, value: any?): ({ update.Effect }, boolean)
	return update.apply(s, { type = "action", name = name, value = value })
end

local function effects(out: { update.Effect }, kind: string): { any }
	local result = {}
	for _, e in out do if e.type == kind then table.insert(result, e) end end
	return result
end

local function work(out: { update.Effect }): number
	local count = 0
	for _, e in out do if WORK[e.type] then count += 1 end end
	return count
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

local function bot_event(s: Model, cmd: string, target: string, chat: string?): ({ update.Effect }, boolean)
	return update.apply(s, { type = "bot-event", event = { type = "im.message.receive_v1", sender_type = "user",
		message_id = cmd, sender_id = "ou_me", chat_type = "group", chat_id = chat or "chat",
		content = "@bot 排查", reply_to = target, mentions = { { id = "ou_bot" } } } })
end

local function bot_result(s: Model, cmd: string, target: string, chat: string?): ({ update.Effect }, boolean)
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

-- A verified bot command in one call: the protected topic and the turn it minted.
local function bot_turn(s: Model, cmd: string?, target: string?): (Topic, any)
	local command, replied = cmd or "om_cmd", target or "om_target"
	configure_bot(s)
	bot_event(s, command, replied)
	local out = bot_result(s, command, replied)
	local it = s.topics[#s.topics]
	return it, effects(out, "analyze")[1]
end

local function pending_cluster(id: string): any
	return { cluster_id = id, chat_id = "chat", chat_name = "研发", chat_type = "group",
		messages = { { id = id, chat_id = "chat", chat_name = "研发", chat_type = "group", sender = "甲", sender_id = "u1",
			sender_name = "甲", sender_type = "user", time = "2026-11-01 10:00:00", content = "请排查",
			mention = true, at_all = false, mine = false, deleted = false, images = {} } },
		entities = {}, mention = true, generation = 0 }
end

t.test("ordinary selection, refresh, init and tick never start model or workspace work", function()
	local s = model()
	s.cfg.visible, s.cfg.settings.background, s.cfg.settings.agent_enabled = true, true, true
	local it = add(s, "m1")
	it.analysis.phase = "queued"
	local seen = { update.apply(s, { type = "select", id = it.id }) }
	t.eq(work(seen[1]), 0, "select")
	local fetched = update.apply(s, { type = "init" })
	t.eq(#effects(fetched, "fetch"), 1); t.eq(work(fetched), 0, "init")
	local ticked = update.apply(s, { type = "tick" })
	t.eq(work(ticked), 0, "tick")
	local continued = update.apply(s, { type = "continue" })
	t.eq(work(continued), 0, "continue")
	t.eq(it.analysis.phase, "queued")
end)

t.test("retired shortcuts cannot emit work or mutate an observed topic", function()
	local s = model()
	local it = add(s, "m1")
	it.analysis.phase, it.analysis.judgment = "done", judgment("reply")
	it.analysis.session, it.buckets.chat.watermark = "sess", "m1"
	local target = topic.ensure_target(it, { chat_id = "chat", chat_name = "研发", reply_to_id = "m1" })
	target.draft = "旧稿"
	s.selected, s.command = it.id, "改一下"
	local revision, epoch = it.revision, it.context_epoch
	for _, name in { "force", "redraft", "retry", "retry-context", "edit", "copy", "primary", "confirm-task",
		"confirm-reply", "handoff-target", "confirm-target", "dismiss-target", "cite", "run-command",
		"select-target", "target-move", "mute", "unmute", "archive", "snooze", "split", "merge",
		"hide-chat", "manual-chat", "star", "stop", "stop-all", "undo", "mark" } do
		local out = action(s, name, target.target_id)
		t.eq(work(out), 0, name)
		t.eq(#effects(out, "rule"), 0, name .. " rule")
	end
	t.eq(target.status, nil); t.eq(it.disposition, nil); t.eq(it.task, nil)
	t.eq(it.revision, revision); t.eq(it.context_epoch, epoch)
	t.eq(it.analysis.session, "sess"); t.eq(it.buckets.chat.watermark, "m1")
	t.eq(it.analysis.phase, "done")
end)

t.test("a stale analysis drops its judgment and watermark and only a live turn re-reads", function()
	local s = model()
	local it, analyze = bot_turn(s)
	t.eq(analyze ~= nil, true)
	it.buckets.chat.message_ids = { "m1", "m2" }
	it.revision += 1
	local out = update.apply(s, { type = "analyzed", id = it.id, gen = analyze.gen, judgment = judgment("reply"),
		request = { gen = analyze.gen, revision = analyze.revision, context_epoch = 0, watermarks = { chat = "m2" } } })
	t.eq(it.analysis.judgment, nil); t.eq(it.buckets.chat.watermark, nil)
	local again = effects(out, "analyze")[1]
	t.eq(again ~= nil, true); t.eq(again.gen ~= analyze.gen, true)
	-- The matching successor commits the watermark.
	update.apply(s, { type = "analyzed", id = it.id, gen = again.gen, judgment = judgment("reply"), session = "s",
		request = { gen = again.gen, revision = it.revision, context_epoch = 0, resumed = true, watermarks = { chat = "m2" } } })
	t.eq(it.buckets.chat.watermark, "m2"); t.eq(it.analysis.phase, "done")
end)

t.test("a reloaded protected topic is provenance, never standing authorization", function()
	local s = model()
	local it = bot_turn(s)
	it.urgent, it.auto_task = nil, nil
	it.analysis.phase, it.analysis.gen = "queued", 0
	s.cfg.visible, s.cfg.settings.background, s.cfg.settings.agent_enabled = true, true, true
	local out = update.apply(s, { type = "init" })
	t.eq(work(out), 0)
	t.eq(it.analysis.phase, "queued")
end)

t.test("a failed bot analysis never advances a watermark or keeps a judgment", function()
	local s = model()
	local it, analyze = bot_turn(s)
	it.buckets.chat.watermark = "m0"
	update.apply(s, { type = "analyzed", id = it.id, gen = analyze.gen, error = "boom",
		request = { gen = analyze.gen, revision = it.revision, context_epoch = 0, watermarks = { chat = "m1" } } })
	t.eq(it.analysis.phase, "failed"); t.eq(it.buckets.chat.watermark, "m0")
	t.eq(it.analysis.judgment, nil)
end)

t.test("retired draft, chat and status callbacks are dropped without mutation", function()
	local s = model()
	local it, analyze = bot_turn(s)
	local target = topic.ensure_target(it, { chat_id = "chat", chat_name = "研发", reply_to_id = "m1" })
	target.draft = "保持"
	local talk = #it.talk
	local _, drafted = update.apply(s, { type = "drafted", id = it.id, target_id = target.target_id, gen = 1, draft = "新" })
	local _, conversed = update.apply(s, { type = "conversed", id = it.id, gen = 1, reply = "答", session = "s" })
	local _, spoken = update.apply(s, { type = "spoken", id = it.id, target_id = target.target_id, revision = it.revision, text = "我回复了" })
	local _, read = update.apply(s, { type = "read-status", gen = 1, found = {}, added = 1 })
	t.eq(drafted or conversed or spoken or read, false)
	t.eq(target.draft, "保持"); t.eq(#it.talk, talk); t.eq(it.analysis.phase, "running"); t.eq(it.is_read, nil)
	t.eq(analyze ~= nil, true)
end)

t.test("an authorized deep bot turn starts its task once and replays create nothing", function()
	local s = model()
	local it, analyze = bot_turn(s)
	local assessed = update.apply(s, { type = "analyzed", id = it.id, gen = analyze.gen, judgment = judgment("deep"), session = "s",
		request = { gen = analyze.gen, revision = it.revision, context_epoch = 0, watermarks = {} } })
	local req = effects(assessed, "context")[1]
	t.eq(req ~= nil, true); t.eq(it.preparation.auto, true)
	local launched = update.apply(s, { type = "context-prepared", id = it.id, gen = req.gen, revision = req.revision,
		prompt = "机器人任务", needs = nil })
	local write = effects(launched, "write-task")[1]
	t.eq(write ~= nil, true); t.eq(write.auto, true); t.eq(it.disposition, "doing")
	t.eq((it.task :: types.Task).auto, true)
	-- The same command is never authorized twice.
	bot_event(s, "om_cmd", "om_target")
	local replay = bot_result(s, "om_cmd", "om_target")
	t.eq(#s.topics, 1); t.eq(work(replay), 0)
end)

t.test("a task result is recorded once and never becomes an outward draft", function()
	local s = model()
	local it = add(s, "m1")
	local target = topic.ensure_target(it, { chat_id = "chat", chat_name = "研发", reply_to_id = "m1" })
	target.draft = "已有稿"
	it.disposition = "doing"
	it.task = { phase = "working", new_messages = 0, request_id = 1, revision = 0,
		task_text = "排查", workspace = "/w", default_workspace = "/w" }
	local state: any = { version = 2, matter_id = it.id, revision = 0, request_id = 1, state = "done",
		result = "结论\n<reply>不应复制的对外稿</reply>" }
	local first = update.apply(s, { type = "tasks", tasks = { [it.id] = state } })
	t.eq(#effects(first, "workbench-event"), 1)
	t.eq(string.find((it.task :: types.Task).result or "", "不应复制的对外稿", 1, true) ~= nil, true)
	t.eq(target.draft, "已有稿"); t.eq(#effects(first, "copy"), 0)
	local again = update.apply(s, { type = "tasks", tasks = { [it.id] = state } })
	t.eq(#effects(again, "workbench-event"), 0)
end)

t.test("ordinary observation never authorizes a bot command", function()
	local s = model(); s.fetch_gen = 1
	configure_bot(s)
	local message = { id = "om_cmd", chat_id = "chat", chat_name = "研发", chat_type = "group", sender_id = "ou_me",
		sender_name = "我", sender_type = "user", time = "2026-11-01 10:00:00", content = "@bot 排查",
		mention = true, mine = true, deleted = false, images = {} }
	update.apply(s, { type = "fetch-page", gen = 1, chat_id = "chat",
		pending = { c1 = { cluster_id = "c1", chat_id = "chat", chat_name = "研发", chat_type = "group",
			messages = { message }, entities = {}, mention = true, generation = 0 } } })
	t.eq(s.bot_seen == nil or next(s.bot_seen) == nil, true)
	t.eq(#s.topics, 0); t.eq(#s.pending_clusters.c1.messages, 1)
end)

t.test("a verified bot command authorizes once across replay and arrival order", function()
	local s = model()
	configure_bot(s)
	local out = bot_event(s, "om_cmd", "om_target")
	t.eq(#effects(out, "bot-fetch"), 1)
	bot_result(s, "om_cmd", "om_target")
	t.eq(#s.topics, 1); t.eq(s.topics[1].bot_profile, "dedicated")
	t.eq((s.bot_seen :: any)["dedicated:om_cmd"], true)
	t.eq(#effects(bot_event(s, "om_cmd", "om_target"), "bot-fetch"), 0)
	t.eq(work(bot_result(s, "om_cmd", "om_target")), 0); t.eq(#s.topics, 1)
	-- A callback for a different chat is refused without a receipt.
	local s2 = model()
	configure_bot(s2)
	bot_event(s2, "om_cmd", "om_target")
	update.apply(s2, { type = "bot-message", command = "om_cmd", bot_profile = "dedicated",
		message = { message_id = "om_target", chat_id = "other", content = "x", create_time = "2026-11-01 09:59:00" } })
	t.eq(#s2.topics, 0); t.eq(s2.bot_seen == nil or next(s2.bot_seen) == nil, true)
	-- A bot command never reopens a muted topic.
	local s3 = model()
	configure_bot(s3)
	local muted = add(s3, "om_target")
	muted.disposition = "muted"
	local revision, epoch = muted.revision, muted.context_epoch
	bot_event(s3, "om_cmd", "om_target"); bot_result(s3, "om_cmd", "om_target")
	t.eq(muted.disposition, "muted"); t.eq(muted.revision, revision); t.eq(muted.context_epoch, epoch)
	t.eq(#s3.topics, 2)
end)

t.test("cluster callbacks apply atomically and a stale generation consumes nothing", function()
	local s = model(); s.cfg.visible, s.cfg.settings.agent_enabled = true, true
	s.pending_clusters.c1 = pending_cluster("c1")
	update.apply(s, { type = "continue" })
	s.cfg.now += 46
	local effect = effects(update.apply(s, { type = "continue" }), "cluster")[1]
	t.eq(effect ~= nil, true); t.eq(effect.gen, s.cluster_gen)
	update.apply(s, { type = "clustered", gen = effect.gen, batch = effect.batch,
		routes = { { cluster_id = "c1", action = "create", temp_id = "n1", title = "主题", summary = "摘要", entities = {} } } })
	t.eq(#s.topics, 1); t.eq(next(s.pending_clusters), nil)
	s.pending_clusters.c2 = pending_cluster("c2")
	update.apply(s, { type = "continue" })
	s.cfg.now += 46
	effect = effects(update.apply(s, { type = "continue" }), "cluster")[1]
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
	t.eq(s.loaded, true); t.eq(s.chat_watermarks.chat, "2026-11-01 10:10:00")
	t.eq(s.seen_message_ids.m1.chat_id, "chat"); t.eq(#s.pending_clusters.c1.messages, 1)
	t.eq(#effects(out, "save-now"), 1)
	t.eq(#effects(update.apply(s, { type = "fetch-page", gen = 4, chat_id = "chat", pending = page }), "save-now"), 1)
	t.eq(#s.pending_clusters.c1.messages, 1)
	local before = s.chat_watermarks.chat
	update.apply(s, { type = "fetch-search", gen = 4, pending = page })
	t.eq(s.chat_watermarks.chat, before); t.eq(#s.pending_clusters.c1.messages, 1)
	local s2 = model(); s2.fetch_gen = 9
	update.apply(s2, { type = "fetch-page", gen = 9, chat_id = "chat", pending = {}, error = "page-a" })
	update.apply(s2, { type = "fetched", gen = 9, cursors = {}, error = "final-b" })
	assert(s2.problem and string.find(s2.problem, "page-a", 1, true) and string.find(s2.problem, "final-b", 1, true))
end)

t.test("pending reply chains survive a chat rename and reload without losing evidence", function()
	local s = model(); s.fetch_gen = 1
	update.apply(s, { type = "fetch-page", gen = 1, chat_id = "chat",
		pending = pending_page("chat:root", { pending_message("root") }) })
	local reply = pending_message("reply", "chat", "恢复后补充的消息")
	reply.chat_name = "研发（已恢复）"
	reply.root_id = "root"
	local page = pending_page("chat:root", { reply })
	page[1].chat_name = reply.chat_name
	update.apply(s, { type = "fetch-page", gen = 1, chat_id = "chat", pending = page })
	local saved = snapshot.encode(s)
	local loaded = snapshot.decode(saved, s.cfg)
	assert(loaded)
	local chain = loaded.pending_clusters["chat:root"]
	t.eq(#chain.messages, 2)
	t.eq(chain.messages[1].id, "root")
	t.eq(chain.messages[1].chat_name, "研发")
	t.eq(chain.messages[2].id, "reply")
	t.eq(chain.messages[2].chat_name, reply.chat_name)
	t.eq(chain.messages[2].content, reply.content)
	t.eq(chain.messages[2].root_id, "root")
	t.eq(loaded.seen_message_ids.reply.chat_id, "chat")
	-- Only mutable names may differ, never the conversation or its type.
	saved.pending_clusters["chat:root"].messages[2].chat_id = "other-chat"
	t.errors(function() snapshot.decode(saved, s.cfg) end, "messages[2]")
	saved.pending_clusters["chat:root"].messages[2].chat_id = "chat"
	saved.pending_clusters["chat:root"].messages[2].chat_type = "p2p"
	t.errors(function() snapshot.decode(saved, s.cfg) end, "messages[2]")
end)

t.test("bot bodies leave real reply chains and never re-route later history", function()
	local s = model(); s.fetch_gen = 1
	configure_bot(s)
	local page = pending_page("chat:root", {
		pending_message("om_other", "chat", "同帖其他证据"),
		pending_message("om_cmd", "chat", "@bot 排查"),
		pending_message("om_target", "chat", "订单报错"),
	})
	update.apply(s, { type = "fetch-page", gen = 1, chat_id = "chat", pending = page })
	bot_event(s, "om_cmd", "om_target"); bot_result(s, "om_cmd", "om_target")
	t.eq(#s.topics, 1)
	t.eq((s.seen_message_ids :: any).om_cmd ~= nil, true)
	t.eq((s.seen_message_ids :: any).om_target ~= nil, true)
	local unit = s.pending_clusters["chat:root"]
	t.eq(unit ~= nil and #unit.messages == 1 and unit.messages[1].id == "om_other", true)
	-- Bot first: later history cannot route the owned bodies again.
	local s2 = model(); s2.fetch_gen = 2
	configure_bot(s2)
	bot_event(s2, "om_cmd", "om_target"); bot_result(s2, "om_cmd", "om_target")
	update.apply(s2, { type = "fetch-page", gen = 2, chat_id = "chat",
		pending = pending_page("chat:root", { pending_message("om_other"), pending_message("om_cmd"), pending_message("om_target") }) })
	t.eq(#s2.topics, 1)
	local kept = s2.pending_clusters["chat:root"]
	t.eq(kept ~= nil and #kept.messages == 1 and kept.messages[1].id == "om_other", true)
	-- Receipts survive encode/decode: a reload cannot re-authorize.
	local restored = snapshot.decode(snapshot.encode(s2), s2.cfg) :: Model
	t.eq((restored.bot_seen :: any)["dedicated:om_cmd"], true)
	t.eq(#effects(bot_event(restored, "om_cmd", "om_target"), "bot-fetch"), 0)
	t.eq(work(bot_result(restored, "om_cmd", "om_target")), 0); t.eq(#restored.topics, 1)
end)

t.test("an in-flight cluster reply containing the command is invalidated, not applied", function()
	local s = model(); s.cfg.visible, s.cfg.settings.agent_enabled = true, true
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
	bot_event(s, "om_cmd", "om_target"); bot_result(s, "om_cmd", "om_target")
	t.eq(#s.topics, 1); t.eq(s.cluster_gen > effect.gen, true)
	update.apply(s, { type = "clustered", gen = effect.gen, batch = effect.batch,
		routes = { { cluster_id = "chat:root", action = "create", temp_id = "n1", title = "旧", summary = "", entities = {} } } })
	t.eq(#s.topics, 1)
	local unit = s.pending_clusters["chat:root"]
	t.eq(unit ~= nil and #unit.messages == 1 and unit.messages[1].id == "om_other", true)
end)

t.test("facts expose the active feed with progress and route archived/quiet topics to history, excluding bot topics", function()
	local s = model()
	local a = add(s, "a", "2026-11-01 09:00:00")
	a.buckets.chat.latest_time = "2026-11-01 09:00:00"
	topic.commit_progress(a, { { summary = "进展 A", evidence = { { chat_id = "chat", message_id = "a" } } } })
	local b = add(s, "b", "2026-11-01 11:00:00")
	b.buckets.chat.latest_time = "2026-11-01 11:00:00"
	topic.commit_progress(b, { { summary = "进展 B", evidence = { { chat_id = "chat", message_id = "b" } } } })
	local c = add(s, "c", "2026-11-01 12:00:00")
	c.buckets.chat.latest_time, c.disposition = "2026-11-01 12:00:00", "archived"
	local d = add(s, "d", "2026-11-01 13:00:00")
	d.buckets.chat.latest_time, d.disposition = "2026-11-01 13:00:00", "muted"
	topic.commit_progress(d, { { summary = "进展 D", evidence = { { chat_id = "chat", message_id = "d" } } } })
	local it = bot_turn(s)
	s.view, s.filter = "fyi", "all"
	local facts = update.facts(s)
	t.eq(#facts.queue, 3)
	t.eq(facts.queue[1].id, d.id); t.eq(facts.queue[2].id, b.id); t.eq(facts.queue[3].id, a.id)
	for _, item in facts.queue do t.eq(item.id ~= it.id, true) end
	t.eq(#views.visible(s.topics, { view = "observed", filter = "all", shelf = "history" }), 1)
	t.eq(#views.visible(s.topics, { view = "bot", bot_profile = "dedicated" }), 1)
	t.eq(#facts.filters, 4)
end)

t.test("progress is preserved, ordered last-current, and never fabricated", function()
	local s = model()
	local it = add(s, "m1")
	local bucket = it.buckets.chat
	table.insert(bucket.messages, { id = "old", sender = "甲", time = "2026-10-31 09:00:00", content = "旧",
		deleted = false, mine = false, chat_id = "chat" })
	table.insert(bucket.message_ids, 2, "old")
	bucket.latest_link = "https://applink.feishu.cn/client/message/open?wrong=1"
	it.progress = {
		{ summary = "开始", at = "2026-10-31 09:00:00", evidence = { { chat_id = "chat", message_id = "old" } } },
		{ summary = "进展", at = "2026-11-01 10:00:00", evidence = { { chat_id = "chat", message_id = "m1" } } },
	}
	local snapshot_progress = snapshot.encode(s)
	update.apply(s, { type = "select", id = it.id })
	update.apply(s, { type = "tick" })
	update.apply(s, { type = "init" })
	local progress = it.progress :: { types.ProgressEntry }
	t.eq(#progress, 2); t.eq(progress[2].summary, "进展")
	local facts = update.facts(s)
	t.eq(#facts.progress, 2); t.eq((facts.current_progress :: types.ProgressEntry).summary, "进展")
	-- An older message without its own link never borrows the bucket's latest link.
	local sources = views.progress_sources(it, progress[1])
	t.eq(sources[1].link, nil)
	local out = action(s, "open-evidence", "chat:old")
	t.eq(#effects(out, "open"), 0); t.eq(#effects(out, "toast"), 1)
	out = action(s, "open-evidence", "chat:m1")
	t.eq(#effects(out, "open"), 1)
	out = action(s, "open-evidence", "chat:missing")
	t.eq(#effects(out, "open"), 0); t.eq(#effects(out, "toast"), 1)
	-- Migration keeps no history and invents none.
	local migrated = assert(snapshot.decode({ version = 1, items = { { id = "om_source", chat_id = "oc_group",
		chat = "发布群", chat_type = "group", name = "用户", sender_id = "ou_source", sender_type = "user",
		time = "2026-11-25 12:30", content = "发版前核对", deleted = false, mention = true, via = "@我",
		folded = {}, agent = "done",
		analysis = { state = "deep", pri = "P1", summary = "核对", why = "风险操作", risk = "需要审批",
			draft = "", task = { title = "核对", prompt = "检查发布单" } } } } }, s.cfg))
	t.eq(migrated.topics[1].progress, nil)
	assert(snapshot_progress ~= nil)
end)

t.test("a paused workbench keeps pending evidence and arms no wake until resumed", function()
	local s = model()
	s.loaded = true
	s.cfg.visible, s.cfg.settings.background, s.cfg.settings.agent_enabled = true, false, false
	s.pending_clusters.c1 = pending_cluster("c1")
	local paused = update.apply(s, { type = "continue" })
	t.eq(#effects(paused, "cluster"), 0); t.eq(#effects(paused, "wake"), 0)
	t.eq(next(s.pending_clusters) ~= nil, true)
	s.cfg.settings.agent_enabled = true
	local resumed = update.apply(s, { type = "continue" })
	t.eq(#effects(resumed, "cluster"), 0); t.eq(#effects(resumed, "wake"), 1)
	s.cfg.now += 46
	t.eq(#effects(update.apply(s, { type = "continue" }), "cluster"), 1)
end)

t.test("a paused observation keeps refreshing while spending no model turn", function()
	local s = model()
	s.loaded = true
	s.cfg.visible, s.cfg.settings.background, s.cfg.settings.agent_enabled = true, false, false
	s.last_refresh = s.cfg.now - 600
	local out = update.apply(s, { type = "tick" })
	t.eq(#effects(out, "fetch"), 1); t.eq(work(out), 0)
	local it = add(s, "m1")
	it.analysis.phase = "queued"
	t.eq(#effects(update.apply(s, { type = "init" }), "analyze"), 0)
end)

t.test("reading preferences survive reload without interrupting observation", function()
	local s = model()
	s.loaded = true
	s.cfg.settings.agent_enabled, s.cfg.settings.background = true, true
	s.cfg.settings.chat_scope = "recent_active"
	local function observe(id: string, first: boolean, summary: string?)
		s.pending_clusters[id] = pending_cluster(id)
		update.apply(s, { type = "continue" })
		s.cfg.now += 46
		local batch = assert(effects(update.apply(s, { type = "wake" }), "cluster")[1])
		local route: any = {cluster_id = id, progress = if summary then
			{summary = summary, evidence = {{chat_id = "chat", message_id = id}}} else "unchanged"}
		if first then
			route.action, route.temp_id, route.title = "create", "release", "发布进度"
		else
			route.action, route.topic_id = "attach", s.topics[1].id
		end
		local out = update.apply(s, {type = "clustered", gen = batch.gen, batch = batch.batch, routes = {route}})
		t.eq(work(out), 0)
		t.eq(next(s.pending_clusters), nil)
	end
	observe("start", true, "灰度暂停")
	local id = s.topics[1].id
	t.eq(views.has_new_progress(s.topics[1]), true)
	action(s, "follow", id)
	t.eq(views.has_new_progress(s.topics[1]), true, "star does not read")
	update.apply(s, {type = "select", id = id})
	t.eq(views.has_new_progress(s.topics[1]), false)
	action(s, "shelve-until", id)
	t.eq(#update.facts(s).queue, 0)
	s = assert(snapshot.decode(snapshot.encode(s), s.cfg))
	observe("ack", false, nil)
	t.eq(s.topics[1].shelved, "until_progress"); t.eq(views.has_new_progress(s.topics[1]), false)
	observe("resume", false, "灰度重启")
	t.eq(#s.topics, 1); t.eq(s.topics[1].shelved, nil)
	action(s, "shelf", "following")
	t.eq(update.facts(s).queue[1].id, id); t.eq(views.has_new_progress(s.topics[1]), true)
	action(s, "shelve-always", id)
	observe("done", false, "发布完成")
	t.eq(#update.facts(s).queue, 0)
	action(s, "shelf", "shelved")
	t.eq(update.facts(s).queue[1].id, id)
	action(s, "restore", id)
	action(s, "shelf", "all")
	t.eq(update.facts(s).queue[1].followed, true); t.eq(views.has_new_progress(s.topics[1]), true)
end)

t.test("mark controls never select another row or mutate excluded topics", function()
	local s = model()
	local first, other, hidden = add(s, "first"), add(s, "other"), add(s, "hidden")
	topic.commit_progress(first, { { summary = "进展1", evidence = { { chat_id = "chat", message_id = "first" } } } })
	topic.commit_progress(other, { { summary = "进展2", evidence = { { chat_id = "chat", message_id = "other" } } } })
	s.selected, hidden.hidden = first.id, true
	action(s, "follow", other.id)
	t.eq(other.followed, true); t.eq(s.selected, first.id); t.eq(s.reading, nil)
	action(s, "follow", hidden.id)
	t.eq(hidden.followed, nil)
	action(s, "more", first.id); t.eq(s.more_for, first.id)
	action(s, "shelf", "following"); t.eq(s.more_for, nil); t.eq(s.selected, other.id)
	action(s, "shelve-always", first.id)
	t.eq(first.shelved, nil, "stale action cannot mutate a different shelf")
	action(s, "follow", other.id); t.eq(#update.facts(s).queue, 0); t.eq(s.selected, nil)
end)

t.test("paging through a large shelf does not mark progress as read or fetch older messages", function()
	local s = model()
	for i = 1, views.PAGE_SIZE + 1 do
		local id = tostring(i)
		local item = add(s, id)
		topic.commit_progress(item, {{summary = "进展 " .. id, evidence = {{chat_id = "chat", message_id = id}}}})
	end
	local queue = update.facts(s).queue
	s.selected = queue[1].id
	local last = queue[#queue]
	local out = action(s, "queue-page", "1")
	t.eq(s.selected, last.id); t.eq(s.reading, nil); t.eq(views.has_new_progress(last), true)
	t.eq(#effects(out, "fetch"), 0)
	action(s, "queue-page", "-1"); t.eq(s.selected, queue[1].id)
end)

t.done()
